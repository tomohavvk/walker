import Foundation
import Combine
import os

final class MessageSender {
    private let wsClient: WebSocketClient
    private let encoder: JSONEncoder
    private let queue = OutgoingQueue()
    private var cancellables = Set<AnyCancellable>()
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "MessageSender")

    /// CoreData-backed offline message cache. Exposed so VMs can hydrate
    /// at init and persist optimistic sends without extra plumbing.
    let messageCache: MessageCacheRepository

    /// Fires right after the offline queue has been drained on a reconnect.
    /// VMs subscribe to re-fetch the current page so bulk replies can purge
    /// pending placeholders whose server echo won't arrive via WS broadcast
    /// (server-side "createDirectMessage" response isn't re-delivered to the
    /// sender's own socket).
    private let reconnectFlushedSubject = PassthroughSubject<Void, Never>()
    var reconnectFlushed: AnyPublisher<Void, Never> { reconnectFlushedSubject.eraseToAnyPublisher() }

    /// Live snapshot of the WS connection. Exposed so non-message-queue
    /// clients (e.g. the location recorder that persists to CoreData
    /// first and ships only when online) can gate sends without having
    /// to hold a reference to the underlying WebSocketClient.
    var isConnected: Bool { wsClient.isConnected }

    /// Publisher that mirrors the underlying socket's connected flag with
    /// `removeDuplicates()` so every subscriber sees edges only. Useful
    /// for triggering a CoreData-backed unsynced-rows flush on reconnect.
    var connectionState: AnyPublisher<Bool, Never> {
        wsClient.$isConnected.removeDuplicates().eraseToAnyPublisher()
    }

    init(wsClient: WebSocketClient, messageCache: MessageCacheRepository) {
        self.wsClient = wsClient
        self.messageCache = messageCache
        self.encoder = JSONEncoder()
        self.encoder.keyEncodingStrategy = .convertToSnakeCase

        // Drain the offline queue on every false→true transition of the
        // socket. We attach the sink before wsClient.connect() is called
        // (see WalkerApp), so the first real connect triggers the flush.
        wsClient.$isConnected
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in self?.flushQueue() }
            .store(in: &cancellables)
    }

    private func flushQueue() {
        queue.flush { [weak self] frame in
            self?.wsClient.send(frame)
        }
        reconnectFlushedSubject.send(())
    }

    func sendDeviceLocation(_ locations: [LocationDTO]) {
        send(OutgoingMessage(type: .persistLocation, data: LocationPersistData(locations: locations)))
    }

    func createGroup(id: String, name: String, isPublic: Bool, publicId: String?, description: String?) {
        send(OutgoingMessage(type: .createGroup, data: CreateGroupData(
            id: id, name: name, isPublic: isPublic, publicId: publicId, description: description
        )))
    }

    func joinGroup(groupId: String) {
        send(OutgoingMessage(type: .joinGroup, data: JoinGroupData(groupId: groupId)))
    }

    /// Remove the caller from a group membership. Server echoes
    /// `leave_group` with the group id; the handler drops the row from
    /// `GroupsViewModel.myGroups` and flips `isJoined` back to false on
    /// any matching search-result row so "Join" reappears next time.
    func leaveGroup(groupId: String) {
        send(OutgoingMessage(type: .leaveGroup, data: LeaveGroupData(groupId: groupId)))
    }

    func getGroups(limit: Int = AppConfig.defaultPageSize, offset: Int = 0, since: Date? = nil) {
        send(OutgoingMessage(type: .getGroups, data: GetGroupsData(limit: limit, offset: offset, since: formatCursor(since))))
    }

    func searchGroups(filter: String, limit: Int = AppConfig.defaultPageSize, offset: Int = 0) {
        send(OutgoingMessage(type: .searchGroups, data: SearchGroupsData(filter: filter, limit: limit, offset: offset)))
    }

    func fetchGroupDevicesLocations(groupId: String) {
        send(OutgoingMessage(type: .groupDevicesLocations, data: GroupDevicesLocationsData(groupId: groupId)))
    }

    func createGroupMessage(groupId: String, message: String) {
        send(OutgoingMessage(type: .createGroupMessage, data: CreateGroupMessageData(groupId: groupId, message: message)))
    }

    func getGroupMessages(groupId: String, limit: Int = AppConfig.defaultPageSize, offset: Int = 0, before: Date? = nil) {
        send(OutgoingMessage(type: .getGroupMessages, data: GetGroupMessagesData(
            groupId: groupId, limit: limit, offset: offset, before: formatCursor(before)
        )))
    }

    func checkPublicIdAvailability(publicId: String) {
        send(OutgoingMessage(type: .isPublicIdAvailable, data: IsPublicIdAvailableData(publicId: publicId)))
    }

    func updateDeviceName(name: String) {
        send(OutgoingMessage(type: .updateDeviceName, data: UpdateDeviceNameData(name: name)))
    }

    func updateUserColor(color: String) {
        send(OutgoingMessage(type: .updateUserColor, data: UpdateUserColorData(color: color)))
    }

    func getDeviceLocationHistory(deviceId: String, limit: Int = 200) {
        send(OutgoingMessage(type: .getDeviceLocationHistory, data: GetDeviceLocationHistoryData(deviceId: deviceId, limit: limit)))
    }

    func openDirectConversation(otherUserId: String) {
        send(OutgoingMessage(type: .openDirectConversation, data: OpenDirectConversationData(otherUserId: otherUserId)))
    }

    func getDirectConversations(limit: Int = AppConfig.defaultPageSize, offset: Int = 0, since: Date? = nil) {
        send(OutgoingMessage(type: .getDirectConversations, data: GetDirectConversationsData(
            limit: limit, offset: offset, since: formatCursor(since)
        )))
    }

    func getDirectMessages(conversationId: String, limit: Int = AppConfig.defaultPageSize, offset: Int = 0, before: Date? = nil) {
        send(OutgoingMessage(type: .getDirectMessages, data: GetDirectMessagesData(
            conversationId: conversationId, limit: limit, offset: offset, before: formatCursor(before)
        )))
    }

    /// Shared RFC3339 + fractional-seconds formatter for cursor/since
    /// params. Matches the server's time.Time JSON layout so `<`
    /// comparisons don't lose precision at second boundaries.
    private func formatCursor(_ date: Date?) -> String? {
        guard let date = date else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    func sendDirectMessage(conversationId: String, message: String) {
        send(OutgoingMessage(type: .sendDirectMessage, data: SendDirectMessageData(conversationId: conversationId, message: message)))
    }

    func markDirectRead(conversationId: String) {
        send(OutgoingMessage(type: .markDirectRead, data: MarkDirectReadData(conversationId: conversationId)))
    }

    func markGroupRead(groupId: String) {
        send(OutgoingMessage(type: .markGroupRead, data: MarkGroupReadData(groupId: groupId)))
    }

    func addContact(username: String) {
        send(OutgoingMessage(type: .addContact, data: AddContactData(username: username)))
    }

    /// userId-addressed contact request — used by UI flows that only
    /// know the target's userId (group avatar tap, future QR flow). The
    /// server response reuses `add_contact` type, so MessageHandler
    /// doesn't need a separate arm.
    func addContactByUserId(userId: String) {
        send(OutgoingMessage(type: .addContactByUserId, data: AddContactByUserIdData(userId: userId)))
    }

    func removeContact(contactUserId: String) {
        send(OutgoingMessage(type: .removeContact, data: RemoveContactData(contactUserId: contactUserId)))
    }

    func getContacts(limit: Int = AppConfig.defaultPageSize, offset: Int = 0, since: Date? = nil) {
        send(OutgoingMessage(type: .getContacts, data: GetContactsData(limit: limit, offset: offset, since: formatCursor(since))))
    }

    func setContactLocationHidden(contactUserId: String, hidden: Bool) {
        send(OutgoingMessage(type: .setContactLocationHidden, data: SetContactLocationHiddenData(contactUserId: contactUserId, hidden: hidden)))
    }

    func searchUsers(query: String, limit: Int = AppConfig.defaultPageSize, offset: Int = 0) {
        send(OutgoingMessage(type: .searchUsers, data: SearchUsersData(query: query, limit: limit, offset: offset)))
    }

    func acceptContactRequest(contactUserId: String) {
        send(OutgoingMessage(type: .acceptContactRequest, data: AcceptContactRequestData(contactUserId: contactUserId)))
    }

    func declineContactRequest(contactUserId: String) {
        send(OutgoingMessage(type: .declineContactRequest, data: DeclineContactRequestData(contactUserId: contactUserId)))
    }

    /// Open a live server push stream for one device's location updates.
    /// Every subsequent persist_location from that device fans a
    /// `device_location_update` frame back; the initial ack also carries
    /// the current latest point so the pin can snap to the freshest
    /// coords without a separate history query.
    func subscribeDeviceLocation(deviceId: String) {
        send(OutgoingMessage(type: .subscribeDeviceLocation,
                             data: SubscribeDeviceLocationData(deviceId: deviceId)))
    }

    /// Tear down a previously-opened device-location subscription. Safe
    /// to call even when the server doesn't have a matching entry.
    func unsubscribeDeviceLocation(deviceId: String) {
        send(OutgoingMessage(type: .unsubscribeDeviceLocation,
                             data: UnsubscribeDeviceLocationData(deviceId: deviceId)))
    }

    private func send<T: Encodable>(_ message: OutgoingMessage<T>) {
        do {
            let data = try encoder.encode(message)
            guard let jsonString = String(data: data, encoding: .utf8) else { return }
            if wsClient.isConnected {
                wsClient.send(jsonString)
            } else if Self.isQueueable(message.type) {
                queue.enqueue(jsonString)
            } else {
                // Read-only queries and telemetry: caller will retry the
                // next time the relevant screen opens / next location tick.
                logger.debug("dropping transient \(message.type.rawValue) while offline")
            }
        } catch {
            logger.error("Failed to encode message: \(error.localizedDescription)")
        }
    }

    /// Whitelist of user-intent message types that survive disconnects.
    /// Telemetry (location pings) and read-only queries are intentionally
    /// dropped when offline — replaying a stale getGroups or an obsolete
    /// GPS point just wastes a round-trip / produces misleading data.
    private static func isQueueable(_ type: MessageOutType) -> Bool {
        switch type {
        case .createGroup, .joinGroup, .leaveGroup, .createGroupMessage,
             .sendDirectMessage, .markDirectRead, .markGroupRead,
             .updateDeviceName, .updateUserColor, .openDirectConversation,
             .addContact, .addContactByUserId, .removeContact,
             .setContactLocationHidden,
             .acceptContactRequest, .declineContactRequest:
            return true
        case .persistLocation, .groupDevicesLocations, .getGroupMessages,
             .getGroups, .searchGroups, .isPublicIdAvailable,
             .getDeviceLocationHistory, .getDirectConversations,
             .getDirectMessages, .getContacts, .searchUsers,
             .subscribeDeviceLocation, .unsubscribeDeviceLocation:
            // Subscription state is per-socket on the server (cleared on
            // disconnect). Callers re-issue subscribe on reconnect via
            // the MessageSender.reconnectFlushed publisher — there's
            // nothing useful to replay here.
            return false
        }
    }
}
