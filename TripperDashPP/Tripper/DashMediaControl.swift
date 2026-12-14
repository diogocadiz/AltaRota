//
//  DashMediaControl.swift
//  TripperDashPP
//
//  The dash now-playing screen, both directions, for the Music app.
//
//  Buttons: while the now-playing screen is up the Tripper's joystick emits
//  CONTEXT-DEPENDENT codes (see `K1GPacket.DashButton`): `prevTrack` (0x0a) /
//  `nextTrack` (0x09), `playPause` (0x05) and `volumeUp` / `volumeDown`
//  (0x06 / 0x07), all seen on the bike. `AppStatus.wireDashButtons()`
//  routes them here.
//
//  Song details: `nowPlaying()` snapshots title / artist / album / playing
//  for `BikeLink.sendMusic`, and `onChange` fires on the Music app's
//  now-playing-item and playback-state notifications.
//
//  IMPLEMENTATION NOTE — what this can and cannot control:
//  `MPMusicPlayerController.systemMusicPlayer` needs no special entitlement.
//  It drives and reads the SYSTEM music player — Apple Music / the built-in
//  Music app queue. It does NOT control or read third-party players
//  (Spotify, YouTube Music, etc.); Apple exposes no public API for an
//  arbitrary now-playing app. While another app plays (Spotify…) and the
//  Music app isn't playing, play/pause is ignored (`play()` would resume a
//  stale Music item and stop the other app) and the dash shows no song;
//  next/previous still go to the Music app queue as before. Reading the song
//  needs the Media & Apple Music permission (NSAppleMusicUsageDescription);
//  this file only checks it and never prompts (PermissionsView asks).
//  Matches the app's keyless stance elsewhere (CLAUDE.md).
//
//  Concurrency: Apple requires the music player on the main thread, so the
//  whole type is `@MainActor` — the button callback in AppStatus already
//  runs on the main actor.
//

import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import MediaPlayer
import Observation
import os.log
import Security
#if canImport(AuthenticationServices)
import AuthenticationServices
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Thin wrapper over the system music player for the dash now-playing
/// screen. Holds no queue of its own: it forwards commands to, and reads
/// from, whatever the system Music app is playing.
@MainActor
final class DashMediaControl {

    private let player = MPMusicPlayerController.systemMusicPlayer
    let spotify = SpotifyClient()
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "DashMediaControl")
    private var generatingNotifications = false
    /// When the Music app was last seen playing. After a pause it fades out
    /// and iOS still reports it as other audio for under a second (bike log
    /// 2026-12-06: every dash pause sent "no source", then the card ~0.8 s
    /// later), so it stays the rider's music for `fadeGrace` after playing.
    private var lastPlayingAt = Date.distantPast
    private var lastState = MPMusicPlaybackState.stopped
    nonisolated static let fadeGrace: TimeInterval = 2

    /// Called on the main actor when the Music app or Spotify changes song or
    /// playback state.
    var onChange: (() -> Void)?

    init() {
        for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange,
                     .MPMusicPlayerControllerPlaybackStateDidChange] {
            _ = NotificationCenter.default.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                // `queue: .main`: already on the main actor (same as DeviceTelemetry).
                MainActor.assumeIsolated { self?.onChange?() }
            }
        }
        spotify.onChange = { [weak self] in
            self?.onChange?()
        }
    }

    /// True when the built-in Apple Music player owns audio right now;
    /// otherwise a connected Spotify session handles joystick commands and
    /// feeds the dash now-playing screen.
    private var shouldRouteToSpotify: Bool {
        guard spotify.isConnected else { return false }
        return player.playbackState != .playing
    }

    /// Dash "next track" (button 0x09). Drives Spotify when connected and
    /// Apple Music isn't playing; otherwise skips the system Music app.
    func skipToNext() {
        if shouldRouteToSpotify {
            log.info("Dash → skip to NEXT track (Spotify Web API)")
            Task { await spotify.nextTrack() }
            return
        }
        log.info("Dash → skip to NEXT track (system music player)")
        player.skipToNextItem()
    }

    /// Dash "previous track" (button 0x0a). Drives Spotify when connected and
    /// Apple Music isn't playing; otherwise skips the system Music app.
    func skipToPrevious() {
        if shouldRouteToSpotify {
            log.info("Dash → skip to PREVIOUS track (Spotify Web API)")
            Task { await spotify.previousTrack() }
            return
        }
        log.info("Dash → skip to PREVIOUS track (system music player)")
        player.skipToPreviousItem()
    }

    /// Dash "play/pause" (button 0x05): pause when playing, otherwise play.
    func togglePlayPause() {
        if shouldRouteToSpotify {
            log.info("Dash → PLAY/PAUSE (Spotify Web API)")
            Task { await spotify.togglePlayPause() }
            return
        }
        let pause = Self.shouldPause(player.playbackState)
        guard ownsMusicNow() else {
            log.info("Dash → play/pause ignored: another app is playing audio")
            return
        }
        log.info("Dash → \(pause ? "PAUSE" : "PLAY", privacy: .public) (system music player)")
        if pause { player.pause() } else { player.play() }
    }

    /// Dash volume up / down (0x06 / 0x07): system volume in 1/16 steps,
    /// like the phone's buttons. The player's `volume` is marked unavailable
    /// to Swift (deprecated since iOS 7; the only replacement is an on-screen
    /// `MPVolumeView`, useless with the phone locked), so it is set through
    /// KVC on the Objective-C property, guarded so a missing property is a
    /// logged no-op, not a crash. Works on the bike, also with the screen
    /// off (iOS 27.2.1, 2026-12-06). `AVAudioSession.outputVolume` stayed at
    /// 0.4 throughout that test, so it is not logged: it doesn't track this.
    func changeVolume(up: Bool) {
        let dir = up ? "UP" : "DOWN"
        guard player.responds(to: NSSelectorFromString("volume")),
              player.responds(to: NSSelectorFromString("setVolume:")),
              let before = (player.value(forKey: "volume") as? NSNumber)?.floatValue else {
            log.info("Dash → volume \(dir, privacy: .public) ignored: player has no volume property")
            return
        }
        let target = min(1, max(0, before + Float(up ? 1 : -1) / 16))
        player.setValue(target, forKey: "volume")
        let after = (player.value(forKey: "volume") as? NSNumber)?.floatValue ?? -1
        log.info("Dash → volume \(dir, privacy: .public): player \(before, privacy: .public) → \(target, privacy: .public) (reads \(after, privacy: .public))")
    }

    /// Only `.playing` pauses; paused, stopped, interrupted and seeking all
    /// resume playback.
    nonisolated static func shouldPause(_ state: MPMusicPlaybackState) -> Bool {
        state == .playing
    }

    /// The Music app is the rider's music unless it isn't playing (and
    /// didn't just play: the pause fade) while another app is
    /// (`isOtherAudioPlaying` is also true for the Music app itself, hence
    /// the `.playing` check first).
    nonisolated static func ownsMusic(_ state: MPMusicPlaybackState, otherAudioPlaying: Bool,
                                      playedRecently: Bool = false) -> Bool {
        state == .playing || playedRecently || !otherAudioPlaying
    }

    private func ownsMusicNow() -> Bool {
        let state = player.playbackState
        // Stamp while playing and on the first sighting after it, so a pause
        // from Control Center / AirPods counts from when it was seen.
        // Only a recent `.playing` sighting: one from before a suspension
        // (hours old) must not fake ownership over another app.
        if state == .playing
            || (lastState == .playing && Date().timeIntervalSince(lastPlayingAt) < Self.fadeGrace) {
            lastPlayingAt = Date()
        }
        lastState = state
        return Self.ownsMusic(state,
                              otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying,
                              playedRecently: Date().timeIntervalSince(lastPlayingAt) < Self.fadeGrace)
    }

    /// True when Spotify is currently handling playback (connected and Apple
    /// Music isn't playing).
    var isUsingSpotify: Bool { shouldRouteToSpotify }

    /// Album cover thumbnail (`CGImage`) for the active song — either Apple
    /// Music's local artwork or Spotify's cached cover downloaded from the
    /// Web API. Used by the 6-second on-map mini-card.
    func nowPlayingArtwork() -> CGImage? {
        if MPMediaLibrary.authorizationStatus() == .authorized,
           let item = player.nowPlayingItem,
           ownsMusicNow() {
            return item.artwork?.image(at: CGSize(width: 72, height: 72))?.cgImage
        }
        if spotify.isConnected {
            return spotify.currentArtworkImage
        }
        return nil
    }

    /// The current song for the dash now-playing card: Apple Music when it
    /// owns playback, else Spotify's cached now-playing snapshot (with a
    /// throttled 5-second background refresh while connected).
    func nowPlaying() -> K1GPacket.NowPlaying? {
        if MPMediaLibrary.authorizationStatus() == .authorized {
            if !generatingNotifications {
                player.beginGeneratingPlaybackNotifications()
                generatingNotifications = true
            }
            if let item = player.nowPlayingItem, ownsMusicNow() {
                return K1GPacket.NowPlaying(
                    title: item.title ?? "",
                    artist: item.artist ?? "",
                    album: item.albumTitle ?? "",
                    playing: player.playbackState == .playing
                )
            }
        }

        if spotify.isConnected {
            spotify.pollIfDue()
            return spotify.currentTrack
        }
        return nil
    }
}

// MARK: - Spotify OAuth 2.0 PKCE & Web API Client

/// Secure Keychain persistence for Spotify PKCE tokens and user Client ID.
nonisolated enum SpotifyKeychain {
    private static let service = "eu.kolaczek.tripperdashpp.spotify"

    struct Tokens: Codable, Sendable {
        let clientID: String
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
    }

    static func save(_ tokens: Tokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        clear()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "oauth_tokens",
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load() -> Tokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "oauth_tokens",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let tokens = try? JSONDecoder().decode(Tokens.self, from: data)
        else { return nil }
        return tokens
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "oauth_tokens",
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Zero-dependency Spotify Web API client using OAuth 2.0 PKCE (no client
/// secret, no backend server). Uses the app's existing `tripperdash://` URL
/// scheme (`tripperdash://spotify-callback`) and runs over cellular in
/// parallel to the Tripper Dash Wi-Fi link.
@MainActor
@Observable
final class SpotifyClient: NSObject {

    nonisolated static let redirectURI = "tripperdash://spotify-callback"
    nonisolated static let callbackScheme = "tripperdash"
    nonisolated static let scopes = "user-read-playback-state user-modify-playback-state user-read-currently-playing"

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "Spotify")

    private(set) var isConnected: Bool = false
    private(set) var currentTrack: K1GPacket.NowPlaying?
    private(set) var currentArtworkURL: URL?
    @ObservationIgnored private(set) var currentArtworkImage: CGImage?
    private(set) var lastError: String?
    private(set) var savedClientID: String = ""

    /// Fires on track/play-state/artwork change so `AppStatus.syncDashMusic()`
    /// pushes the update to the Tripper Dash and its 6s on-map music card.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private var tokens: SpotifyKeychain.Tokens?
    @ObservationIgnored private var lastPollAt: Date = .distantPast
    @ObservationIgnored private var pollInFlight = false
    @ObservationIgnored private var artworkCache: [URL: CGImage] = [:]
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private static let pollIntervalSeconds: TimeInterval = 5

    #if canImport(AuthenticationServices)
    @ObservationIgnored private var authSession: ASWebAuthenticationSession?
    #endif

    @ObservationIgnored private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        cfg.allowsCellularAccess = true
        return URLSession(configuration: cfg)
    }()

    override init() {
        super.init()
        if let saved = SpotifyKeychain.load() {
            tokens = saved
            savedClientID = saved.clientID
            isConnected = true
        }
    }

    enum SpotifyError: LocalizedError {
        case emptyClientID
        case cancelled
        case invalidCallback
        case httpError(Int, String)
        case notConnected
        var errorDescription: String? {
            switch self {
            case .emptyClientID:
                return "Informe o Client ID do seu app no Spotify Developer Dashboard."
            case .cancelled:
                return "Login no Spotify cancelado."
            case .invalidCallback:
                return "Resposta inválida do login do Spotify."
            case .httpError(let code, let detail):
                if code == 403 {
                    return "Spotify exige conta Premium para controle de reprodução (HTTP 403)."
                }
                if code == 404 {
                    return "Nenhum dispositivo Spotify ativo no momento — dê play no Spotify primeiro."
                }
                return "Erro na API do Spotify (HTTP \(code)): \(detail)"
            case .notConnected:
                return "Spotify não conectado."
            }
        }
    }

    // MARK: - PKCE helpers (pure, unit-testable)

    nonisolated static func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    nonisolated static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func authorizeURL(clientID: String, codeChallenge: String, state: String) -> URL? {
        var comps = URLComponents(string: "https://accounts.spotify.com/authorize")
        comps?.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "state", value: state),
        ]
        return comps?.url
    }

    /// Decoded Spotify track + best compact album artwork URL (`64–300 px`).
    nonisolated struct DecodedTrack: Equatable, Sendable {
        let nowPlaying: K1GPacket.NowPlaying
        let artworkURL: URL?
    }

    /// Decode Spotify `/v1/me/player/currently-playing` JSON into track metadata
    /// plus the best compact album cover URL (prefers `64–300 px` for quick
    /// cellular download onto the 34×34 dash thumbnail).
    nonisolated static func decodeCurrentlyPlayingWithArtwork(_ data: Data) -> DecodedTrack? {
        guard !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let item = root["item"] as? [String: Any]
        else { return nil }

        let title = (item["name"] as? String) ?? ""
        let artists = (item["artists"] as? [[String: Any]] ?? [])
            .compactMap { $0["name"] as? String }
            .joined(separator: ", ")
        let albumObj = item["album"] as? [String: Any]
        let album = (albumObj?["name"] as? String) ?? ""
        let playing = (root["is_playing"] as? Bool) ?? false

        guard !title.isEmpty || !artists.isEmpty else { return nil }

        let images = (albumObj?["images"] as? [[String: Any]] ?? [])
            .compactMap { dict -> (width: Int, url: URL)? in
                guard let urlStr = dict["url"] as? String,
                      let url = URL(string: urlStr) else { return nil }
                let w = (dict["width"] as? Int) ?? 300
                return (w, url)
            }
        // Pick the smallest image ≥ 64 px (usually 64 or 300 px); fall back to first.
        let artworkURL = images
            .filter { $0.width >= 64 }
            .min(by: { $0.width < $1.width })?.url
            ?? images.first?.url

        return DecodedTrack(
            nowPlaying: K1GPacket.NowPlaying(title: title, artist: artists, album: album, playing: playing),
            artworkURL: artworkURL
        )
    }

    /// Decode Spotify `/v1/me/player/currently-playing` JSON into `K1GPacket.NowPlaying`.
    nonisolated static func decodeCurrentlyPlaying(_ data: Data) -> K1GPacket.NowPlaying? {
        decodeCurrentlyPlayingWithArtwork(data)?.nowPlaying
    }

    // MARK: - OAuth Login / Disconnect

    func connect(clientID rawClientID: String) async throws {
        let clientID = rawClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { throw SpotifyError.emptyClientID }

        let verifier = Self.generateCodeVerifier()
        let challenge = Self.codeChallenge(for: verifier)
        let stateToken = UUID().uuidString
        guard let authURL = Self.authorizeURL(clientID: clientID,
                                              codeChallenge: challenge,
                                              state: stateToken) else {
            throw SpotifyError.invalidCallback
        }

        let callbackURL = try await startAuthSession(url: authURL)
        guard let comps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
              comps.queryItems?.first(where: { $0.name == "state" })?.value == stateToken
        else {
            throw SpotifyError.invalidCallback
        }

        let exchanged = try await exchangeCode(code, clientID: clientID, verifier: verifier)
        tokens = exchanged
        savedClientID = clientID
        SpotifyKeychain.save(exchanged)
        isConnected = true
        lastError = nil
        await refreshNowPlaying()
    }

    func disconnect() {
        tokens = nil
        isConnected = false
        currentTrack = nil
        lastError = nil
        SpotifyKeychain.clear()
        onChange?()
    }

    private func startAuthSession(url: URL) async throws -> URL {
        #if canImport(AuthenticationServices)
        return try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: Self.callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.authSession = nil
                    if let callbackURL {
                        cont.resume(returning: callbackURL)
                    } else if let asErr = error as? ASWebAuthenticationSessionError,
                              asErr.code == .canceledLogin {
                        cont.resume(throwing: SpotifyError.cancelled)
                    } else {
                        cont.resume(throwing: error ?? SpotifyError.invalidCallback)
                    }
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.authSession = session
            session.start()
        }
        #else
        throw SpotifyError.invalidCallback
        #endif
    }

    private func exchangeCode(_ code: String,
                              clientID: String,
                              verifier: String) async throws -> SpotifyKeychain.Tokens {
        let body = formEncode([
            ("client_id", clientID),
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", Self.redirectURI),
            ("code_verifier", verifier),
        ])
        return try await requestToken(body: body, clientID: clientID, fallbackRefresh: "")
    }

    private func ensureValidAccessToken() async throws -> String {
        guard var t = tokens else { throw SpotifyError.notConnected }
        if Date() < t.expiresAt.addingTimeInterval(-60) {
            return t.accessToken
        }
        let body = formEncode([
            ("client_id", t.clientID),
            ("grant_type", "refresh_token"),
            ("refresh_token", t.refreshToken),
        ])
        t = try await requestToken(body: body, clientID: t.clientID, fallbackRefresh: t.refreshToken)
        tokens = t
        SpotifyKeychain.save(t)
        return t.accessToken
    }

    private func requestToken(body: Data,
                              clientID: String,
                              fallbackRefresh: String) async throws -> SpotifyKeychain.Tokens {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty
        else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw SpotifyError.httpError(code, msg)
        }
        let refresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackRefresh
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        return SpotifyKeychain.Tokens(
            clientID: clientID,
            accessToken: access,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(expiresIn)
        )
    }

    private func formEncode(_ pairs: [(String, String)]) -> Data {
        let str = pairs.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(str.utf8)
    }

    // MARK: - Playback Controls & Polling

    func nextTrack() async {
        await sendPlayerCommand(method: "POST", path: "/v1/me/player/next")
        try? await Task.sleep(for: .milliseconds(450))
        await refreshNowPlaying()
    }

    func previousTrack() async {
        await sendPlayerCommand(method: "POST", path: "/v1/me/player/previous")
        try? await Task.sleep(for: .milliseconds(450))
        await refreshNowPlaying()
    }

    func togglePlayPause() async {
        let shouldPause = currentTrack?.playing ?? AVAudioSession.sharedInstance().isOtherAudioPlaying
        let path = shouldPause ? "/v1/me/player/pause" : "/v1/me/player/play"
        await sendPlayerCommand(method: "PUT", path: path)
        if let cur = currentTrack {
            currentTrack = K1GPacket.NowPlaying(
                title: cur.title, artist: cur.artist, album: cur.album, playing: !shouldPause
            )
            onChange?()
        }
        try? await Task.sleep(for: .milliseconds(450))
        await refreshNowPlaying()
    }

    func pollIfDue() {
        guard isConnected, !pollInFlight,
              Date().timeIntervalSince(lastPollAt) >= Self.pollIntervalSeconds
        else { return }
        lastPollAt = Date()
        Task { await refreshNowPlaying() }
    }

    func refreshNowPlaying() async {
        guard isConnected, !pollInFlight else { return }
        pollInFlight = true
        defer { pollInFlight = false }
        do {
            let token = try await ensureValidAccessToken()
            var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/currently-playing")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 204 {
                if currentTrack != nil {
                    currentTrack = nil
                    currentArtworkURL = nil
                    currentArtworkImage = nil
                    onChange?()
                }
                return
            }
            guard (200..<300).contains(code) else { return }
            let decoded = Self.decodeCurrentlyPlayingWithArtwork(data)
            let trackChanged = decoded?.nowPlaying != currentTrack
            let artURLChanged = decoded?.artworkURL != currentArtworkURL
            if trackChanged || artURLChanged {
                currentTrack = decoded?.nowPlaying
                currentArtworkURL = decoded?.artworkURL
                if let url = decoded?.artworkURL {
                    if let cached = artworkCache[url] {
                        currentArtworkImage = cached
                    } else {
                        currentArtworkImage = nil
                        fetchArtwork(url: url)
                    }
                } else {
                    currentArtworkImage = nil
                }
                onChange?()
            }
            lastError = nil
        } catch {
            log.debug("Spotify currently-playing failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func fetchArtwork(url: URL) {
        artworkTask?.cancel()
        artworkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (data, resp) = try await self.session.data(from: url)
                guard !Task.isCancelled,
                      let code = (resp as? HTTPURLResponse)?.statusCode,
                      (200..<300).contains(code),
                      let cg = UIImage(data: data)?.cgImage
                else { return }
                if self.artworkCache.count >= 12 {
                    self.artworkCache.removeAll()
                }
                self.artworkCache[url] = cg
                if self.currentArtworkURL == url {
                    self.currentArtworkImage = cg
                    self.onChange?()
                }
            } catch {
                // Non-fatal: fallback glyph renders cleanly on the dash.
            }
        }
    }

    private func sendPlayerCommand(method: String, path: String) async {
        do {
            let token = try await ensureValidAccessToken()
            var req = URLRequest(url: URL(string: "https://api.spotify.com\(path)")!)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(code) {
                let detail = String(data: data, encoding: .utf8) ?? ""
                lastError = SpotifyError.httpError(code, detail).errorDescription
                log.warning("Spotify \(method, privacy: .public) \(path, privacy: .public) HTTP \(code, privacy: .public)")
            } else {
                lastError = nil
            }
        } catch {
            lastError = error.localizedDescription
            log.warning("Spotify command failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

#if canImport(AuthenticationServices)
extension SpotifyClient: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let win = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return win
        }
        return scenes.first.map { ASPresentationAnchor(windowScene: $0) } ?? ASPresentationAnchor()
        #else
        return ASPresentationAnchor()
        #endif
    }
}
#endif
