//
//  SpeedCameraService.swift
//  TripperDashPP
//
//  Best-effort speed-camera overlay for the dash map. Mirrors the kind of
//  radar awareness riders expect from a nav app, sourced from
//  OpenStreetMap (`highway=speed_camera`) via the public Overpass API.
//  Cameras along the active route are prefetched when navigation starts
//  (bbox query around the route corridor) and again when a reroute / leg
//  change leaves the covered area, cached on disk, and handed to
//  `MapViewSource` which draws a small camera pictograph at each
//  position (see `MapFrame.drawSpeedCameras`).
//
//  IMPORTANT — this is a BEST-EFFORT map enrichment, not a guaranteed
//  safety system. OSM speed-camera coverage is crowd-sourced and
//  incomplete: some real cameras are missing, some mapped ones are gone,
//  and mobile/temporary cameras are never in the data. The rider must
//  not treat an empty map as "no enforcement here."
//
//  Why Overpass + OSM (not a commercial radar DB):
//    - Keyless and free, consistent with the app's keyless
//      stance (see CLAUDE.md). Commercial radar feeds (TomTom, RadarBot)
//      need an API key + a paid plan + per-region licensing.
//    - OSM already underpins the basemap; staying in the OSM ecosystem
//      keeps attribution and licensing simple (ODbL).
//    - Verified Overpass shape (6/2026):
//        POST https://overpass-api.de/api/interpreter
//        data=[out:json][timeout:25];
//             node["highway"="speed_camera"](south,west,north,east);
//             out body;
//        → { elements: [ { type:"node", id, lat, lon,
//                          tags:{ highway:"speed_camera",
//                                 maxspeed?, direction?, note? } }, … ] }
//      The live query (`fetch`) also pulls average-speed relations and
//      their from/to/device nodes; see `makeCameras` / `makeSections`.
//    - Road hazards: speed bumps (`traffic_calming` nodes), road–rail level
//      crossings (`railway=level_crossing`), fords (`ford=yes` nodes) and
//      more; see `RoadHazard`. Free ride gets them in the same query; a
//      route gets them per ~20 km piece (`hazards(in:)`, `hazardPieces`),
//      so a long route is covered too and a reroute fetches only its new
//      pieces.
//

import CoreLocation
import Foundation
import Observation
import OSLog
import Security

// MARK: - Model

/// One mapped speed camera. `id` is the OSM node id (stable across
/// fetches, used for de-duplication). `maxspeedKmh` is parsed from the
/// `maxspeed` tag when present, via the shared `MaxspeedParser` — so an
/// imperial "55 mph" camera is stored as 89 km/h, same as the limit
/// service. `isSection` flags average-speed / section-control cameras
/// (OSM `enforcement=average_speed` / `speed_camera=section`, a "section"
/// / "average" / Czech "úsekové měření" note, or a `device` member of an
/// average-speed relation); the renderer draws them in violet instead of
/// the red of a spot camera.
/// Radar / camera classification (MapaRadar categories) used for map markers,
/// dash disc styling, and spoken warnings.
nonisolated enum RadarKind: String, Codable, Equatable, Sendable, CaseIterable {
    case fixed              // Radar Fixo
    case mobile             // Radar Móvel
    case trafficLightCamera // Semáforo c/ Câmera
    case trafficLightRadar  // Semáforo c/ Radar
    case monitoring         // Câmera de Monitoramento (fallback)
}

struct SpeedCamera: Equatable, Sendable, Identifiable {
    let id: Int64
    let coordinate: CLLocationCoordinate2D
    let maxspeedKmh: Int?
    let isSection: Bool
    var kind: RadarKind = .fixed

    static func == (lhs: SpeedCamera, rhs: SpeedCamera) -> Bool {
        lhs.id == rhs.id
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.maxspeedKmh == rhs.maxspeedKmh
            && lhs.isSection == rhs.isSection
            && lhs.kind == rhs.kind
    }
}

/// One OSM average-speed section (relation `type=enforcement` +
/// `enforcement=average_speed`), reduced to its `from` / `to` points and
/// posted limit. Direction matters: each carriageway has its own relation,
/// so a section only applies when the rider passes `from` with `to` still
/// ahead on the route (see `SpeedSectionTracker`).
nonisolated struct SpeedSection: Equatable, Sendable {
    let id: Int64
    let fromLat: Double, fromLon: Double
    let toLat: Double, toLon: Double
    let maxspeedKmh: Int?
}

/// One OSM road hazard node: a speed bump, a road–rail level crossing, a
/// ford, a warning sign (`hazard=*`: falling rocks, slippery road, animals,
/// …), a toll booth or a border crossing. Announced along the route
/// (`RoadHazardAnnouncer`) and drawn on the dash map: a warning triangle,
/// or a blue sign for a toll booth / border crossing.
nonisolated struct RoadHazard: Equatable, Sendable, Codable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case bump, levelCrossing, ford, warning, toll, border, police
    }
    let id: Int64
    let lat: Double, lon: Double
    let kind: Kind
    /// The OSM `hazard` value of a `.warning` (picks the spoken phrase).
    var sign: String? = nil

    /// Max distance (m) of a hazard node from the route line to count as
    /// on it. The node sits on the OSM centreline, the MapKit line within a
    /// few metres of it; 15 m (not the cameras' 60 m, which sit on poles and
    /// across dual carriageways) keeps out the bumps of a parallel street,
    /// of the other carriageway, and the side-street crossings of a railway
    /// running beside the road. ponytail: not tuned on a ride yet.
    static let maxLateralMeters: Double = 15

    /// `traffic_calming` values that lift or drop the wheel: what a rider
    /// feels. Left out: horizontal calming (chicane, choker, island), only
    /// painted (painted_table), rumble_strip (felt, not a hazard) and the
    /// untyped `yes` (as often a chicane as a bump).
    static let bumpValues: Set<String> = ["bump", "hump", "table", "cushion",
                                          "mini_bumps", "dip", "double_dip"]

    /// `hazard=*` values announced, grouped by phrase: the ones with real
    /// node counts on taginfo (Dec 2026). Left out: curve / turn signs (every
    /// mountain bend has one; the route shows the bends), the town ones
    /// (children, pedestrians, school zone) and farm animals (the phrase
    /// says wild animals). ponytail: nodes only, while ~85% of `hazard=*`
    /// is on ways (animal_crossing 3.7k nodes vs 19k ways); fetch ways'
    /// first node if riders miss them.
    static let rockSigns: Set<String> = ["falling_rocks", "landslide", "rock_slide"]
    static let slipperySigns: Set<String> = ["slippery", "slippery_road", "ice", "loose_gravel"]
    static let animalSigns: Set<String> = ["animal_crossing", "wild_animals", "deer"]
    static let potholeSigns: Set<String> = ["damaged_road", "pothole", "potholes", "uneven_road"]
    static let roadworksSigns: Set<String> = ["roadworks", "construction"]
    static let floodSigns: Set<String> = ["flooding", "flood", "flood_prone"]
    static let waterloggedSigns: Set<String> = ["waterlogged", "standing_water"]
    static let accidentSigns: Set<String> = ["accident", "crash"]
    static let crimeSigns: Set<String> = ["robbery", "theft", "crime", "risk_zone"]
    static let otherSigns: Set<String> = ["dangerous_junction", "road_narrows", "side_winds"]
    static var warningSigns: Set<String> {
        rockSigns
            .union(slipperySigns)
            .union(animalSigns)
            .union(potholeSigns)
            .union(roadworksSigns)
            .union(floodSigns)
            .union(waterloggedSigns)
            .union(accidentSigns)
            .union(crimeSigns)
            .union(otherSigns)
    }

    /// OSM tags → kind, nil when not a hazard we announce.
    /// `railway=level_crossing` is road–rail by definition (path–rail is
    /// `railway=crossing`, road–tram `railway=tram_level_crossing`, neither
    /// is fetched); `ford=stepping_stones` is a footpath.
    static func kind(tags: [String: String]) -> Kind? {
        if tags["railway"] == "level_crossing" { return .levelCrossing }
        if tags["ford"] == "yes" { return .ford }
        if let t = tags["traffic_calming"], bumpValues.contains(t) { return .bump }
        if let h = tags["hazard"], warningSigns.contains(h) { return .warning }
        if tags["barrier"] == "toll_booth" { return .toll }
        if tags["barrier"] == "border_control" { return .border }
        if tags["amenity"] == "police" || tags["police"] == "checkpoint" || tags["highway"] == "checkpoint" {
            return .police
        }
        return nil
    }

    /// Hazards within `maxMeters` of the route polyline. The fetch box holds
    /// every bump in every town it covers (6.7k nodes for the Praha–Plzeň box), so
    /// the map and the announcer only get the ones on this route. Grid of
    /// 0.001° cells (≥ 38 m up to 70° N, more than `maxMeters`) over the route
    /// densified to ≤ 10 m steps; a hazard checks its own and the 8 adjacent
    /// cells, so it is O(route + hazards), not O(route × hazards).
    static func along(route: [(lat: Double, lon: Double)], _ hazards: [RoadHazard],
                      maxMeters: Double = RoadHazard.maxLateralMeters) -> [RoadHazard] {
        guard route.count >= 2, !hazards.isEmpty else { return [] }
        func idx(_ deg: Double) -> Int { Int((deg * 1000).rounded(.down)) }
        // Distinct cells may share a key; that only adds candidates.
        func key(_ y: Int, _ x: Int) -> Int { y &* 1_000_003 &+ x }
        // Equirectangular metres: exact enough at tens of metres, and
        // `RouteProjection` is main-actor isolated.
        func meters(_ aLat: Double, _ aLon: Double, _ bLat: Double, _ bLon: Double) -> Double {
            let x = (bLon - aLon) * cos(aLat * .pi / 180), y = bLat - aLat
            return (x * x + y * y).squareRoot() * 111_320
        }
        var grid: [Int: [(Double, Double)]] = [:]
        for (a, b) in zip(route, route.dropFirst()) {
            let n = max(1, Int(meters(a.lat, a.lon, b.lat, b.lon) / 10))
            for i in 0...n {
                let t = Double(i) / Double(n)
                let p = (a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t)
                grid[key(idx(p.0), idx(p.1)), default: []].append(p)
            }
        }
        return hazards.filter { h in
            for dy in -1...1 {
                for dx in -1...1 {
                    if grid[key(idx(h.lat) + dy, idx(h.lon) + dx)]?.contains(where: { meters(h.lat, h.lon, $0.0, $0.1) <= maxMeters }) == true {
                        return true
                    }
                }
            }
            return false
        }
    }
}

/// One rider-relevant point of interest on the dash map: gas station,
/// restaurant, or café (from OpenStreetMap `amenity=fuel|restaurant|cafe`).
nonisolated struct RidePOI: Equatable, Sendable, Codable, Identifiable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case fuel, restaurant, cafe
    }
    let id: Int64
    let lat: Double, lon: Double
    let kind: Kind
    var name: String? = nil

    static let maxLateralMeters: Double = 250

    static func kind(tags: [String: String]) -> Kind? {
        switch tags["amenity"] {
        case "fuel":       return .fuel
        case "cafe":       return .cafe
        case "restaurant", "fast_food": return .restaurant
        default:           return nil
        }
    }

    /// Filter POIs to those within `maxMeters` of the active route polyline
    /// (O(route + pois) spatial grid, mirroring `RoadHazard.along`).
    static func along(route: [(lat: Double, lon: Double)], _ pois: [RidePOI],
                      maxMeters: Double = RidePOI.maxLateralMeters) -> [RidePOI] {
        guard route.count >= 2, !pois.isEmpty else { return [] }
        // Cell size 0.004° ≈ 440 m lat (≥ 150 m lon up to 70° N); check 3×3 cells.
        func idx(_ deg: Double) -> Int { Int((deg * 250).rounded(.down)) }
        func key(_ y: Int, _ x: Int) -> Int { y &* 1_000_003 &+ x }
        func meters(_ aLat: Double, _ aLon: Double, _ bLat: Double, _ bLon: Double) -> Double {
            let x = (bLon - aLon) * cos(aLat * .pi / 180), y = bLat - aLat
            return (x * x + y * y).squareRoot() * 111_320
        }
        var grid: [Int: [(Double, Double)]] = [:]
        for (a, b) in zip(route, route.dropFirst()) {
            let n = max(1, Int(meters(a.lat, a.lon, b.lat, b.lon) / 80))
            for i in 0...n {
                let t = Double(i) / Double(n)
                let p = (a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t)
                grid[key(idx(p.0), idx(p.1)), default: []].append(p)
            }
        }
        return pois.filter { poi in
            for dy in -1...1 {
                for dx in -1...1 {
                    if grid[key(idx(poi.lat) + dy, idx(poi.lon) + dx)]?.contains(where: {
                        meters(poi.lat, poi.lon, $0.0, $0.1) <= maxMeters
                    }) == true {
                        return true
                    }
                }
            }
            return false
        }
    }
}

/// Everything one Overpass query returns for a region.
nonisolated struct SpeedCameraData: Sendable {
    let cameras: [SpeedCamera]
    let sections: [SpeedSection]
    var hazards: [RoadHazard] = []
    var pois: [RidePOI] = []
    static let empty = SpeedCameraData(cameras: [], sections: [])

    /// Union by OSM id (a reroute/leg fetch overlaps the earlier one).
    func merged(with other: SpeedCameraData) -> SpeedCameraData {
        let camIds = Set(cameras.map(\.id))
        let secIds = Set(sections.map(\.id))
        let hazIds = Set(hazards.map(\.id))
        let poiIds = Set(pois.map(\.id))
        return SpeedCameraData(
            cameras: cameras + other.cameras.filter { !camIds.contains($0.id) },
            sections: sections + other.sections.filter { !secIds.contains($0.id) },
            hazards: hazards + other.hazards.filter { !hazIds.contains($0.id) },
            pois: pois + other.pois.filter { !poiIds.contains($0.id) })
    }
}

// MARK: - Service

/// Fetches + caches OSM speed cameras along a route. The actor owns the
/// network session and the disk cache. Results are
/// `Sendable` value types so the MainActor renderer can hold them without
/// a hop.
actor SpeedCameraService {

    static let shared = SpeedCameraService()

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "SpeedCamera")

    /// Public Overpass endpoints. We try them in order on failure — the
    /// main instance occasionally returns 504/429 under load, and the
    /// Kumi mirror is a courteous fallback. Both speak the identical API.
    private let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
    ]

    /// Lateral buffer (m) added around the route bbox so cameras just off
    /// the corridor (e.g. on a parallel carriageway, or right after a
    /// junction the route takes) are still captured. 1 km is generous
    /// without ballooning the query area.
    static let corridorBufferMeters: Double = 1_000

    /// Disk cache directory. Cameras change slowly; a 30-day TTL means a
    /// region is fetched roughly monthly. Keyed by a coarse bbox hash so
    /// re-riding the same area is a disk hit, not a network call.
    private let cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("SpeedCameras", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let cacheTTL: TimeInterval = 30 * 24 * 3600
    /// Bump when `fetch`'s query shape changes (2: section `device` nodes,
    /// 3: road hazards — older caches have none, so they count as a miss).
    /// Also bump it when raising `hazardMaxBoxKm2`: a box over the old cap is
    /// cached as complete with no hazards. 4: warning signs, toll booths,
    /// border crossings. 5: radar kind + traffic monitoring cameras.
    /// 6: rider POIs (fuel, café, restaurant).
    private static let cacheSchema = 6

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 40
        cfg.allowsCellularAccess = true
        cfg.waitsForConnectivity = true
        cfg.httpAdditionalHeaders = [
            "User-Agent": "TripperDashPP/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)"
        ]
        return cfg.makeSession()
    }()

    /// Fetch every speed camera and average-speed section within the
    /// bounding box of `route` (expanded by the corridor buffer). Disk-cache first; only the first
    /// ride through a region hits the network. Returns nil on total
    /// failure (no network, no cache) so the caller can retry later — a
    /// missing radar layer must never break navigation.
    func camerasAlong(route coords: [CLLocationCoordinate2D]) async -> SpeedCameraData? {
        guard coords.count >= 2 else { return .empty }
        let box = Self.boundingBox(of: coords, bufferMeters: Self.corridorBufferMeters)
        let key = box.cacheKey

        let cached = loadCache(key: key)
        if let cached, cached.complete {
            log.info("Speed cameras: disk-cache hit \(key, privacy: .private) (\(cached.data.cameras.count, privacy: .public) + \(cached.data.sections.count, privacy: .public) sections)")
            return cached.data
        }

        do {
            // The hazards come per route piece (`hazards(in:)`).
            let data = try await fetch(box: box, hazards: [])
            saveCache(key: key, data: data)
            log.info("Speed cameras: fetched \(data.cameras.count, privacy: .public) + \(data.sections.count, privacy: .public) sections for \(key, privacy: .private)")
            return data
        } catch {
            log.warning("Speed cameras fetch failed: \(String(describing: error), privacy: .public)")
            return cached?.data
        }
    }

    /// The road hazards (every kind) in one route piece's box, disk-cached
    /// per box: a piece is under `hazardMaxBoxKm2`, so its answer is whole
    /// and serves any route through it. nil on failure, so the caller retries.
    /// ponytail: the query also re-runs the piece's cameras and its
    /// average-speed relations with their members, all dropped here; a
    /// hazards-only query if Overpass time shows it.
    func hazards(in box: BBox) async -> [RoadHazard]? {
        await hazardsAndPOIs(in: box)?.hazards
    }

    /// Fetch both road hazards and rider POIs (fuel, café, restaurant) for one
    /// ~20 km route piece box, sharing the disk cache.
    func hazardsAndPOIs(in box: BBox) async -> (hazards: [RoadHazard], pois: [RidePOI])? {
        let key = box.cacheKey + "-hazards"
        if let cached = loadCache(key: key), cached.complete {
            return (cached.data.hazards, cached.data.pois)
        }
        do {
            let data = try await fetch(box: box, includePOIs: true)
            saveCache(key: key, data: data)
            return (data.hazards, data.pois)
        } catch {
            log.warning("Road hazards / POIs fetch failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The query boxes of a route's hazard fetch: one per ~20 km piece (the
    /// speed limits' `SpeedLimitService.chunks`), at most ~16×16 km with the
    /// buffer even on a diagonal, so a dense town stays far under
    /// `hazardMaxBoxKm2` and a route of any length is covered. Pieces with
    /// every segment inside one of `claimed` (boxes are convex) are left
    /// out, so a reroute gets only its new road.
    nonisolated static func hazardPieces(of coords: [CLLocationCoordinate2D],
                                         notIn claimed: [BBox] = []) -> [BBox] {
        SpeedLimitService.chunks(of: coords, meters: SpeedLimitService.chunkMeters)
            .filter { piece in
                !zip(piece, piece.dropFirst()).allSatisfy { a, b in
                    claimed.contains { $0.contains(a) && $0.contains(b) }
                }
            }
            .map { boundingBox(of: $0, bufferMeters: corridorBufferMeters) }
    }

    // MARK: - Network

    /// The kinds free ride fetches and draws. No speed bumps (every side
    /// street in town) and no warning signs: free ride has no route to gate
    /// them on, and `hazard=*` nodes often mark an area beside the road.
    static let aroundHazardKinds: Set<RoadHazard.Kind> = [.levelCrossing, .ford, .toll, .border, .police]

    /// Fetch every speed camera and the `aroundHazardKinds` hazards within a
    /// square bbox of `radiusMeters` around `center`. Used by FREE-RIDE
    /// (`AppStatus.refreshFreeRideAlerts`), which has no route corridor to
    /// query along — instead it shows them all in the rider's vicinity on
    /// the map (map overlay only, NO voice: free-ride has no turn-by-turn,
    /// so the announcer is never fed this set). No speed bumps: without a
    /// route every side street's bumps would be drawn (thousands in a town).
    /// Same fetch / disk-cache / `makeCameras` path as `camerasAlong`; only
    /// the bbox construction differs (a square around a point vs. a route
    /// corridor). Returns `.empty` on total failure.
    func camerasAround(center: CLLocationCoordinate2D,
                       radiusMeters: Double) async -> SpeedCameraData {
        guard center.latitude.isFinite, center.longitude.isFinite else { return .empty }
        let box = Self.boundingBox(around: center, radiusMeters: radiusMeters)
        // Its own key: this answer has no bumps, a route's must.
        let key = box.cacheKey + "-around"

        // Section devices are cameras too, so an older-schema cache is
        // re-fetched here as well; it still serves as the offline fallback.
        let cached = loadCache(key: key)
        if let cached, cached.complete {
            log.info("Speed cameras (around): disk-cache hit \(key, privacy: .private) (\(cached.data.cameras.count, privacy: .public) + \(cached.data.hazards.count, privacy: .public) hazards)")
            return cached.data
        }

        do {
            let data = try await fetch(box: box, hazards: Self.aroundHazardKinds, includePOIs: true)
            saveCache(key: key, data: data)
            log.info("Speed cameras (around): fetched \(data.cameras.count, privacy: .public) + \(data.hazards.count, privacy: .public) hazards + \(data.pois.count, privacy: .public) POIs for \(key, privacy: .private)")
            return data
        } catch {
            log.warning("Speed cameras (around) fetch failed: \(String(describing: error), privacy: .public)")
            return cached?.data ?? .empty
        }
    }

    // MARK: - Network

    // Internal (not private) so `makeCamera` — which is `internal` and
    // unit-testable — can take `Element` in its signature without tripping
    // "method cannot be declared internal because its parameter uses a
    // private type". Still namespaced under the actor.
    struct OverpassResponse: Decodable {
        struct Element: Decodable {
            let type: String?
            let id: Int64
            let lat: Double?
            let lon: Double?
            let tags: [String: String]?
            let members: [Member]?
        }
        struct Member: Decodable {
            let type: String
            let ref: Int64
            let role: String
        }
        let elements: [Element]
        /// Overpass reports a query timeout / out-of-memory as HTTP 200 +
        /// `"remark": "runtime error: …"`, with no or only SOME elements.
        let remark: String?
    }

    /// Road hazards are fetched only for boxes up to this area (km²).
    /// Measured on overpass-api.de (12/2026), cameras + hazards in one query:
    /// a Praha–Plzeň box (4,700 km², all of Prague) returned 6,666 nodes,
    /// 1.16 MB of JSON (183 KB gzipped), within a 10 s server timeout; a
    /// Praha–Brno box (17,000 km², 8,191 hazard nodes, 1.33 MB) and a
    /// Praha–München box (46,000 km², 11,197 nodes, 1.9 MB) ran out of time
    /// at 10 s and at the 25 s the app asks for, and a runtime-error
    /// remark fails the whole answer, cameras included. A route is fetched
    /// per piece (`hazardPieces`), so this only guards odd boxes.
    static let hazardMaxBoxKm2: Double = 5_000

    /// ONE query for all layers: camera nodes, plus the average-speed
    /// section relations and (as bare `skel` nodes) their `from` / `to` /
    /// `device` members, plus the road-hazard nodes when the box is small
    /// enough. `makeCameras` keeps tagged camera nodes and the relations'
    /// `device` nodes; bare `from` / `to` nodes are not cameras.
    /// `traffic_calming` is fetched by key and its value filtered here
    /// (`RoadHazard.kind`): that is the query shape measured above.
    private func fetch(box: BBox,
                       hazards kinds: Set<RoadHazard.Kind> = Set(RoadHazard.Kind.allCases),
                       includePOIs: Bool = false) async throws -> SpeedCameraData {
        let bbox = "(\(box.south),\(box.west),\(box.north),\(box.east))"
        let signs = RoadHazard.warningSigns.sorted().joined(separator: "|")
        let filters: [(RoadHazard.Kind, String)] = [(.bump, #"node["traffic_calming"]"#),
                                                    (.levelCrossing, #"node["railway"="level_crossing"]"#),
                                                    (.ford, #"node["ford"="yes"]"#),
                                                    (.warning, #"node["hazard"~"^("# + signs + #")$"]"#),
                                                    (.toll, #"node["barrier"="toll_booth"]"#),
                                                    (.border, #"node["barrier"="border_control"]"#),
                                                    (.police, #"node["amenity"="police"]"#)]
        var clauses = filters.filter { kinds.contains($0.0) }.map { $0.1 + bbox + ";" }
        if includePOIs {
            clauses.append(#"node["amenity"~"^(fuel|cafe|restaurant)$"]"# + bbox + ";")
        }
        let union = clauses.joined(separator: " ")
        let extras = !union.isEmpty && box.areaKm2 <= Self.hazardMaxBoxKm2 ? """
        (\(union));
        out body;
        """ : ""
        let query = """
        [out:json][timeout:25];
        (
          node["highway"="speed_camera"]\(bbox);
          node["man_made"="surveillance"]["surveillance:zone"="traffic"]\(bbox);
        );
        out body;
        relation["type"="enforcement"]["enforcement"="average_speed"]\(bbox)->.sec;
        .sec out body;
        (node(r.sec:"from"); node(r.sec:"to"); node(r.sec:"device"););
        out skel;
        \(extras)
        """
        let elements = try await overpass(query).elements
        return SpeedCameraData(cameras: Self.makeCameras(elements),
                               sections: Self.makeSections(elements),
                               hazards: Self.makeHazards(elements),
                               pois: Self.makePOIs(elements))
    }

    /// POST one Overpass query, trying each endpoint in turn.
    private func overpass(_ query: String) async throws -> OverpassResponse {
        var lastError: Error?
        for endpoint in endpoints {
            do {
                var req = URLRequest(url: URL(string: endpoint)!)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? "")"
                    .data(using: .utf8)
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                guard http.statusCode == 200 else {
                    log.warning("Speed cameras: \(endpoint, privacy: .public) HTTP \(http.statusCode, privacy: .public)")
                    // 429/504 from a busy mirror — try the next endpoint.
                    lastError = URLError(.badServerResponse)
                    continue
                }
                let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
                // An empty camera set is legitimate, so only the remark tells
                // a busy mirror apart; never cache that (as `complete`) for
                // 30 days, try the next endpoint instead.
                if let remark = decoded.remark, remark.contains("runtime error") {
                    log.warning("Speed cameras: \(endpoint, privacy: .public) remark: \(remark, privacy: .public)")
                    lastError = URLError(.badServerResponse)
                    continue
                }
                return decoded
            } catch {
                // One line per mirror, so a field log shows WHY each failed
                // (timeout / offline / cancelled), not just the last error.
                let ns = error as NSError
                log.warning("Speed cameras: \(endpoint, privacy: .public) failed: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)")
                lastError = error
                continue
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    /// Pure decode of one Overpass node → `SpeedCamera?`. Skips elements
    /// missing coordinates. `nonisolated static` so it's unit-testable
    /// against canned Overpass JSON without the actor or the network.
    nonisolated static func makeCamera(_ e: OverpassResponse.Element) -> SpeedCamera? {
        guard let lat = e.lat, let lon = e.lon else { return nil }
        let tags = e.tags ?? [:]
        // Shared parser with the limit service: handles "50", "50 km/h",
        // "80;100", and crucially "55 mph" → 89 (US/UK cameras). Before,
        // this took bare leading digits and rendered "55" for a 55 mph
        // zone.
        let maxspeed: Int? = MaxspeedParser.kmh(tags["maxspeed"])
        let note = ((tags["note"] ?? "") + " " + (tags["description"] ?? "")).lowercased()
        let isSection = tags["enforcement"] == "average_speed"
            || tags["speed_camera"] == "section"
            || note.contains("úsek")     // Czech "úsekové měření"
            || note.contains("section")
            || note.contains("average")
        let kind = Self.classifyKind(tags: tags, isSection: isSection)
        return SpeedCamera(
            id: e.id,
            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            maxspeedKmh: maxspeed,
            isSection: isSection,
            kind: kind
        )
    }

    /// Classify an OSM camera node into MapaRadar categories:
    /// `.fixed`, `.mobile`, `.trafficLightCamera`, `.trafficLightRadar`, or `.monitoring`.
    nonisolated static func classifyKind(tags: [String: String], isSection: Bool = false) -> RadarKind {
        if isSection { return .fixed }
        let sc = (tags["speed_camera"] ?? "").lowercased()
        let enf = (tags["enforcement"] ?? "").lowercased()
        let text = ((tags["note"] ?? "") + " " + (tags["description"] ?? "") + " " + (tags["name"] ?? "")).lowercased()
        let hasSpeedLimit = MaxspeedParser.kmh(tags["maxspeed"]) != nil

        if sc == "mobile" || enf == "mobile" || tags["mobile"] == "yes"
            || text.contains("mobile") || text.contains("móvel") || text.contains("movel")
            || text.contains("portátil") || text.contains("portatil") || text.contains("estático") {
            return .mobile
        }
        if enf == "traffic_signals" || enf == "red_light"
            || text.contains("semáforo") || text.contains("semaforo")
            || text.contains("avanco") || text.contains("avanço") {
            return hasSpeedLimit ? .trafficLightRadar : .trafficLightCamera
        }
        if tags["man_made"] == "surveillance"
            || (tags["surveillance:zone"] ?? "").lowercased() == "traffic"
            || sc == "traffic"
            || text.contains("monitoramento") || text.contains("monitoring")
            || text.contains("faixa exclusiva") || text.contains("rodízio") {
            return .monitoring
        }
        return .fixed
    }

    /// Camera nodes: `highway=speed_camera` nodes, plus the `device` members
    /// of average-speed relations. Czech sections are often mapped with
    /// `man_made=surveillance` devices and no `highway=speed_camera` node,
    /// so without them a section drew no marker at all. Skips the tagless
    /// `from`/`to` skel nodes. A node that is both (tagged camera AND a
    /// device) appears twice in the response; it is kept once.
    nonisolated static func makeCameras(_ elements: [OverpassResponse.Element]) -> [SpeedCamera] {
        var deviceLimit: [Int64: Int?] = [:]
        for e in elements where e.type == "relation" {
            let kmh = MaxspeedParser.kmh(e.tags?["maxspeed"])
            for m in e.members ?? [] where m.type == "node" && m.role == "device" {
                // A device shared by both carriageways' relations: keep a
                // known limit over a missing one. (`.some(nil)` = device
                // with no limit; the key's presence is what marks a device.)
                if deviceLimit[m.ref].flatMap({ $0 }) == nil { deviceLimit[m.ref] = .some(kmh) }
            }
        }
        var seen = Set<Int64>()
        var out: [SpeedCamera] = []
        for e in elements where e.tags?["highway"] == "speed_camera"
            || (e.tags?["man_made"] == "surveillance" && e.tags?["surveillance:zone"] == "traffic") {
            guard seen.insert(e.id).inserted, var cam = makeCamera(e) else { continue }
            if let limit = deviceLimit[e.id] {
                cam = SpeedCamera(id: cam.id, coordinate: cam.coordinate,
                                  maxspeedKmh: cam.maxspeedKmh ?? limit, isSection: true, kind: .fixed)
            }
            out.append(cam)
        }
        for e in elements where e.type == "node" && deviceLimit[e.id] != nil {
            guard let lat = e.lat, let lon = e.lon, seen.insert(e.id).inserted else { continue }
            out.append(SpeedCamera(id: e.id,
                                   coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                   maxspeedKmh: deviceLimit[e.id] ?? nil, isSection: true))
        }
        return out
    }

    /// Hazard nodes (`RoadHazard.kind`), once each.
    nonisolated static func makeHazards(_ elements: [OverpassResponse.Element]) -> [RoadHazard] {
        var seen = Set<Int64>()
        return elements.compactMap { e in
            guard e.type == "node", let lat = e.lat, let lon = e.lon,
                  let kind = RoadHazard.kind(tags: e.tags ?? [:]),
                  seen.insert(e.id).inserted else { return nil }
            return RoadHazard(id: e.id, lat: lat, lon: lon, kind: kind,
                              sign: kind == .warning ? e.tags?["hazard"] : nil)
        }
    }

    /// Rider POI nodes (`RidePOI.kind`: fuel, café, restaurant), once each.
    nonisolated static func makePOIs(_ elements: [OverpassResponse.Element]) -> [RidePOI] {
        var seen = Set<Int64>()
        return elements.compactMap { e in
            guard e.type == "node", let lat = e.lat, let lon = e.lon,
                  let kind = RidePOI.kind(tags: e.tags ?? [:]),
                  seen.insert(e.id).inserted else { return nil }
            return RidePOI(id: e.id, lat: lat, lon: lon, kind: kind,
                           name: e.tags?["name"])
        }
    }

    /// Average-speed relations → `SpeedSection`s. A relation needs a `from`
    /// AND a `to` node with known coordinates; the ~15% mapped with
    /// role-less members can't be oriented and are skipped. A missing
    /// `maxspeed` stays nil (the renderer falls back to the road limit).
    nonisolated static func makeSections(_ elements: [OverpassResponse.Element]) -> [SpeedSection] {
        var coords: [Int64: (Double, Double)] = [:]
        for e in elements where e.type == "node" {
            if let lat = e.lat, let lon = e.lon { coords[e.id] = (lat, lon) }
        }
        return elements.compactMap { e in
            guard e.type == "relation", let members = e.members else { return nil }
            func point(_ role: String) -> (Double, Double)? {
                members.first { $0.type == "node" && $0.role == role }.flatMap { coords[$0.ref] }
            }
            guard let from = point("from"), let to = point("to") else { return nil }
            return SpeedSection(id: e.id, fromLat: from.0, fromLon: from.1,
                                toLat: to.0, toLon: to.1,
                                maxspeedKmh: MaxspeedParser.kmh(e.tags?["maxspeed"]))
        }
    }

    // MARK: - Bounding box

    struct BBox: Sendable, Equatable {
        let south: Double, west: Double, north: Double, east: Double
        /// Coarse cache key — round to 2 decimals (~1.1 km) so nearby
        /// routes share a cached region instead of each cutting a new
        /// micro-bbox fetch.
        var cacheKey: String {
            String(format: "%.2f_%.2f_%.2f_%.2f", south, west, north, east)
        }
        func contains(_ o: BBox) -> Bool {
            o.south >= south && o.north <= north && o.west >= west && o.east <= east
        }
        nonisolated func contains(_ p: CLLocationCoordinate2D) -> Bool {
            p.latitude >= south && p.latitude <= north && p.longitude >= west && p.longitude <= east
        }
        var areaKm2: Double {
            (north - south) * 111.32 * (east - west) * 111.32 * cos((north + south) / 2 * .pi / 180)
        }

    }

    /// Axis-aligned bbox of `coords`, expanded by `bufferMeters` on every
    /// side. `nonisolated static` for testability.
    nonisolated static func boundingBox(of coords: [CLLocationCoordinate2D],
                                        bufferMeters: Double) -> BBox {
        var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0
        for c in coords {
            minLat = min(minLat, c.latitude);  maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        let latBuf = bufferMeters / 111_320.0
        let midLat = (minLat + maxLat) / 2
        let lonBuf = bufferMeters / (111_320.0 * max(0.01, cos(midLat * .pi / 180)))
        return BBox(south: minLat - latBuf, west: minLon - lonBuf,
                    north: maxLat + latBuf, east: maxLon + lonBuf)
    }

    /// Square bbox of half-side `radiusMeters` centred on `center`. Used by
    /// free-ride's "cameras around me" fetch. `nonisolated static` for
    /// testability.
    nonisolated static func boundingBox(around center: CLLocationCoordinate2D,
                                        radiusMeters: Double) -> BBox {
        let latBuf = radiusMeters / 111_320.0
        let lonBuf = radiusMeters / (111_320.0 * max(0.01, cos(center.latitude * .pi / 180)))
        return BBox(south: center.latitude - latBuf, west: center.longitude - lonBuf,
                    north: center.latitude + latBuf, east: center.longitude + lonBuf)
    }

    // MARK: - Disk cache

    private struct CacheEnvelope: Codable {
        let savedAt: Date
        let cameras: [Cam]
        /// nil in caches written before sections existed → `complete: false`,
        /// so the route path re-fetches once but can fall back to the old
        /// cameras when offline.
        let sections: [Sec]?
        /// Query shape the cache was written with; older caches (nil) lack
        /// section `device` nodes, so they count as incomplete too.
        let schema: Int?
        /// Since schema 3; nil before. Empty for a route box: a route's
        /// hazards are cached per piece (`hazards(in:)`).
        let hazards: [RoadHazard]?
        let pois: [RidePOI]?
        struct Cam: Codable {
            let id: Int64, lat: Double, lon: Double
            let maxspeed: Int?, section: Bool
            let kind: RadarKind?
        }
        struct Sec: Codable {
            let id: Int64
            let fromLat: Double, fromLon: Double, toLat: Double, toLon: Double
            let maxspeed: Int?
        }
    }

    private func cacheURL(key: String) -> URL {
        cacheDir.appendingPathComponent("\(key).json")
    }

    private func loadCache(key: String) -> (data: SpeedCameraData, complete: Bool)? {
        let url = cacheURL(key: key)
        guard let data = try? Data(contentsOf: url),
              let env = try? JSONDecoder().decode(CacheEnvelope.self, from: data)
        else { return nil }
        guard Date().timeIntervalSince(env.savedAt) < Self.cacheTTL else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let cameras = env.cameras.map {
            SpeedCamera(id: $0.id,
                        coordinate: CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon),
                        maxspeedKmh: $0.maxspeed,
                        isSection: $0.section,
                        kind: $0.kind ?? .fixed)
        }
        let sections = (env.sections ?? []).map {
            SpeedSection(id: $0.id, fromLat: $0.fromLat, fromLon: $0.fromLon,
                         toLat: $0.toLat, toLon: $0.toLon, maxspeedKmh: $0.maxspeed)
        }
        return (SpeedCameraData(cameras: cameras, sections: sections,
                                hazards: env.hazards ?? [], pois: env.pois ?? []),
                env.sections != nil && env.schema == Self.cacheSchema)
    }

    private func saveCache(key: String, data: SpeedCameraData) {
        let env = CacheEnvelope(
            savedAt: Date(),
            cameras: data.cameras.map {
                .init(id: $0.id, lat: $0.coordinate.latitude, lon: $0.coordinate.longitude,
                      maxspeed: $0.maxspeedKmh, section: $0.isSection, kind: $0.kind)
            },
            sections: data.sections.map {
                .init(id: $0.id, fromLat: $0.fromLat, fromLon: $0.fromLon,
                      toLat: $0.toLat, toLon: $0.toLon, maxspeed: $0.maxspeedKmh)
            },
            schema: Self.cacheSchema,
            hazards: data.hazards,
            pois: data.pois
        )
        if let data = try? JSONEncoder().encode(env) {
            try? data.write(to: cacheURL(key: key), options: .atomic)
        }
    }

    // MARK: - Cache maintenance (Settings)

    /// (fileCount, totalBytes) for the on-disk speed-camera cache. Reuses
    /// `SpeedLimitService.dirStats` so the two RideAlerts caches count
    /// their `.json` files the exact same way.
    func diskCacheStats() -> (count: Int, bytes: Int) {
        SpeedLimitService.dirStats(cacheDir)
    }

    /// Nuke the whole speed-camera disk cache, then recreate the empty
    /// directory. Called from Settings → "Clear cache" so a rider who
    /// wants a clean slate clears cameras too, not just map tiles.
    func clearDiskCache() {
        let fm = FileManager.default
        do {
            try fm.removeItem(at: cacheDir)
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            log.info("Speed-camera disk cache CLEARED")
        } catch {
            log.warning("Speed-camera cache clear failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Helpers

private extension URLSessionConfiguration {
    nonisolated func makeSession() -> URLSession { URLSession(configuration: self) }
}

extension CharacterSet {
    /// Percent-encoding set for an x-www-form-urlencoded VALUE — stricter
    /// than `.urlQueryAllowed`, which leaves `+`, `&`, `=` unescaped and
    /// would corrupt the Overpass query.
    nonisolated static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}

// MARK: - Risk Zones (GeoJSON / KML) & Fogo Cruzado Real-Time API v2.0

/// One imported risk-area polygon (from a user-supplied `.geojson` or `.kml`
/// file, e.g. public academic/safety datasets). Stored with a precomputed
/// bounding box so per-frame culling and per-tick proximity checks stay O(1)
/// for distant polygons even with 2,000+ zones loaded.
nonisolated struct RiskZone: Equatable, Sendable, Codable, Identifiable {
    struct Coord: Equatable, Sendable, Codable {
        let lat: Double
        let lon: Double
    }

    let id: String
    let name: String
    let group: String?
    let ring: [Coord]
    let minLat: Double
    let maxLat: Double
    let minLon: Double
    let maxLon: Double

    init(id: String, name: String, group: String? = nil, ring: [Coord]) {
        self.id = id
        self.name = name
        self.group = group
        self.ring = ring
        var loLat = 90.0, hiLat = -90.0, loLon = 180.0, hiLon = -180.0
        for p in ring {
            if p.lat < loLat { loLat = p.lat }
            if p.lat > hiLat { hiLat = p.lat }
            if p.lon < loLon { loLon = p.lon }
            if p.lon > hiLon { hiLon = p.lon }
        }
        self.minLat = loLat
        self.maxLat = hiLat
        self.minLon = loLon
        self.maxLon = hiLon
    }

    /// Cheap bbox proximity pre-check in degrees (~0.01° ≈ 1.1 km).
    func mightBeWithin(meters: Double, ofLat lat: Double, lon: Double) -> Bool {
        let degLat = meters / 111_320.0
        let degLon = meters / max(10_000.0, 111_320.0 * cos(lat * .pi / 180.0))
        return lat >= minLat - degLat && lat <= maxLat + degLat
            && lon >= minLon - degLon && lon <= maxLon + degLon
    }

    /// Ray-casting point-in-polygon test.
    func contains(lat: Double, lon: Double) -> Bool {
        guard ring.count >= 3,
              lat >= minLat, lat <= maxLat, lon >= minLon, lon <= maxLon
        else { return false }
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let yi = ring[i].lat, xi = ring[i].lon
            let yj = ring[j].lat, xj = ring[j].lon
            let intersects = ((yi > lat) != (yj > lat))
                && (lon < (xj - xi) * (lat - yi) / ((yj - yi) == 0 ? 1e-12 : (yj - yi)) + xi)
            if intersects { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Distance in metres from `(lat, lon)` to this polygon: `0` when inside,
    /// otherwise the shortest distance to any edge segment (equirectangular
    /// local tangent plane, accurate to <0.5% at city/highway scales).
    func distanceMeters(fromLat lat: Double, lon: Double) -> Double {
        guard ring.count >= 3 else { return .infinity }
        if contains(lat: lat, lon: lon) { return 0 }
        let mPerDegLat = 111_320.0
        let mPerDegLon = 111_320.0 * max(0.05, cos(lat * .pi / 180.0))
        var bestSq = Double.infinity
        for i in 0..<ring.count {
            let a = ring[i]
            let b = ring[(i + 1) % ring.count]
            let ax = (a.lon - lon) * mPerDegLon
            let ay = (a.lat - lat) * mPerDegLat
            let bx = (b.lon - lon) * mPerDegLon
            let by = (b.lat - lat) * mPerDegLat
            let dx = bx - ax, dy = by - ay
            let lenSq = dx * dx + dy * dy
            let t = lenSq > 0 ? max(0, min(1, -(ax * dx + ay * dy) / lenSq)) : 0
            let px = ax + t * dx, py = ay + t * dy
            let dSq = px * px + py * py
            if dSq < bestSq { bestSq = dSq }
        }
        return bestSq.squareRoot()
    }
}

/// Parses `.geojson` and `.kml` polygon files into `[RiskZone]`.
nonisolated enum RiskZoneParser {

    enum ParseError: LocalizedError {
        case unsupportedFormat
        case noPolygonsFound
        var errorDescription: String? {
            switch self {
            case .unsupportedFormat:
                return "Formato não suportado. Use um arquivo .geojson ou .kml."
            case .noPolygonsFound:
                return "Nenhuma área (polígono) encontrada no arquivo."
            }
        }
    }

    static func parse(data: Data, filename: String) throws -> [RiskZone] {
        let lower = filename.lowercased()
        let zones: [RiskZone]
        if lower.hasSuffix(".kml") || looksLikeXML(data) {
            zones = parseKML(data)
        } else if lower.hasSuffix(".geojson") || lower.hasSuffix(".json") || looksLikeJSON(data) {
            zones = try parseGeoJSON(data)
        } else {
            throw ParseError.unsupportedFormat
        }
        guard !zones.isEmpty else { throw ParseError.noPolygonsFound }
        return zones
    }

    private static func looksLikeXML(_ data: Data) -> Bool {
        let prefix = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return prefix.hasPrefix("<")
    }

    private static func looksLikeJSON(_ data: Data) -> Bool {
        let prefix = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return prefix.hasPrefix("{") || prefix.hasPrefix("[")
    }

    /// Parse standard GeoJSON `FeatureCollection` / `Feature` with `Polygon`
    /// or `MultiPolygon` geometries.
    static func parseGeoJSON(_ data: Data) throws -> [RiskZone] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.unsupportedFormat
        }
        let features: [[String: Any]]
        if let list = root["features"] as? [[String: Any]] {
            features = list
        } else if (root["type"] as? String) == "Feature" {
            features = [root]
        } else {
            throw ParseError.unsupportedFormat
        }

        var out: [RiskZone] = []
        for (idx, feature) in features.enumerated() {
            guard let geom = feature["geometry"] as? [String: Any],
                  let gType = geom["type"] as? String else { continue }
            let props = feature["properties"] as? [String: Any] ?? [:]
            let name = firstString(in: props, keys: ["name", "nome", "local", "comunidade", "bairro", "title", "label"])
                ?? "Área de risco \(idx + 1)"
            let group = firstString(in: props, keys: ["faccao", "facção", "grupo", "group", "tipo", "risco", "category"])

            if gType == "Polygon", let rings = geom["coordinates"] as? [[[Any]]] {
                if let outer = decodeRing(rings.first) {
                    out.append(RiskZone(id: "gj-\(idx)", name: name, group: group, ring: outer))
                }
            } else if gType == "MultiPolygon", let polys = geom["coordinates"] as? [[[[Any]]]] {
                for (pIdx, poly) in polys.enumerated() {
                    if let outer = decodeRing(poly.first) {
                        out.append(RiskZone(id: "gj-\(idx)-\(pIdx)", name: name, group: group, ring: outer))
                    }
                }
            }
        }
        return out
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        let lowered = Dictionary(uniqueKeysWithValues: dict.map { ($0.key.lowercased(), $0.value) })
        for k in keys {
            if let v = lowered[k] as? String {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    private static func decodeRing(_ raw: [[Any]]?) -> [RiskZone.Coord]? {
        guard let raw else { return nil }
        let coords: [RiskZone.Coord] = raw.compactMap { pair in
            guard pair.count >= 2,
                  let lon = (pair[0] as? NSNumber)?.doubleValue,
                  let lat = (pair[1] as? NSNumber)?.doubleValue,
                  lat.isFinite, lon.isFinite
            else { return nil }
            return RiskZone.Coord(lat: lat, lon: lon)
        }
        return coords.count >= 3 ? coords : nil
    }

    /// Lightweight KML `<Placemark>` polygon parser via `XMLParser`.
    static func parseKML(_ data: Data) -> [RiskZone] {
        let delegate = KMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.zones
    }

    private final class KMLDelegate: NSObject, XMLParserDelegate {
        var zones: [RiskZone] = []
        private var inPlacemark = false
        private var inPolygon = false
        private var currentElement = ""
        private var currentName = ""
        private var currentDesc = ""
        private var currentCoords = ""
        private var currentRings: [[RiskZone.Coord]] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let tag = elementName.lowercased()
            currentElement = tag
            if tag == "placemark" {
                inPlacemark = true
                currentName = ""
                currentDesc = ""
                currentRings = []
            } else if tag == "polygon" {
                inPolygon = true
            } else if tag == "coordinates" {
                currentCoords = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inPlacemark else { return }
            switch currentElement {
            case "name":        currentName += string
            case "description": currentDesc += string
            case "coordinates": if inPolygon { currentCoords += string }
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            let tag = elementName.lowercased()
            if tag == "coordinates", inPolygon {
                let coords: [RiskZone.Coord] = currentCoords
                    .components(separatedBy: .whitespacesAndNewlines)
                    .compactMap { token in
                        let parts = token.split(separator: ",")
                        guard parts.count >= 2,
                              let lon = Double(parts[0]),
                              let lat = Double(parts[1]),
                              lat.isFinite, lon.isFinite
                        else { return nil }
                        return RiskZone.Coord(lat: lat, lon: lon)
                    }
                if coords.count >= 3 {
                    currentRings.append(coords)
                }
                currentCoords = ""
            } else if tag == "polygon" {
                inPolygon = false
            } else if tag == "placemark" {
                inPlacemark = false
                let name = currentName.trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = currentDesc.trimmingCharacters(in: .whitespacesAndNewlines)
                for (idx, ring) in currentRings.enumerated() {
                    zones.append(RiskZone(
                        id: "kml-\(zones.count)-\(idx)",
                        name: name.isEmpty ? "Área de risco \(zones.count + 1)" : name,
                        group: desc.isEmpty ? nil : String(desc.prefix(40)),
                        ring: ring
                    ))
                }
            }
            currentElement = ""
        }
    }
}

/// On-disk persistence for imported `[RiskZone]` polygons.
@MainActor
@Observable
final class RiskZoneStore {
    private(set) var zones: [RiskZone] = []
    private(set) var sourceFileName: String?

    private struct DiskPayload: Codable {
        let sourceFileName: String?
        let zones: [RiskZone]
    }

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let dir = base.appendingPathComponent("RiskZones", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("zones.json")
        }
        load()
    }

    func importFile(at url: URL) throws -> Int {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let parsed = try RiskZoneParser.parse(data: data, filename: url.lastPathComponent)
        zones = parsed
        sourceFileName = url.lastPathComponent
        save()
        return parsed.count
    }

    func clear() {
        zones = []
        sourceFileName = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data)
        else { return }
        zones = payload.zones
        sourceFileName = payload.sourceFileName
    }

    private func save() {
        let payload = DiskPayload(sourceFileName: sourceFileName, zones: zones)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// One real-time armed-violence occurrence from the official Fogo Cruzado
/// API v2.0 (`https://api-service.fogocruzado.org.br/api/v2/occurrences`).
nonisolated struct FogoCruzadoOccurrence: Equatable, Sendable, Identifiable {
    let id: String
    let latitude: Double
    let longitude: Double
    let date: Date
    let address: String?
    let neighborhood: String?
    let policeAction: Bool

    var shortLabel: String {
        if let nb = neighborhood, !nb.isEmpty { return nb }
        if let addr = address, !addr.isEmpty { return addr }
        return policeAction ? "Operação policial" : "Tiroteio"
    }
}

/// Minimal Keychain wrapper for storing the rider's free Fogo Cruzado API v2
/// credentials securely on the device (never written to UserDefaults or logs).
nonisolated enum FogoCruzadoKeychain {
    private static let service = "eu.kolaczek.tripperdashpp.fogocruzado"
    private static let emailAccount = "email"
    private static let passwordAccount = "password"

    static func save(email: String, password: String) {
        write(email.trimmingCharacters(in: .whitespacesAndNewlines), account: emailAccount)
        write(password, account: passwordAccount)
    }

    static func load() -> (email: String, password: String)? {
        guard let email = read(account: emailAccount), !email.isEmpty,
              let password = read(account: passwordAccount), !password.isEmpty
        else { return nil }
        return (email, password)
    }

    static func clear() {
        delete(account: emailAccount)
        delete(account: passwordAccount)
    }

    private static func write(_ value: String, account: String) {
        delete(account: account)
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    private static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Official Fogo Cruzado API v2.0 client (real-time RJ/BR armed-violence alerts).
/// Free registration at `https://fogocruzado.org.br`.
actor FogoCruzadoService {
    static let shared = FogoCruzadoService()

    private let baseURL = "https://api-service.fogocruzado.org.br"
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "FogoCruzado")

    private var cachedToken: String?
    private var tokenExpiresAt: Date = .distantPast
    private var cachedRJStateID: String?

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.allowsCellularAccess = true
        return cfg.makeSession()
    }()

    enum ServiceError: LocalizedError {
        case missingCredentials
        case authFailed(Int)
        case httpError(Int)
        var errorDescription: String? {
            switch self {
            case .missingCredentials:
                return "Informe e-mail e senha da API Fogo Cruzado."
            case .authFailed(let code):
                return "Falha no login do Fogo Cruzado (HTTP \(code)). Verifique e-mail e senha."
            case .httpError(let code):
                return "Erro na API Fogo Cruzado (HTTP \(code))."
            }
        }
    }

    /// Authenticate with the given credentials to verify login in Settings.
    func testCredentials(email: String, password: String) async throws -> Int {
        cachedToken = nil
        tokenExpiresAt = .distantPast
        let token = try await login(email: email, password: password)
        cachedToken = token
        tokenExpiresAt = Date().addingTimeInterval(45 * 60)
        let stateID = try await resolveRJStateID(token: token)
        let recent = try await fetchOccurrences(token: token, stateID: stateID, maxAgeHours: 24)
        return recent.count
    }

    /// Fetch live occurrences from the last `maxAgeHours` (default 3 h) for RJ.
    func fetchRecentOccurrences(maxAgeHours: Double = 3) async throws -> [FogoCruzadoOccurrence] {
        guard let creds = FogoCruzadoKeychain.load() else {
            throw ServiceError.missingCredentials
        }
        let token = try await validToken(email: creds.email, password: creds.password)
        let stateID = try await resolveRJStateID(token: token)
        return try await fetchOccurrences(token: token, stateID: stateID, maxAgeHours: maxAgeHours)
    }

    private func validToken(email: String, password: String) async throws -> String {
        if let token = cachedToken, Date() < tokenExpiresAt {
            return token
        }
        let token = try await login(email: email, password: password)
        cachedToken = token
        tokenExpiresAt = Date().addingTimeInterval(45 * 60)
        return token
    }

    private func login(email: String, password: String) async throws -> String {
        var req = URLRequest(url: URL(string: "\(baseURL)/api/v2/auth/login")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "email": email,
            "password": password,
        ])
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw ServiceError.authFailed(code)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = json["data"] as? [String: Any],
              let token = inner["accessToken"] as? String, !token.isEmpty
        else {
            throw ServiceError.authFailed(code)
        }
        return token
    }

    private func resolveRJStateID(token: String) async throws -> String? {
        if let cachedRJStateID { return cachedRJStateID }
        var req = URLRequest(url: URL(string: "\(baseURL)/api/v2/states")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["data"] as? [[String: Any]] {
            if let rj = list.first(where: {
                (($0["name"] as? String) ?? "").lowercased().contains("rio de janeiro")
            }), let id = rj["id"] as? String {
                cachedRJStateID = id
                return id
            }
        }
        return nil
    }

    private func fetchOccurrences(token: String,
                                  stateID: String?,
                                  maxAgeHours: Double) async throws -> [FogoCruzadoOccurrence] {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "America/Sao_Paulo") ?? .current
        fmt.dateFormat = "yyyy-MM-dd"
        let now = Date()
        let start = now.addingTimeInterval(-max(maxAgeHours, 24) * 3600)

        var comps = URLComponents(string: "\(baseURL)/api/v2/occurrences")!
        var items = [
            URLQueryItem(name: "initialdate", value: fmt.string(from: start)),
            URLQueryItem(name: "finaldate", value: fmt.string(from: now)),
            URLQueryItem(name: "take", value: "100"),
        ]
        if let stateID { items.append(URLQueryItem(name: "idState", value: stateID)) }
        comps.queryItems = items

        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            if code == 401 { cachedToken = nil }
            throw ServiceError.httpError(code)
        }
        return Self.decodeOccurrences(data, now: now, maxAgeHours: maxAgeHours)
    }

    /// Pure JSON decoder for Fogo Cruzado `/api/v2/occurrences` payload.
    nonisolated static func decodeOccurrences(_ data: Data,
                                              now: Date = Date(),
                                              maxAgeHours: Double = 3) -> [FogoCruzadoOccurrence] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]]
        else { return [] }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]

        let cutoff = now.addingTimeInterval(-maxAgeHours * 3600)

        return list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let lat: Double? = (item["latitude"] as? NSNumber)?.doubleValue
                ?? (item["latitude"] as? String).flatMap(Double.init)
            let lon: Double? = (item["longitude"] as? NSNumber)?.doubleValue
                ?? (item["longitude"] as? String).flatMap(Double.init)
            guard let lat, let lon, lat.isFinite, lon.isFinite,
                  abs(lat) > 0.01, abs(lon) > 0.01 else { return nil }

            let dateStr = (item["date"] as? String) ?? ""
            let date = isoFrac.date(from: dateStr) ?? isoBasic.date(from: dateStr) ?? now
            guard date >= cutoff else { return nil }

            let address = item["address"] as? String
            let nb = (item["neighborhood"] as? [String: Any])?["name"] as? String
            let police = (item["policeAction"] as? Bool) ?? false

            return FogoCruzadoOccurrence(
                id: id,
                latitude: lat,
                longitude: lon,
                date: date,
                address: address,
                neighborhood: nb,
                policeAction: police
            )
        }
    }
}

// MARK: - MapaRadar Official Database Importer & Offline Store (maparadar.com)

/// Parses official Brazilian radar & road-hazard exports downloaded from
/// `https://maparadar.com`:
///   - **iGO / iGO Primo / iGO Amigo (`speedcam.txt` / `.csv`)**:
///     `X,Y,TYPE,SPEED,DIRTYPE,DIRECTION` (longitude, latitude, numeric MapaRadar type, limit km/h)
///   - **GPX (`.gpx`)**: `<wpt lat="..." lon="..."><name>Radar Fixo 60</name></wpt>`
///   - **KML (`.kml`)**: `<Placemark><name>...</name><Point><coordinates>lon,lat</coordinates></Point></Placemark>`
///
/// Produces negative deterministic IDs (`-900_000_000 - index`) so MapaRadar
/// points never collide with positive OpenStreetMap node IDs, and provides
/// spatial 80 m deduplication that prefers MapaRadar over OSM.
nonisolated enum MapaRadarImporter {

    struct ParseResult: Equatable, Sendable {
        let cameras: [SpeedCamera]
        let hazards: [RoadHazard]
    }

    enum ImportError: LocalizedError, Sendable {
        case unreadableEncoding
        case emptyResult

        var errorDescription: String? {
            switch self {
            case .unreadableEncoding:
                return "Não foi possível ler o arquivo (codificação inválida)."
            case .emptyResult:
                return "Nenhum radar ou ponto de atenção do MapaRadar encontrado no arquivo."
            }
        }
    }

    private enum ClassifiedPoint {
        case camera(RadarKind, maxspeedKmh: Int?, isSection: Bool)
        case hazard(RoadHazard.Kind)
    }

    static func parse(data: Data, filename: String = "") throws -> ParseResult {
        guard let rawText = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? String(data: data, encoding: .windowsCP1252)
        else { throw ImportError.unreadableEncoding }

        let ext = (filename as NSString).pathExtension.lowercased()
        let result: ParseResult
        if ext == "gpx" || rawText.range(of: "<wpt", options: .caseInsensitive) != nil {
            result = parseGPX(rawText)
        } else if ext == "kml" || rawText.range(of: "<Placemark", options: .caseInsensitive) != nil {
            result = parseKML(rawText)
        } else {
            result = parseIGO(rawText)
        }

        guard !result.cameras.isEmpty || !result.hazards.isEmpty else {
            throw ImportError.emptyResult
        }
        return result
    }

    /// Parse iGO / iGO Primo / iGO Amigo `speedcam.txt` (`X,Y,TYPE,SPEED,DIRTYPE,DIRECTION`).
    static func parseIGO(_ text: String) -> ParseResult {
        var cameras: [SpeedCamera] = []
        var hazards: [RoadHazard] = []
        var seq: Int64 = 1

        text.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.hasPrefix("#"),
                  !line.hasPrefix(";")
            else { return }
            let upper = line.uppercased()
            if upper.hasPrefix("X,Y") || upper.hasPrefix("X;Y") || upper.hasPrefix("LON") {
                return
            }

            let sep: Character = line.contains(";") && !line.contains(",") ? ";" : ","
            let cols = line.split(separator: sep, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard cols.count >= 3,
                  let lon = Double(cols[0]),
                  let lat = Double(cols[1]),
                  lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon),
                  abs(lat) > 0.001 || abs(lon) > 0.001,
                  let typeCode = Int(cols[2])
            else { return }

            let speedRaw = cols.count >= 4 ? Int(Double(cols[3]) ?? 0) : 0
            let limit: Int? = (10...180).contains(speedRaw) ? speedRaw : nil

            let id = -900_000_000 - seq
            seq += 1

            switch classifyIGOType(typeCode, limit: limit) {
            case .camera(let kind, let maxspeed, let isSection):
                cameras.append(SpeedCamera(
                    id: id,
                    coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                    maxspeedKmh: maxspeed,
                    isSection: isSection,
                    kind: kind
                ))
            case .hazard(let kind):
                hazards.append(RoadHazard(id: id, lat: lat, lon: lon, kind: kind, sign: nil))
            }
        }

        return ParseResult(cameras: cameras, hazards: hazards)
    }

    /// Official MapaRadar iGO / Primo numeric TYPE mapping.
    private static func classifyIGOType(_ code: Int, limit: Int?) -> ClassifiedPoint {
        switch code {
        case 1:
            return .camera(.fixed, maxspeedKmh: limit, isSection: false)
        case 2:
            return .camera(.trafficLightRadar, maxspeedKmh: limit, isSection: false)
        case 3:
            return .camera(.trafficLightCamera, maxspeedKmh: nil, isSection: false)
        case 4:
            return .camera(.fixed, maxspeedKmh: limit, isSection: true)
        case 5:
            return .camera(.mobile, maxspeedKmh: limit, isSection: false)
        case 6, 7, 30, 31:
            return .hazard(.police)
        case 8, 12:
            return .hazard(.toll)
        case 9, 14, 18, 19:
            return .hazard(.bump)
        default:
            return .camera(.fixed, maxspeedKmh: limit, isSection: false)
        }
    }

    /// Parse MapaRadar `.gpx` waypoint exports (`<wpt lat="..." lon="...">...<name>...</name>...</wpt>`).
    static func parseGPX(_ text: String) -> ParseResult {
        var cameras: [SpeedCamera] = []
        var hazards: [RoadHazard] = []
        var seq: Int64 = 1

        let pattern = #"<wpt\b([^>]*)>(.*?)</wpt>"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return ParseResult(cameras: [], hazards: []) }

        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in matches {
            let attrs = ns.substring(with: m.range(at: 1))
            let body = ns.substring(with: m.range(at: 2))
            guard let lat = extractXMLAttr("lat", from: attrs).flatMap(Double.init),
                  let lon = extractXMLAttr("lon", from: attrs).flatMap(Double.init),
                  lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon)
            else { continue }

            let name = [
                extractXMLTag("name", from: body),
                extractXMLTag("cmt", from: body),
                extractXMLTag("desc", from: body),
            ].compactMap { $0 }.joined(separator: " ")

            let id = -910_000_000 - seq
            seq += 1
            appendClassified(id: id, lat: lat, lon: lon, label: name,
                             cameras: &cameras, hazards: &hazards)
        }
        return ParseResult(cameras: cameras, hazards: hazards)
    }

    /// Parse MapaRadar `.kml` placemark exports (`<Placemark>...</Placemark>`).
    /// Linear O(n) scanner (no regex backtracking over 20 MB+ Brazil exports)
    /// supporting official `maparadar.com` `<styleUrl>#fixed_60km</styleUrl>`,
    /// `#mobile_80km`, `#traffic_camera`, `#traffic_light_60km`,
    /// `#highway_patrol`, `#toll`, `#speed_bump`, plus `<name>`/`<description>`.
    static func parseKML(_ text: String) -> ParseResult {
        var cameras: [SpeedCamera] = []
        var hazards: [RoadHazard] = []
        var seq: Int64 = 1

        var cursor = text.startIndex
        while let openRange = text.range(of: "<Placemark", options: .caseInsensitive, range: cursor..<text.endIndex),
              let closeRange = text.range(of: "</Placemark>", options: .caseInsensitive, range: openRange.upperBound..<text.endIndex) {
            let body = text[openRange.upperBound..<closeRange.lowerBound]
            cursor = closeRange.upperBound

            guard let coordsStr = fastXMLTag("coordinates", in: body) else { continue }
            let firstToken = coordsStr
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
                .first
            guard let firstToken else { continue }
            let parts = firstToken.split(separator: ",")
            guard parts.count >= 2,
                  let lon = Double(parts[0]),
                  let lat = Double(parts[1]),
                  lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon)
            else { continue }

            let id = -920_000_000 - seq
            seq += 1

            // Official maparadar.com KML carries exact type & speed in <styleUrl>.
            if let styleUrl = fastXMLTag("styleUrl", in: body),
               let classified = classifyKMLStyleUrl(styleUrl) {
                appendClassifiedPoint(classified, id: id, lat: lat, lon: lon,
                                      cameras: &cameras, hazards: &hazards)
                continue
            }

            let label = [
                fastXMLTag("name", in: body),
                fastXMLTag("description", in: body),
            ].compactMap { $0 }.joined(separator: " ")
            appendClassified(id: id, lat: lat, lon: lon, label: label,
                             cameras: &cameras, hazards: &hazards)
        }
        return ParseResult(cameras: cameras, hazards: hazards)
    }

    private static func fastXMLTag(_ tag: String, in slice: Substring) -> String? {
        guard let openStart = slice.range(of: "<\(tag)", options: .caseInsensitive),
              let openEnd = slice[openStart.upperBound...].firstIndex(of: ">"),
              let closeStart = slice.range(of: "</\(tag)>", options: .caseInsensitive, range: slice.index(after: openEnd)..<slice.endIndex)
        else { return nil }
        var content = slice[slice.index(after: openEnd)..<closeStart.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if content.hasPrefix("<![CDATA["), content.hasSuffix("]]>") {
            content = String(content.dropFirst(9).dropLast(3))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return content.isEmpty ? nil : content
    }

    /// Maps official `maparadar.com` KML `<styleUrl>` values (`#fixed_60km`,
    /// `#mobile_80km`, `#traffic_camera`, `#traffic_light_60km`,
    /// `#highway_patrol`, `#toll`, `#speed_bump`).
    private static func classifyKMLStyleUrl(_ raw: String) -> ClassifiedPoint? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "#", with: "")
        let speed: Int? = {
            let digits = s.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            return digits.first(where: { (20...160).contains($0) })
        }()
        if s.hasPrefix("fixed") {
            return .camera(.fixed, maxspeedKmh: speed, isSection: false)
        }
        if s.hasPrefix("mobile") {
            return .camera(.mobile, maxspeedKmh: speed, isSection: false)
        }
        if s == "traffic_camera" || s.hasPrefix("traffic_camera") {
            return .camera(.trafficLightCamera, maxspeedKmh: nil, isSection: false)
        }
        if s.hasPrefix("traffic_light") || s.hasPrefix("traffic_radar") {
            return .camera(.trafficLightRadar, maxspeedKmh: speed, isSection: false)
        }
        if s.contains("highway_patrol") || s.contains("police") {
            return .hazard(.police)
        }
        if s.contains("toll") {
            return .hazard(.toll)
        }
        if s.contains("speed_bump") || s.contains("bump") {
            return .hazard(.bump)
        }
        return nil
    }

    private static func appendClassifiedPoint(_ point: ClassifiedPoint,
                                              id: Int64, lat: Double, lon: Double,
                                              cameras: inout [SpeedCamera],
                                              hazards: inout [RoadHazard]) {
        switch point {
        case .camera(let kind, let maxspeed, let isSection):
            cameras.append(SpeedCamera(
                id: id,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                maxspeedKmh: maxspeed,
                isSection: isSection,
                kind: kind
            ))
        case .hazard(let kind):
            hazards.append(RoadHazard(id: id, lat: lat, lon: lon, kind: kind, sign: nil))
        }
    }

    private static func appendClassified(id: Int64, lat: Double, lon: Double, label: String,
                                         cameras: inout [SpeedCamera], hazards: inout [RoadHazard]) {
        appendClassifiedPoint(classifyLabel(label), id: id, lat: lat, lon: lon,
                              cameras: &cameras, hazards: &hazards)
    }

    /// Classify Portuguese MapaRadar labels (`"Radar Fixo 60"`, `"Semáforo com Radar 50"`,
    /// `"Polícia Rodoviária"`, `"Pedágio"`, `"Lombada"`, etc.) into our 7 categories.
    private static func classifyLabel(_ raw: String) -> ClassifiedPoint {
        let norm = raw
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased()

        let speed = extractSpeedKmh(from: norm)

        if norm.contains("policia") || norm.contains("prf") || norm.contains("posto policial") {
            return .hazard(.police)
        }
        if norm.contains("pedagio") {
            return .hazard(.toll)
        }
        if norm.contains("lombada") || norm.contains("quebra-mola") || norm.contains("quebra mola") {
            return .hazard(.bump)
        }
        if norm.contains("semaforo") {
            if norm.contains("radar") || speed != nil {
                return .camera(.trafficLightRadar, maxspeedKmh: speed, isSection: false)
            }
            return .camera(.trafficLightCamera, maxspeedKmh: nil, isSection: false)
        }
        if norm.contains("movel") {
            return .camera(.mobile, maxspeedKmh: speed, isSection: false)
        }
        if norm.contains("monitoramento") {
            return .camera(.monitoring, maxspeedKmh: speed, isSection: false)
        }
        let isSection = norm.contains("trecho") || norm.contains("media") || norm.contains("secao")
        return .camera(.fixed, maxspeedKmh: speed, isSection: isSection)
    }

    private static func extractSpeedKmh(from text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"\b([1-9][0-9]|1[0-6][0-9])\b"#) else {
            return nil
        }
        let ns = text as NSString
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if let v = Int(ns.substring(with: m.range(at: 1))), v >= 20, v <= 160, v % 5 == 0 {
                return v
            }
        }
        return nil
    }

    private static func extractXMLAttr(_ name: String, from attrs: String) -> String? {
        let pattern = #"\b\#(name)\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return nil
        }
        let ns = attrs as NSString
        guard let m = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: m.range(at: 1))
    }

    private static func extractXMLTag(_ tag: String, from body: String) -> String? {
        let pattern = #"<\#(tag)\b[^>]*>(.*?)</\#(tag)>"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        let ns = body as NSString
        guard let m = regex.firstMatch(in: body, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var content = ns.substring(with: m.range(at: 1))
        if content.hasPrefix("<![CDATA["), content.hasSuffix("]]>") {
            content = String(content.dropFirst(9).dropLast(3))
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Merge MapaRadar cameras with OpenStreetMap cameras, keeping all MapaRadar
    /// entries and dropping OSM duplicates within `dedupeMeters` (default 80 m).
    static func mergeCameras(mapaRadar: [SpeedCamera],
                             osm: [SpeedCamera],
                             dedupeMeters: Double = 80) -> [SpeedCamera] {
        guard !mapaRadar.isEmpty else { return osm }
        guard !osm.isEmpty else { return mapaRadar }
        let latDeg = dedupeMeters / 111_320.0 + 0.0002
        var merged = mapaRadar
        merged.reserveCapacity(mapaRadar.count + osm.count)
        for cam in osm {
            let dup = mapaRadar.contains { mr in
                guard abs(mr.coordinate.latitude - cam.coordinate.latitude) <= latDeg,
                      abs(mr.coordinate.longitude - cam.coordinate.longitude) <= latDeg * 2.0
                else { return false }
                return haversineMeters(
                    lat1: mr.coordinate.latitude, lon1: mr.coordinate.longitude,
                    lat2: cam.coordinate.latitude, lon2: cam.coordinate.longitude
                ) <= dedupeMeters
            }
            if !dup { merged.append(cam) }
        }
        return merged
    }

    /// Merge MapaRadar hazards (PRF, pedágios, lombadas) with OSM hazards,
    /// keeping all MapaRadar entries and dropping same-kind OSM duplicates
    /// within `dedupeMeters` (default 80 m).
    static func mergeHazards(mapaRadar: [RoadHazard],
                             osm: [RoadHazard],
                             dedupeMeters: Double = 80) -> [RoadHazard] {
        guard !mapaRadar.isEmpty else { return osm }
        guard !osm.isEmpty else { return mapaRadar }
        let latDeg = dedupeMeters / 111_320.0 + 0.0002
        var merged = mapaRadar
        merged.reserveCapacity(mapaRadar.count + osm.count)
        for h in osm {
            let dup = mapaRadar.contains { mr in
                guard mr.kind == h.kind,
                      abs(mr.lat - h.lat) <= latDeg,
                      abs(mr.lon - h.lon) <= latDeg * 2.0
                else { return false }
                return haversineMeters(lat1: mr.lat, lon1: mr.lon, lat2: h.lat, lon2: h.lon) <= dedupeMeters
            }
            if !dup { merged.append(h) }
        }
        return merged
    }

    private static func haversineMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0) * sin(dLon / 2) * sin(dLon / 2)
        return 2.0 * r * atan2(sqrt(a), sqrt(max(0, 1.0 - a)))
    }
}

/// Persistent offline store for user-imported MapaRadar (`maparadar.com`)
/// databases (`.txt` / `.gpx` / `.kml`). Runs 100% offline with fast bounding
/// box filtering so even a full 35,000-point Brazil export renders smoothly.
@MainActor
@Observable
final class MapaRadarStore {
    private(set) var cameras: [SpeedCamera] = []
    private(set) var hazards: [RoadHazard] = []
    private(set) var sourceFileName: String?
    private(set) var importedAt: Date?

    var cameraCount: Int { cameras.count }
    var hazardCount: Int { hazards.count }
    var isEmpty: Bool { cameras.isEmpty && hazards.isEmpty }

    private struct StoredCamera: Codable {
        let id: Int64
        let lat: Double
        let lon: Double
        let maxspeedKmh: Int?
        let isSection: Bool
        let kind: RadarKind

        init(_ c: SpeedCamera) {
            self.id = c.id
            self.lat = c.coordinate.latitude
            self.lon = c.coordinate.longitude
            self.maxspeedKmh = c.maxspeedKmh
            self.isSection = c.isSection
            self.kind = c.kind
        }

        func toModel() -> SpeedCamera {
            SpeedCamera(
                id: id,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                maxspeedKmh: maxspeedKmh,
                isSection: isSection,
                kind: kind
            )
        }
    }

    private struct DiskPayload: Codable {
        let sourceFileName: String?
        let importedAt: Date?
        let cameras: [StoredCamera]
        let hazards: [RoadHazard]
    }

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let dir = base.appendingPathComponent("MapaRadar", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("database.json")
        }
        load()
    }

    @discardableResult
    func importFile(at url: URL) throws -> (cameras: Int, hazards: Int) {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let parsed = try MapaRadarImporter.parse(data: data, filename: url.lastPathComponent)
        cameras = parsed.cameras
        hazards = parsed.hazards
        sourceFileName = url.lastPathComponent
        importedAt = Date()
        save()
        return (parsed.cameras.count, parsed.hazards.count)
    }

    func clear() {
        cameras = []
        hazards = []
        sourceFileName = nil
        importedAt = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    func cameras(in box: SpeedCameraService.BBox) -> [SpeedCamera] {
        guard !cameras.isEmpty else { return [] }
        return cameras.filter {
            let lat = $0.coordinate.latitude
            let lon = $0.coordinate.longitude
            return lat >= box.south && lat <= box.north && lon >= box.west && lon <= box.east
        }
    }

    func hazards(in box: SpeedCameraService.BBox) -> [RoadHazard] {
        guard !hazards.isEmpty else { return [] }
        return hazards.filter {
            $0.lat >= box.south && $0.lat <= box.north && $0.lon >= box.west && $0.lon <= box.east
        }
    }

    func cameras(around center: CLLocationCoordinate2D, radiusMeters: Double) -> [SpeedCamera] {
        cameras(in: SpeedCameraService.boundingBox(around: center, radiusMeters: radiusMeters))
    }

    func hazards(around center: CLLocationCoordinate2D, radiusMeters: Double) -> [RoadHazard] {
        hazards(in: SpeedCameraService.boundingBox(around: center, radiusMeters: radiusMeters))
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data)
        else { return }
        cameras = payload.cameras.map { $0.toModel() }
        hazards = payload.hazards
        sourceFileName = payload.sourceFileName
        importedAt = payload.importedAt
    }

    private func save() {
        let payload = DiskPayload(
            sourceFileName: sourceFileName,
            importedAt: importedAt,
            cameras: cameras.map(StoredCamera.init),
            hazards: hazards
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - TomTom Traffic Incidents API v5 (Real-Time Road Incidents)

/// Fetches real-time traffic incidents (accidents, roadworks, flooding,
/// slippery/dangerous road conditions) from the official TomTom Traffic
/// Incidents API v5 using the rider's existing TomTom Traffic API key.
/// No scraping, no extra key required (covered by TomTom's 2,500 req/day
/// free tier alongside live traffic flow tiles).
nonisolated final class TomTomIncidentsService: Sendable {
    static let shared = TomTomIncidentsService()

    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 12
            cfg.timeoutIntervalForResource = 16
            self.session = URLSession(configuration: cfg)
        }
    }

    /// Build the official TomTom Traffic Incidents v5 URL for `box`, clamped
    /// to ≤ 0.40° × 0.40° around the center to stay well within TomTom's
    /// 10,000 km² bbox limit. Returns `nil` when `apiKey` is empty.
    static func incidentDetailsURL(box: SpeedCameraService.BBox, apiKey: String) -> URL? {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let midLat = (box.south + box.north) * 0.5
        let midLon = (box.west + box.east) * 0.5
        let halfLat = min(0.20, max(0.03, (box.north - box.south) * 0.5))
        let halfLon = min(0.20, max(0.03, (box.east - box.west) * 0.5))

        let minLon = max(-180.0, midLon - halfLon)
        let maxLon = min(180.0, midLon + halfLon)
        let minLat = max(-85.0, midLat - halfLat)
        let maxLat = min(85.0, midLat + halfLat)

        var comps = URLComponents(string: "https://api.tomtom.com/traffic/services/5/incidentDetails")
        comps?.queryItems = [
            URLQueryItem(name: "bbox", value: String(format: "%.5f,%.5f,%.5f,%.5f", minLon, minLat, maxLon, maxLat)),
            URLQueryItem(
                name: "fields",
                value: "{incidents{type,geometry{type,coordinates},properties{id,iconCategory,magnitudeOfDelay,events{description,code}}}}"
            ),
            URLQueryItem(name: "language", value: "pt-BR"),
            URLQueryItem(name: "timeValidityFilter", value: "present"),
            URLQueryItem(name: "key", value: trimmed),
        ]
        return comps?.url
    }

    /// Map TomTom `iconCategory` (both v5 integer codes and Orbis string names)
    /// into our `RoadHazard.sign` taxonomy so every incident displays the
    /// matching Apple 3D pin and pt-BR voice callout.
    static func mapIconCategory(intCode: Int? = nil, stringCode: String? = nil) -> String? {
        if let code = intCode {
            switch code {
            case 1:        return "accident"           // Accident
            case 7, 8, 9:  return "roadworks"          // Lane closed / Road closed / Road works
            case 11:       return "flooding"           // Flooding
            case 3, 4, 5:  return "slippery_road"      // Dangerous conditions / Heavy rain / Ice
            case 12:       return "dangerous_junction" // Broken down vehicle / obstruction
            default:       return nil                  // Skip unknown (0), jam (6), fog (2), wind (10)
            }
        }
        if let raw = stringCode?.lowercased() {
            switch raw {
            case "accident":                             return "accident"
            case "roadworks", "laneclosed", "roadclosed": return "roadworks"
            case "flooding":                             return "flooding"
            case "dangerousconditions", "rain", "ice":   return "slippery_road"
            case "brokendownvehicle":                    return "dangerous_junction"
            default:                                     return nil
            }
        }
        return nil
    }

    /// Parse a TomTom Traffic Incidents v5 GeoJSON payload into `RoadHazard`
    /// points (supporting both `Point` and `LineString` geometries).
    static func parseIncidentsJSON(_ data: Data) -> [RoadHazard] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let incidents = root["incidents"] as? [[String: Any]]
        else { return [] }

        var results: [RoadHazard] = []
        results.reserveCapacity(incidents.count)

        for item in incidents {
            guard let props = item["properties"] as? [String: Any],
                  let geom = item["geometry"] as? [String: Any],
                  let geomType = geom["type"] as? String
            else { continue }

            let intCat = props["iconCategory"] as? Int
            let strCat = props["iconCategory"] as? String
            guard let sign = mapIconCategory(intCode: intCat, stringCode: strCat) else { continue }

            let coord: (lat: Double, lon: Double)? = {
                if geomType == "Point",
                   let arr = geom["coordinates"] as? [Double], arr.count >= 2 {
                    return (arr[1], arr[0])
                }
                if geomType == "LineString",
                   let pts = geom["coordinates"] as? [[Double]], !pts.isEmpty {
                    let pick = pts[pts.count / 2]
                    if pick.count >= 2 { return (pick[1], pick[0]) }
                }
                return nil
            }()
            guard let c = coord,
                  abs(c.lat) <= 90, abs(c.lon) <= 180
            else { continue }

            let rawID = (props["id"] as? String) ?? "\(sign)_\(Int((c.lat * 10000).rounded()))_\(Int((c.lon * 10000).rounded()))"
            var hash: UInt64 = 14695981039346656037
            for b in rawID.utf8 {
                hash ^= UInt64(b)
                hash = hash &* 1099511628211
            }
            let stableID = -Int64(hash & 0x1FFF_FFFF_FFFF_FFFF) - 2_000_000

            results.append(RoadHazard(
                id: stableID,
                lat: c.lat,
                lon: c.lon,
                kind: .warning,
                sign: sign
            ))
        }
        return results
    }

    func fetchIncidents(in box: SpeedCameraService.BBox, apiKey: String) async -> [RoadHazard] {
        guard let url = Self.incidentDetailsURL(box: box, apiKey: apiKey) else { return [] }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return []
            }
            return Self.parseIncidentsJSON(data)
        } catch {
            return []
        }
    }
}

// MARK: - Rider Quick-Report Custom Road Hazards (Offline Store)

/// Categories the rider can mark on the map with 1 tap (matching the 7
/// Apple 3D road incident pins).
nonisolated enum CustomHazardKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case thief
    case accident
    case roadworks
    case pothole
    case flood
    case waterlogged
    case slippery

    var id: String { rawValue }

    var label: String {
        switch self {
        case .thief:       return "Ladrão / Área de risco"
        case .accident:    return "Acidente na via"
        case .roadworks:   return "Obras na pista"
        case .pothole:     return "Buraco na via"
        case .flood:       return "Inundação"
        case .waterlogged: return "Alagamento"
        case .slippery:    return "Pista escorregadia"
        }
    }

    var shortLabel: String {
        switch self {
        case .thief:       return "Ladrão"
        case .accident:    return "Acidente"
        case .roadworks:   return "Obras"
        case .pothole:     return "Buraco"
        case .flood:       return "Inundação"
        case .waterlogged: return "Alagamento"
        case .slippery:    return "Escorreg."
        }
    }

    var sign: String {
        switch self {
        case .thief:       return "robbery"
        case .accident:    return "accident"
        case .roadworks:   return "roadworks"
        case .pothole:     return "pothole"
        case .flood:       return "flooding"
        case .waterlogged: return "waterlogged"
        case .slippery:    return "slippery_road"
        }
    }

    var sfSymbol: String {
        switch self {
        case .thief:       return "exclamationmark.shield.fill"
        case .accident:    return "car.2.fill"
        case .roadworks:   return "cone.fill"
        case .pothole:     return "exclamationmark.triangle.fill"
        case .flood:       return "water.waves"
        case .waterlogged: return "drop.fill"
        case .slippery:    return "road.lanes.curved.right"
        }
    }
}

nonisolated struct SavedCustomHazard: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let kind: CustomHazardKind
    let lat: Double
    let lon: Double
    let note: String?
    let createdAt: Date

    func toRoadHazard() -> RoadHazard {
        var hash: UInt64 = 14695981039346656037
        for b in id.uuidString.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        let stableID = -Int64(hash & 0x1FFF_FFFF_FFFF_FFFF) - 9_000_000
        return RoadHazard(id: stableID, lat: lat, lon: lon, kind: .warning, sign: kind.sign)
    }
}

@MainActor
@Observable
final class CustomHazardStore {
    private(set) var items: [SavedCustomHazard] = []

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let dir = base.appendingPathComponent("CustomHazards", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("hazards.json")
        }
        load()
    }

    @discardableResult
    func add(kind: CustomHazardKind, lat: Double, lon: Double, note: String? = nil) -> SavedCustomHazard {
        let item = SavedCustomHazard(id: UUID(), kind: kind, lat: lat, lon: lon, note: note, createdAt: Date())
        items.insert(item, at: 0)
        save()
        return item
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    func clear() {
        items = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    func hazards(in box: SpeedCameraService.BBox) -> [RoadHazard] {
        guard !items.isEmpty else { return [] }
        return items.compactMap { item in
            guard item.lat >= box.south && item.lat <= box.north
                  && item.lon >= box.west && item.lon <= box.east
            else { return nil }
            return item.toRoadHazard()
        }
    }

    func hazards(around center: CLLocationCoordinate2D, radiusMeters: Double) -> [RoadHazard] {
        hazards(in: SpeedCameraService.boundingBox(around: center, radiusMeters: radiusMeters))
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([SavedCustomHazard].self, from: data)
        else { return }
        items = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
