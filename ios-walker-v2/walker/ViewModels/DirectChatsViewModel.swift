import Foundation
import Combine

final class DirectChatsViewModel: ObservableObject {
    @Published var conversations: [DirectConversationDTO] = [] {
        didSet { persistCache() }
    }

    /// Set by MessageHandler when an `open_direct_conversation` response
    /// arrives. The view observes this to trigger navigation after the
    /// server has created/returned the conversation row.
    @Published var pendingOpenedConversation: DirectConversationDTO?

    private let messageSender: MessageSender
    private var cancellables = Set<AnyCancellable>()
    private static let cacheKey = "DirectChatsViewModel.conversations.v1"

    init(messageSender: MessageSender) {
        self.messageSender = messageSender
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode([DirectConversationDTO].self, from: data) {
            self.conversations = cached
        }
        // Retry on reconnect so the initial refresh() isn't lost to a WS
        // handshake race (getDirectConversations isn't queueable).
        messageSender.reconnectFlushed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    /// Cache-aware refresh: sends a `since` cursor when we already have
    /// a local list, so the server responds with only changed rows.
    func refresh() {
        let since = conversations.isEmpty ? nil : conversations.map { $0.syncWatermark }.max()
        messageSender.getDirectConversations(since: since)
    }

    func applyDelta(_ delta: [DirectConversationDTO]) {
        var byId: [String: Int] = [:]
        for (i, c) in conversations.enumerated() { byId[c.id] = i }
        var next = conversations
        for c in delta {
            if let idx = byId[c.id] {
                // Server's unread count is authoritative (computed from
                // read_at) — accept it over the local value.
                next[idx] = c
            } else {
                next.append(c)
                byId[c.id] = next.count - 1
            }
        }
        conversations = next.sorted { $0.activityDate > $1.activityDate }
    }

    func replaceAll(_ convs: [DirectConversationDTO]) {
        conversations = convs
    }

    private func persistCache() {
        if let data = try? JSONEncoder().encode(conversations) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }

    func openConversation(with otherUserId: String) {
        messageSender.openDirectConversation(otherUserId: otherUserId)
    }

    func upsertConversation(_ conv: DirectConversationDTO) {
        if let idx = conversations.firstIndex(where: { $0.id == conv.id }) {
            // Preserve unreadCount from the existing row when the
            // server echoes the conversation (open_direct_conversation
            // always returns unread_count=0 by design).
            var merged = conv
            merged.unreadCount = conversations[idx].unreadCount
            conversations[idx] = merged
        } else {
            conversations.insert(conv, at: 0)
        }
    }

    func onMessageReceived(_ msg: DirectMessageDTO) {
        guard let idx = conversations.firstIndex(where: { $0.id == msg.conversationId }) else {
            // New conversation — ask server for the fresh list.
            refresh()
            return
        }
        var conv = conversations[idx]
        conv.lastMessageAt = msg.createdAt
        conv.lastMessagePreview = msg.message
        conv.lastMessageAuthorUserId = msg.authorUserId
        conv.updatedAt = msg.createdAt
        // Bump unread only if the message is incoming.
        if msg.recipientUserId == conv.otherUserId {
            // outgoing — no unread bump
        } else {
            conv.unreadCount += 1
        }
        conversations.remove(at: idx)
        conversations.insert(conv, at: 0)
    }

    func clearUnread(conversationId: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].unreadCount = 0
    }

    var totalUnread: Int {
        conversations.reduce(0) { $0 + $1.unreadCount }
    }
}
