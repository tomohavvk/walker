import Foundation
import Combine
import CoreData
import CoreLocation
import os

/// Records GPS fixes through a CoreData-first pipeline:
///   1. Every valid fix from the full CoreLocation batch is persisted
///      with `isSynced=false` (never dropped, even offline).
///   2. After each save we try to flush — on a live socket the batch
///      ships immediately and the rows flip to `isSynced=true`.
///   3. On every WS reconnect edge we also flush, so anything queued
///      during the outage reaches the server as soon as we're back.
///
/// Net effect: locations survive offline, app restarts, and force-quits,
/// and the server eventually sees every point rather than just the last
/// element of each CLLocationManager batch (which is what the previous
/// `$lastLocation`-based flow silently discarded).
final class LocationRecordingService: ObservableObject {
    private let messageSender: MessageSender
    private let persistenceController: PersistenceController
    private weak var locationViewModel: LocationViewModel?
    private var cancellables = Set<AnyCancellable>()
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "LocationRecording")

    /// Guard against overlapping flushes. A batch save → flush can land
    /// at the same moment as a reconnect-triggered flush; without this
    /// guard we'd re-fetch the same unsynced rows on both paths, ship
    /// them twice, and the server would happily store duplicates.
    private var isFlushing = false

    /// Per-flush cap. Kept deliberately high so a long offline drive
    /// drains in a handful of trips through `flushUnsynced()` rather
    /// than hundreds.
    private let flushBatchSize = 500

    /// Suppresses recording while the device is genuinely stationary
    /// but GPS is jittering. Stateful across batches; call sites are
    /// serialised by `locationBatch.sink` on the main actor.
    private let stationaryDetector: StationaryDetector

    /// `true` while the detector is in its `.stationary` state. Useful
    /// for UI hints if we ever want to surface "you're parked" to the
    /// user — not consumed yet.
    @Published private(set) var isStationary = false

    init(locationService: LocationService, messageSender: MessageSender, persistenceController: PersistenceController, locationViewModel: LocationViewModel, stationaryDetector: StationaryDetector = StationaryDetector()) {
        self.messageSender = messageSender
        self.persistenceController = persistenceController
        self.locationViewModel = locationViewModel
        self.stationaryDetector = stationaryDetector

        // Hot path: every CoreLocation batch → persist all valid fixes
        // → attempt flush. Subscribes to the batch publisher, not
        // `$lastLocation`, because CoreLocation can coalesce multiple
        // fixes into a single callback and taking only `.last` used to
        // punch gaps in the recorded polyline.
        locationService.locationBatch
            .sink { [weak self] batch in
                self?.recordAndFlush(batch)
            }
            .store(in: &cancellables)

        // Reconnect flush: drain whatever accumulated while offline.
        // `.dropFirst()` skips the initial `false` emission on subscribe
        // so we don't fire a pointless flush before the socket has ever
        // tried to open.
        messageSender.connectionState
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in self?.flushUnsynced() }
            .store(in: &cancellables)

        // Cold start catch-up: anything left as isSynced=false from a
        // previous run (force-quit mid-send, crash, iOS suspend during
        // a socket close) gets another shot as soon as the service
        // exists. The actual send will no-op until the socket is up,
        // and the reconnect hook above will retry.
        flushUnsynced()
    }

    private func recordAndFlush(_ locations: [CLLocation]) {
        // Sort by timestamp first — CoreLocation docs say callbacks
        // arrive chronologically but we've seen the occasional batch
        // with one out-of-order straggler after a background wake.
        // Then drop anything less accurate than the threshold. Finally
        // thin within the batch: CoreLocation's own `distanceFilter`
        // only compares across callbacks, so a single batch can hold
        // several sub-meter neighbours that add no shape to the track
        // and just pay WS + storage cost.
        let sorted = locations.sorted { $0.timestamp < $1.timestamp }
        let accurate = sorted.filter { $0.horizontalAccuracy <= AppConfig.locationAccuracyThreshold }
        let droppedByAccuracy = sorted.count - accurate.count
        // Stationary dwell filter — drops fixes that are part of an
        // in-place GPS jitter swarm. Must run on accuracy-filtered,
        // chronologically-ordered fixes (its windowing logic assumes
        // monotonic timestamps and trustworthy coords). Runs BEFORE
        // `thinByDistance` because thinning compares against the last
        // *kept* point — if jitter were already thinned, a borderline
        // outlier could survive thinning and confuse the detector.
        let dwellFiltered = accurate.compactMap { stationaryDetector.process($0) }
        let droppedByDwell = accurate.count - dwellFiltered.count
        // Mirror detector state for UI/observers. Cheap; only flips
        // when the detector actually transitions.
        let stationary = stationaryDetector.isStationary
        if isStationary != stationary { isStationary = stationary }
        let thinned = Self.thinByDistance(dwellFiltered, minMeters: AppConfig.locationBatchThinDistance)
        let droppedByThinning = dwellFiltered.count - thinned.count
        let dtos = thinned.map { $0.asLocationDTO() }

        // One info-line per batch with the funnel: incoming → accurate
        // → dwell-passed → thinned → kept. Cheap to read in the
        // attached Xcode console; gives "тисячі точок" debugging without
        // having to cross-reference detector debug lines.
        let accStats = Self.accuracyStats(accurate)
        logger.info(
            "batch in=\(locations.count) accurate=\(accurate.count) (dropAcc=\(droppedByAccuracy), accMin/med/max=\(accStats.min, format: .fixed(precision: 1))/\(accStats.median, format: .fixed(precision: 1))/\(accStats.max, format: .fixed(precision: 1))m) afterDwell=\(dwellFiltered.count) (dropDwell=\(droppedByDwell)) afterThin=\(thinned.count) (dropThin=\(droppedByThinning)) | stationary=\(stationary)"
        )

        guard !dtos.isEmpty else { return }

        // Persist first, flush second. If the app dies between the save
        // and the send, the rows are still on disk with isSynced=false
        // and next launch will ship them.
        persistenceController.saveLocations(dtos) { [weak self] in
            DispatchQueue.main.async {
                self?.locationViewModel?.notifyHistoryUpdated()
                self?.flushUnsynced()
            }
        }
    }

    /// Ship whatever is still `isSynced=false`, oldest first, in chunks
    /// capped by `flushBatchSize`. No-ops when offline (reconnect hook
    /// will retry) or when another flush is in flight.
    private func flushUnsynced() {
        guard messageSender.isConnected else { return }
        guard !isFlushing else { return }
        isFlushing = true

        let pending = persistenceController.fetchUnsyncedLocations(limit: flushBatchSize)
        guard !pending.isEmpty else { isFlushing = false; return }

        let ids = pending.map { $0.0 }
        let dtos = pending.map { $0.1 }

        // Fire-and-mark. The server has no per-point ack so we treat a
        // successful handoff to the live socket as success. If the
        // socket dies mid-send, at most one batch worth of rows will
        // be mistakenly flipped to isSynced=true — rare and acceptable
        // for MVP; a proper ack/clientMsgId round-trip is on the
        // CLAUDE.md pending list.
        messageSender.sendDeviceLocation(dtos)
        persistenceController.markLocationsSynced(ids)

        isFlushing = false

        // If we hit the cap there's likely more to drain — chain the
        // next slice asynchronously so we don't block the caller.
        if pending.count == flushBatchSize {
            DispatchQueue.main.async { [weak self] in self?.flushUnsynced() }
        }
    }

    /// Accuracy summary for a per-batch debug line. Returns 0/0/0 for
    /// empty input so the caller's format string stays simple.
    private static func accuracyStats(_ locs: [CLLocation]) -> (min: Double, median: Double, max: Double) {
        guard !locs.isEmpty else { return (0, 0, 0) }
        let sorted = locs.map { $0.horizontalAccuracy }.sorted()
        return (sorted.first!, sorted[sorted.count / 2], sorted.last!)
    }

    /// Thin a time-ordered run of fixes so no two consecutive kept
    /// points are closer than `minMeters`. Always keeps the first
    /// point so the track doesn't skip the start of a batch, and
    /// compares each candidate against the last *kept* point (not
    /// the previous sample) so a cluster of sub-threshold samples
    /// still collapses to a single kept fix.
    private static func thinByDistance(_ locations: [CLLocation], minMeters: Double) -> [CLLocation] {
        guard minMeters > 0 else { return locations }
        var result: [CLLocation] = []
        result.reserveCapacity(locations.count)
        for loc in locations {
            if let last = result.last {
                if loc.distance(from: last) >= minMeters {
                    result.append(loc)
                }
            } else {
                result.append(loc)
            }
        }
        return result
    }
}

extension CLLocation {
    func asLocationDTO() -> LocationDTO {
        LocationDTO(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            accuracy: horizontalAccuracy,
            speed: max(speed, 0),
            time: Int64(timestamp.timeIntervalSince1970 * 1000),
            altitude: altitude,
            altitudeAccuracy: verticalAccuracy,
            bearing: max(course, 0)
        )
    }
}
