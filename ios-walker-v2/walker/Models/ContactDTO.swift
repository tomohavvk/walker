import Foundation

struct ContactDTO: Codable, Identifiable, Hashable {
    var userId: String
    var username: String
    var name: String
    var color: String
    var locationHidden: Bool
    var online: Bool
    var updatedAt: String
    var latestDeviceId: String?
    var latestLat: Double?
    var latestLng: Double?
    var latestLocationAt: String?
    /// Contact relationship state. Server values: "pending_out",
    /// "pending_in", "accepted". Default to "accepted" for back-compat
    /// with older cached rows that predate this field.
    var status: String = "accepted"

    var id: String { userId }
    var updatedAtDate: Date? { ISO8601.parse(updatedAt) }
    var latestLocationAtDate: Date? { latestLocationAt.flatMap(ISO8601.parse) }

    /// Newest server-stamped timestamp on this row. Drives delta-sync
    /// cursor and list ordering.
    var syncWatermark: Date { updatedAtDate ?? .distantPast }

    var isAccepted: Bool { status == "accepted" }
    var isPendingIncoming: Bool { status == "pending_in" }
    var isPendingOutgoing: Bool { status == "pending_out" }
}
