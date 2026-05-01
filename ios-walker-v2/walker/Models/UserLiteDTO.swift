import Foundation

struct UserLiteDTO: Codable, Identifiable, Hashable {
    var userId: String
    var username: String
    var name: String
    var color: String

    var id: String { userId }
}
