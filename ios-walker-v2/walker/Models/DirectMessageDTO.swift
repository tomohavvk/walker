import Foundation

struct DirectMessageDTO: Codable, Identifiable, Hashable {
    var id: String
    var conversationId: String
    var authorUserId: String
    var recipientUserId: String
    var message: String
    var createdAt: String
    var readAt: String?

    /// Client-only: true for an optimistic placeholder inserted at
    /// send-time while the message is still sitting in the offline queue
    /// or in-flight. Replaced once the server echoes the real row back.
    /// Excluded from Codable so it never leaks over the wire.
    var isPending: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, conversationId, authorUserId, recipientUserId, message, createdAt, readAt
    }

    var createdAtDate: Date? { ISO8601.parse(createdAt) }
}
