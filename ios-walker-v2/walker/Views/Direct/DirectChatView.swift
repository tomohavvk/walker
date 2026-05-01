import SwiftUI

struct DirectChatView: View {
    let conversation: DirectConversationDTO
    let messageSender: MessageSender
    let messageHandler: MessageHandler
    @ObservedObject var contactsViewModel: ContactsViewModel
    @ObservedObject var directChatsViewModel: DirectChatsViewModel
    let locationViewModel: LocationViewModel
    let userId: String
    var onBack: () -> Void
    @Binding var expanded: Bool

    @StateObject private var viewModel: DirectChatViewModel
    @StateObject private var keyboard = KeyboardObserver()
    @FocusState private var inputFocused: Bool
    @State private var expandedByFocus = false
    @State private var userScrolled: Bool = false
    @State private var scrollReady: Bool = false
    @State private var scrollAnchor: ScrollAnchor = ScrollAnchor()
    @State private var presentedContactSheet: ContactDetailTarget? = nil

    init(conversation: DirectConversationDTO,
         messageSender: MessageSender,
         messageHandler: MessageHandler,
         contactsViewModel: ContactsViewModel,
         directChatsViewModel: DirectChatsViewModel,
         locationViewModel: LocationViewModel,
         userId: String,
         expanded: Binding<Bool>,
         onBack: @escaping () -> Void) {
        self.conversation = conversation
        self.messageSender = messageSender
        self.messageHandler = messageHandler
        self.contactsViewModel = contactsViewModel
        self.directChatsViewModel = directChatsViewModel
        self.locationViewModel = locationViewModel
        self.userId = userId
        self._expanded = expanded
        self.onBack = onBack
        self._viewModel = StateObject(wrappedValue: DirectChatViewModel(
            conversation: conversation,
            userId: userId,
            messageSender: messageSender
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Theme.separator.frame(height: 0.5)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        // Flipped-scrollview layout (see GroupDetailView / CLAUDE.md).
                        ForEach(viewModel.messages, id: \.id) { message in
                            DirectMessageBubble(
                                message: message,
                                isCurrentUser: message.authorUserId == userId
                            )
                            .id(message.id)
                            .scaleEffect(x: 1, y: -1)
                            .onAppear {
                                if message.id == viewModel.messages.last?.id {
                                    viewModel.loadOlder()
                                }
                                if userScrolled {
                                    viewModel.handle(.rowAppearedDuringScroll(message))
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 12)
                }
                .scaleEffect(x: 1, y: -1)
                .scrollPosition(
                    id: Binding(
                        get: { scrollAnchor.id },
                        set: { scrollAnchor.id = $0 }
                    ),
                    anchor: .bottom
                )
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    max(0, geo.contentOffset.y)
                } action: { _, distance in
                    // See GroupDetailView — trust VM init's isAtBottom
                    // (derived from firstUnreadId) until the user
                    // actually scrolls. proxy.scrollTo's render timing
                    // is not guaranteed to precede the first geometry
                    // tick, so gating on scrollReady alone was racy.
                    guard userScrolled else { return }
                    viewModel.handle(.scrollGeometryChanged(distanceFromBottom: distance))
                }
                .opacity(scrollReady ? 1 : 0)
                .task(id: viewModel.didLoadInitialPage) {
                    if viewModel.didLoadInitialPage,
                       let target = viewModel.firstUnreadId,
                       !userScrolled {
                        proxy.scrollTo(target, anchor: .bottom)
                    }
                    await Task.yield()
                    if !scrollReady { scrollReady = true }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { _ in userScrolled = true }
                )
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: inputFocused) {
                    if inputFocused && !expanded {
                        expandedByFocus = true
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            expanded = true
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            scrollToBottom(proxy: proxy)
                        }
                    } else if inputFocused {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            scrollToBottom(proxy: proxy)
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    if expandedByFocus { expandedByFocus = false; return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        scrollToBottom(proxy: proxy)
                    }
                }
                .onChange(of: viewModel.messages.first?.id) { _, newestId in
                    guard viewModel.badge.isAtBottom, let newestId else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(newestId, anchor: .top)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    DirectJumpToBottomOverlay(
                        badge: viewModel.badge,
                        directChatsViewModel: directChatsViewModel,
                        conversationId: conversation.id,
                        onTap: {
                            scrollToBottom(proxy: proxy)
                            viewModel.handle(.jumpToBottomTapped)
                        }
                    )
                }
            }
            .background(Theme.background)

            inputArea
                .padding(.bottom, max(0, keyboard.height - bottomSafeInset))
        }
        .background(Theme.background)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onAppear {
            messageHandler.directChatViewModel = viewModel
            // Cache-first open: WS pushes keep the warm cache current,
            // so only hit the server when we have nothing to show.
            if viewModel.messages.isEmpty {
                viewModel.loadMessages()
            }
        }
        .onDisappear {
            // Flush final badge count onto the conversations list on
            // exit (DirectJumpToBottomOverlay debounces the live
            // mirror at 200ms; a fast exit could otherwise leave a
            // stale count).
            if let idx = directChatsViewModel.conversations.firstIndex(where: { $0.id == conversation.id }),
               directChatsViewModel.conversations[idx].unreadCount != viewModel.badge.unreadCount {
                directChatsViewModel.conversations[idx].unreadCount = viewModel.badge.unreadCount
            }
            messageHandler.directChatViewModel = nil
        }
        .fullScreenCover(item: $presentedContactSheet) { target in
            ContactDetailSheet(
                target: target,
                contactsViewModel: contactsViewModel,
                messageSender: messageSender,
                locationViewModel: locationViewModel,
                directChatsViewModel: directChatsViewModel,
                sheetExpanded: $expanded,
                onDismiss: { presentedContactSheet = nil }
            )
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 10) {
            Button { onBack() } label: {
                Image(systemName: "chevron.left")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            Button { presentedContactSheet = makeContactTarget() } label: {
                Text(conversation.otherUserName)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            Button { presentedContactSheet = makeContactTarget() } label: {
                ZStack {
                    Circle()
                        .fill(avatarColor)
                        .frame(width: 34, height: 34)
                    Text(String(conversation.otherUserName.prefix(1)).uppercased())
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.background)
    }

    // MARK: - Input

    @ViewBuilder
    private var inputArea: some View {
        VStack(spacing: 0) {
            Theme.separator.frame(height: 0.5)
            HStack(spacing: 10) {
                TextField("Message...", text: $viewModel.messageText)
                    .focused($inputFocused)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.backgroundInput)
                    .clipShape(RoundedRectangle(cornerRadius: 20))

                Button {
                    viewModel.sendMessage()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(
                            viewModel.messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Theme.textSecondary
                                : Theme.accent
                        )
                }
                .disabled(viewModel.messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.background)
        }
    }

    // MARK: - Helpers

    private func makeContactTarget() -> ContactDetailTarget {
        if let existing = contactsViewModel.contacts.first(where: { $0.userId == conversation.otherUserId }) {
            return .contact(existing)
        }
        return .user(UserLiteDTO(
            userId: conversation.otherUserId,
            username: String(conversation.otherUserId.prefix(8)),
            name: conversation.otherUserName,
            color: conversation.otherUserColor
        ))
    }

    private var bottomSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?
            .safeAreaInsets.bottom ?? 0
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        guard let newestId = viewModel.messages.first?.id else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(newestId, anchor: .top)
        }
    }

    private var avatarColor: Color {
        var s = conversation.otherUserColor.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return Theme.groupIconBackground }
        return Color(
            red: Double((v >> 16) & 0xff) / 255.0,
            green: Double((v >> 8) & 0xff) / 255.0,
            blue: Double(v & 0xff) / 255.0
        )
    }
}

// MARK: - Jump-to-bottom overlay (direct)

/// Mirror of the group-chat overlay, observing the same isolated
/// `ChatUnreadBadge`. Debounced mirror flushes to
/// `DirectChatsViewModel.conversations[i].unreadCount` so the list
/// badge tracks without triggering the parent's
/// `didSet { persistCache() }` UserDefaults write per scroll tick.
private struct DirectJumpToBottomOverlay: View {
    @ObservedObject var badge: ChatUnreadBadge
    let directChatsViewModel: DirectChatsViewModel
    let conversationId: String
    let onTap: () -> Void

    @State private var mirrorTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            if !badge.isAtBottom || badge.unreadCount > 0 {
                Button(action: onTap) {
                    ZStack(alignment: .topTrailing) {
                        ZStack {
                            Circle()
                                .fill(Theme.background)
                                .shadow(color: .black.opacity(0.2), radius: 4, x: 0, y: 2)
                            Circle()
                                .stroke(Theme.separator, lineWidth: 0.5)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                        }
                        .frame(width: 42, height: 42)

                        if badge.unreadCount > 0 {
                            Text(badge.unreadCount > 99 ? "99+" : "\(badge.unreadCount)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .frame(minWidth: 18)
                                .background(Theme.accent)
                                .clipShape(Capsule())
                                .offset(x: 4, y: -4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: badge.isAtBottom)
        .animation(.easeInOut(duration: 0.18), value: badge.unreadCount)
        .onChange(of: badge.unreadCount) { _, newCount in
            mirrorTask?.cancel()
            mirrorTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                if let idx = directChatsViewModel.conversations.firstIndex(where: { $0.id == conversationId }),
                   directChatsViewModel.conversations[idx].unreadCount != newCount {
                    directChatsViewModel.conversations[idx].unreadCount = newCount
                }
            }
        }
    }
}

// MARK: - Message bubble

private struct DirectMessageBubble: View {
    let message: DirectMessageDTO
    let isCurrentUser: Bool

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f
    }()

    private var timeLabel: String {
        guard let d = message.createdAtDate else { return "" }
        return Self.timeFormatter.string(from: d)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isCurrentUser { Spacer(minLength: 60) }

            HStack(alignment: .bottom, spacing: 6) {
                Text(message.message)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                metaRow
                    .padding(.bottom, 1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isCurrentUser ? Theme.bubbleOutgoing : Theme.bubbleIncoming)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .opacity(message.isPending ? 0.55 : 1.0)

            if !isCurrentUser { Spacer(minLength: 60) }
        }
    }

    @ViewBuilder
    private var metaRow: some View {
        HStack(spacing: 3) {
            Text(timeLabel)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textPrimary.opacity(0.55))

            if isCurrentUser {
                Image(systemName: message.isPending ? "clock" : "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        message.readAt != nil
                            ? Theme.accent
                            : Theme.textPrimary.opacity(0.55)
                    )
            }
        }
    }
}
