import Foundation
import Combine

// MARK: - Reducer event

/// Mirror of GroupChatEvent for the 1:1 direct chat. Same shape so
/// reasoning transfers: every state mutation funnels through
/// `handle(_:)`.
enum DirectChatEvent {
    case initialPageLoaded([DirectMessageDTO])
    case olderPageLoaded([DirectMessageDTO])
    case incomingMessage(DirectMessageDTO)
    case placeholderInserted(DirectMessageDTO)
    case scrollGeometryChanged(distanceFromBottom: CGFloat)
    case rowAppearedDuringScroll(DirectMessageDTO)
    case jumpToBottomTapped
    /// Remote participant opened the conversation on their end;
    /// server echoed the read timestamp so we can flip outgoing
    /// bubbles from "sent" to "read".
    case remoteRead(conversationId: String, readAt: String)
}

// MARK: - View model

final class DirectChatViewModel: ObservableObject {
    @Published var messages: [DirectMessageDTO] = []
    @Published var messageText: String = ""
    @Published var hasMoreHistory: Bool = true
    @Published var didLoadInitialPage: Bool = false

    let badge = ChatUnreadBadge()
    private(set) var firstUnreadId: String?

    let conversation: DirectConversationDTO
    let userId: String
    private let messageSender: MessageSender

    private var marker: LastReadMarker?
    private var serverPageLanded: Bool = false
    private var lastRequestedLimit: Int = AppConfig.defaultPageSize
    var isLoadingOlder: Bool = false
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(conversation: DirectConversationDTO, userId: String, messageSender: MessageSender) {
        self.conversation = conversation
        self.userId = userId
        self.messageSender = messageSender
        self.marker = ChatReadState.lastReadDirect(conversation.id)
        self.messages = messageSender.messageCache.hydrateDirect(conversationId: conversation.id)
        self.didLoadInitialPage = !self.messages.isEmpty
        self.recomputeDerivedState()
        self.badge.isAtBottom = (self.firstUnreadId == nil)
        messageSender.reconnectFlushed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.loadMessages() }
            .store(in: &cancellables)
    }

    // MARK: - Reducer

    /// See GroupDetailViewModel.handle for the full rationale.
    func handle(_ event: DirectChatEvent) {
        switch event {
        case .initialPageLoaded(let page):
            mergeInitialPage(page)
            serverPageLanded = true
            if !didLoadInitialPage { didLoadInitialPage = true }
            recomputeDerivedState()

        case .olderPageLoaded(let page):
            appendOlderPage(page)

        case .incomingMessage(let msg):
            if reconcilePending(with: msg) { return }
            insertIncoming(msg)
            // Only foreign (recipient == me) messages move unread.
            let isForeign = msg.recipientUserId == userId
            if badge.isAtBottom, isForeign {
                advanceMarkerTo(msg)
                messageSender.markDirectRead(conversationId: conversation.id)
            }
            recomputeDerivedState()

        case .placeholderInserted(let msg):
            messages.insert(msg, at: 0)
            messageSender.messageCache.upsertDirect([msg], conversationId: conversation.id)

        case .scrollGeometryChanged(let distance):
            let atBottom = distance < chatAtBottomThreshold
            if atBottom, !badge.isAtBottom {
                badge.isAtBottom = true
                markAtBottom()
            } else if !atBottom, badge.isAtBottom {
                badge.isAtBottom = false
            }

        case .rowAppearedDuringScroll(let msg):
            guard msg.recipientUserId == userId else { return }
            guard let d = msg.createdAtDate else { return }
            if let m = marker, d <= m.createdAt { return }
            advanceMarkerTo(msg)
            recomputeDerivedState()

        case .jumpToBottomTapped:
            badge.isAtBottom = true
            markAtBottom()

        case .remoteRead(let convId, let readAt):
            guard convId == conversation.id else { return }
            for i in messages.indices where messages[i].authorUserId == userId && messages[i].readAt == nil {
                messages[i].readAt = readAt
            }
            messageSender.messageCache.markDirectRead(
                conversationId: convId, readAt: readAt, authorUserId: userId
            )
        }
    }

    // MARK: - Derived

    private func recomputeDerivedState() {
        var foreignOldestToNewest: [DirectMessageDTO] = []
        foreignOldestToNewest.reserveCapacity(messages.count)
        // Foreign = recipient is me (i.e. author is the other user).
        for m in messages.reversed() where m.recipientUserId == userId {
            foreignOldestToNewest.append(m)
        }
        let unread: [DirectMessageDTO]
        if let m = marker {
            unread = foreignOldestToNewest.filter {
                ($0.createdAtDate ?? .distantPast) > m.createdAt
            }
        } else {
            unread = foreignOldestToNewest
        }
        let serverCount = conversation.unreadCount
        let localCount = unread.count
        let effective: Int = {
            if marker == nil && !serverPageLanded {
                return max(localCount, serverCount)
            }
            return localCount
        }()
        badge.unreadCount = effective
        if effective == 0 {
            firstUnreadId = nil
        } else if let oldestUnread = unread.first {
            firstUnreadId = oldestUnread.id
        } else {
            firstUnreadId = foreignOldestToNewest.first?.id
        }
    }

    private func advanceMarkerTo(_ message: DirectMessageDTO) {
        guard let d = message.createdAtDate else { return }
        if let m = marker, d <= m.createdAt { return }
        let next = LastReadMarker(messageId: message.id, createdAt: d)
        marker = next
        ChatReadState.setLastReadDirect(conversation.id, next)
    }

    private func markAtBottom() {
        guard let newest = messages.first else {
            badge.unreadCount = 0
            firstUnreadId = nil
            return
        }
        advanceMarkerTo(newest)
        badge.unreadCount = 0
        firstUnreadId = nil
        messageSender.markDirectRead(conversationId: conversation.id)
    }

    // MARK: - Merges

    private func mergeInitialPage(_ page: [DirectMessageDTO]) {
        let existingIds = Set(messages.map { $0.id })
        let pendingPurge: [String] = messages.compactMap { m in
            guard m.isPending else { return nil }
            let reconciled = page.contains {
                !$0.isPending
                    && $0.authorUserId == m.authorUserId
                    && $0.recipientUserId == m.recipientUserId
                    && $0.message == m.message
            }
            return reconciled ? m.id : nil
        }
        let toInsert = page.filter { !$0.isPending && !existingIds.contains($0.id) }

        if !pendingPurge.isEmpty || !toInsert.isEmpty {
            var merged = messages
            if !pendingPurge.isEmpty {
                let purge = Set(pendingPurge)
                merged.removeAll { purge.contains($0.id) }
                messageSender.messageCache.deleteDirect(ids: pendingPurge)
            }
            if !toInsert.isEmpty {
                merged.append(contentsOf: toInsert)
                merged.sort {
                    ($0.createdAtDate ?? .distantPast) > ($1.createdAtDate ?? .distantPast)
                }
            }
            messages = merged
        }
        if page.count < max(AppConfig.defaultPageSize, lastRequestedLimit) {
            hasMoreHistory = false
        }
        messageSender.messageCache.upsertDirect(page, conversationId: conversation.id)
    }

    private func appendOlderPage(_ page: [DirectMessageDTO]) {
        defer { isLoadingOlder = false }
        let known = Set(messages.map { $0.id })
        let fresh = page.filter { !known.contains($0.id) }
        if !fresh.isEmpty {
            messages.append(contentsOf: fresh)
        }
        if page.count < max(AppConfig.defaultPageSize, lastRequestedLimit) {
            hasMoreHistory = false
        }
        messageSender.messageCache.upsertDirect(page, conversationId: conversation.id)
    }

    private func reconcilePending(with msg: DirectMessageDTO) -> Bool {
        guard msg.authorUserId == userId,
              let idx = messages.firstIndex(where: {
                  $0.isPending
                      && $0.authorUserId == userId
                      && $0.message == msg.message
              }) else { return false }
        let pendingId = messages[idx].id
        messages[idx] = msg
        messageSender.messageCache.reconcilePendingDirect(pendingId: pendingId, with: msg)
        return true
    }

    private func insertIncoming(_ msg: DirectMessageDTO) {
        if !messages.contains(where: { $0.id == msg.id }) {
            messages.insert(msg, at: 0)
        }
        messageSender.messageCache.upsertDirect([msg], conversationId: conversation.id)
    }

    // MARK: - Network / actions

    func loadMessages() {
        lastRequestedLimit = AppConfig.defaultPageSize
        messageSender.getDirectMessages(conversationId: conversation.id, limit: lastRequestedLimit)
    }

    func loadOlder() {
        guard hasMoreHistory, !isLoadingOlder,
              let oldest = messages.last?.createdAtDate else { return }
        isLoadingOlder = true
        lastRequestedLimit = AppConfig.defaultPageSize
        messageSender.getDirectMessages(conversationId: conversation.id, before: oldest)
    }

    func sendMessage() {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let placeholder = DirectMessageDTO(
            id: "pending-\(UUID().uuidString)",
            conversationId: conversation.id,
            authorUserId: userId,
            recipientUserId: conversation.otherUserId,
            message: text,
            createdAt: f.string(from: Date()),
            readAt: nil,
            isPending: true
        )
        handle(.placeholderInserted(placeholder))
        messageSender.sendDirectMessage(conversationId: conversation.id, message: text)
        messageText = ""
    }

    // MARK: - MessageHandler adapters

    func applyMessagesPage(_ page: [DirectMessageDTO], pageSize _: Int) {
        if isLoadingOlder {
            handle(.olderPageLoaded(page))
        } else {
            handle(.initialPageLoaded(page))
        }
    }

    func onMessageReceived(_ msg: DirectMessageDTO) {
        guard msg.conversationId == conversation.id else { return }
        handle(.incomingMessage(msg))
    }

    func onRemoteRead(conversationId: String, readAt: String) {
        handle(.remoteRead(conversationId: conversationId, readAt: readAt))
    }
}
