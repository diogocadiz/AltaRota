//
//  VoiceNavigator.swift
//  TripperDashPP
//
//  feat/voice-nav — spoken turn-by-turn guidance.
//
//  Speaks maneuver prompts ("In 300 metres, turn right", "Recalculating",
//  "You have arrived"), plus the speed-camera and optional speed-limit
//  warnings, through the phone's speaker / connected Bluetooth
//  headset while the rider follows a route. Offline, keyless, account-free
//  via `AVSpeechSynthesizer` — consistent with the app's keyless
//  stance (no cloud TTS, no API key).
//
//  ── Audio session ownership (the load-bearing detail) ───────────────
//
//  VoiceNavigator OWNS the shared `AVAudioSession` for spoken guidance.
//  It configures the session as `.playback` + `.mixWithOthers` (so the
//  rider's music/podcast keeps playing) and, crucially, keeps it ACTIVE
//  for the whole ride (and while a real dash is connected) so a prompt
//  can play over the LOCKED screen — the `audio` UIBackgroundMode in
//  Info.plist is what makes that legal, and it is backed by this real
//  audio feature (not a silent-loop wakelock).
//  Right before it speaks it re-asserts the category WITH `.duckOthers`
//  so music dips for the prompt, then restores plain `.mixWithOthers` on
//  `didFinish`. The session is activated on `startSession()` (called when
//  `AppStatus.applyKeepAwake` takes the location wakelock) and torn down by
//  `stopSession()` when the wakelock is released, so there is no gap
//  where a prompt would be routed to a dead session.
//
//  NOTE: the app's background survival does NOT depend on audio — that is
//  owned entirely by CoreLocation background updates (see `LocationService`).
//  Audio here is purely the spoken-guidance feature.
//
//  ── Queueing / priority ──────────────────────────────────────────────
//
//  Prompts are time-sensitive: a "in 300 m" cue is worthless once the rider
//  is at the turn. So the queue is shallow and priority-ordered — a fresh
//  maneuver/arrival/reroute prompt CANCELS whatever lower-priority thing is
//  mid-sentence rather than waiting behind it (the speed-limit warning is
//  `.advisory`, so any other prompt cuts it off). Same-or-lower priority
//  prompts are dropped if one is already speaking within the same beat to
//  avoid stutter.
//
//  Actor isolation: @MainActor — matches AVSpeechSynthesizer's delegate
//  callbacks and the ActiveNavLoop/AppStatus that drive it, so no hops.
//

import AVFoundation
import Foundation
import os.log
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class VoiceNavigator: NSObject {

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "VoiceNav")
    private let synth = AVSpeechSynthesizer()
    private let radarBeepEngine = RadarBeepEngine()
    private var clipPlayer: AVAudioPlayer?
    private var pendingClipNames: [String] = []

    /// Serial queue owning every `AVAudioSession` mutation.
    ///
    /// `setCategory` / `setActive` are synchronous IPC to `mediaserverd` and
    /// can block for tens of milliseconds — on the main thread that is a
    /// dropped-frame hang, which is what Xcode's "AVAudioSession Hang Risk"
    /// diagnostic flags. This type is `@MainActor` (it has to be: it drives
    /// `AVSpeechSynthesizer` and its delegate callbacks), so the session work
    /// is hopped off here instead.
    ///
    /// Deliberately a serial `DispatchQueue` rather than an `actor`: these
    /// calls are order-sensitive (duck on → duck off, activate → deactivate)
    /// and a queue guarantees FIFO, whereas Swift actors make no ordering
    /// promise about the tasks awaiting them. Reordering a duck pair would
    /// leave the rider's music permanently quiet.
    ///
    /// Apple's suggested `activate(options:completionHandler:)` is not an
    /// option: it is watchOS-only, and it would not cover `setCategory`,
    /// which is two of the three flagged call sites.
    private let sessionQueue = DispatchQueue(
        label: "eu.kolaczek.tripperdashpp.audio-session",
        qos: .userInitiated
    )

    /// Priority of a spoken prompt. A higher-priority prompt interrupts a
    /// lower-priority one that is mid-sentence.
    enum Priority: Int, Comparable {
        case advisory = 0    // speed-limit warning — any prompt cuts it off
        case maneuver = 1    // "in 300 m, turn right"
        case critical = 2    // arrival, reroute — always cut through
        static func < (l: Priority, r: Priority) -> Bool { l.rawValue < r.rawValue }
    }

    /// Priority of whatever is currently being spoken, for interrupt logic.
    private var speakingPriority: Priority?

    /// Whether voice output is globally enabled (mirrors the user setting;
    /// AppStatus keeps this in sync). When false, `speak` is a no-op.
    var enabled: Bool = true

    override init() {
        super.init()
        synth.delegate = self
    }

    // MARK: - Public API

    /// Speak a phrase in the given BCP-47 language, at the given priority.
    /// Higher priority interrupts a lower-priority utterance in flight;
    /// equal/lower priority is dropped while something is already speaking.
    /// Returns whether the phrase was handed to the synthesizer (false =
    /// disabled, empty or dropped as busy).
    @discardableResult
    func speak(_ phrase: String,
               language: String,
               priority: Priority,
               bypassGlobalDisable: Bool = false) -> Bool {
        guard enabled || bypassGlobalDisable else { return false }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if synth.isSpeaking {
            // Only pre-empt strictly-lower-priority speech; otherwise let
            // the current sentence finish so we don't stutter.
            if let cur = speakingPriority, priority > cur {
                synth.stopSpeaking(at: .immediate)
            } else {
                log.debug("drop prompt (busy, prio \(priority.rawValue) ≤ \(self.speakingPriority?.rawValue ?? -1)): \(trimmed, privacy: .public)")
                return false
            }
        }

        duckOthers(true)
        let utt = AVSpeechUtterance(string: trimmed)
        utt.voice = Self.resolveVoice(language: language)
        // Slightly slower than default reads clearer over wind / a helmet
        // intercom without sounding robotic.
        utt.rate = AVSpeechUtteranceDefaultSpeechRate * 0.96
        utt.postUtteranceDelay = 0.0
        speakingPriority = priority
        log.info("speak[\(priority.rawValue)] \(language, privacy: .public): \(trimmed, privacy: .public)")
        synth.speak(utt)
        return true
    }

    /// Stop any in-flight speech and un-duck. Called on stop-streaming
    /// teardown and from `stopSession()` so a half-spoken prompt doesn't hang the duck.
    func stop() {
        radarBeepEngine.stop()
        stopClips(unduck: false)
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        speakingPriority = nil
        duckOthers(false)
    }

    /// Play a sequence of embedded offline neural M4A clips from
    /// `Assets.xcassets/VoiceClips` (e.g. `["voice_francisca_radar_fixed",
    /// "voice_francisca_limit_60"]`). Ducks music while speaking and pauses
    /// progressive radar beeps until the last clip finishes.
    /// Returns `false` if the first clip isn't found in the asset catalog so
    /// the caller can seamlessly fall back to `AVSpeechSynthesizer`.
    @discardableResult
    func playClipSequence(_ assetNames: [String], priority: Priority = .maneuver) -> Bool {
        #if canImport(UIKit)
        guard !assetNames.isEmpty else { return false }
        // Don't interrupt a strictly higher-priority utterance in flight.
        if let cur = speakingPriority, (synth.isSpeaking || clipPlayer?.isPlaying == true),
           priority <= cur {
            return false
        }
        guard let firstData = NSDataAsset(name: assetNames[0])?.data else {
            return false
        }
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        stopClips(unduck: false)

        pendingClipNames = Array(assetNames.dropFirst())
        speakingPriority = priority
        duckOthers(true)
        return startClip(data: firstData)
        #else
        return false
        #endif
    }

    /// Build the embedded asset names for a radar voice alert (returns `nil`
    /// when `.system` is selected so the caller uses iOS TTS).
    nonisolated static func radarClipAssets(pack: DashNavSettings.AlertVoicePack,
                                            kind: RadarKind,
                                            limitDisplay: Int?) -> [String]? {
        guard pack != .system else { return nil }
        let kindSlug: String = switch kind {
        case .fixed:              "radar_fixed"
        case .mobile:             "radar_mobile"
        case .trafficLightCamera: "radar_sem_cam"
        case .trafficLightRadar:  "radar_sem_rad"
        case .monitoring:         "radar_monitoring"
        }
        var names = ["voice_\(pack.rawValue)_\(kindSlug)"]
        if let lim = limitDisplay, lim > 0 {
            let buckets = [30, 40, 50, 60, 70, 80, 90, 100, 110, 120]
            if let nearest = buckets.min(by: { abs($0 - lim) < abs($1 - lim) }),
               abs(nearest - lim) <= 5 {
                names.append("voice_\(pack.rawValue)_limit_\(nearest)")
            }
        }
        return names
    }

    /// Build the embedded neural voice clip asset for MapaRadar & road
    /// incident hazards (Polícia Rodoviária, Pedágio, Lombada, Ladrão/Área de
    /// risco, Acidente, Obras, Buraco, Inundação, Alagamento, Pista escorregadia).
    /// Returns `nil` for `.system` or generic hazards handled by iOS TTS.
    nonisolated static func hazardClipAssets(pack: DashNavSettings.AlertVoicePack,
                                             kind: RoadHazard.Kind,
                                             sign: String? = nil) -> [String]? {
        guard pack != .system else { return nil }
        let slug: String?
        switch kind {
        case .police: slug = "hazard_prf"
        case .toll:   slug = "hazard_toll"
        case .bump:   slug = "hazard_bump"
        case .ford:   slug = "incident_waterlogged"
        case .warning:
            if let s = sign {
                if RoadHazard.crimeSigns.contains(s)            { slug = "incident_thief" }
                else if RoadHazard.accidentSigns.contains(s)    { slug = "incident_accident" }
                else if RoadHazard.roadworksSigns.contains(s)   { slug = "incident_roadworks" }
                else if RoadHazard.potholeSigns.contains(s)     { slug = "incident_pothole" }
                else if RoadHazard.floodSigns.contains(s)       { slug = "incident_flood" }
                else if RoadHazard.waterloggedSigns.contains(s) { slug = "incident_waterlogged" }
                else if RoadHazard.slipperySigns.contains(s)    { slug = "incident_slippery" }
                else                                            { slug = nil }
            } else {
                slug = nil
            }
        default:      slug = nil
        }
        guard let slug else { return nil }
        return ["voice_\(pack.rawValue)_\(slug)"]
    }

    /// Build the embedded asset name for an RJ risk alert (returns `nil` for `.system`).
    nonisolated static func riskClipAssets(pack: DashNavSettings.AlertVoicePack,
                                           kind: RiskAlertTracker.Kind) -> [String]? {
        guard pack != .system else { return nil }
        let slug: String = switch kind {
        case .liveIncident(let police): police ? "risk_police" : "risk_shootout"
        case .insideZone:               "risk_inside"
        case .approachingZone:          "risk_zone"
        }
        return ["voice_\(pack.rawValue)_\(slug)"]
    }

    private func startClip(data: Data) -> Bool {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            guard player.play() else {
                stopClips(unduck: true)
                return false
            }
            clipPlayer = player
            return true
        } catch {
            log.warning("Clip playback failed: \(error.localizedDescription, privacy: .public)")
            stopClips(unduck: true)
            return false
        }
    }

    private func stopClips(unduck: Bool) {
        pendingClipNames.removeAll()
        clipPlayer?.stop()
        clipPlayer = nil
        if unduck {
            speakingPriority = nil
            duckOthers(false)
        }
    }

    /// Drive Radarbot-style progressive proximity beeps for the current
    /// approaching camera (or silence when `alert == nil` or disabled).
    /// Shares the already-active ride `AVAudioSession` (`.playback` +
    /// `.mixWithOthers`) so beeps play cleanly over music and with the
    /// phone screen locked, pausing automatically while speech is active.
    func updateRadarBeep(alert: RadarAlertTracker.Alert?, enabled: Bool) {
        radarBeepEngine.update(alert: alert, enabled: enabled) { [weak self] in
            guard let self else { return false }
            return self.synth.isSpeaking || (self.clipPlayer?.isPlaying == true)
        }
    }

    // MARK: - Session lifecycle

    /// Activate the shared audio session for the ride. Called when
    /// `AppStatus` takes the location wakelock (also on a plain connect to a
    /// real dash) and again at each ride start. Configures `.playback` + `.mixWithOthers` and
    /// activates it so spoken prompts can play over the locked screen
    /// (backed by the `audio` UIBackgroundMode). Idempotent — iOS
    /// tolerates re-activating an already-active session.
    func startSession() {
        let log = self.log
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .voicePrompt, options: [.mixWithOthers])
                try session.setActive(true, options: [])
                log.info("audio session active (playback/voicePrompt, mixWithOthers)")
            } catch {
                log.error("startSession failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Deactivate the shared audio session when `AppStatus` releases the
    /// location wakelock (not right after arrival, so the arrival prompt
    /// finishes), so we stop holding audio focus. Notifies others so their
    /// audio un-ducks.
    func stopSession() {
        stop()
        let log = self.log
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setActive(false, options: [.notifyOthersOnDeactivation])
                log.info("audio session deactivated")
            } catch {
                log.error("stopSession failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Ducking

    /// Re-assert the shared audio session's category with or without
    /// `.duckOthers`. We never call `setActive(false)` here — the session
    /// stays active for the whole ride, or while a real dash is connected
    /// (see `startSession`/`stopSession`).
    /// We only flip the ducking option, which iOS applies live.
    ///
    /// Runs on `sessionQueue`, so the duck lands a moment after the
    /// utterance is handed to the synthesizer rather than strictly before
    /// it. That ordering is fine — the synthesizer takes its own time to
    /// start producing audio, and iOS applies ducking to a live session —
    /// but the on/off pair must stay in order, which the serial queue
    /// guarantees.
    private func duckOthers(_ duck: Bool) {
        let log = self.log
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            var options: AVAudioSession.CategoryOptions = [.mixWithOthers]
            if duck { options.insert(.duckOthers) }
            do {
                try session.setCategory(.playback, mode: .voicePrompt, options: options)
            } catch {
                log.error("duck(\(duck)) setCategory failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Voice resolution

    /// Resolve the highest-quality `AVSpeechSynthesisVoice` available on the
    /// device for a BCP-47 language, preferring `.premium` → `.enhanced` →
    /// `.default` so iOS picks natural voices (e.g. Luciana / Felipe Enhanced
    /// in pt-BR) instead of the robotic compact fallback.
    nonisolated static func resolveVoice(language: String) -> AVSpeechSynthesisVoice? {
        let preferred = voiceCode(language, region: Locale.current.region?.identifier)
        let prefix = String(language.prefix(2)).lowercased()
        let voices = AVSpeechSynthesisVoice.speechVoices()

        func best(matching predicate: (AVSpeechSynthesisVoice) -> Bool) -> AVSpeechSynthesisVoice? {
            voices
                .filter(predicate)
                .max { $0.quality.rawValue < $1.quality.rawValue }
        }

        if let v = best(matching: { $0.language.caseInsensitiveCompare(preferred) == .orderedSame }) {
            return v
        }
        if let v = best(matching: { $0.language.caseInsensitiveCompare(language) == .orderedSame }) {
            return v
        }
        if let v = best(matching: { $0.language.lowercased().hasPrefix(prefix) }) {
            return v
        }
        return AVSpeechSynthesisVoice(language: preferred)
            ?? AVSpeechSynthesisVoice(language: language)
            ?? AVSpeechSynthesisVoice(language: prefix)
    }

    /// English guidance on a phone whose region is India gets the Indian English
    /// voice (Rishi, ships with iOS) instead of the British one.
    nonisolated static func voiceCode(_ language: String, region: String?) -> String {
        language == "en-GB" && region == "IN" ? "en-IN" : language
    }
}

// MARK: - AVSpeechSynthesizerDelegate

extension VoiceNavigator: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.speakingPriority = nil
            self.duckOthers(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            // A cancel is only from a higher-priority interrupt (which
            // immediately speaks its own utterance and re-ducks) or from
            // stop(). In both cases clearing state is correct; the incoming
            // utterance re-asserts the duck itself.
            self.speakingPriority = nil
        }
    }
}

// MARK: - AVAudioPlayerDelegate (embedded neural voice clip queue)

extension VoiceNavigator: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            #if canImport(UIKit)
            while !self.pendingClipNames.isEmpty {
                let nextName = self.pendingClipNames.removeFirst()
                if let data = NSDataAsset(name: nextName)?.data,
                   self.startClip(data: data) {
                    return
                }
            }
            #endif
            self.clipPlayer = nil
            self.speakingPriority = nil
            self.duckOthers(false)
        }
    }
}

// MARK: - Radarbot-mode progressive beep engine

/// Synthesizes Radarbot-style proximity beeps over the ride's shared
/// `AVAudioSession` using `AVAudioEngine` + `AVAudioPlayerNode`.
///
/// Key properties:
///   - Zero bundled audio assets: generates click-free Hanning-windowed
///     sine-tone PCM buffers on demand with a gentle 2nd harmonic so the
///     tone cuts cleanly through helmet wind noise.
///   - Dynamically accelerates tempo and raises pitch as `alert.distanceMeters`
///     drops (and emits an urgent double-pulse on `.critical` / overspeed).
///   - Lazily starts `AVAudioEngine` only while a camera is within range and
///     stops it cleanly when the camera is passed or the ride ends.
@MainActor
final class RadarBeepEngine {

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "RadarBeep")
    private let sampleRate: Double = 44_100
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var format: AVAudioFormat?

    private var currentAlert: RadarAlertTracker.Alert?
    private var isVoiceSpeaking: () -> Bool = { false }
    private var loopTask: Task<Void, Never>?

    func update(alert: RadarAlertTracker.Alert?,
                enabled: Bool,
                isVoiceSpeaking: @escaping () -> Bool) {
        self.isVoiceSpeaking = isVoiceSpeaking
        guard enabled, let alert else {
            stop()
            return
        }
        currentAlert = alert
        if loopTask == nil {
            startLoop()
        }
    }

    func stop() {
        currentAlert = nil
        loopTask?.cancel()
        loopTask = nil
        playerNode?.stop()
        if let engine, engine.isRunning {
            engine.stop()
        }
    }

    private func startLoop() {
        loopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let alert = self.currentAlert else { break }

                if !self.isVoiceSpeaking() {
                    self.playTone(for: alert)
                }

                let sleepSec = max(0.14, alert.beepIntervalSeconds)
                let ns = UInt64(sleepSec * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    private func ensureEngineRunning() -> (AVAudioPlayerNode, AVAudioFormat)? {
        if engine == nil {
            let eng = AVAudioEngine()
            let node = AVAudioPlayerNode()
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
                return nil
            }
            eng.attach(node)
            eng.connect(node, to: eng.mainMixerNode, format: fmt)
            self.engine = eng
            self.playerNode = node
            self.format = fmt
        }
        guard let engine, let playerNode, let format else { return nil }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                log.warning("RadarBeepEngine start failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        return (playerNode, format)
    }

    private func playTone(for alert: RadarAlertTracker.Alert) {
        guard let (node, fmt) = ensureEngineRunning() else { return }

        // Volume rises slightly with urgency so far alerts stay polite and
        // close/overspeed alerts demand immediate attention.
        let amplitude: Float = switch alert.intensity {
        case .far:      0.24
        case .medium:   0.32
        case .near:     0.42
        case .critical: 0.52
        }

        let buffer: AVAudioPCMBuffer?
        if alert.doublePulse {
            buffer = makeDoublePulseBuffer(format: fmt,
                                           frequencyHz: alert.beepFrequencyHz,
                                           amplitude: amplitude)
        } else {
            let dur = alert.intensity == .near ? 0.055 : 0.070
            buffer = makePulseBuffer(format: fmt,
                                     frequencyHz: alert.beepFrequencyHz,
                                     durationSec: dur,
                                     amplitude: amplitude)
        }
        guard let buffer else { return }
        node.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }

    private func makePulseBuffer(format: AVAudioFormat,
                                 frequencyHz: Double,
                                 durationSec: Double,
                                 amplitude: Float) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(max(1, Int(sampleRate * durationSec)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let samples = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = frameCount

        let total = Int(frameCount)
        let rampSamples = min(total / 3, Int(sampleRate * 0.006))
        let twoPiF = 2.0 * Double.pi * frequencyHz

        for i in 0..<total {
            let t = Double(i) / sampleRate
            // Fundamental + soft 2nd harmonic cuts through helmet wind noise.
            let wave = sin(twoPiF * t) * 0.82 + sin(2.0 * twoPiF * t) * 0.18
            let env: Double
            if i < rampSamples {
                env = 0.5 * (1.0 - cos(Double.pi * Double(i) / Double(max(1, rampSamples))))
            } else if i >= total - rampSamples {
                let rem = total - 1 - i
                env = 0.5 * (1.0 - cos(Double.pi * Double(rem) / Double(max(1, rampSamples))))
            } else {
                env = 1.0
            }
            samples[i] = Float(wave * env) * amplitude
        }
        return buffer
    }

    private func makeDoublePulseBuffer(format: AVAudioFormat,
                                       frequencyHz: Double,
                                       amplitude: Float) -> AVAudioPCMBuffer? {
        let pulseSec = 0.048
        let gapSec = 0.042
        let pulseFrames = Int(sampleRate * pulseSec)
        let gapFrames = Int(sampleRate * gapSec)
        let total = pulseFrames * 2 + gapFrames
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)),
              let samples = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(total)

        let rampSamples = min(pulseFrames / 3, Int(sampleRate * 0.005))
        let f1 = 2.0 * Double.pi * frequencyHz
        // Second beep slightly higher for unmistakable Radarbot urgency.
        let f2 = 2.0 * Double.pi * (frequencyHz * 1.12)

        for i in 0..<total {
            samples[i] = 0
        }

        for pulseIndex in 0..<2 {
            let offset = pulseIndex == 0 ? 0 : (pulseFrames + gapFrames)
            let twoPiF = pulseIndex == 0 ? f1 : f2
            for i in 0..<pulseFrames {
                let t = Double(i) / sampleRate
                let wave = sin(twoPiF * t) * 0.80 + sin(2.0 * twoPiF * t) * 0.20
                let env: Double
                if i < rampSamples {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(i) / Double(max(1, rampSamples))))
                } else if i >= pulseFrames - rampSamples {
                    let rem = pulseFrames - 1 - i
                    env = 0.5 * (1.0 - cos(Double.pi * Double(rem) / Double(max(1, rampSamples))))
                } else {
                    env = 1.0
                }
                samples[offset + i] = Float(wave * env) * amplitude
            }
        }
        return buffer
    }
}
