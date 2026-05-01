import Foundation

struct DeviceLocationDTO: Codable, Identifiable {
    var id: String { deviceId }
    var deviceId: String
    var userId: String?
    var deviceName: String?
    var deviceColor: String?
    var latitude: Double
    var longitude: Double
    var accuracy: Double
    var speed: Double
    var time: String
    var altitude: Double?
    var altitudeAccuracy: Double?
    var bearing: Double?
    var isOnline: Bool?
}
