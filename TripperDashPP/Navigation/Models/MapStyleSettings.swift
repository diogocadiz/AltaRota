//
//  MapStyleSettings.swift
//  TripperDashPP
//
//  Persisted user preference for the map appearance: Light, Dark, or
//  Auto (follow local sunrise/sunset). This is the USER-FACING knob —
//  distinct from `MapStyle` (the resolved palette the renderer actually
//  paints). `MapStyleResolver` turns this mode + the live GPS fix + the
//  clock into a concrete `MapStyle`.
//
//  Storage mirrors `DashNavSettings`: a small Codable blob in
//  UserDefaults under a versioned key, observable so the settings UI and
//  the render pipeline react immediately when the rider changes it.
//

import Foundation
import Observation
import Security

/// Visual map theme layered on top of Light / Dark mode.
/// `nonisolated`: read off-main by `RouteTileCache` and `MapFrame`.
nonisolated enum MapVisualTheme: String, Codable, Sendable, CaseIterable, Identifiable {
    case apple
    case waze
    case classic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .apple:   return "Estilo Apple"
        case .waze:    return "Estilo Waze"
        case .classic: return "Clássico"
        }
    }
}

/// Raster tile provider powering the Tripper Dash map.
/// `nonisolated`: read off-main by `MapStyle`, `OSMTileFetcher`, and `RouteTileCache`.
nonisolated enum MapTileProvider: String, Codable, Sendable, CaseIterable, Identifiable {
    case osm
    case esriCleanUrban
    case esriStreet
    case esriDark
    case esriLight
    case osmHot
    case esriSatellite
    case googleRoadmap
    case googleHybrid
    case customXYZ

    var id: String { rawValue }

    var label: String {
        switch self {
        case .osm:            return "OpenStreetMap (Padrão)"
        case .esriCleanUrban: return "Esri Urbano Limpo (Recomendado)"
        case .esriStreet:     return "Esri Ruas (Detalhado)"
        case .esriDark:       return "Esri Noturno (Escuro)"
        case .esriLight:      return "Esri Minimalista (Ultra limpo)"
        case .osmHot:         return "OSM Clean (Suave)"
        case .esriSatellite:  return "Esri Satélite (Grátis)"
        case .googleRoadmap:  return "Google Maps (Ruas)"
        case .googleHybrid:   return "Google Maps (Satélite)"
        case .customXYZ:      return "Personalizado (URL XYZ)"
        }
    }

    var shortLabel: String {
        switch self {
        case .osm:            return "OSM"
        case .esriCleanUrban: return "Esri Urbano"
        case .esriStreet:     return "Esri Ruas"
        case .esriDark:       return "Esri Dark"
        case .esriLight:      return "Esri Min."
        case .osmHot:         return "OSM Clean"
        case .esriSatellite:  return "Esri Sat."
        case .googleRoadmap:  return "Google"
        case .googleHybrid:   return "Google Sat."
        case .customXYZ:      return "Custom XYZ"
        }
    }

    /// Disk & in-flight cache namespace (`Caches/RouteTiles/<namespace>/…`).
    var cacheNamespace: String {
        switch self {
        case .osm:            return "osm"
        case .esriCleanUrban: return "esri_clean_urban"
        case .esriStreet:     return "esri_street"
        case .esriDark:       return "esri_dark"
        case .esriLight:      return "esri_light"
        case .osmHot:         return "osm_hot"
        case .esriSatellite:  return "esri_satellite"
        case .googleRoadmap:  return "google_roadmap"
        case .googleHybrid:   return "google_hybrid"
        case .customXYZ:
            return "custom_\(MapTileProviderConfig.customTemplateHash)"
        }
    }

    /// True for providers backed by Google Maps Platform official 2D Map Tiles API.
    var requiresGoogleAPIKey: Bool {
        switch self {
        case .googleRoadmap, .googleHybrid:
            return true
        case .osm, .esriCleanUrban, .esriStreet, .esriDark, .esriLight, .osmHot,
             .esriSatellite, .customXYZ:
            return false
        }
    }

    /// Satellite imagery should stay photorealistic (never inverted in Dark Mode).
    var isSatelliteImagery: Bool {
        self == .googleHybrid || self == .esriSatellite
    }

    /// Native dark-styled basemaps (like Esri Dark Gray) are already dark
    /// by design and must NOT be colour-inverted in Dark Mode.
    var isNativeDarkMap: Bool {
        self == .esriDark
    }

    /// Persistent 30-day disk cache is permitted for all keyless OSM/CARTO/Topo/Esri/XYZ
    /// providers; Google Maps Platform ToS restricts long-term disk caching.
    var allowsPersistentDiskCache: Bool {
        !requiresGoogleAPIKey
    }

    var googleMapType: String? {
        switch self {
        case .googleRoadmap: return "roadmap"
        case .googleHybrid:  return "satellite"
        default:             return nil
        }
    }

    var googleLayerTypes: [String] {
        self == .googleHybrid ? ["layerRoadmap"] : []
    }
}

/// Thread-safe snapshot + Keychain store for the active map tile provider,
/// optional Google Maps Platform 2D Map Tiles API key, and optional custom XYZ
/// tile URL template.
nonisolated enum MapTileProviderConfig {
    private static let keychainService = "eu.kolaczek.tripperdashpp.googlemaps"
    private static let keychainAccount = "map_tiles_api_key"
    private static let lock = NSLock()
    private static var _provider: MapTileProvider = .osm
    private static var _googleAPIKey: String = ""
    private static var _customURLTemplate: String = ""

    static var selectedProvider: MapTileProvider {
        lock.withLock { _provider }
    }

    static var googleAPIKey: String {
        lock.withLock { _googleAPIKey }
    }

    static var customURLTemplate: String {
        lock.withLock { _customURLTemplate }
    }

    /// Short deterministic hex hash of the active custom XYZ template so
    /// changing the URL never serves stale tiles from an older server.
    static var customTemplateHash: String {
        let tpl = customURLTemplate
        var hash: UInt32 = 2166136261
        for byte in tpl.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "%08x", hash)
    }

    /// True when `raw` is a valid HTTP(S) slippy-map XYZ template containing
    /// `{z}`, `{x}`, and `{y}` placeholders.
    static func isValidCustomTemplate(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://"),
              trimmed.contains("{z}"),
              trimmed.contains("{x}"),
              trimmed.contains("{y}")
        else { return false }
        let sample = trimmed
            .replacingOccurrences(of: "{s}", with: "a")
            .replacingOccurrences(of: "{z}", with: "15")
            .replacingOccurrences(of: "{x}", with: "12420")
            .replacingOccurrences(of: "{y}", with: "18582")
        return URL(string: sample) != nil
    }

    /// Resolved provider actually used by tile fetches: falls back to `.osm`
    /// if Google Maps has no API key or Custom XYZ has an invalid template.
    static var effectiveProvider: MapTileProvider {
        lock.withLock {
            if _provider.requiresGoogleAPIKey && _googleAPIKey.isEmpty {
                return .osm
            }
            if _provider == .customXYZ && !isValidCustomTemplate(_customURLTemplate) {
                return .osm
            }
            return _provider
        }
    }

    static func sync(provider: MapTileProvider,
                     googleAPIKey: String? = nil,
                     customURLTemplate: String? = nil) {
        lock.withLock {
            _provider = provider
            if let googleAPIKey {
                _googleAPIKey = googleAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let customURLTemplate {
                _customURLTemplate = customURLTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    static func loadGoogleAPIKeyFromKeychain() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var ref: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess,
              let data = ref as? Data,
              let str = String(data: data, encoding: .utf8)
        else { return "" }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { _googleAPIKey = trimmed }
        return trimmed
    }

    static func saveGoogleAPIKey(_ rawKey: String) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { _googleAPIKey = trimmed }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// Thread-safe snapshot + Keychain store for live traffic tile settings so
/// background tile baking (`RouteTileCache` / `LiveTrafficTileFetcher`) can
/// read the active TomTom API key and toggle without hopping to `@MainActor`.
nonisolated enum LiveTrafficConfig {
    private static let keychainService = "eu.kolaczek.tripperdashpp.tomtom"
    private static let keychainAccount = "traffic_api_key"
    private static let lock = NSLock()
    private static var _enabled: Bool = true
    private static var _apiKey: String = ""
    private static var _theme: MapVisualTheme = .waze

    static var isEnabled: Bool {
        lock.withLock { _enabled }
    }

    static var apiKey: String {
        lock.withLock { _apiKey }
    }

    static var theme: MapVisualTheme {
        lock.withLock { _theme }
    }

    static func sync(enabled: Bool, theme: MapVisualTheme, apiKey: String? = nil) {
        lock.withLock {
            _enabled = enabled
            _theme = theme
            if let apiKey { _apiKey = apiKey }
        }
    }

    static func loadAPIKeyFromKeychain() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var ref: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess,
              let data = ref as? Data,
              let str = String(data: data, encoding: .utf8)
        else { return "" }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { _apiKey = trimmed }
        return trimmed
    }

    static func saveAPIKey(_ rawKey: String) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { _apiKey = trimmed }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    /// TomTom Traffic Flow transparent raster tile URL (`relative0`: green/yellow/orange/red
    /// speeds relative to free-flow). Free developer tier includes 2,500 req/day.
    static func flowTileURL(z: Int, x: Int, y: Int, apiKey key: String? = nil) -> URL? {
        let k = (key ?? apiKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return nil }
        var comps = URLComponents(string: "https://api.tomtom.com/traffic/map/4/tile/flow/relative0/\(z)/\(x)/\(y).png")
        comps?.queryItems = [
            URLQueryItem(name: "key", value: k),
            URLQueryItem(name: "tileSize", value: "256"),
        ]
        return comps?.url
    }
}

@Observable
final class MapStyleSettings {

    /// What the rider picked in Settings → Map → Appearance.
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case light
        case dark
        case auto

        var id: String { rawValue }

        var label: String {
            switch self {
            case .light: return "Claro"
            case .dark:  return "Escuro"
            case .auto:  return "Automático (sol)"
            }
        }
    }

    /// Default Auto — the whole point of the feature is hands-off
    /// day/night switching; riders who want a fixed palette pick it
    /// explicitly.
    var mode: Mode = .auto {
        didSet { persist() }
    }

    /// Visual theme: Waze-inspired slate + neon purple route (default) vs Classic.
    var theme: MapVisualTheme = .waze {
        didSet {
            LiveTrafficConfig.sync(enabled: liveTrafficEnabled, theme: theme)
            persist()
        }
    }

    /// Raster map tile provider (`OSM`, `CARTO`, `OpenTopoMap`, `Esri`, `Google Maps`, or `Custom XYZ`).
    var tileProvider: MapTileProvider = .osm {
        didSet {
            MapTileProviderConfig.sync(provider: tileProvider, customURLTemplate: customTileURLTemplate)
            persist()
        }
    }

    /// Optional custom XYZ raster tile URL template (e.g. `https://.../{z}/{x}/{y}.png`).
    var customTileURLTemplate: String = "" {
        didSet {
            MapTileProviderConfig.sync(provider: tileProvider, customURLTemplate: customTileURLTemplate)
            persist()
        }
    }

    /// Automatically download all map tiles along a planned route as soon as
    /// the route finishes calculating (while still on Wi-Fi / 4G before riding).
    var preloadRouteMapEnabled: Bool = true {
        didSet { persist() }
    }

    /// Live traffic overlay on both the iPhone map (Apple MapKit traffic) and
    /// the Tripper Dash map (TomTom Traffic Flow tiles when key is configured).
    var liveTrafficEnabled: Bool = true {
        didSet {
            LiveTrafficConfig.sync(enabled: liveTrafficEnabled, theme: theme)
            persist()
        }
    }

    /// Settings → Map → 3D map: the dash map tilted towards the direction
    /// of travel (`DashPerspective`). Default on.
    var perspective = true {
        didSet { persist() }
    }

    /// User-adjustable 3D tilt angle in degrees (`15°…55°`, default `55°`).
    var tiltDegrees: Double = DashPerspective.maxTilt {
        didSet {
            let clamped = DashPerspective.clampedMaxTilt(tiltDegrees)
            if clamped != tiltDegrees { tiltDegrees = clamped; return }
            persist()
        }
    }

    // MARK: - Persistence

    private static let storeKey = "mapStyleSettings.v1"

    private struct Persisted: Codable {
        var mode: Mode
        // Optional: blobs saved before the 3D / Waze / traffic / tilt / provider toggles lack them.
        var perspective: Bool?
        var tiltDegrees: Double?
        var theme: MapVisualTheme?
        var liveTrafficEnabled: Bool?
        var tileProvider: String?
        var customTileURLTemplate: String?
        var preloadRouteMapEnabled: Bool?
    }

    init() {
        load()
        let key = LiveTrafficConfig.loadAPIKeyFromKeychain()
        LiveTrafficConfig.sync(enabled: liveTrafficEnabled, theme: theme, apiKey: key)
        let googleKey = MapTileProviderConfig.loadGoogleAPIKeyFromKeychain()
        MapTileProviderConfig.sync(provider: tileProvider,
                                   googleAPIKey: googleKey,
                                   customURLTemplate: customTileURLTemplate)
    }

    private func load() {
        guard let raw = UserDefaults.standard.data(forKey: Self.storeKey),
              let p = try? JSONDecoder().decode(Persisted.self, from: raw)
        else { return }
        self.mode = p.mode
        self.perspective = p.perspective ?? true
        self.tiltDegrees = DashPerspective.clampedMaxTilt(p.tiltDegrees ?? DashPerspective.maxTilt)
        self.theme = p.theme ?? .waze
        self.liveTrafficEnabled = p.liveTrafficEnabled ?? true
        self.tileProvider = p.tileProvider.flatMap(MapTileProvider.init(rawValue:)) ?? .osm
        self.customTileURLTemplate = p.customTileURLTemplate ?? ""
        self.preloadRouteMapEnabled = p.preloadRouteMapEnabled ?? true
    }

    private func persist() {
        if let raw = try? JSONEncoder().encode(Persisted(
            mode: mode,
            perspective: perspective,
            tiltDegrees: tiltDegrees,
            theme: theme,
            liveTrafficEnabled: liveTrafficEnabled,
            tileProvider: tileProvider.rawValue,
            customTileURLTemplate: customTileURLTemplate,
            preloadRouteMapEnabled: preloadRouteMapEnabled
        )) {
            UserDefaults.standard.set(raw, forKey: Self.storeKey)
        }
    }
}
