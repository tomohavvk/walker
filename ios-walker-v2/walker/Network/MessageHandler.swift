import Foundation
import Combine
import os

final class MessageHandler: ObservableObject {
    private var cancellable: AnyCancellable?
    private let decoder: JSONDecoder
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "MessageHandler")

    weak var groupsViewModel: GroupsViewModel?
    weak var groupDetailViewModel: GroupDetailViewModel?
    weak var createGroupViewModel: CreateGroupViewModel?
    weak var locationViewModel: LocationViewModel?
    weak var directChatsViewModel: DirectChatsViewModel?
    weak var directChatViewModel: DirectChatViewModel?
    weak var contactsViewModel: ContactsViewModel?

    /// Needed to decide whether an incoming group message should bump unread
    /// (messages authored by this user never bump).
    var currentUserId: String = ""
    /// Physical device identifier — used by any handler/VM that still needs
    /// to distinguish "this device" (e.g. location-related filtering).
    var currentDeviceId: String = ""

    init(wsClient: WebSocketClient) {
        self.decoder = JSONDecoder()
        self.decoder.keyDecodingStrategy = .convertFromSnakeCase

        self.cancellable = wsClient.$lastReceivedMessage
            .filter { !$0.isEmpty }
            .sink { [weak self] message in
                self?.handleMessage(message)
            }
    }

    private func handleMessage(_ jsonString: String) {
        guard let data = jsonString.data(using: .utf8) else { return }

        do {
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let typeString = json?["type"] as? String,
                  let type = MessageInType(rawValue: typeString),
                  let msgData = json?["data"] else {
                logger.warning("Unknown message format")
                return
            }

            let dataBytes = try JSONSerialization.data(withJSONObject: msgData)

            switch type {
            case .error:
                handleError(dataBytes)
            case .getGroups:
                handleGetGroups(dataBytes)
            case .searchGroups:
                handleSearchGroups(dataBytes)
            case .createGroup:
                handleCreateGroup(dataBytes)
            case .joinGroup:
                handleJoinGroup(dataBytes)
            case .leaveGroup:
                handleLeaveGroup(dataBytes)
            case .groupDevicesLocations:
                handleGroupDevicesLocations(dataBytes)
            case .createGroupMessage:
                handleCreateGroupMessage(dataBytes)
            case .getGroupMessages:
                handleGetGroupMessages(dataBytes)
            case .isPublicIdAvailable:
                handleIsPublicIdAvailable(dataBytes)
            case .getDeviceLocationHistory:
                handleDeviceLocationHistory(dataBytes)
            case .updateDeviceName:
                break
            case .updateUserColor:
                break
            case .persistLocation:
                break
            case .openDirectConversation:
                handleOpenDirectConversation(dataBytes)
            case .getDirectConversations:
                handleGetDirectConversations(dataBytes)
            case .getDirectMessages:
                handleGetDirectMessages(dataBytes)
            case .sendDirectMessage:
                handleSendDirectMessage(dataBytes)
            case .markDirectRead:
                handleMarkDirectRead(dataBytes)
            case .directRead:
                handleDirectRead(dataBytes)
            case .markGroupRead:
                handleMarkGroupRead(dataBytes)
            case .addContact:
                handleAddContact(dataBytes)
            case .removeContact:
                handleRemoveContact(dataBytes)
            case .getContacts:
                handleGetContacts(dataBytes)
            case .setContactLocationHidden:
                handleSetContactLocationHidden(dataBytes)
            case .searchUsers:
                handleSearchUsers(dataBytes)
            case .presence:
                handlePresence(dataBytes)
            case .acceptContactRequest:
                handleAcceptContactRequest(dataBytes)
            case .declineContactRequest:
                handleDeclineContactRequest(dataBytes)
            case .contactRequestReceived:
                handleContactRequestReceived(dataBytes)
            case .contactRequestAccepted:
                handleContactRequestAccepted(dataBytes)
            case .contactLocationHiddenChanged:
                handleContactLocationHiddenChanged(dataBytes)
            case .subscribeDeviceLocation:
                handleSubscribeDeviceLocation(dataBytes)
            case .deviceLocationUpdate:
                handleDeviceLocationUpdate(dataBytes)
            }
        } catch {
            logger.error("Failed to parse message: \(error.localizedDescription)")
        }
    }

    private func handleError(_ data: Data) {
        if let error = try? decoder.decode([String: String].self, from: data),
           let msg = error["error"] {
            logger.error("Server error: \(msg)")
        }
    }

    private func handleGetGroups(_ data: Data) {
        // NB: decoder uses .convertFromSnakeCase, so JSON "is_delta"
        // already arrives as `isDelta` — a custom CodingKeys mapping
        // would race the strategy and fail the decode silently.
        struct Response: Decodable {
            let groups: [GroupDTO]
            let isDelta: Bool
        }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let vm = self?.groupsViewModel else { return }
            if response.isDelta {
                vm.applyGroupsDelta(response.groups)
            } else {
                vm.replaceGroups(response.groups)
            }
        }
    }

    private func handleSearchGroups(_ data: Data) {
        struct Response: Decodable { let groups: [GroupDTO] }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.groupsViewModel?.searchResults = response.groups
        }
    }

    private func handleCreateGroup(_ data: Data) {
        struct Response: Decodable { let group: GroupDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.groupsViewModel?.myGroups.insert(response.group, at: 0)
        }
    }

    private func handleJoinGroup(_ data: Data) {
        // Patch cached search/my-groups lists so re-entering the group from
        // search results doesn't show the Join button again (searchResults
        // isn't rewritten by refreshGroups).
        struct Response: Decodable {
            struct DG: Decodable { let groupId: String }
            let deviceGroup: DG
        }
        let groupId = (try? decoder.decode(Response.self, from: data))?.deviceGroup.groupId
        DispatchQueue.main.async { [weak self] in
            if let gid = groupId {
                self?.groupsViewModel?.markJoined(groupId: gid)
            }
            self?.groupsViewModel?.refreshGroups()
            self?.groupDetailViewModel?.onJoined()
        }
    }

    private func handleLeaveGroup(_ data: Data) {
        struct Response: Decodable { let groupId: String }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.groupsViewModel?.removeGroup(groupId: response.groupId)
        }
    }

    private func handleGroupDevicesLocations(_ data: Data) {
        struct Response: Decodable { let locations: [DeviceLocationDTO] }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.locationViewModel?.groupDevicesLocations = response.locations
        }
    }

    private func handleCreateGroupMessage(_ data: Data) {
        guard let message = try? decoder.decode(GroupMessageDTO.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.groupDetailViewModel?.onMessageReceived(message)
            self.groupsViewModel?.onGroupMessage(message, currentUserId: self.currentUserId)
        }
    }

    private func handleMarkGroupRead(_ data: Data) {
        struct Response: Decodable { let groupId: String; let readAt: String }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.groupsViewModel?.clearUnread(groupId: response.groupId)
        }
    }

    private func handleGetGroupMessages(_ data: Data) {
        struct Response: Decodable { let messages: [GroupMessageDTO] }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.groupDetailViewModel?.applyMessagesPage(response.messages, pageSize: AppConfig.defaultPageSize)
        }
    }

    private func handleDeviceLocationHistory(_ data: Data) {
        struct Response: Decodable { let deviceId: String; let locations: [DeviceLocationDTO] }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let vm = self?.locationViewModel else { return }
            if vm.selectedDeviceId == response.deviceId {
                vm.selectedDeviceHistory = response.locations
            }
        }
    }

    private func handleOpenDirectConversation(_ data: Data) {
        struct Response: Decodable { let conversation: DirectConversationDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.directChatsViewModel?.upsertConversation(response.conversation)
            self?.directChatsViewModel?.pendingOpenedConversation = response.conversation
        }
    }

    private func handleGetDirectConversations(_ data: Data) {
        struct Response: Decodable {
            let conversations: [DirectConversationDTO]
            let isDelta: Bool
        }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let vm = self?.directChatsViewModel else { return }
            if response.isDelta {
                vm.applyDelta(response.conversations)
            } else {
                vm.replaceAll(response.conversations)
            }
        }
    }

    private func handleGetDirectMessages(_ data: Data) {
        struct Response: Decodable { let conversationId: String; let messages: [DirectMessageDTO] }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            if let vm = self?.directChatViewModel, vm.conversation.id == response.conversationId {
                vm.applyMessagesPage(response.messages, pageSize: AppConfig.defaultPageSize)
            }
        }
    }

    private func handleSendDirectMessage(_ data: Data) {
        struct Response: Decodable { let message: DirectMessageDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.directChatViewModel?.onMessageReceived(response.message)
            self?.directChatsViewModel?.onMessageReceived(response.message)
            // Local-evidence presence: if the message arrived from another
            // user, they're demonstrably online even if the server-push
            // `presence` frame hasn't reached us yet.
            if let me = self?.currentUserId,
               response.message.authorUserId != me {
                self?.contactsViewModel?.applyPresence(userId: response.message.authorUserId, online: true)
            }
        }
    }

    private func handlePresence(_ data: Data) {
        struct Response: Decodable { let userId: String; let online: Bool }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.applyPresence(userId: response.userId, online: response.online)
            // Also flip `isOnline` on any live map pins this user owns so
            // the marker dims immediately on disconnect / re-brightens on
            // reconnect. Without this the pill+dot stay lit until the
            // user re-opens the group and triggers a fresh
            // group_devices_locations fetch.
            self?.locationViewModel?.applyPresence(userId: response.userId, online: response.online)
        }
    }

    private func handleMarkDirectRead(_ data: Data) {
        struct Response: Decodable { let conversationId: String; let readAt: String }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.directChatsViewModel?.clearUnread(conversationId: response.conversationId)
        }
    }

    private func handleDirectRead(_ data: Data) {
        struct Response: Decodable { let conversationId: String; let readerUserId: String; let readAt: String }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.directChatViewModel?.onRemoteRead(conversationId: response.conversationId, readAt: response.readAt)
        }
    }

    private func handleGetContacts(_ data: Data) {
        struct Response: Decodable {
            let contacts: [ContactDTO]
            let isDelta: Bool
        }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let vm = self?.contactsViewModel else { return }
            if response.isDelta {
                vm.applyDelta(response.contacts)
            } else {
                vm.replaceAll(response.contacts)
            }
        }
    }

    private func handleAddContact(_ data: Data) {
        struct Response: Decodable { let contact: ContactDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onAddResponse(response.contact)
        }
    }

    private func handleRemoveContact(_ data: Data) {
        struct Response: Decodable { let contactUserId: String }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onRemoveResponse(userId: response.contactUserId)
        }
    }

    private func handleSetContactLocationHidden(_ data: Data) {
        struct Response: Decodable { let contact: ContactDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onAddResponse(response.contact)
        }
    }

    private func handleSearchUsers(_ data: Data) {
        struct Response: Decodable { let query: String?; let users: [UserLiteDTO] }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.applySearchResults(response.users, forQuery: response.query)
        }
    }

    private func handleAcceptContactRequest(_ data: Data) {
        struct Response: Decodable { let contact: ContactDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onAddResponse(response.contact)
        }
    }

    private func handleDeclineContactRequest(_ data: Data) {
        struct Response: Decodable { let contactUserId: String }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onRemoveResponse(userId: response.contactUserId)
        }
    }

    private func handleContactRequestReceived(_ data: Data) {
        struct Response: Decodable { let contact: ContactDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onAddResponse(response.contact)
        }
    }

    private func handleContactRequestAccepted(_ data: Data) {
        struct Response: Decodable { let contact: ContactDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onAddResponse(response.contact)
        }
    }

    /// Server push fired when the *other* side of a contacts pair
    /// toggles their `location_hidden` flag. Upserting the refreshed
    /// ContactDTO replaces the cached row; when they hid from us the
    /// server-masked latest-location fields arrive as null, which
    /// hides "View on Map" immediately. No restart required.
    private func handleContactLocationHiddenChanged(_ data: Data) {
        struct Response: Decodable { let contact: ContactDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.contactsViewModel?.onAddResponse(response.contact)
        }
    }

    // Live per-device location stream. Subscribe ack may carry the
    // freshest point so a pin can snap before the next persist_location
    // fires; device_location_update is the push-on-every-write frame.
    private func handleSubscribeDeviceLocation(_ data: Data) {
        struct Response: Decodable { let deviceId: String; let location: DeviceLocationDTO? }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        guard let loc = response.location else { return }
        DispatchQueue.main.async { [weak self] in
            self?.locationViewModel?.applyLiveLocationUpdate(loc)
            // Focus camera on the FRESH position from the subscribe ack,
            // not the stale ContactDTO snapshot. viewOnMap() deliberately
            // skips navigateToDevice so this is the first real focus.
            if self?.locationViewModel?.trackingDeviceId == loc.deviceId {
                self?.locationViewModel?.navigateToDevice(loc.deviceId)
            }
        }
    }

    private func handleDeviceLocationUpdate(_ data: Data) {
        struct Response: Decodable { let location: DeviceLocationDTO }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.locationViewModel?.applyLiveLocationUpdate(response.location)
        }
    }

    private func handleIsPublicIdAvailable(_ data: Data) {
        struct Response: Decodable { let available: Bool }
        guard let response = try? decoder.decode(Response.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.createGroupViewModel?.publicIdAvailable = response.available
            self?.createGroupViewModel?.isCheckingPublicId = false
        }
    }
}
