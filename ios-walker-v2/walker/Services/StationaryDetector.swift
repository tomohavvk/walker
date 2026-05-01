import CoreLocation
import Foundation
import os

/// Suppresses recording of GPS fixes while the device is genuinely
/// stationary but the receiver is jittering (indoors, urban canyon,
/// underground). Sits between accuracy filtering and CoreData
/// persistence in `LocationRecordingService`. State is in-memory only —
/// returning to the same spot later is a fresh detection cycle.
///
/// State machine:
///   - `.moving` — record everything; gather a sliding window of recent
///     fixes; once the window has ≥ `dwellMinSamples` and its max
///     pairwise distance ≤ `dwellRadius`, transition to `.stationary`.
///   - `.stationary(anchor)` — drop fixes inside the exit radius. A fix
///     beyond `exitDistance` opens an exit candidacy; we commit the
///     transition only after fixes stay outside for ≥ `exitMinDuration`,
///     so a lone outlier can't trigger a false exit. On commit, return
///     to `.moving` and emit the triggering fix as the first recorded
///     post-dwell point.
///
/// Thread-safety: not safe for concurrent calls. Call sites in
/// `LocationRecordingService` are serialised by Combine on the main
/// actor (`locationBatch.sink`), so this is fine in practice.
final class StationaryDetector {
    enum State {
        case moving
        case stationary(anchor: CLLocationCoordinate2D)
    }

    // Tunables — bound at init from `AppConfig` so tests can pass
    // explicit values without touching globals.
    private let dwellWindow: TimeInterval
    private let dwellMinSamples: Int
    private let dwellRadius: CLLocationDistance
    private let exitDistance: CLLocationDistance
    private let exitMinDuration: TimeInterval

    private(set) var state: State = .moving
    /// Recent fixes inside the current window; only maintained while
    /// `.moving`. Cleared on entry to `.stationary` since we no longer
    /// need to re-evaluate clustering until we've left the anchor.
    private var recent: [CLLocation] = []
    /// First timestamp at which a beyond-`exitDistance` fix was seen
    /// while stationary. Reset to `nil` on any fix that pulls back
    /// inside, or on commit.
    private var exitCandidateSince: Date?

    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "StationaryDetector")

    init(
        dwellWindow: TimeInterval = AppConfig.stationaryDwellWindow,
        dwellMinSamples: Int = AppConfig.stationaryDwellMinSamples,
        dwellRadius: CLLocationDistance = AppConfig.stationaryDwellRadius,
        exitDistance: CLLocationDistance = AppConfig.stationaryExitDistance,
        exitMinDuration: TimeInterval = AppConfig.stationaryExitMinDuration
    ) {
        self.dwellWindow = dwellWindow
        self.dwellMinSamples = dwellMinSamples
        self.dwellRadius = dwellRadius
        self.exitDistance = exitDistance
        self.exitMinDuration = exitMinDuration
    }

    var isStationary: Bool {
        if case .stationary = state { return true }
        return false
    }

    /// Decide whether `loc` should reach the recorded track. Returns
    /// `nil` to drop, or the same `CLLocation` (possibly the anchor on
    /// transition) to record.
    func process(_ loc: CLLocation) -> CLLocation? {
        switch state {
        case .moving:
            return processMoving(loc)
        case .stationary(let anchor):
            return processStationary(loc, anchor: anchor)
        }
    }

    /// Reset state — used when location updates pause for so long that
    /// the in-flight window/anchor would be stale. Optional helper for
    /// callers wiring in significant-change wakeups, app foreground,
    /// etc. Not called automatically — keeps the class side-effect-free.
    func reset() {
        state = .moving
        recent.removeAll(keepingCapacity: true)
        exitCandidateSince = nil
    }

    // MARK: - Internal state transitions

    private func processMoving(_ loc: CLLocation) -> CLLocation? {
        // Drop any window samples older than `dwellWindow` relative to
        // the new fix. Also covers app-suspend gaps without a special
        // "did we just resume?" check — old samples just fall out.
        let cutoff = loc.timestamp.addingTimeInterval(-dwellWindow)
        let trimmedFrom = recent.count
        recent.removeAll { $0.timestamp < cutoff }
        let trimmedTo = recent.count
        recent.append(loc)

        let pair = Self.maxPairwiseDistance(recent)
        let canEnter = recent.count >= dwellMinSamples && pair <= dwellRadius

        // Per-fix decision trace. `.debug` so it doesn't leak into
        // release / Console.app default views; visible in Xcode's
        // attached console and `log show --predicate
        // 'subsystem == "com.tomohavvk.walker" and category == "StationaryDetector"' --debug`.
        logger.debug(
            "moving fix \(self.fmt(loc)) acc=\(loc.horizontalAccuracy, format: .fixed(precision: 1))m | window \(trimmedFrom)→\(trimmedTo)+1=\(self.recent.count) maxPair=\(pair, format: .fixed(precision: 1))m thr=\(self.dwellRadius, format: .fixed(precision: 1))m | min=\(self.dwellMinSamples) → \(canEnter ? "ENTER" : "keep")"
        )

        if canEnter {
            // Use the median point's coord as anchor — robust to a
            // single far outlier dragging the centroid.
            let anchor = Self.medianCoordinate(recent)
            state = .stationary(anchor: anchor)
            recent.removeAll(keepingCapacity: true)
            logger.notice(
                "STATIONARY ENTER at \(anchor.latitude, format: .fixed(precision: 6)),\(anchor.longitude, format: .fixed(precision: 6)) (cluster maxPair=\(pair, format: .fixed(precision: 1))m, samples=\(self.dwellMinSamples)+)"
            )
        }

        // Record everything while moving — including the fix that
        // triggered the transition. The track's last "moving" point
        // sits near the anchor, which is what the user sees.
        return loc
    }

    private func processStationary(_ loc: CLLocation, anchor: CLLocationCoordinate2D) -> CLLocation? {
        let anchorLoc = CLLocation(latitude: anchor.latitude, longitude: anchor.longitude)
        let d = loc.distance(from: anchorLoc)

        if d <= exitDistance {
            let wasCandidate = exitCandidateSince != nil
            exitCandidateSince = nil
            logger.debug(
                "stationary fix \(self.fmt(loc)) acc=\(loc.horizontalAccuracy, format: .fixed(precision: 1))m | dFromAnchor=\(d, format: .fixed(precision: 1))m ≤ exit=\(self.exitDistance, format: .fixed(precision: 1))m → DROP\(wasCandidate ? " (candidacy cancelled)" : "")"
            )
            return nil
        }

        // Beyond exit radius. Open or extend an exit candidacy.
        if exitCandidateSince == nil {
            exitCandidateSince = loc.timestamp
            logger.debug(
                "stationary fix \(self.fmt(loc)) | dFromAnchor=\(d, format: .fixed(precision: 1))m > exit=\(self.exitDistance, format: .fixed(precision: 1))m → DROP, candidacy OPENED"
            )
            return nil
        }

        let elapsed = loc.timestamp.timeIntervalSince(exitCandidateSince!)
        if elapsed < exitMinDuration {
            logger.debug(
                "stationary fix \(self.fmt(loc)) | dFromAnchor=\(d, format: .fixed(precision: 1))m, candidacy elapsed=\(elapsed, format: .fixed(precision: 1))s < min=\(self.exitMinDuration, format: .fixed(precision: 1))s → DROP, candidacy continues"
            )
            return nil
        }

        // Sustained departure — commit exit. Reset window using the
        // current fix so we don't immediately re-detect stationary on
        // the very next sample.
        state = .moving
        exitCandidateSince = nil
        recent = [loc]
        logger.notice(
            "STATIONARY EXIT after \(elapsed, format: .fixed(precision: 1))s of departure (dFromAnchor=\(d, format: .fixed(precision: 1))m)"
        )
        return loc
    }

    /// Compact lat/lon string for logs.
    private func fmt(_ loc: CLLocation) -> String {
        String(format: "%.6f,%.6f", loc.coordinate.latitude, loc.coordinate.longitude)
    }

    // MARK: - Geometry helpers

    /// Max pairwise great-circle distance across a list of fixes.
    /// O(n²) but `n` is bounded by `dwellWindow / sample-rate` ≈ 30 at
    /// 1Hz, so ~900 distance calls — negligible.
    static func maxPairwiseDistance(_ locs: [CLLocation]) -> CLLocationDistance {
        guard locs.count > 1 else { return 0 }
        var maxD: CLLocationDistance = 0
        for i in 0..<(locs.count - 1) {
            for j in (i + 1)..<locs.count {
                let d = locs[i].distance(from: locs[j])
                if d > maxD { maxD = d }
            }
        }
        return maxD
    }

    /// Median lat / median lon, computed independently. Cheap, robust
    /// to a single outlier — preferable to mean for an anchor we'll
    /// compare distances against for the next several minutes.
    static func medianCoordinate(_ locs: [CLLocation]) -> CLLocationCoordinate2D {
        let lats = locs.map { $0.coordinate.latitude }.sorted()
        let lons = locs.map { $0.coordinate.longitude }.sorted()
        return CLLocationCoordinate2D(
            latitude: lats[lats.count / 2],
            longitude: lons[lons.count / 2]
        )
    }
}

// MARK: - History collapse (render-time)

/// Minimal shape the history collapser needs from a DTO so it can be
/// applied uniformly to OWN history (`LocationDTO`, ms epoch) and OTHER
/// devices' history (`DeviceLocationDTO`, ISO-8601 string). DTOs conform
/// with one-line extensions below.
protocol CollapseableLocation {
    var latitude: Double { get }
    var longitude: Double { get }
    /// Milliseconds since 1970-01-01 UTC. Implementations parse from
    /// whatever native time field they expose.
    var timeMs: TimeInterval { get }
}

extension LocationDTO: CollapseableLocation {
    var timeMs: TimeInterval { TimeInterval(time) }
}

extension DeviceLocationDTO: CollapseableLocation {
    var timeMs: TimeInterval {
        // ISO-8601 with fractional seconds is what the server emits. Fall
        // back to the no-fraction parser for legacy rows. If both fail,
        // 0 — the caller's chronological invariant is broken anyway and
        // we'd rather degrade quietly than crash a render.
        if let d = Self.iso8601Frac.date(from: time) ?? Self.iso8601.date(from: time) {
            return d.timeIntervalSince1970 * 1000
        }
        return 0
    }
    private static let iso8601Frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}

/// Stats produced by `StationaryDetector.collapseHistory` for logging.
/// Lets a caller print one informative line per render instead of
/// instrumenting the collapser internally.
struct HistoryCollapseStats {
    var inputCount: Int
    var outputCount: Int
    var dwellsDetected: Int
    var totalStationarySeconds: TimeInterval
    var largestDwellSamples: Int
    var droppedBySpike: Int  // points discarded because no dwell, but were lone outliers
}

extension StationaryDetector {
    /// Render-time history collapser. Walks an already-time-sorted
    /// `[LocationDTO]` through the same dwell state machine the live
    /// recorder uses, and returns only the points that should reach
    /// the polyline builder. Designed for the case where CoreData
    /// already contains thousands of jitter samples around home /
    /// indoor parking — we don't mutate storage (so a future improved
    /// algorithm can be re-applied on the same raw data), we just hide
    /// the noise from the renderer.
    ///
    /// Behavioural parity with the live detector:
    ///   - `.moving` keeps every point.
    ///   - On enter `.stationary` → drop subsequent fixes inside the
    ///     anchor's `exitDistance`. The last "moving" point already
    ///     anchors the line near the dwell, so we don't synthesise an
    ///     extra anchor vertex.
    ///   - Exit requires `exitMinDuration` of sustained departure to
    ///     commit; an outlier alone doesn't reopen the line.
    ///   - On exit commit, the triggering fix is emitted as the first
    ///     post-dwell vertex, so the line picks up at the leaving-home
    ///     moment (not still parked at the anchor).
    static func collapseHistory<Loc: CollapseableLocation>(
        _ history: [Loc],
        dwellWindow: TimeInterval = AppConfig.stationaryDwellWindow,
        dwellMinSamples: Int = AppConfig.stationaryDwellMinSamples,
        dwellRadius: CLLocationDistance = AppConfig.stationaryDwellRadius,
        exitDistance: CLLocationDistance = AppConfig.stationaryExitDistance,
        exitMinDuration: TimeInterval = AppConfig.stationaryExitMinDuration
    ) -> (kept: [Loc], stats: HistoryCollapseStats) {
        guard !history.isEmpty else {
            return ([], HistoryCollapseStats(
                inputCount: 0, outputCount: 0, dwellsDetected: 0,
                totalStationarySeconds: 0, largestDwellSamples: 0,
                droppedBySpike: 0))
        }

        var kept: [Loc] = []
        kept.reserveCapacity(history.count / 4)
        var window: [Loc] = []
        var anchor: CLLocationCoordinate2D? = nil
        var anchorEnteredAt: TimeInterval = 0  // ms epoch
        var anchorSampleCount = 0
        var exitCandidateAt: TimeInterval? = nil  // ms epoch

        var dwellsDetected = 0
        var totalStationaryMs: TimeInterval = 0
        var largestDwellSamples = 0

        for loc in history {
            if let a = anchor {
                // STATIONARY branch.
                let d = haversine(loc.latitude, loc.longitude, a.latitude, a.longitude)
                anchorSampleCount += 1
                if d <= exitDistance {
                    exitCandidateAt = nil
                    continue
                }
                if exitCandidateAt == nil {
                    exitCandidateAt = loc.timeMs
                    continue
                }
                let elapsedMs = loc.timeMs - exitCandidateAt!
                if elapsedMs < exitMinDuration * 1000 {
                    continue
                }
                // Commit exit.
                let stayMs = loc.timeMs - anchorEnteredAt
                totalStationaryMs += stayMs
                largestDwellSamples = max(largestDwellSamples, anchorSampleCount)
                anchor = nil
                exitCandidateAt = nil
                anchorSampleCount = 0
                kept.append(loc)
                window = [loc]
                continue
            }

            // MOVING branch.
            let cutoffMs = loc.timeMs - dwellWindow * 1000
            window.removeAll { $0.timeMs < cutoffMs }
            window.append(loc)

            kept.append(loc)

            if window.count >= dwellMinSamples,
               maxPairwise(window) <= dwellRadius {
                let med = medianCoord(window)
                anchor = med
                anchorEnteredAt = window.first?.timeMs ?? loc.timeMs
                anchorSampleCount = window.count
                dwellsDetected += 1
                window.removeAll(keepingCapacity: true)
            }
        }

        // If we ended still stationary, account for the cluster size in stats.
        if anchor != nil {
            largestDwellSamples = max(largestDwellSamples, anchorSampleCount)
            // We don't know the exit time so we can't bound stay — leave
            // totalStationaryMs as-is. Truthful: we genuinely didn't see
            // an exit in the data.
        }

        let stats = HistoryCollapseStats(
            inputCount: history.count,
            outputCount: kept.count,
            dwellsDetected: dwellsDetected,
            totalStationarySeconds: totalStationaryMs / 1000,
            largestDwellSamples: largestDwellSamples,
            droppedBySpike: 0  // reserved for a future spike-only filter; unused
        )
        return (kept, stats)
    }

    private static func haversine(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> CLLocationDistance {
        let R = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2) +
            cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) *
            sin(dLon / 2) * sin(dLon / 2)
        return 2 * R * atan2(sqrt(a), sqrt(1 - a))
    }

    private static func maxPairwise<Loc: CollapseableLocation>(_ locs: [Loc]) -> CLLocationDistance {
        guard locs.count > 1 else { return 0 }
        var maxD: CLLocationDistance = 0
        for i in 0..<(locs.count - 1) {
            for j in (i + 1)..<locs.count {
                let d = haversine(locs[i].latitude, locs[i].longitude,
                                  locs[j].latitude, locs[j].longitude)
                if d > maxD { maxD = d }
            }
        }
        return maxD
    }

    private static func medianCoord<Loc: CollapseableLocation>(_ locs: [Loc]) -> CLLocationCoordinate2D {
        let lats = locs.map { $0.latitude }.sorted()
        let lons = locs.map { $0.longitude }.sorted()
        return CLLocationCoordinate2D(
            latitude: lats[lats.count / 2],
            longitude: lons[lons.count / 2]
        )
    }
}
