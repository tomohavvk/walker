import Foundation

struct GroupMessageDTO: Codable, Identifiable, Hashable {
    var groupId: String
    var authorUserId: String
    var authorName: String?
    var message: String
    var createdAt: String

    /// Client-only optimistic flag — see DirectMessageDTO.isPending.
    /// Excluded from Codable via CodingKeys so it never goes over the wire.
    var isPending: Bool = false

    enum CodingKeys: String, CodingKey {
        case groupId, authorUserId, authorName, message, createdAt
    }

    var id: String { "\(groupId)-\(authorUserId)-\(createdAt)" }

    var createdAtDate: Date? { ISO8601.parse(createdAt) }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: GroupMessageDTO, rhs: GroupMessageDTO) -> Bool {
        lhs.id == rhs.id
    }
}
