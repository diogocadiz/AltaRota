//
//  SpeedCameraAnnouncer.swift
//  TripperDashPP
//
//  Pure decision logic for the spoken ride alerts, isolated from both the
//  synthesizer (`VoiceNavigator`) and the phrase templates (`VoicePhrase`)
//  so it is unit-testable headless, with no AVFoundation / CoreLocation
//  actor dependencies, exactly like `VoicePromptScheduler`. Three types:
//
//    * `SpeedCameraAnnouncer` — WHEN to speak a proximity warning for an
//      approaching speed camera (the rules below).
//    * `SpeedSectionTracker` — am I inside an average-speed section, and
//      how fast have I gone (feeds the dash's section panel, and tells the
//      announcer which section-end cameras to skip).
//    * `SpeedLimitWarner` — WHEN to speak "Speed limit N" once the rider
//      goes over the posted limit.
//    * `RoadHazardAnnouncer` — WHEN to speak a speed bump / level crossing /
//      ford ahead (its own rules, see the type).
//
//  ── Speed-camera warning ──────────────────────────────────────────────
//
//  Each tick `ActiveNavLoop.emitCameraVoice` feeds the announcer the
//  rider's plain lat/lon/heading, the cameras loaded for the route and,
//  while navigating, the route-ahead polyline; it answers with the camera
//  to announce, or nil. The warning is spoken ONCE per camera, when the
//  rider enters the warning radius AND the camera is genuinely ahead (not
//  one already passed, sitting behind the rider), then never repeats.
//
//  ── Firing rules ─────────────────────────────────────────────────────
//
//   1. Proximity — the camera must be within `warnRadiusMeters` (400 m).
//      Beyond that it is silent. With a usable route polyline
//      (`onTickAlongRoute`) that is the distance ALONG THE ROUTE;
//      without one (`onTick`) it is the straight-line distance.
//   2. Ahead, not behind — along the route, the camera must project onto
//      the polyline further on than the rider and within
//      `maxLateralOffsetMeters` of it (a parallel road never warns).
//      Without a polyline the bearing from the rider to the camera must
//      be within `aheadHalfAngleDegrees` of the rider's heading, so a
//      camera behind (bearing ~180° off) does not chime. When the heading
//      is unknown (course < 0, e.g. stationary) that check is skipped and
//      pure proximity decides, so a cold start near a camera still warns.
//   3. Once per camera — each camera id fires at most once. Tracked in a
//      fired-id set, cleared by `reset()`: nav stop, free ride / arrival,
//      and whenever `ActiveNavLoop.setSpeedCameras` installs a fresh set
//      (including the merged fetch after a reroute or leg advance).
//   4. Section ends — cameras at the end of an average-speed section being
//      approached or ridden are filtered out first
//      (`excludingSectionEnds`), so a section is announced once, at its
//      start.
//
//  All thresholds are plain constants; if they ever need to be
//  user-tunable they move to `DashNavSettings`, same discipline as
//  `VoicePromptScheduler`.
//

import Foundation

/// Pure, value-type announcer. `ActiveNavLoop` owns one instance; the
/// caller feeds it the rider fix + cameras each tick and it returns the
/// camera to announce or nil.
///
/// Geometry is done in plain Double lat/lon so the whole type is testable
/// off-device — no `CLLocationCoordinate2D`, no CoreLocation. The caller
/// (`ActiveNavLoop`) adapts its `Fix` / `SpeedCamera` values into these
/// primitives.
struct SpeedCameraAnnouncer {

    /// A camera reduced to the primitives this decider needs. The caller
    /// maps `SpeedCamera` → this so the announcer stays CoreLocation-free.
    struct Target: Equatable {
        let id: Int64
        let latitude: Double
        let longitude: Double
    }

    /// Warn when a camera is at most this far ahead. 400 m gives a rider at
    /// 90 km/h (25 m/s) ~16 s of notice — enough to check the speedo, short
    /// enough that the callout is about THIS camera, not one two junctions
    /// away.
    static let warnRadiusMeters: Double = 400

    /// Half-angle (degrees) of the "ahead" cone around the rider's heading.
    /// 75° each side (150° total) treats anything roughly in front as
    /// ahead while rejecting a camera squarely behind (bearing ~180° off).
    /// Generous because GPS heading is noisy at low speed and cameras just
    /// off a curve should still warn.
    static let aheadHalfAngleDegrees: Double = 75

    /// Cameras already announced since the last `reset()`. A camera fires
    /// once; re-riding the same road only re-warns after a `reset()`.
    private var firedIDs: Set<Int64> = []

    init() {}

    /// Feed one tick, straight-line (heading cone) variant: the one used
    /// when no route polyline is available. Returns the camera to
    /// announce, or nil.
    ///
    /// - Parameters:
    ///   - riderLat/riderLon: current GPS fix.
    ///   - headingDegrees: rider course over ground in degrees (0 = north,
    ///     clockwise). Pass a negative value when unknown (CoreLocation
    ///     reports -1 for a stationary fix); the ahead-check is then skipped
    ///     and proximity alone decides.
    ///   - cameras: the cameras currently loaded for the route.
    ///
    /// When several cameras qualify on the same tick, the NEAREST is chosen
    /// so the most imminent hazard is spoken first; the others will fire on
    /// subsequent ticks as they become the nearest un-fired one.
    mutating func onTick(riderLat: Double,
                         riderLon: Double,
                         headingDegrees: Double,
                         cameras: [Target]) -> Target? {
        guard riderLat.isFinite, riderLon.isFinite else { return nil }

        let headingKnown = headingDegrees.isFinite && headingDegrees >= 0

        var best: Target?
        var bestDistance = Double.infinity

        for cam in cameras {
            if firedIDs.contains(cam.id) { continue }
            let d = Self.haversineMeters(lat1: riderLat, lon1: riderLon,
                                         lat2: cam.latitude, lon2: cam.longitude)
            guard d.isFinite, d <= Self.warnRadiusMeters else { continue }

            if headingKnown {
                let bearing = Self.bearingDegrees(lat1: riderLat, lon1: riderLon,
                                                  lat2: cam.latitude, lon2: cam.longitude)
                let delta = Self.angularDifference(headingDegrees, bearing)
                if delta > Self.aheadHalfAngleDegrees { continue }
            }

            if d < bestDistance {
                bestDistance = d
                best = cam
            }
        }

        if let best {
            firedIDs.insert(best.id)
        }
        return best
    }

    /// Max lateral offset (metres) a camera's projection may sit off the
    /// route polyline and still be treated as "on this road." Beyond this
    /// the camera is on a parallel/adjacent road the route never takes and
    /// must not warn. 60 m clears dual carriageways and wide junctions
    /// while rejecting a genuinely different road. `SpeedSectionTracker`
    /// uses the same gate for a section's `from` / `to` points.
    static let maxLateralOffsetMeters: Double = 60

    /// Along-route variant of `onTick`. Used by `ActiveNavLoop` whenever
    /// the route-ahead polyline has at least two points: it decides "ahead" and
    /// "distance" by projecting the rider and each camera onto the route
    /// polyline and comparing arc-lengths, so a camera just past a sharp
    /// bend is correctly reported as (say) 300 m ahead instead of being
    /// rejected by a straight-line heading cone.
    ///
    /// - Parameters:
    ///   - riderLat/riderLon: current GPS fix.
    ///   - routeAhead: the route polyline from (around) the rider's current
    ///     position onward, as plain `[(lat, lon)]`. The caller passes the
    ///     navigator's route-ahead coordinates. When this has < 2 points
    ///     (no usable route) the method falls back to the cone-based
    ///     `onTick` using `headingDegrees`.
    ///   - headingDegrees: only used for the fallback path (see `onTick`).
    ///   - cameras: cameras currently loaded for the route.
    ///
    /// Firing discipline (once per camera, nearest-first, `reset()` clears)
    /// is identical to `onTick` — only the ahead/distance test changes.
    mutating func onTickAlongRoute(riderLat: Double,
                                   riderLon: Double,
                                   routeAhead: [(lat: Double, lon: Double)],
                                   headingDegrees: Double,
                                   cameras: [Target]) -> Target? {
        guard riderLat.isFinite, riderLon.isFinite else { return nil }

        let projection = RouteProjection(
            coords: routeAhead.map { RouteProjection.Point(latitude: $0.lat, longitude: $0.lon) })

        // No usable polyline → fall back to the heading cone. Should not
        // normally happen while navigating, but it's the safe fallback.
        guard projection.isUsable else {
            return onTick(riderLat: riderLat, riderLon: riderLon,
                          headingDegrees: headingDegrees, cameras: cameras)
        }

        let rider = RouteProjection.Point(latitude: riderLat, longitude: riderLon)

        var best: Target?
        var bestDistance = Double.infinity

        for cam in cameras {
            if firedIDs.contains(cam.id) { continue }
            let camTarget = RouteProjection.Target(
                id: cam.id, latitude: cam.latitude, longitude: cam.longitude)
            guard let ahead = projection.alongRouteDistanceAhead(
                rider: rider,
                target: camTarget,
                maxLateralMeters: Self.maxLateralOffsetMeters)
            else { continue }
            guard ahead <= Self.warnRadiusMeters else { continue }
            if ahead < bestDistance {
                bestDistance = ahead
                best = cam
            }
        }

        if let best {
            firedIDs.insert(best.id)
        }
        return best
    }

    /// A camera this close to a section end point counts as that end's
    /// camera (OSM devices sit a few metres off the `to` node).
    static let sectionEndRadiusMeters: Double = 50

    /// `cameras` minus those at the end of a section being approached or
    /// ridden (`SpeedSectionTracker.endPoints`), so a section is announced
    /// once, at its start, and never again at its end.
    static func excludingSectionEnds(_ cameras: [Target],
                                     ends: [(lat: Double, lon: Double)]) -> [Target] {
        guard !ends.isEmpty else { return cameras }
        return cameras.filter { cam in
            !ends.contains {
                haversineMeters(lat1: cam.latitude, lon1: cam.longitude,
                                lat2: $0.lat, lon2: $0.lon) < sectionEndRadiusMeters
            }
        }
    }

    /// Forget all announced cameras (nav stopped, free ride, or a fresh
    /// camera set installed). Next tick starts fresh so the same road can
    /// warn again.
    mutating func reset() {
        firedIDs.removeAll(keepingCapacity: true)
    }

    // MARK: - Geometry (pure, testable)

    /// Great-circle distance in metres between two lat/lon points.
    static func haversineMeters(lat1: Double, lon1: Double,
                                lat2: Double, lon2: Double) -> Double {
        let earthRadius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180)
            * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))
        return earthRadius * c
    }

    /// Initial bearing (degrees, 0 = north, clockwise) from point 1 to
    /// point 2 — the compass direction the rider must face to reach the
    /// camera.
    static func bearingDegrees(lat1: Double, lon1: Double,
                               lat2: Double, lon2: Double) -> Double {
        let phi1 = lat1 * .pi / 180
        let phi2 = lat2 * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let y = sin(dLon) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLon)
        let deg = atan2(y, x) * 180 / .pi
        return (deg + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Smallest absolute difference between two compass bearings, in
    /// [0, 180]. Handles the 350°↔10° wrap.
    static func angularDifference(_ a: Double, _ b: Double) -> Double {
        var diff = abs(a - b).truncatingRemainder(dividingBy: 360)
        if diff > 180 { diff = 360 - diff }
        return diff
    }
}

// MARK: - Road hazards

/// Pure "speak a road-hazard warning now?" decision for every road hazard
/// kind (`RoadHazard.Kind`). Fed once per nav tick with the rider
/// fix, the route ahead and the hazards on the route; returns the hazard to
/// announce, or nil. Rules:
///   - Distance ALONG the route, like the cameras, and only hazards within
///     `RoadHazard.maxLateralMeters` (15 m) of the line.
///   - Bumps at `bumpWarnMeters` (200 m: ~14 s at 50 km/h, the town speed
///     they sit at; earlier and the rider forgets it by the bump). The other
///     kinds at `warnMeters` (400 m, the camera distance): they sit on
///     90 km/h country roads, and a ford or a toll booth may need a stop.
///   - Cluster: a hazard within `clusterMeters` (150 m) of one of the same
///     kind already handled (spoken or silenced) is silent, so a series of
///     bumps, or the two nodes of a double-track crossing, is one callout.
///   - Towns: a bump within `bumpQuietMeters` (500 m) of the last SPOKEN bump
///     is silent too. A traffic-calmed street has a bump every 100–300 m; the
///     first callout says "bumps here", the dash triangles mark the rest.
///     Crossings and fords are rare and always spoken.
///   - `skipCrossingNear`: the node of a MapKit railroad step, whose own
///     prompt already says "caution, railway crossing"; crossings within
///     `clusterMeters` of it stay silent.
///   - A hazard is announced once, also across reroutes and leg changes
///     (the same set is handed again); it is forgotten once the rider is
///     `forgetMeters` (700 m = town rule + bump distance) from it, or when
///     the ride ends, so a later pass warns again.
/// `onTick` handles the silent ones itself; the one it returns only counts
/// once `didSpeak` is called, so a busy voice retries it on the next tick.
struct RoadHazardAnnouncer {
    static let bumpWarnMeters: Double = 200
    static let warnMeters: Double = 400
    static let clusterMeters: Double = 150
    static let bumpQuietMeters: Double = 500
    static let forgetMeters: Double = 700

    /// Spoken or silenced since the last `reset()`.
    private var handled: [RoadHazard] = []
    private var handledIDs: Set<Int64> = []
    private var lastSpokenBump: RoadHazard?

    mutating func reset() {
        handled = []
        handledIDs = []
        lastSpokenBump = nil
    }

    mutating func onTick(riderLat: Double, riderLon: Double,
                         routeAhead: [(lat: Double, lon: Double)],
                         hazards: [RoadHazard],
                         skipCrossingNear: (lat: Double, lon: Double)? = nil) -> RoadHazard? {
        // Only the first stretch: on a loop or out-and-back route the
        // return leg would otherwise claim a hazard on the way out. Counted
        // from the rider: `routeAhead` starts at the start of the rider's
        // segment, which on a long straight can be far behind.
        let intoSegment = routeAhead.first.map {
            RouteProjection.haversineMeters(lat1: $0.lat, lon1: $0.lon, lat2: riderLat, lon2: riderLon)
        } ?? 0
        let projection = RouteProjection(coords: routeAhead.map {
            RouteProjection.Point(latitude: $0.lat, longitude: $0.lon)
        }, trimmedTo: Self.warnMeters + 200 + intoSegment)
        guard projection.isUsable, riderLat.isFinite, riderLon.isFinite else { return nil }
        let rider = RouteProjection.Point(latitude: riderLat, longitude: riderLon)
        func meters(_ h: RoadHazard, _ lat: Double, _ lon: Double) -> Double {
            RouteProjection.haversineMeters(lat1: h.lat, lon1: h.lon, lat2: lat, lon2: lon)
        }
        if !handled.isEmpty {
            handled.removeAll { meters($0, riderLat, riderLon) > Self.forgetMeters }
            handledIDs = Set(handled.map(\.id))
        }
        if let b = lastSpokenBump, meters(b, riderLat, riderLon) > Self.forgetMeters { lastSpokenBump = nil }
        // The straight line is never longer than the road, so this cheap
        // cut drops nothing in range before the O(route) projection.
        let inRange = hazards.compactMap { h -> (RoadHazard, Double)? in
            guard !handledIDs.contains(h.id),
                  meters(h, riderLat, riderLon) <= Self.warnMeters,
                  let ahead = projection.alongRouteDistanceAhead(
                      rider: rider,
                      target: .init(id: h.id, latitude: h.lat, longitude: h.lon),
                      maxLateralMeters: RoadHazard.maxLateralMeters),
                  ahead <= (h.kind == .bump ? Self.bumpWarnMeters : Self.warnMeters)
            else { return nil }
            return (h, ahead)
        }.sorted { $0.1 < $1.1 }

        for (h, _) in inRange {
            let silent = handled.contains { $0.kind == h.kind && meters($0, h.lat, h.lon) <= Self.clusterMeters }
                || (h.kind == .bump
                    && lastSpokenBump.map { meters($0, h.lat, h.lon) <= Self.bumpQuietMeters } == true)
                || (h.kind == .levelCrossing
                    && skipCrossingNear.map { meters(h, $0.lat, $0.lon) <= Self.clusterMeters } == true)
            guard silent else { return h }
            handled.append(h)
            handledIDs.insert(h.id)
        }
        return nil
    }

    /// `h` (from `onTick`) was handed to the voice.
    mutating func didSpeak(_ h: RoadHazard) {
        handled.append(h)
        handledIDs.insert(h.id)
        if h.kind == .bump { lastSpokenBump = h }
    }
}

// MARK: - Average-speed sections

/// Pure "am I inside an average-speed section, and how fast have I gone"
/// state. Fed once per nav tick with the rider's fix and the route ahead;
/// returns a `Reading` while inside a section, nil otherwise (the dash
/// panel shows only inside a section).
///
/// Entry = a section's `from` point flips from "ahead on the route" to
/// "behind" between two ticks while its `to` is still ahead. That also
/// settles direction: the opposite carriageway's relation has `to` before
/// `from`, so it never qualifies. Exit = `to` is no longer ahead (passed,
/// or the rider left the route).
///
/// The average is a GPS estimate — distance along the route since `from`
/// over elapsed time — not what the enforcement cameras measure.
struct SpeedSectionTracker {

    struct Reading: Equatable {
        /// km/h since `from`. nil for the first seconds, when a 1 Hz fix
        /// can't give a meaningful average.
        let averageKmh: Double?
        let remainingMeters: Double
        let lengthMeters: Double
        /// Posted section limit from OSM; nil when the relation has none.
        let limitKmh: Int?
    }

    /// Only sections whose `from` is within this straight-line distance
    /// get projected each tick — keeps the tick cheap on long routes.
    static let lookaheadMeters: Double = 2_000
    /// Hide the average until this many seconds into the section.
    static let minElapsedSeconds: Double = 3

    private struct Approach { let section: SpeedSection; let fromAhead: Double; let toAhead: Double; let time: Date }
    private struct Inside { let section: SpeedSection; let length: Double; let start: Date }

    private var approaching: [Int64: Approach] = [:]
    private var inside: Inside?

    /// `to` points of the sections the rider is approaching (in the right
    /// direction) or inside, as of the last tick. The camera announcer skips
    /// cameras here: the section's start camera is the warning, the end one
    /// would be a second callout while the dash panel is already up.
    private(set) var endPoints: [(lat: Double, lon: Double)] = []

    mutating func reset() {
        approaching = [:]
        inside = nil
        endPoints = []
    }

    mutating func onTick(riderLat: Double, riderLon: Double, time: Date,
                         routeAhead: [(lat: Double, lon: Double)],
                         sections: [SpeedSection]) -> Reading? {
        let projection = RouteProjection(coords: routeAhead.map {
            RouteProjection.Point(latitude: $0.lat, longitude: $0.lon)
        })
        let rider = RouteProjection.Point(latitude: riderLat, longitude: riderLon)
        func ahead(_ lat: Double, _ lon: Double) -> Double? {
            projection.alongRouteDistanceAhead(
                rider: rider,
                target: .init(id: 0, latitude: lat, longitude: lon),
                maxLateralMeters: SpeedCameraAnnouncer.maxLateralOffsetMeters)
        }

        // Exit first, so a section starting exactly where this one ends
        // can be entered on the same tick.
        if let cur = inside, ahead(cur.section.toLat, cur.section.toLon) == nil {
            inside = nil
        }

        // Keep tracking approaches even while inside, for the same reason.
        var next: [Int64: Approach] = [:]
        for s in sections where s.id != inside?.section.id {
            guard RouteProjection.haversineMeters(lat1: riderLat, lon1: riderLon,
                                                  lat2: s.fromLat, lon2: s.fromLon) <= Self.lookaheadMeters,
                  let toAhead = ahead(s.toLat, s.toLon)
            else { continue }
            if let fromAhead = ahead(s.fromLat, s.fromLon) {
                if toAhead > fromAhead {
                    next[s.id] = Approach(section: s, fromAhead: fromAhead, toAhead: toAhead, time: time)
                }
            } else if inside == nil, let prev = approaching[s.id] {
                // Crossed `from` since the last tick. Interpolate the
                // crossing time from the distance covered so the first
                // averages aren't skewed by up to a tick of latency.
                let covered = prev.toAhead - toAhead
                let frac = covered > 0 ? min(1, prev.fromAhead / covered) : 1
                inside = Inside(
                    section: s,
                    length: prev.toAhead - prev.fromAhead,
                    start: prev.time.addingTimeInterval(time.timeIntervalSince(prev.time) * frac))
            }
        }
        approaching = next
        endPoints = (approaching.values.map(\.section) + [inside?.section].compactMap { $0 })
            .map { (lat: $0.toLat, lon: $0.toLon) }

        guard let cur = inside,
              let remaining = ahead(cur.section.toLat, cur.section.toLon)
        else { return nil }
        let elapsed = time.timeIntervalSince(cur.start)
        let travelled = max(0, cur.length - remaining)
        return Reading(
            averageKmh: elapsed >= Self.minElapsedSeconds ? travelled / elapsed * 3.6 : nil,
            remainingMeters: remaining,
            lengthMeters: cur.length,
            limitKmh: cur.section.maxspeedKmh)
    }
}

// MARK: - Speed-limit warning

/// Pure "speak the speed limit now?" decision, fed once per tick with the
/// sign's number (display unit, nil = no sign this tick) and the renderer's
/// over-limit state. Says it once per over-limit episode:
///   - only after `overTicksNeeded` over ticks in a row (one GPS spike is quiet);
///   - an episode ends only after `rearmSeconds` back under the limit;
///   - a posted limit other than the one last spoken is news and speaks
///     again (after its own over ticks), but a one-fix flicker to another
///     limit and back does not repeat the warning;
///   - never two warnings within `cooldownSeconds`.
/// A tick without a sign keeps the episode but restarts both counts, so the
/// gap counts as neither over nor under time. `shouldSpeak` doesn't consume
/// the warning: call `didSpeak(limit:now:)` once the phrase was handed to
/// the voice, else the next over tick asks again.
struct SpeedLimitWarner {
    static let overTicksNeeded = 2
    static let rearmSeconds: TimeInterval = 10
    static let cooldownSeconds: TimeInterval = 60

    private var armed = true
    private var lastLimit: Int?
    private var spokenLimit: Int?
    private var overTicks = 0
    private var underSince: Date?
    private var lastSpoken: Date?

    mutating func shouldSpeak(limit: Int?, over: Bool, now: Date) -> Bool {
        guard let limit else {
            overTicks = 0
            underSince = nil
            return false
        }
        if limit != lastLimit {
            lastLimit = limit
            // A new limit needs its own two over ticks: one wrong map-match
            // (a 50 slip road for one fix at an interchange) must not speak.
            overTicks = 0
        }
        guard over else {
            overTicks = 0
            let since = underSince ?? now
            underSince = since
            if now.timeIntervalSince(since) >= Self.rearmSeconds { armed = true }
            return false
        }
        underSince = nil
        overTicks = min(overTicks + 1, Self.overTicksNeeded)
        // Armed again after `rearmSeconds` under the limit; a limit other
        // than the one spoken is news in the same episode. Flickering to a
        // wrong limit for one fix and back leaves `spokenLimit` unchanged,
        // so it never repeats the warning.
        guard armed || limit != spokenLimit, overTicks >= Self.overTicksNeeded else { return false }
        if let lastSpoken, now.timeIntervalSince(lastSpoken) < Self.cooldownSeconds {
            return false
        }
        return true
    }

    /// The warning was spoken: end the episode and start the cooldown.
    mutating func didSpeak(limit: Int, now: Date) {
        armed = false
        spokenLimit = limit
        lastSpoken = now
    }
}

// MARK: - Radarbot-mode proximity tracker

/// Pure, continuous proximity tracker for Radarbot-mode. Unlike
/// `SpeedCameraAnnouncer` (which fires a single spoken callout once per
/// camera), `RadarAlertTracker` evaluates the nearest approaching camera
/// on EVERY tick so the dash can show a live circular countdown disc and
/// `RadarBeepEngine` can smoothly accelerate its beeps as the rider closes
/// in — stopping the instant the camera is passed.
struct RadarAlertTracker {

    /// Progressive urgency tier driving both ring color and beep pattern.
    nonisolated enum Intensity: Int, Equatable, Comparable, Sendable {
        case far = 0       // 320–500 m (amber, slow beep)
        case medium = 1    // 160–320 m (orange, medium beep)
        case near = 2      // 80–160 m, or 160–320 m while over limit (red, fast beep)
        case critical = 3  // ≤ 80 m, or ≤ 200 m while over limit (pulsing red, urgent double-beep)

        static func < (lhs: Intensity, rhs: Intensity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Plain value-type camera input (no CoreLocation dependency).
    nonisolated struct Camera: Equatable, Sendable {
        let id: Int64
        let latitude: Double
        let longitude: Double
        let maxspeedKmh: Int?
        let isSection: Bool
        var kind: RadarKind = .fixed
    }

    /// Live proximity snapshot pushed to `MapViewSource` (dash disc) and
    /// `RadarBeepEngine` (progressive acoustic beeps).
    nonisolated struct Alert: Equatable, Sendable {
        let cameraID: Int64
        let distanceMeters: Double
        /// Effective limit in km/h (camera's own tag, else fallback road limit).
        let maxspeedKmh: Int?
        /// Rider's live GPS speed in km/h (`nil` if unknown) — rendered as the
        /// big digital speedometer inside the green/red radar disc.
        let riderSpeedKmh: Double?
        let isSection: Bool
        let kind: RadarKind
        /// Non-nil when the nearest approaching MapaRadar point is a road
        /// hazard (`.police` = PRF, `.toll` = Pedágio, `.bump` = Lombada)
        /// rather than a speed/traffic-light camera.
        var hazardKind: RoadHazard.Kind? = nil
        var hazardSign: String? = nil
        var isSpeedCamera: Bool { hazardKind == nil }
        let isOverLimit: Bool
        let intensity: Intensity
        /// 0.0 at `warnRadiusMeters`, 1.0 at 0 m — drives the circular gauge arc.
        let progress: Double
        /// Time between consecutive radar beeps (accelerates as distance drops).
        let beepIntervalSeconds: TimeInterval
        /// Fundamental tone frequency (Hz), rising as distance drops.
        let beepFrequencyHz: Double
        /// True on `.critical` to emit an urgent Radarbot-style double-beep.
        let doublePulse: Bool
    }

    /// Range at which the Radarbot circular disc and slow beeps begin.
    /// 500 m gives ~20 s at 90 km/h and ~30 s at 60 km/h.
    static let warnRadiusMeters: Double = 500

    /// Forward cone half-angle (degrees) used in free-ride when no route
    /// polyline is available. Slightly tighter than `SpeedCameraAnnouncer`
    /// so cameras on perpendicular cross-streets stay quiet.
    static let aheadHalfAngleDegrees: Double = 60

    static let maxLateralOffsetMeters: Double = SpeedCameraAnnouncer.maxLateralOffsetMeters

    init() {}

    /// Evaluate the nearest approaching camera for this tick.
    /// - Parameters:
    ///   - riderLat / riderLon: current GPS fix.
    ///   - headingDegrees: course over ground (degrees, `< 0` when unknown).
    ///   - riderSpeedKmh: current GPS speed in km/h (`nil` if unknown).
    ///   - fallbackLimitKmh: matched road speed limit when the camera has no
    ///     `maxspeed` tag of its own.
    ///   - toleranceKmh: overspeed tolerance matching the dash speed-limit sign.
    ///   - routeAhead: route-ahead polyline when navigating (`[]` in free-ride).
    ///   - cameras: loaded speed cameras for the region/route.
    func evaluate(riderLat: Double,
                  riderLon: Double,
                  headingDegrees: Double,
                  riderSpeedKmh: Double?,
                  fallbackLimitKmh: Int?,
                  toleranceKmh: Double,
                  routeAhead: [(lat: Double, lon: Double)],
                  cameras: [Camera],
                  hazards: [RoadHazard] = []) -> Alert? {
        guard riderLat.isFinite, riderLon.isFinite, (!cameras.isEmpty || !hazards.isEmpty) else { return nil }

        let projection: RouteProjection? = routeAhead.count >= 2
            ? RouteProjection(coords: routeAhead.map { RouteProjection.Point(latitude: $0.lat, longitude: $0.lon) })
            : nil

        let useRoute = projection?.isUsable == true
        let riderPoint = RouteProjection.Point(latitude: riderLat, longitude: riderLon)
        let headingKnown = headingDegrees.isFinite && headingDegrees >= 0

        func distanceAhead(id: Int64, lat: Double, lon: Double, radius: Double, maxLateral: Double) -> Double? {
            if useRoute, let projection {
                let straight = SpeedCameraAnnouncer.haversineMeters(
                    lat1: riderLat, lon1: riderLon, lat2: lat, lon2: lon)
                guard straight.isFinite, straight <= radius else { return nil }
                guard let ahead = projection.alongRouteDistanceAhead(
                    rider: riderPoint,
                    target: RouteProjection.Target(id: id, latitude: lat, longitude: lon),
                    maxLateralMeters: maxLateral),
                      ahead <= radius
                else { return nil }
                return ahead
            } else {
                let d = SpeedCameraAnnouncer.haversineMeters(
                    lat1: riderLat, lon1: riderLon, lat2: lat, lon2: lon)
                guard d.isFinite, d <= radius else { return nil }
                if headingKnown {
                    let bearing = SpeedCameraAnnouncer.bearingDegrees(
                        lat1: riderLat, lon1: riderLon, lat2: lat, lon2: lon)
                    let delta = SpeedCameraAnnouncer.angularDifference(headingDegrees, bearing)
                    if delta > Self.aheadHalfAngleDegrees { return nil }
                }
                return d
            }
        }

        enum Candidate {
            case camera(Camera, Double)
            case hazard(RoadHazard, Double, Double)
        }
        var best: Candidate?
        var bestDist = Double.infinity

        for cam in cameras {
            if let dist = distanceAhead(id: cam.id, lat: cam.latitude, lon: cam.longitude,
                                        radius: Self.warnRadiusMeters, maxLateral: Self.maxLateralOffsetMeters),
               dist < bestDist {
                bestDist = dist
                best = .camera(cam, dist)
            }
        }

        for h in hazards {
            let warnR: Double
            switch h.kind {
            case .police, .toll:                  warnR = Self.warnRadiusMeters
            case .bump:                           warnR = 300
            case .levelCrossing, .ford, .warning: warnR = 400
            default:                              continue
            }
            let latTol = (h.kind == .bump) ? RoadHazard.maxLateralMeters : Self.maxLateralOffsetMeters
            if let dist = distanceAhead(id: h.id, lat: h.lat, lon: h.lon, radius: warnR, maxLateral: latTol),
               dist < bestDist {
                bestDist = dist
                best = .hazard(h, dist, warnR)
            }
        }

        guard let best else { return nil }
        let cleanSpeed = riderSpeedKmh.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }

        switch best {
        case .camera(let cam, let dist):
            let clampedDist = max(0, min(Self.warnRadiusMeters, dist))
            let effectiveLimit = cam.maxspeedKmh ?? fallbackLimitKmh
            let isOverLimit: Bool
            if let speed = cleanSpeed, let limit = effectiveLimit {
                isOverLimit = speed > Double(limit) + toleranceKmh
            } else {
                isOverLimit = false
            }

            let intensity = Self.intensity(forDistance: clampedDist, isOverLimit: isOverLimit)
            let progress = max(0, min(1, 1.0 - clampedDist / Self.warnRadiusMeters))
            let interval = Self.beepInterval(forDistance: clampedDist, isOverLimit: isOverLimit)
            let freq = Self.beepFrequency(forDistance: clampedDist, isOverLimit: isOverLimit)

            return Alert(
                cameraID: cam.id,
                distanceMeters: clampedDist,
                maxspeedKmh: effectiveLimit,
                riderSpeedKmh: cleanSpeed,
                isSection: cam.isSection,
                kind: cam.kind,
                hazardKind: nil,
                isOverLimit: isOverLimit,
                intensity: intensity,
                progress: progress,
                beepIntervalSeconds: interval,
                beepFrequencyHz: freq,
                doublePulse: intensity == .critical
            )

        case .hazard(let h, let dist, let warnR):
            let clampedDist = max(0, min(warnR, dist))
            let progress = max(0, min(1, 1.0 - clampedDist / warnR))
            let intensity = Self.intensity(forDistance: clampedDist, isOverLimit: false)
            let uniqueID: Int64 = -abs(h.id == 0 ? 1 : h.id)
            return Alert(
                cameraID: uniqueID,
                distanceMeters: clampedDist,
                maxspeedKmh: nil,
                riderSpeedKmh: cleanSpeed,
                isSection: false,
                kind: .monitoring,
                hazardKind: h.kind,
                hazardSign: h.sign,
                isOverLimit: false,
                intensity: intensity,
                progress: progress,
                beepIntervalSeconds: 1.0,
                beepFrequencyHz: 880,
                doublePulse: false
            )
        }
    }

    static func intensity(forDistance d: Double, isOverLimit: Bool) -> Intensity {
        if d <= 80 || (isOverLimit && d <= 200) { return .critical }
        if d <= 160 || (isOverLimit && d <= 320) { return .near }
        if d <= 320 { return .medium }
        return .far
    }

    /// Smoothly decreasing interval between beeps as distance shrinks:
    ///   500 m → 1.15 s  |  300 m → 0.70 s  |  150 m → 0.34 s  |  0 m → 0.16 s
    /// Over-limit compresses the interval by 28% (floor 0.14 s).
    static func beepInterval(forDistance d: Double, isOverLimit: Bool) -> TimeInterval {
        let clamped = max(0, min(warnRadiusMeters, d))
        let base: TimeInterval
        if clamped >= 300 {
            let t = (clamped - 300) / 200.0   // 0 at 300 m, 1 at 500 m
            base = 0.70 + t * (1.15 - 0.70)
        } else if clamped >= 150 {
            let t = (clamped - 150) / 150.0   // 0 at 150 m, 1 at 300 m
            base = 0.34 + t * (0.70 - 0.34)
        } else {
            let t = clamped / 150.0           // 0 at 0 m, 1 at 150 m
            base = 0.16 + t * (0.34 - 0.16)
        }
        return isOverLimit ? max(0.14, base * 0.72) : base
    }

    /// Tone pitch rises smoothly from 780 Hz (500 m) to 1260 Hz (0 m),
    /// plus a +180 Hz shift while over the posted limit.
    static func beepFrequency(forDistance d: Double, isOverLimit: Bool) -> Double {
        let progress = max(0, min(1, 1.0 - max(0, min(warnRadiusMeters, d)) / warnRadiusMeters))
        let base = 780.0 + progress * 480.0
        return isOverLimit ? base + 180.0 : base
    }
}

// MARK: - Risk Zone & Real-Time Incident Proximity Tracker (RJ)

/// Pure proximity evaluator combining live Fogo Cruzado occurrences (higher
/// priority) and imported GeoJSON/KML risk-area polygons. Produces:
///   - `banner`: live warning banner to display on the dash (nil when clear)
///   - `spokenPhrase`: one-shot Brazilian Portuguese voice warning when a new
///     live occurrence or risk zone enters the configured radius (with a
///     10-minute per-ID cooldown so it never spams).
struct RiskAlertTracker {

    nonisolated enum Kind: Equatable, Sendable {
        case liveIncident(policeAction: Bool)
        case insideZone
        case approachingZone
    }

    nonisolated struct Alert: Equatable, Sendable {
        let id: String
        let kind: Kind
        let title: String
        let distanceMeters: Double
        let isCritical: Bool
    }

    /// Re-announce the same zone/incident only after 10 minutes.
    static let voiceCooldownSeconds: TimeInterval = 10 * 60

    private var spokenAt: [String: Date] = [:]

    init() {}

    mutating func reset() {
        spokenAt.removeAll(keepingCapacity: true)
    }

    /// Evaluate live occurrences and risk polygons around the rider.
    /// Live Fogo Cruzado occurrences take priority over static risk zones.
    mutating func evaluate(riderLat: Double,
                           riderLon: Double,
                           radiusMeters: Double,
                           zones: [RiskZone],
                           incidents: [FogoCruzadoOccurrence],
                           now: Date = Date()) -> (alert: Alert?, spokenPhrase: String?) {
        guard riderLat.isFinite, riderLon.isFinite, radiusMeters > 0 else {
            return (nil, nil)
        }

        // 1. Live Fogo Cruzado occurrences (wider horizon: max(radius, 1200 m)).
        let incidentRadius = max(radiusMeters, 1_200)
        var bestIncident: (occ: FogoCruzadoOccurrence, dist: Double)?
        for occ in incidents {
            let d = SpeedCameraAnnouncer.haversineMeters(
                lat1: riderLat, lon1: riderLon,
                lat2: occ.latitude, lon2: occ.longitude)
            guard d.isFinite, d <= incidentRadius else { continue }
            if bestIncident == nil || d < bestIncident!.dist {
                bestIncident = (occ, d)
            }
        }

        if let hit = bestIncident {
            let alert = Alert(
                id: "fc-\(hit.occ.id)",
                kind: .liveIncident(policeAction: hit.occ.policeAction),
                title: hit.occ.policeAction ? "OPERAÇÃO POLICIAL" : "TIROTEIO",
                distanceMeters: hit.dist,
                isCritical: true
            )
            let phrase = maybeSpeak(id: alert.id, now: now) {
                let distBucket = Self.spokenMeters(hit.dist)
                let noun = hit.occ.policeAction ? "operação policial" : "tiroteio"
                let place = hit.occ.neighborhood.map { " em \($0)" } ?? ""
                return "Atenção, ocorrência de \(noun) registrada\(place), a \(distBucket)."
            }
            return (alert, phrase)
        }

        // 2. Imported GeoJSON / KML risk zones.
        var bestZone: (zone: RiskZone, dist: Double)?
        for zone in zones {
            guard zone.mightBeWithin(meters: radiusMeters, ofLat: riderLat, lon: riderLon) else { continue }
            let d = zone.distanceMeters(fromLat: riderLat, lon: riderLon)
            guard d.isFinite, d <= radiusMeters else { continue }
            if bestZone == nil || d < bestZone!.dist {
                bestZone = (zone, d)
                if d == 0 { break } // already inside a zone
            }
        }

        if let hit = bestZone {
            let inside = hit.dist <= 1
            let alert = Alert(
                id: "rz-\(hit.zone.id)-\(inside ? "in" : "near")",
                kind: inside ? .insideZone : .approachingZone,
                title: hit.zone.name,
                distanceMeters: hit.dist,
                isCritical: inside || hit.dist <= 300
            )
            let phrase = maybeSpeak(id: alert.id, now: now) {
                if inside {
                    return "Atenção, você entrou em uma área de risco: \(hit.zone.name)."
                } else {
                    let distBucket = Self.spokenMeters(hit.dist)
                    return "Atenção, área de risco a \(distBucket): \(hit.zone.name)."
                }
            }
            return (alert, phrase)
        }

        return (nil, nil)
    }

    private mutating func maybeSpeak(id: String, now: Date, build: () -> String) -> String? {
        if let prev = spokenAt[id], now.timeIntervalSince(prev) < Self.voiceCooldownSeconds {
            return nil
        }
        spokenAt[id] = now
        return build()
    }

    private static func spokenMeters(_ d: Double) -> String {
        if d >= 1000 {
            let km = (d / 100.0).rounded() / 10.0
            let formatted = String(format: "%.1f", km).replacingOccurrences(of: ".", with: ",")
            return "\(formatted) quilômetros"
        }
        let m = max(50, Int((d / 50.0).rounded()) * 50)
        return "\(m) metros"
    }
}
