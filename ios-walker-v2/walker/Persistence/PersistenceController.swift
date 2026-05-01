import CoreData
import os

final class PersistenceController {
    let container: NSPersistentContainer
    let messageCache: MessageCacheRepository
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "Persistence")

    init() {
        container = NSPersistentContainer(name: "WalkerCoreData")
        self.messageCache = MessageCacheRepository(container: container)
        container.loadPersistentStores { [weak self] _, error in
            if let error = error {
                self?.logger.error("CoreData load failed: \(error.localizedDescription)")
            }
        }
        container.viewContext.automaticallyMergesChangesFromParent = true
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    /// Persist a single location with `isSynced=false`. Callers that
    /// produce a whole batch should prefer `saveLocations(_:)` to get
    /// one `context.save()` instead of N.
    func saveLocation(_ location: LocationDTO) {
        saveLocations([location])
    }

    /// Persist a whole batch in one context.save(). Every row starts as
    /// `isSynced=false` — the recorder's flush loop is responsible for
    /// marking them synced once the server has them. Completion fires on
    /// the background queue after save has committed, so the caller can
    /// kick off a flush attempt without racing the write.
    func saveLocations(_ locations: [LocationDTO], completion: (() -> Void)? = nil) {
        guard !locations.isEmpty else { completion?(); return }
        let context = container.newBackgroundContext()
        context.perform {
            for location in locations {
                let entity = LocationHistory(context: context)
                entity.latitude = location.latitude
                entity.longitude = location.longitude
                entity.accuracy = location.accuracy
                entity.speed = location.speed
                entity.time = location.time
                entity.altitude = location.altitude ?? 0
                entity.altitudeAccuracy = location.altitudeAccuracy ?? 0
                entity.bearing = location.bearing ?? 0
                entity.isSynced = false
            }

            do {
                try context.save()
            } catch {
                self.logger.error("Failed to save locations: \(error.localizedDescription)")
            }
            completion?()
        }
    }

    /// Rows still waiting to reach the server. Oldest-first so the
    /// server sees them in the order they happened. NSManagedObjectID
    /// is returned alongside the DTO so the caller can mark exactly
    /// what it shipped — avoids racing a concurrent record write that
    /// just inserted a fresh unsynced row.
    func fetchUnsyncedLocations(limit: Int = 500) -> [(NSManagedObjectID, LocationDTO)] {
        let context = container.viewContext
        let request = NSFetchRequest<LocationHistory>(entityName: "LocationHistory")
        request.predicate = NSPredicate(format: "isSynced == NO")
        request.sortDescriptors = [NSSortDescriptor(key: "time", ascending: true)]
        request.fetchLimit = limit

        do {
            let results = try context.fetch(request)
            return results.map { entity in
                let dto = LocationDTO(
                    latitude: entity.latitude,
                    longitude: entity.longitude,
                    accuracy: entity.accuracy,
                    speed: entity.speed,
                    time: entity.time,
                    altitude: entity.altitude,
                    altitudeAccuracy: entity.altitudeAccuracy,
                    bearing: entity.bearing
                )
                return (entity.objectID, dto)
            }
        } catch {
            logger.error("fetchUnsyncedLocations failed: \(error.localizedDescription)")
            return []
        }
    }

    /// Count of rows still waiting to ship. Used by the debug status
    /// badge to visualise the backlog — a healthy device on a live
    /// socket should sit at zero or single digits; a parked number in
    /// the hundreds means flush is misbehaving.
    func unsyncedLocationsCount() -> Int {
        let context = container.viewContext
        let request = NSFetchRequest<LocationHistory>(entityName: "LocationHistory")
        request.predicate = NSPredicate(format: "isSynced == NO")
        request.resultType = .countResultType
        do {
            return try context.count(for: request)
        } catch {
            logger.error("unsyncedLocationsCount failed: \(error.localizedDescription)")
            return 0
        }
    }

    /// Flip `isSynced` to true for the given rows in a background
    /// context. Uses `existingObject(with:)` so a concurrently-deleted
    /// row (e.g. clearLocationHistory) just skips silently.
    func markLocationsSynced(_ ids: [NSManagedObjectID]) {
        guard !ids.isEmpty else { return }
        let context = container.newBackgroundContext()
        context.perform {
            for id in ids {
                guard let entity = try? context.existingObject(with: id) as? LocationHistory else { continue }
                entity.isSynced = true
            }
            do {
                try context.save()
            } catch {
                self.logger.error("markLocationsSynced failed: \(error.localizedDescription)")
            }
        }
    }

    /// Wipe every stored LocationHistory row. Called from the 410-Gone
    /// cleanup path so a re-registered device starts with no residual
    /// GPS trail from the previous identity.
    func clearLocationHistory() {
        let context = container.newBackgroundContext()
        context.performAndWait {
            let req = NSFetchRequest<NSFetchRequestResult>(entityName: "LocationHistory")
            let delete = NSBatchDeleteRequest(fetchRequest: req)
            delete.resultType = .resultTypeObjectIDs
            do {
                let result = try context.execute(delete) as? NSBatchDeleteResult
                if let ids = result?.result as? [NSManagedObjectID], !ids.isEmpty {
                    NSManagedObjectContext.mergeChanges(
                        fromRemoteContextSave: [NSDeletedObjectsKey: ids],
                        into: [self.container.viewContext]
                    )
                }
            } catch {
                self.logger.error("clearLocationHistory: \(error.localizedDescription)")
            }
        }
    }

    /// UserDefaults key for the soft-archive cutoff. Rows with
    /// `time <= cutoff` are hidden from the default view query (used by
    /// MapView's own-polyline render) but remain on disk and continue to
    /// surface in explicit time-range queries (`fetchLocationHistory
    /// (from:to:)`). Stored as a single Int64 ms-epoch — `nil`/missing
    /// means "no archive set, show everything".
    ///
    /// Soft archive instead of `clearLocationHistory()` because the user
    /// plans a future "render by time range" feature; we want to keep
    /// the raw rows so they can still be re-queried later (e.g. "show
    /// me last week's track even if I archived").
    private static let archiveCutoffKey = "locationHistory.archiveCutoff.v1"

    /// Current archive cutoff in ms epoch, or `nil` if nothing's
    /// archived. Public so UI/tests can display the cutoff and decide
    /// whether to show a "restore" affordance.
    func archiveCutoffMs() -> Int64? {
        let raw = UserDefaults.standard.object(forKey: Self.archiveCutoffKey)
        guard let value = raw as? Int64 else {
            // UserDefaults stores Int64 as NSNumber; handle both shapes.
            if let n = raw as? NSNumber { return n.int64Value }
            return nil
        }
        return value
    }

    /// Snapshot the current moment as the archive cutoff. After this:
    ///   - default `fetchLocationHistory(limit:)` filters out everything
    ///     with `time <= cutoff` → MapView renders only NEW points.
    ///   - rows themselves are untouched on disk; raising/lowering the
    ///     cutoff or clearing it via `unarchiveAll()` is reversible.
    /// Returns the count of rows that just transitioned to archived
    /// (for UI feedback).
    @discardableResult
    func archiveLocationHistoryNow() -> Int {
        let cutoff = Int64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(cutoff, forKey: Self.archiveCutoffKey)

        // Count what just became archived so the caller can display
        // "Archived N points". Counted with a single COUNT request — no
        // payload load.
        let context = container.viewContext
        let request = NSFetchRequest<LocationHistory>(entityName: "LocationHistory")
        request.predicate = NSPredicate(format: "time <= %lld", cutoff)
        request.resultType = .countResultType
        let count = (try? context.count(for: request)) ?? 0
        logger.info("archived \(count) location rows up to cutoff=\(cutoff)")
        return count
    }

    /// Drop the archive cutoff entirely — every historical row is
    /// visible to default queries again. Useful for "Restore" UI and
    /// for tests that want to verify the soft-archive is non-destructive.
    func unarchiveAll() {
        UserDefaults.standard.removeObject(forKey: Self.archiveCutoffKey)
        logger.info("unarchived: cutoff cleared, all rows visible to default queries")
    }

    /// Default render query: newest-first up to `limit` rows, honouring
    /// the soft-archive cutoff if one is set. Used by MapView for the
    /// own-polyline track. Anything `time <= cutoff` is filtered out at
    /// the predicate level so we don't pay decode cost on archived rows.
    func fetchLocationHistory(limit: Int = 500) -> [LocationDTO] {
        let context = container.viewContext
        let request = NSFetchRequest<LocationHistory>(entityName: "LocationHistory")
        if let cutoff = archiveCutoffMs() {
            request.predicate = NSPredicate(format: "time > %lld", cutoff)
        }
        request.sortDescriptors = [NSSortDescriptor(key: "time", ascending: false)]
        request.fetchLimit = limit

        do {
            let results = try context.fetch(request)
            return results.map(Self.toDTO)
        } catch {
            logger.error("Failed to fetch locations: \(error.localizedDescription)")
            return []
        }
    }

    /// Explicit time-range query — ignores the archive cutoff so a
    /// future "render by time range" view can surface old rows that
    /// were soft-archived. Bounds are inclusive on both ends; pass
    /// `from = 0` for "since the beginning of time".
    func fetchLocationHistory(from: Int64, to: Int64, limit: Int = 20000) -> [LocationDTO] {
        let context = container.viewContext
        let request = NSFetchRequest<LocationHistory>(entityName: "LocationHistory")
        request.predicate = NSPredicate(format: "time >= %lld AND time <= %lld", from, to)
        request.sortDescriptors = [NSSortDescriptor(key: "time", ascending: true)]
        request.fetchLimit = limit

        do {
            let results = try context.fetch(request)
            return results.map(Self.toDTO)
        } catch {
            logger.error("Failed to fetch locations in range: \(error.localizedDescription)")
            return []
        }
    }

    private static func toDTO(_ entity: LocationHistory) -> LocationDTO {
        LocationDTO(
            latitude: entity.latitude,
            longitude: entity.longitude,
            accuracy: entity.accuracy,
            speed: entity.speed,
            time: entity.time,
            altitude: entity.altitude,
            altitudeAccuracy: entity.altitudeAccuracy,
            bearing: entity.bearing
        )
    }
}
