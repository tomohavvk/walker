import Foundation

/// Monotonic per-chat read marker. Carries both the anchor message id
/// (what the user last saw) and its `createdAt` — the ordering key we
/// compare against to derive "is message M newer than the marker".
///
/// Storing the id alone is insufficient: at init time the anchor row
/// may not be loaded in the local cache, so we can't look up its
/// createdAt to compare. Storing the timestamp alone is insufficient:
/// clock skew between sender devices means two messages can share a
/// second. The pair (id, createdAt) is robust to both.
struct LastReadMarker: Codable, Equatable {
    let messageId: String
    let createdAt: Date
}

/// Per-chat last-read anchor, persisted in UserDefaults so the chat
/// remembers where the user left off between app restarts.
///
/// Single source of truth for read state. `unreadCount` and
/// `firstUnreadId` are derived from (messages, marker) — never stored.
///
/// Writes are monotonic: `setLastRead…` never moves the marker
/// backwards (compared by `createdAt`), so a stale call from a
/// background echo can't rewind progress the user already made.
enum ChatReadState {
    private static let defaults = UserDefaults.standard
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    private static func groupKey(_ id: String) -> String { "chat.lastRead.v2.group.\(id)" }
    private static func directKey(_ id: String) -> String { "chat.lastRead.v2.direct.\(id)" }

    static func lastReadGroup(_ groupId: String) -> LastReadMarker? {
        read(key: groupKey(groupId))
    }

    static func setLastReadGroup(_ groupId: String, _ marker: LastReadMarker) {
        write(key: groupKey(groupId), marker: marker)
    }

    static func lastReadDirect(_ conversationId: String) -> LastReadMarker? {
        read(key: directKey(conversationId))
    }

    static func setLastReadDirect(_ conversationId: String, _ marker: LastReadMarker) {
        write(key: directKey(conversationId), marker: marker)
    }

    // MARK: - Internal

    private static func read(key: String) -> LastReadMarker? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? decoder.decode(LastReadMarker.self, from: data)
    }

    private static func write(key: String, marker: LastReadMarker) {
        // Monotonic guard — only move the marker forward. Compared by
        // createdAt; ids are opaque and can't be ordered directly.
        if let existing: LastReadMarker = read(key: key),
           existing.createdAt >= marker.createdAt {
            return
        }
        if let data = try? encoder.encode(marker) {
            defaults.set(data, forKey: key)
        }
    }
}
