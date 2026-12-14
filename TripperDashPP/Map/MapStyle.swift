//
//  MapStyle.swift
//  TripperDashPP
//
//  The single source of truth for a rendered map palette: where its
//  raster tiles come from, how (if at all) the assembled composite is
//  recoloured, and what colours the renderer paints in the "no tile"
//  gaps so a dark map doesn't glow with light-coloured voids.
//
//  `MapStyle` is the RESOLVED palette the tile pipeline actually fetches
//  and paints (`.light` / `.dark`). It is NOT the user's preference —
//  that's `MapStyleSettings.mode`, which can additionally be `.auto`
//  (sun elevation). `MapStyleResolver` turns a mode + GPS + time into
//  one of these concrete styles.
//
//  Why ONE provider (OSM Carto) + a runtime recolour, not two providers:
//  Light and Dark are the SAME raster cartography — plain OSM Carto. The
//  dark palette is produced by running the assembled light composite
//  through one CPU colour matrix (`TileColorTransform.darkInvert`,
//  invert + 180° hue-rotate) at composite time. This beats fetching a
//  second "dark" basemap on two fronts:
//
//    1. One tile on the wire and on disk serves BOTH palettes (the raw
//       OSM bytes are palette-independent; the recolour is a local
//       post-process). Half the network traffic, half the disk, and
//       gentler on OSM's tile policy.
//    2. The light and dark maps are guaranteed to be the same geometry,
//       so an Auto dusk/dawn switch is a pure recolour with zero chance
//       of the two palettes disagreeing about where a road is.
//
//  History: an earlier revision shipped CARTO Positron/Darkmatter as two
//  separate providers. Both palettes came out almost contrast-free and
//  unreadable on the dash, so we reverted to OSM Carto for Light and
//  synthesise Dark with the invert/hue matrix (June 2026). Swapping the
//  provider later (self-host, a different XYZ source) is still a one-line
//  change to `tileURLTemplate`.
//
//  Attribution: OSM Carto requires "© OpenStreetMap contributors". It is
//  shown in Settings → Map; a stamp baked into the composite corner never
//  reached the dash glass (the corner is far outside the visible circle).
//

import CoreGraphics
import Foundation

/// A concrete rendered map palette. The tile pipeline (fetcher, disk
/// cache, composite) is parameterised on this. Each case is bound to a
/// provider URL, an optional composite-time colour transform, and a set
/// of style-aware chrome colours.
nonisolated enum MapStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case light
    case dark

    var id: String { rawValue }

    /// On-disk cache namespace — the FIRST directory component in
    /// `TileDiskCache` (`Caches/RouteTiles/<namespace>/<z>/<x>/<y>.png`)
    /// and the prefix of `OSMTileFetcher`'s in-flight dedupe key.
    ///
    /// Both palettes return the SAME namespace (`"osm"`) on purpose: they
    /// fetch the identical raw OSM tile and the dark recolour happens
    /// later, on the assembled composite, not on the cached tile. Sharing
    /// the namespace means a light and a dark request for the same
    /// (z, x, y) collapse onto ONE fetch and ONE cached PNG — the whole
    /// efficiency win of the runtime-recolour approach. MUST be stable
    /// and filesystem-safe. Change it only when the underlying tile
    /// PROVIDER changes (so stale tiles from the old provider don't get
    /// read as the new one).
    var tileCacheNamespace: String {
        MapTileProviderConfig.effectiveProvider.cacheNamespace
    }

    /// Tile provider URL template. `{s}` (optional) is a subdomain shard,
    /// `{z}`/`{x}`/`{y}` the slippy-map address. Substituted in
    /// `OSMTileFetcher` (Google Maps Official uses `GoogleMapTilesSessionManager`).
    var tileURLTemplate: String {
        switch MapTileProviderConfig.effectiveProvider {
        case .osm:
            return "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
        case .esriCleanUrban:
            return "https://server.arcgisonline.com/ArcGIS/rest/services/World_Topo_Map/MapServer/tile/{z}/{y}/{x}"
        case .esriStreet:
            return "https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/{z}/{y}/{x}"
        case .esriDark:
            return "https://server.arcgisonline.com/ArcGIS/rest/services/Canvas/World_Dark_Gray_Base/MapServer/tile/{z}/{y}/{x}"
        case .esriLight:
            return "https://server.arcgisonline.com/ArcGIS/rest/services/Canvas/World_Light_Gray_Base/MapServer/tile/{z}/{y}/{x}"
        case .osmHot:
            return "https://{s}.tile.openstreetmap.fr/hot/{z}/{x}/{y}.png"
        case .esriSatellite:
            return "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}"
        case .customXYZ:
            let tpl = MapTileProviderConfig.customURLTemplate
            return MapTileProviderConfig.isValidCustomTemplate(tpl)
                ? tpl
                : "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
        case .googleRoadmap, .googleHybrid:
            // Resolved dynamically via GoogleMapTilesSessionManager (session token + key).
            return "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
        }
    }

    /// Subdomain shards for the `{s}` placeholder.
    var subdomains: [String] {
        switch MapTileProviderConfig.effectiveProvider {
        case .osmHot, .customXYZ:
            return ["a", "b", "c"]
        case .osm, .esriCleanUrban, .esriStreet, .esriDark, .esriLight, .esriSatellite, .googleRoadmap, .googleHybrid:
            return []
        }
    }

    /// Optional recolour applied to the assembled composite bitmap after
    /// the tiles are drawn. `nil` for Light (the raw OSM tiles with
    /// `TileColorTransform.contrast` applied instead). `.darkInvert` for
    /// Dark (invert + 180° hue-rotate, so the light map becomes a legible
    /// dark one without flipping hues — water stays blue, parks green).
    /// Runs on the CPU via Accelerate so it works while the phone is
    /// locked; see `TileColorTransform`.
    var colorTransform: TileColorTransform? {
        switch self {
        case .light: return nil
        case .dark:  return .darkInvert
        }
    }

    /// Theme-aware tile recolour (`Apple` vs `Waze` vs `Classic`). Returns `nil` for
    /// satellite imagery (`Google Maps Satélite`, `Esri Satélite`) AND native
    /// dark basemaps (`Esri Noturno`) so aerial photos and native night
    /// palettes stay untouched instead of inverting.
    func compositeTransform(theme: MapVisualTheme) -> TileColorTransform? {
        let provider = MapTileProviderConfig.effectiveProvider
        if provider.isSatelliteImagery || provider.isNativeDarkMap {
            return nil
        }
        switch (self, theme) {
        case (.light, .apple):   return .appleLight
        case (.dark, .apple):    return .appleDark
        case (.light, .waze):    return .wazeLight
        case (.dark, .waze):     return .wazeDark
        case (.light, .classic): return .contrast
        case (.dark, .classic):  return .darkInvert
        }
    }

    // MARK: - Style-aware chrome colours
    //
    // Some "background / no-tile / void" colours are painted INTO the
    // composite (before the dark recolour) and some are painted by the
    // renderer OUTSIDE it (never recoloured). They are handled
    // differently:
    //
    //   * `landFill` is drawn into the composite BEFORE `colorTransform`,
    //     so it is in the LIGHT (raw-tile) palette for both styles — the
    //     dark recolour inverts it along with the tiles, keeping
    //     missing-tile gaps matched to the visible (inverted) tiles.
    //   * `voidColor` / `vectorBackground` are drawn by `MapViewSource`
    //     OUTSIDE the composite and are NOT recoloured, so they carry
    //     explicit per-palette values.
    //
    // The map content itself (tiles) and the user puck are legible on
    // both palettes and stay hard-coded at their draw sites.

    /// Land fill painted behind missing tiles INSIDE a composite bitmap,
    /// before any colour transform. Always the OSM Carto land colour
    /// (~#F2EFE9) regardless of style: for Dark it is inverted by
    /// `colorTransform` to a near-black that matches the recoloured tiles,
    /// so network drop-outs blend in instead of glaring. Palette-
    /// independent precisely because it is a PRE-transform colour.
    var landFill: CGColor {
        let provider = MapTileProviderConfig.effectiveProvider
        if provider.isNativeDarkMap || provider.isSatelliteImagery {
            return CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        }
        // OSM Carto land / populated-area fill. The dark palette inverts
        // this to ~#120F09 via the composite recolour.
        return CGColor(red: 242.0/255, green: 239.0/255, blue: 233.0/255, alpha: 1.0)
    }

    /// Frame clear colour in `renderMapViewToPixelBuffer`, visible at the
    /// corners outside the rotated tile composite. Drawn OUTSIDE the
    /// composite so it is NOT recoloured — explicit per palette.
    /// Near-black both ways; dark style nudges it a touch cooler/darker.
    var voidColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.10, green: 0.10, blue: 0.10, alpha: 1.0)
        case .dark:  return CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)
        }
    }

    /// Background for the pre-navigation / off-corridor vector-only frame
    /// (`drawVectorOnlyFrame`). Drawn OUTSIDE the composite so it is NOT
    /// recoloured — explicit per palette. Light = pale OSM stone (matches
    /// the land fill's visible tone), dark = slate.
    var vectorBackground: CGColor {
        switch self {
        case .light: return CGColor(red: 0.90, green: 0.90, blue: 0.89, alpha: 1.0)
        case .dark:  return CGColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
        }
    }

    /// Sky of the tilted (3D) map, RGB 0–255: overhead, then at the
    /// horizon. Day is a clear blue; night uses a sleek dark slate-teal
    /// cockpit horizon gradient matching the Himalayan 450 dark dash look.
    var skyColors: (top: SIMD3<Double>, horizon: SIMD3<Double>) {
        switch self {
        case .light: return (SIMD3(52, 120, 214), SIMD3(170, 205, 240))
        case .dark:  return (SIMD3(16, 28, 42), SIMD3(42, 64, 82))
        }
    }

    func skyColors(theme: MapVisualTheme) -> (top: SIMD3<Double>, horizon: SIMD3<Double>) {
        switch (self, theme) {
        case (.light, .apple):   return (SIMD3(79, 163, 247), SIMD3(214, 236, 255))
        case (.dark, .apple):    return (SIMD3(16, 21, 30), SIMD3(39, 49, 66))
        case (.light, .waze):    return (SIMD3(66, 158, 245), SIMD3(186, 224, 255))
        case (.dark, .waze):     return (SIMD3(12, 19, 38), SIMD3(34, 48, 82))
        case (.light, .classic): return skyColors
        case (.dark, .classic):  return skyColors
        }
    }

    // MARK: - Route-line colours (stroked by MapViewSource outside the
    // tile composite, so never recoloured: these are the FINAL on-screen
    // colours per palette.)

    /// Fill colour of the navigation route polyline. Bright blue on Light,
    /// luminous electric cyan on Dark (Cockpit Neon 3D look).
    var routeLineColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 0.90)
        case .dark:  return CGColor(red: 0.14, green: 0.86, blue: 1.0, alpha: 1.0)
        }
    }

    /// Theme-aware route fill: Apple System Blue (`#007AFF` day / `#0A84FF` night),
    /// Waze vibrant violet/purple (`#9d42ff` day / `#b65cff` night), or Classic blue/cyan.
    func routeLineColor(theme: MapVisualTheme) -> CGColor {
        switch (self, theme) {
        case (.light, .apple):   return CGColor(red: 0.00, green: 0.48, blue: 1.00, alpha: 0.98)
        case (.dark, .apple):    return CGColor(red: 0.04, green: 0.52, blue: 1.00, alpha: 1.00)
        case (.light, .waze):    return CGColor(red: 0.59, green: 0.24, blue: 0.98, alpha: 0.96)
        case (.dark, .waze):     return CGColor(red: 0.72, green: 0.36, blue: 1.00, alpha: 1.00)
        case (.light, .classic): return routeLineColor
        case (.dark, .classic):  return routeLineColor
        }
    }

    /// Casing / outer glow stroked UNDER the route line. Dark outline on
    /// Light, glowing cyan aura on Dark so the neon route pops cleanly.
    var routeCasingColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.55)
        case .dark:  return CGColor(red: 0.06, green: 0.62, blue: 0.98, alpha: 0.52)
        }
    }

    func routeCasingColor(theme: MapVisualTheme) -> CGColor {
        switch (self, theme) {
        case (.light, .apple):   return CGColor(red: 0.00, green: 0.30, blue: 0.64, alpha: 0.85)
        case (.dark, .apple):    return CGColor(red: 0.03, green: 0.32, blue: 0.72, alpha: 0.75)
        case (.light, .waze):    return CGColor(red: 0.30, green: 0.08, blue: 0.62, alpha: 0.80)
        case (.dark, .waze):     return CGColor(red: 0.48, green: 0.14, blue: 0.92, alpha: 0.62)
        case (.light, .classic): return routeCasingColor
        case (.dark, .classic):  return routeCasingColor
        }
    }

    /// Luminous inner core highlight drawn inside Apple / Dark / Waze route polylines.
    func routeCoreColor(theme: MapVisualTheme) -> CGColor? {
        switch (self, theme) {
        case (.light, .apple):   return CGColor(red: 0.56, green: 0.82, blue: 1.00, alpha: 0.48)
        case (.dark, .apple):    return CGColor(red: 0.65, green: 0.86, blue: 1.00, alpha: 0.82)
        case (.light, .waze):    return CGColor(red: 0.88, green: 0.72, blue: 1.00, alpha: 0.55)
        case (.dark, .waze):     return CGColor(red: 0.93, green: 0.84, blue: 1.00, alpha: 0.88)
        case (.dark, .classic):  return CGColor(red: 0.88, green: 0.99, blue: 1.00, alpha: 0.90)
        case (.light, .classic): return nil
        }
    }

    /// Fill of the intermediate-waypoint pin drawn on the route line.
    /// Same blue as the route; a white outline is drawn around it
    /// (`drawWaypointPin`) so it reads as a distinct marker.
    var waypointDotColor: CGColor { routeLineColor }

    /// Colour of the TRAVELLED breadcrumb — the stretch the rider has
    /// already ridden — drawn over the blue active route (under the blue
    /// route-ahead) so covered road reads as "done". A desaturated grey, distinct from the (bluer)
    /// alternative-line grey and clearly recessive vs the blue ahead.
    /// Slightly lighter on Dark for legibility over the recolour.
    var traveledLineColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.55, green: 0.55, blue: 0.57, alpha: 0.85)
        case .dark:  return CGColor(red: 0.50, green: 0.52, blue: 0.55, alpha: 0.85)
        }
    }

    /// Colour of an ALTERNATIVE (not-currently-navigated) route line,
    /// drawn thin + grey so it's visibly secondary to the blue active
    /// route. Slightly lighter on Dark for legibility over the recolour.
    var alternativeLineColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.45, green: 0.47, blue: 0.50, alpha: 0.85)
        case .dark:  return CGColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 0.85)
        }
    }

    /// Backing colour of the ETA-delta bubble pinned to an alternative
    /// route ("+5 min" / "similar"). Dark pill on Light, light pill on
    /// Dark.
    var alternativeBubbleFill: CGColor {
        switch self {
        case .light: return CGColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 0.88)
        case .dark:  return CGColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 0.90)
        }
    }

    /// Ink of the ETA-delta bubble text — inverse of its fill.
    var alternativeBubbleInk: CGColor {
        switch self {
        case .light: return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        case .dark:  return CGColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)
        }
    }
}
