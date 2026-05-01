import CoreData
import Foundation
import os

/// CoreData-backed offline message cache.
///
/// Invariants:
///  • Writes go through a background context; reads are synchronous on a
///    private context (hydration at VM init) and return plain DTOs so no
///    NSManagedObject ever escapes.
///  • Upsert by `id` uses the model's uniquenessConstraint + the container's
///    `NSMergeByPropertyObjectTrumpMergePolicy` merge policy.
///  • Pending placeholders are kept in cache so offline sends survive restart.
///    `reconcilePending(...)` swaps the `pending-<uuid>` row for the server-
///    stamped one when the echo arrives.
///  • Eviction: keep newest `retain` (default 500) per group/conversation;
///    called after writes that can grow the set.
final class MessageCacheRepository {
    static let retain: Int = 500

    private let container: NSPersistentContainer
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "MessageCache")

    init(container: NSPersistentContainer) {
        self.container = container
    }

    // MARK: - Hydration (sync, viewContext)

    /// Fetch newest-first up to `limit` messages for the group.
    func hydrateGroup(groupId: String, limit: Int = retain) -> [GroupMessageDTO] {
        let ctx = container.viewContext
        let req = NSFetchRequest<NSManagedObject>(entityName: "CachedGroupMessage")
        req.predicate = NSPredicate(format: "groupId == %@", groupId)
        req.sortDescriptors = [NSSortDescriptor(key: "createdAtEpoch", ascending: false)]
        req.fetchLimit = limit
        do {
            return try ctx.fetch(req).map(Self.toGroupDTO)
        } catch {
            logger.error("hydrateGroup: \(error.localizedDescription)")
            return []
        }
    }

    func hydrateDirect(conversationId: String, limit: Int = retain) -> [DirectMessageDTO] {
        let ctx = container.viewContext
        let req = NSFetchRequest<NSManagedObject>(entityName: "CachedDirectMessage")
        req.predicate = NSPredicate(format: "conversationId == %@", conversationId)
        req.sortDescriptors = [NSSortDescriptor(key: "createdAtEpoch", ascending: false)]
        req.fetchLimit = limit
        do {
            return try ctx.fetch(req).map(Self.toDirectDTO)
        } catch {
            logger.error("hydrateDirect: \(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Writes (async, background context)

    func upsertGroup(_ messages: [GroupMessageDTO], groupId: String) {
        guard !messages.isEmpty else { return }
        let ctx = container.newBackgroundContext()
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        ctx.perform { [logger] in
            for m in messages {
                let row = NSEntityDescription.insertNewObject(forEntityName: "CachedGroupMessage", into: ctx)
                row.setValue(m.id, forKey: "id")
                row.setValue(m.groupId, forKey: "groupId")
                row.setValue(m.authorUserId, forKey: "authorUserId")
                row.setValue(m.authorName, forKey: "authorName")
                row.setValue(m.message, forKey: "message")
                row.setValue(m.createdAt, forKey: "createdAt")
                row.setValue(m.createdAtDate?.timeIntervalSince1970 ?? 0, forKey: "createdAtEpoch")
                row.setValue(m.isPending, forKey: "isPending")
            }
            do {
                try ctx.save()
                Self.evict(
                    entity: "CachedGroupMessage",
                    scopeKey: "groupId",
                    scopeValue: groupId,
                    protectedSince: ChatReadState.lastReadGroup(groupId)?.createdAt,
                    in: ctx
                )
            } catch {
                logger.error("upsertGroup: \(error.localizedDescription)")
            }
        }
    }

    func upsertDirect(_ messages: [DirectMessageDTO], conversationId: String) {
        guard !messages.isEmpty else { return }
        let ctx = container.newBackgroundContext()
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        ctx.perform { [logger] in
            for m in messages {
                let row = NSEntityDescription.insertNewObject(forEntityName: "CachedDirectMessage", into: ctx)
                row.setValue(m.id, forKey: "id")
                row.setValue(m.conversationId, forKey: "conversationId")
                row.setValue(m.authorUserId, forKey: "authorUserId")
                row.setValue(m.recipientUserId, forKey: "recipientUserId")
                row.setValue(m.message, forKey: "message")
                row.setValue(m.createdAt, forKey: "createdAt")
                row.setValue(m.createdAtDate?.timeIntervalSince1970 ?? 0, forKey: "createdAtEpoch")
                row.setValue(m.readAt, forKey: "readAt")
                row.setValue(m.isPending, forKey: "isPending")
            }
            do {
                try ctx.save()
                Self.evict(
                    entity: "CachedDirectMessage",
                    scopeKey: "conversationId",
                    scopeValue: conversationId,
                    protectedSince: ChatReadState.lastReadDirect(conversationId)?.createdAt,
                    in: ctx
                )
            } catch {
                logger.error("upsertDirect: \(error.localizedDescription)")
            }
        }
    }

    /// Replace a pending placeholder (`pending-<uuid>` id) with the server-
    /// stamped row. Called from VM.onMessageReceived after reconciliation.
    /// Rewrites authorName for every cached row of one author in a group.
    /// Called when we learn the device has a new display name so old rows
    /// don't keep showing the stale name.
    func renameGroupAuthor(groupId: String, authorUserId: String, newName: String?) {
        let ctx = container.newBackgroundContext()
        ctx.perform { [logger] in
            let req = NSFetchRequest<NSManagedObject>(entityName: "CachedGroupMessage")
            req.predicate = NSPredicate(format: "groupId == %@ AND authorUserId == %@",
                                        groupId, authorUserId)
            do {
                for row in try ctx.fetch(req) { row.setValue(newName, forKey: "authorName") }
                try ctx.save()
            } catch {
                logger.error("renameGroupAuthor: \(error.localizedDescription)")
            }
        }
    }

    func deleteGroup(ids: [String]) {
        guard !ids.isEmpty else { return }
        let ctx = container.newBackgroundContext()
        ctx.perform { [logger] in
            let req = NSFetchRequest<NSManagedObject>(entityName: "CachedGroupMessage")
            req.predicate = NSPredicate(format: "id IN %@", ids)
            do {
                for row in try ctx.fetch(req) { ctx.delete(row) }
                try ctx.save()
            } catch {
                logger.error("deleteGroup: \(error.localizedDescription)")
            }
        }
    }

    func deleteDirect(ids: [String]) {
        guard !ids.isEmpty else { return }
        let ctx = container.newBackgroundContext()
        ctx.perform { [logger] in
            let req = NSFetchRequest<NSManagedObject>(entityName: "CachedDirectMessage")
            req.predicate = NSPredicate(format: "id IN %@", ids)
            do {
                for row in try ctx.fetch(req) { ctx.delete(row) }
                try ctx.save()
            } catch {
                logger.error("deleteDirect: \(error.localizedDescription)")
            }
        }
    }

    func reconcilePendingGroup(pendingId: String, with real: GroupMessageDTO) {
        let ctx = container.newBackgroundContext()
        ctx.perform { [logger] in
            let req = NSFetchRequest<NSManagedObject>(entityName: "CachedGroupMessage")
            req.predicate = NSPredicate(format: "id == %@", pendingId)
            req.fetchLimit = 1
            do {
                if let row = try ctx.fetch(req).first { ctx.delete(row) }
                try ctx.save()
            } catch {
                logger.error("reconcilePendingGroup delete: \(error.localizedDescription)")
            }
        }
        upsertGroup([real], groupId: real.groupId)
    }

    func reconcilePendingDirect(pendingId: String, with real: DirectMessageDTO) {
        let ctx = container.newBackgroundContext()
        ctx.perform { [logger] in
            let req = NSFetchRequest<NSManagedObject>(entityName: "CachedDirectMessage")
            req.predicate = NSPredicate(format: "id == %@", pendingId)
            req.fetchLimit = 1
            do {
                if let row = try ctx.fetch(req).first { ctx.delete(row) }
                try ctx.save()
            } catch {
                logger.error("reconcilePendingDirect delete: \(error.localizedDescription)")
            }
        }
        upsertDirect([real], conversationId: real.conversationId)
    }

    /// Nuke every cached message (group + direct) across all scopes.
    /// Used by the 410-Gone recovery path when the server DB was wiped
    /// — without this, stale messages for the old userId would bleed
    /// into the next signup's UI until eviction eventually aged them
    /// out. Runs synchronously on a background context so the caller
    /// can safely flip UI state right after.
    func clearAll() {
        let ctx = container.newBackgroundContext()
        ctx.performAndWait { [logger] in
            for entity in ["CachedGroupMessage", "CachedDirectMessage"] {
                let req = NSFetchRequest<NSFetchRequestResult>(entityName: entity)
                let delete = NSBatchDeleteRequest(fetchRequest: req)
                delete.resultType = .resultTypeObjectIDs
                do {
                    let result = try ctx.execute(delete) as? NSBatchDeleteResult
                    if let ids = result?.result as? [NSManagedObjectID], !ids.isEmpty {
                        // Merge deletes into viewContext so any live
                        // @FetchRequest observers see the wipe.
                        NSManagedObjectContext.mergeChanges(
                            fromRemoteContextSave: [NSDeletedObjectsKey: ids],
                            into: [container.viewContext]
                        )
                    }
                } catch {
                    logger.error("clearAll \(entity): \(error.localizedDescription)")
                }
            }
        }
    }

    func markDirectRead(conversationId: String, readAt: String, authorUserId: String) {
        let ctx = container.newBackgroundContext()
        ctx.perform { [logger] in
            let req = NSFetchRequest<NSManagedObject>(entityName: "CachedDirectMessage")
            req.predicate = NSPredicate(format: "conversationId == %@ AND authorUserId == %@ AND readAt == nil",
                                        conversationId, authorUserId)
            do {
                for row in try ctx.fetch(req) { row.setValue(readAt, forKey: "readAt") }
                try ctx.save()
            } catch {
                logger.error("markDirectRead: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Eviction

    /// Asymmetric cap: always keep every row with `createdAtEpoch` >=
    /// `protectedSince` (the user's last-read watermark — the "newer
    /// side" grows unlimited so live message flow is never truncated
    /// underneath a user who's behind), plus up to `retain` rows
    /// strictly older than the watermark (history on the "older side"
    /// is bounded so the cache stays small). Once the user reads to
    /// the bottom, the watermark advances to newest and the pre-
    /// watermark side becomes eligible for trimming on the next
    /// upsert.
    ///
    /// When `protectedSince` is nil (no watermark yet — fresh install
    /// in this chat) we fall back to the old "newest `retain` total"
    /// behavior so cold caches don't retain unbounded rows from a
    /// server backfill.
    private static func evict(
        entity: String,
        scopeKey: String,
        scopeValue: String,
        protectedSince: Date?,
        in ctx: NSManagedObjectContext
    ) {
        let req = NSFetchRequest<NSManagedObject>(entityName: entity)
        req.predicate = NSPredicate(format: "%K == %@", scopeKey, scopeValue)
        req.sortDescriptors = [NSSortDescriptor(key: "createdAtEpoch", ascending: false)]
        do {
            let all = try ctx.fetch(req)
            let protectedEpoch = protectedSince?.timeIntervalSince1970
            var keptOlder = 0
            var toDelete: [NSManagedObject] = []
            for row in all {
                let epoch = (row.value(forKey: "createdAtEpoch") as? Double) ?? 0
                if let p = protectedEpoch, epoch >= p {
                    // Newer than (or at) the watermark — always keep.
                    continue
                }
                // Older than watermark (or no watermark at all — then
                // every row falls here and the cap applies to the
                // whole scope).
                if keptOlder < retain {
                    keptOlder += 1
                } else {
                    toDelete.append(row)
                }
            }
            guard !toDelete.isEmpty else { return }
            for row in toDelete { ctx.delete(row) }
            try ctx.save()
        } catch {
            // Eviction failure is non-fatal — surface it silently.
        }
    }

    // MARK: - Mapping

    private static func toGroupDTO(_ row: NSManagedObject) -> GroupMessageDTO {
        GroupMessageDTO(
            groupId: row.value(forKey: "groupId") as? String ?? "",
            authorUserId: row.value(forKey: "authorUserId") as? String ?? "",
            authorName: row.value(forKey: "authorName") as? String,
            message: row.value(forKey: "message") as? String ?? "",
            createdAt: row.value(forKey: "createdAt") as? String ?? "",
            isPending: row.value(forKey: "isPending") as? Bool ?? false
        )
    }

    private static func toDirectDTO(_ row: NSManagedObject) -> DirectMessageDTO {
        DirectMessageDTO(
            id: row.value(forKey: "id") as? String ?? "",
            conversationId: row.value(forKey: "conversationId") as? String ?? "",
            authorUserId: row.value(forKey: "authorUserId") as? String ?? "",
            recipientUserId: row.value(forKey: "recipientUserId") as? String ?? "",
            message: row.value(forKey: "message") as? String ?? "",
            createdAt: row.value(forKey: "createdAt") as? String ?? "",
            readAt: row.value(forKey: "readAt") as? String,
            isPending: row.value(forKey: "isPending") as? Bool ?? false
        )
    }
}
