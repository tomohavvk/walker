import Foundation

struct DirectConversationDTO: Codable, Identifiable, Hashable {
    var id: String
    var otherUserId: String
    var otherUserName: String
    var otherUserColor: String
    var createdAt: String
    var updatedAt: String
    var lastMessageAt: String?
    var lastMessagePreview: String?
    var lastMessageAuthorUserId: String?
    var unreadCount: Int

    var updatedAtDate: Date? { ISO8601.parse(updatedAt) }
    var lastMessageAtDate: Date? { lastMessageAt.flatMap(ISO8601.parse) }

    /// Newest server-stamped timestamp on this row. Drives delta-sync
    /// cursor and list ordering.
    var syncWatermark: Date {
        max(updatedAtDate ?? .distantPast, lastMessageAtDate ?? .distantPast)
    }

    var activityDate: Date {
        lastMessageAtDate ?? updatedAtDate ?? .distantPast
    }
}
