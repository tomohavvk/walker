import Foundation

// MARK: - Incoming message types

enum MessageInType: String, Codable {
    case error
    case persistLocation = "persist_location"
    case createGroup = "create_group"
    case groupDevicesLocations = "group_devices_locations"
    case createGroupMessage = "create_group_message"
    case getGroupMessages = "get_group_messages"
    case joinGroup = "join_group"
    case leaveGroup = "leave_group"
    case getGroups = "get_groups"
    case searchGroups = "search_groups"
    case isPublicIdAvailable = "is_public_id_available"
    case updateDeviceName = "update_device_name"
    case updateUserColor = "update_user_color"
    case getDeviceLocationHistory = "get_device_location_history"
    case openDirectConversation = "open_direct_conversation"
    case getDirectConversations = "get_direct_conversations"
    case getDirectMessages = "get_direct_messages"
    case sendDirectMessage = "send_direct_message"
    case markDirectRead = "mark_direct_read"
    case directRead = "direct_read"
    case markGroupRead = "mark_group_read"
    case addContact = "add_contact"
    case removeContact = "remove_contact"
    case getContacts = "get_contacts"
    case setContactLocationHidden = "set_contact_location_hidden"
    case searchUsers = "search_users"
    case presence = "presence"
    case acceptContactRequest = "accept_contact_request"
    case declineContactRequest = "decline_contact_request"
    case contactRequestReceived = "contact_request_received"
    case contactRequestAccepted = "contact_request_accepted"
    /// Server-push when the *other* side of a contacts pair toggles
    /// `location_hidden`. Carries a ContactDTO with server-masked
    /// latest-location fields so the local cached row refreshes
    /// (in particular, "View on Map" hides the instant the contact
    /// flips their privacy toggle to hidden).
    case contactLocationHiddenChanged = "contact_location_hidden_changed"
    case subscribeDeviceLocation = "subscribe_device_location"
    case deviceLocationUpdate = "device_location_update"
}

struct IncomingMessage: Decodable {
    let type: MessageInType
    let data: AnyCodable
}

// MARK: - Outgoing message types

enum MessageOutType: String, Encodable {
    case persistLocation = "persist_location"
    case groupDevicesLocations = "group_devices_locations"
    case createGroup = "create_group"
    case createGroupMessage = "create_group_message"
    case getGroupMessages = "get_group_messages"
    case joinGroup = "join_group"
    case leaveGroup = "leave_group"
    case getGroups = "get_groups"
    case searchGroups = "search_groups"
    case isPublicIdAvailable = "is_public_id_available"
    case updateDeviceName = "update_device_name"
    case updateUserColor = "update_user_color"
    case getDeviceLocationHistory = "get_device_location_history"
    case openDirectConversation = "open_direct_conversation"
    case getDirectConversations = "get_direct_conversations"
    case getDirectMessages = "get_direct_messages"
    case sendDirectMessage = "send_direct_message"
    case markDirectRead = "mark_direct_read"
    case markGroupRead = "mark_group_read"
    case addContact = "add_contact"
    case addContactByUserId = "add_contact_by_user_id"
    case removeContact = "remove_contact"
    case getContacts = "get_contacts"
    case setContactLocationHidden = "set_contact_location_hidden"
    case searchUsers = "search_users"
    case acceptContactRequest = "accept_contact_request"
    case declineContactRequest = "decline_contact_request"
    case subscribeDeviceLocation = "subscribe_device_location"
    case unsubscribeDeviceLocation = "unsubscribe_device_location"
}

// MARK: - Outgoing message structs

struct OutgoingMessage<T: Encodable>: Encodable {
    let type: MessageOutType
    let data: T
}

struct LocationPersistData: Encodable {
    let locations: [LocationDTO]
}

struct CreateGroupData: Encodable {
    let id: String
    let name: String
    let isPublic: Bool
    let publicId: String?
    let description: String?
}

struct JoinGroupData: Encodable {
    let groupId: String
}

struct LeaveGroupData: Encodable {
    let groupId: String
}

struct GetGroupsData: Encodable {
    let limit: Int
    let offset: Int
    /// ISO8601 watermark — if set, server returns delta (changed rows
    /// only) instead of the full list.
    let since: String?
}

struct SearchGroupsData: Encodable {
    let filter: String
    let limit: Int
    let offset: Int
}

struct GroupDevicesLocationsData: Encodable {
    let groupId: String
}

struct CreateGroupMessageData: Encodable {
    let groupId: String
    let message: String
}

struct GetGroupMessagesData: Encodable {
    let groupId: String
    let limit: Int
    let offset: Int
    let before: String?
}

struct IsPublicIdAvailableData: Encodable {
    let publicId: String
}

struct UpdateDeviceNameData: Encodable {
    let name: String
}

struct UpdateUserColorData: Encodable {
    let color: String
}

struct GetDeviceLocationHistoryData: Encodable {
    let deviceId: String
    let limit: Int
}

struct OpenDirectConversationData: Encodable {
    let otherUserId: String
}

struct GetDirectConversationsData: Encodable {
    let limit: Int
    let offset: Int
    let since: String?
}

struct GetDirectMessagesData: Encodable {
    let conversationId: String
    let limit: Int
    let offset: Int
    let before: String?
}

struct SendDirectMessageData: Encodable {
    let conversationId: String
    let message: String
}

struct MarkDirectReadData: Encodable {
    let conversationId: String
}

struct MarkGroupReadData: Encodable {
    let groupId: String
}

struct AddContactData: Encodable {
    let username: String
}

struct AddContactByUserIdData: Encodable {
    let userId: String
}

struct RemoveContactData: Encodable {
    let contactUserId: String
}

struct GetContactsData: Encodable {
    let limit: Int
    let offset: Int
    let since: String?
}

struct SetContactLocationHiddenData: Encodable {
    let contactUserId: String
    let hidden: Bool
}

struct SearchUsersData: Encodable {
    let query: String
    let limit: Int
    let offset: Int
}

struct AcceptContactRequestData: Encodable {
    let contactUserId: String
}

struct DeclineContactRequestData: Encodable {
    let contactUserId: String
}

struct SubscribeDeviceLocationData: Encodable {
    let deviceId: String
}

struct UnsubscribeDeviceLocationData: Encodable {
    let deviceId: String
}

// MARK: - AnyCodable for flexible JSON decoding

struct AnyCodable: Decodable {
    let value: Any

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else {
            value = NSNull()
        }
    }
}
