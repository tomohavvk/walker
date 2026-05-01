import SwiftUI
import Combine
import os

private let chatViewLog = Logger(subsystem: "com.tomohavvk.walker", category: "GroupChatView")

struct GroupDetailView: View {
    let group: GroupDTO
    let messageSender: MessageSender
    let messageHandler: MessageHandler
    let locationViewModel: LocationViewModel
    @ObservedObject var contactsViewModel: ContactsViewModel
    @ObservedObject var directChatsViewModel: DirectChatsViewModel
    let userId: String
    let deviceId: String
    var onBack: () -> Void
    var onNavigateToDevice: (String) -> Void
    @Binding var expanded: Bool

    @StateObject private var viewModel: GroupDetailViewModel
    @StateObject private var keyboard = KeyboardObserver()
    @FocusState private var inputFocused: Bool
    @State private var expandedByFocus = false

    /// True once the user has dragged the scrollview themselves. Stops
    /// per-row `rowAppearedDuringScroll` events from firing during
    /// initial viewport population (before user has actually read
    /// anything).
    @State private var userScrolled: Bool = false
    /// Opacity gate that covers the one-frame window between first
    /// paint and the `proxy.scrollTo(firstUnread)` landing. Lifts
    /// after the initial scroll commits.
    @State private var scrollReady: Bool = false
    /// Non-observed holder fed into `.scrollPosition(id:)` so SwiftUI
    /// auto-compensates contentOffset when an incoming message
    /// prepends at DESC index 0 — keeps the reader's current row
    /// stable instead of sliding down.
    @State private var scrollAnchor: ScrollAnchor = ScrollAnchor()

    @State private var presentedContactSheet: ContactDetailTarget? = nil
    @State private var presentingProfile: Bool = false

    init(group: GroupDTO, messageSender: MessageSender, messageHandler: MessageHandler, locationViewModel: LocationViewModel, contactsViewModel: ContactsViewModel, directChatsViewModel: DirectChatsViewModel, userId: String, deviceId: String, expanded: Binding<Bool>, onBack: @escaping () -> Void, onNavigateToDevice: @escaping (String) -> Void) {
        self.group = group
        self.messageSender = messageSender
        self.messageHandler = messageHandler
        self.locationViewModel = locationViewModel
        self.contactsViewModel = contactsViewModel
        self.directChatsViewModel = directChatsViewModel
        self.userId = userId
        self.deviceId = deviceId
        self._expanded = expanded
        self.onBack = onBack
        self.onNavigateToDevice = onNavigateToDevice
        // NB: pass the VM construction INLINE so StateObject's
        // `@autoclosure` wraps it and only evaluates on first mount.
        // A local `let vm = GroupDetailViewModel(...)` evaluates eagerly
        // on every `GroupDetailView.init` — and init re-runs on every
        // parent re-render (groupsVM's debounced unread-mirror write
        // fires a @Published on each incoming message → GroupsSheetView
        // body → this init). With eager allocation each re-render
        // hydrates CoreData, reads ChatReadState, runs
        // recomputeDerivedState, then the whole VM is discarded by
        // StateObject. Inlining defers the cost to exactly one init
        // per true view identity.
        self._viewModel = StateObject(wrappedValue: GroupDetailViewModel(
            group: group,
            messageSender: messageSender,
            userId: userId,
            locationViewModel: locationViewModel
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            #if DEBUG
            // Hidden debug panel surfaced ONLY when WALKER_UITEST=1.
            // Lets the XCUITest bundle inspect VM state (marker id,
            // derived firstUnread) through accessibility labels, since
            // the test process can't import the app module. Zero-sized
            // + allowsHitTesting(false) so it doesn't affect layout or
            // user interactions.
            if ProcessInfo.processInfo.environment["WALKER_UITEST"] == "1" {
                VStack(spacing: 0) {
                    Text(viewModel.debug_markerMessageId ?? "nil")
                        .accessibilityIdentifier("debug.marker.messageId")
                    Text(viewModel.firstUnreadId ?? "nil")
                        .accessibilityIdentifier("debug.firstUnreadId")
                    Text("\(viewModel.messages.count)")
                        .accessibilityIdentifier("debug.messages.count")
                    Text("\(viewModel.badge.unreadCount)")
                        .accessibilityIdentifier("debug.badge.unreadCount")
                    Text(viewModel.badge.isAtBottom ? "1" : "0")
                        .accessibilityIdentifier("debug.badge.isAtBottom")
                }
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
            }
            #endif
            header

            Theme.separator.frame(height: 0.5)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        // Flipped-scrollview layout (see CLAUDE.md for
                        // the full rationale). DESC-ordered messages
                        // iterated directly; each cell un-flipped so
                        // text reads upright while the whole
                        // ScrollView is flipped on Y so finger-drag-
                        // down naturally reveals older history.
                        ForEach(Array(viewModel.messages.enumerated()), id: \.element.id) { idx, message in
                            // Double-flip trick: declaration order
                            // inside a cell reads top-to-bottom
                            // visually. Putting `UnreadSeparator`
                            // first lands it visually above the
                            // MessageBubble — exactly where we want
                            // the "Unread messages" banner relative
                            // to the first unread row.
                            VStack(spacing: 6) {
                                if message.id == viewModel.separatorAnchorId {
                                    UnreadSeparator()
                                        .accessibilityIdentifier("chat.unreadSeparator")
                                }
                                MessageBubble(
                                    message: message,
                                    isCurrentUser: message.authorUserId == userId,
                                    onAvatarTap: {
                                        presentedContactSheet = makeContactTarget(
                                            forUserId: message.authorUserId,
                                            fallbackName: message.authorName
                                        )
                                    }
                                )
                            }
                            .padding(.horizontal, 8)
                            .id(message.id)
                            .accessibilityIdentifier("chat.message.\(message.id)")
                            .scaleEffect(x: 1, y: -1)
                            .onAppear {
                                // Prefetch older history when any row
                                // within the trailing `prefetchThreshold`
                                // enters the buffer. `messages` is DESC,
                                // so higher `idx` = older. Firing only
                                // on idx == count-1 (the previous trigger)
                                // meant the user had to scroll to the
                                // very end before the next page started
                                // loading — visible stall every 20-30
                                // rows. A healthy buffer triggers the
                                // fetch well before the viewport reaches
                                // the end so by the time the user needs
                                // the next page it's already merged.
                                // `loadOlder` itself is idempotent (gated
                                // on !isLoadingOlder + hasMoreHistory)
                                // so multiple rows tripping the threshold
                                // coalesce into one request.
                                let count = viewModel.messages.count
                                if idx >= count - AppConfig.prefetchThreshold {
                                    viewModel.loadOlder()
                                }
                                // Live-decrement badge as user walks
                                // up through unread. Gate on
                                // `userScrolled` so initial viewport
                                // population doesn't silently mark
                                // everything read.
                                if userScrolled {
                                    viewModel.handle(.rowAppearedDuringScroll(message))
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, 12)
                }
                .scaleEffect(x: 1, y: -1)
                // .scrollPosition(id:) does two jobs here:
                //   1. Stable reader position: when a new message
                //      prepends at DESC index 0, SwiftUI offsets
                //      content so the anchored row stays visually in
                //      place (no "current message slides down" bug).
                //   2. Initial landing: the `.task` below calls
                //      proxy.scrollTo(firstUnreadId, anchor: .bottom)
                //      — `.bottom` pre-flip = visual top post-flip.
                //
                // Routed through a non-observed class so SwiftUI's
                // per-frame writeback during scrolling doesn't
                // invalidate this view's body. See ScrollAnchor docs.
                .scrollPosition(
                    id: Binding(
                        get: { scrollAnchor.id },
                        set: { newId in
                            // Binding writeback gate: accept SwiftUI's
                            // writes ONLY after the user has started
                            // scrolling. Pre-scroll, SwiftUI's scroll-
                            // physics tick writes whatever id it
                            // currently considers "anchored" during
                            // initial settling / incoming-message
                            // diff — that value races our manual
                            // `scrollAnchor.id = separator` write from
                            // `.task` and silently clobbers it with a
                            // neighbouring id. Next parent re-render
                            // (e.g. bot sends a message every 5s →
                            // groupsVM mirror writeback → body re-run)
                            // re-applies `.scrollPosition(id:)` with
                            // the clobbered id, SwiftUI re-aligns to
                            // that row's bottomLeading corner →
                            // visible jump. Dropping writes until the
                            // user takes over keeps our manual anchor
                            // authoritative through incoming-message
                            // churn.
                            guard userScrolled else { return }
                            if scrollAnchor.id != newId {
                                chatViewLog.debug("anchor.id \(String((scrollAnchor.id ?? "nil").prefix(8)), privacy: .public) -> \(String((newId ?? "nil").prefix(8)), privacy: .public)")
                            }
                            scrollAnchor.id = newId
                        }
                    ),
                    // `.bottomLeading` instead of `.bottom` — avoids a
                    // one-frame horizontal shift on insert. With `.bottom`
                    // (UnitPoint x=0.5), SwiftUI reanchors using the
                    // center of the new content; combined with the Y-axis
                    // `.scaleEffect(x:1,y:-1)` flip, that center-anchor
                    // computation momentarily offsets the ScrollView by
                    // the row's horizontal padding, yanking the LazyVStack
                    // leftward (avatar slams against the screen edge).
                    // Leading-anchored (x=0) insertion keeps the leading
                    // edge stable, which is what the eye cares about.
                    anchor: .bottomLeading
                )
                // Threshold-based at-bottom detection. In the flipped
                // ScrollView, `contentOffset.y` measures how far the
                // user has scrolled *away from* the newest message
                // (natural mount = offset 0 = newest at visual
                // bottom). The VM reducer compares against a 50pt
                // threshold (see chatAtBottomThreshold) that absorbs
                // keyboard inset, bounce inertia, and ~one row of
                // slack so parking just above newest still counts as
                // caught up.
                // Scroll-phase gate: while the user is actively
                // driving scroll (dragging or decelerating), foreign
                // incoming messages are buffered in the VM instead of
                // being inserted into `messages` live — a mid-scroll
                // `insert(at: 0)` forces a LazyVStack re-diff on the
                // main thread that the scroll physics / layout pipeline
                // is already saturating, producing a visible freeze.
                // `.animating` (our own programmatic scrollTo) is
                // treated as inactive so it doesn't block buffering
                // unnecessarily.
                .onScrollPhaseChange { _, newPhase in
                    let active = (newPhase == .tracking
                                  || newPhase == .interacting
                                  || newPhase == .decelerating)
                    viewModel.handle(.scrollPhaseChanged(isActive: active))
                }
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    max(0, geo.contentOffset.y)
                } action: { _, distance in
                    // Gate on `userScrolled`: VM init already computed
                    // the correct `badge.isAtBottom` from the derived
                    // `firstUnreadId`. We trust that until the user
                    // actually touches the scroll. Otherwise the mount-
                    // time geometry tick (at natural offset 0 BEFORE
                    // proxy.scrollTo(firstUnreadId) renders) would cross
                    // the at-bottom threshold, fire markAtBottom,
                    // advance the marker to newest, and nil out
                    // firstUnreadId — so the chat would open at newest
                    // instead of at first-unread. Scroll-position
                    // landing via `.task` is best-effort and its
                    // rendering timing is not guaranteed to precede
                    // geometry ticks, so we don't depend on it here.
                    guard userScrolled else { return }
                    viewModel.handle(.scrollGeometryChanged(distanceFromBottom: distance))
                }
                .opacity(scrollReady ? 1 : 0)
                .task(id: LandingKey(
                    didLoadInitialPage: viewModel.didLoadInitialPage,
                    landingTargetVersion: viewModel.landingTargetVersion
                )) {
                    // Initial / post-server landing. Fires on:
                    //  • mount (warm cache or cold — didLoadInitialPage
                    //    flip or initial value);
                    //  • `landingTargetVersion` bump, i.e. firstUnreadId
                    //    transitioned nil → non-nil because the server
                    //    page landed after the initial sync hydrate had
                    //    already parked the view at the newest cached
                    //    row. Reproduces the warm-cache bug where the
                    //    user opened the chat while offline / after a
                    //    relaunch and the stale cache showed no unread.
                    // Guarded on `!userScrolled` so a reader who has
                    // already scrolled doesn't get yanked.
                    // Landing target = `separatorAnchorId` (frozen —
                    // set exactly once per session, either in VM init
                    // for fresh cache or on the first server page for
                    // stale cache). No fallback to `firstUnreadId`:
                    // it's mutable and fires a second scroll when the
                    // authoritative state shifts it. If the anchor is
                    // still nil it means we're waiting for server
                    // confirmation — let the ScrollView rest at its
                    // natural offset (newest at visual bottom) for
                    // the tens-of-ms window until finalize fires.
                    let target = viewModel.separatorAnchorId
                    chatViewLog.debug("LandingKey.task fired didLoad=\(viewModel.didLoadInitialPage) target=\(String((target ?? "nil").prefix(8)), privacy: .public) userScrolled=\(userScrolled) version=\(viewModel.landingTargetVersion)")
                    if viewModel.didLoadInitialPage,
                       let target = target,
                       !userScrolled {
                        chatViewLog.debug("LandingKey.task SCROLL to=\(String(target.prefix(8)), privacy: .public)")
                        // Manual write into the non-observed anchor so
                        // the `.scrollPosition(id:)` binding reflects
                        // reality. Without this, scrollAnchor.id stays
                        // whatever it was (typically nil) and any later
                        // body re-render re-applies `.scrollPosition(id:
                        // nil, anchor: .bottomLeading)` — which with no
                        // pinned id lets SwiftUI re-align content to
                        // the leading-bottom corner → visible jump when
                        // the parent view re-renders (e.g. groupsVM
                        // debounced badge mirror on incoming messages).
                        // Same pattern as scrollToBottom(proxy:).
                        scrollAnchor.id = target
                        proxy.scrollTo(target, anchor: .bottom)
                    }
                    await Task.yield()
                    // Opacity gate: lift only once we've either
                    //   (a) actually scrolled to a target, or
                    //   (b) confirmed no scroll is needed —
                    //       separator is finalized AND resolved to
                    //       nil (all caught up; natural offset 0 =
                    //       newest at visual bottom is the right
                    //       position), or
                    //   (c) the user started scrolling themselves
                    //       (their gesture wins, don't keep the
                    //       screen black).
                    // Without this, the stale-cache path lifts
                    // opacity on the first `.task` fire (target=nil,
                    // separator DEFERRED), showing the user newest-
                    // at-bottom for ~300ms until the server page
                    // lands — then scroll jumps up through N rows
                    // to the real separator. Holding the gate closed
                    // until finalize means the jump happens behind
                    // the opacity=0 curtain.
                    let scrolled = viewModel.didLoadInitialPage
                        && viewModel.separatorAnchorId != nil
                        && !userScrolled
                    let allRead = viewModel.separatorFinalized
                        && viewModel.separatorAnchorId == nil
                    if !scrollReady, (scrolled || allRead || userScrolled) {
                        scrollReady = true
                    }
                }
                // Fallback timer for the offline / slow-server case.
                // If the stale-cache path never finalizes (WS down,
                // request dropped), the opacity gate above would hang
                // on the first blank render forever. After 2s lift it
                // unconditionally — user sees cache's natural offset
                // (newest at bottom), worst case they scroll up
                // themselves.
                .task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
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
                // Auto-scroll only when the user is already at the
                // bottom — matches spec §"New Messages Handling".
                // When scrolled up reading history, the jump-to-
                // bottom pill's badge is the right signal, not a yank.
                .onChange(of: viewModel.messages.first?.id) { oldId, newestId in
                    chatViewLog.debug("messages.first.id \(String((oldId ?? "nil").prefix(8)), privacy: .public) -> \(String((newestId ?? "nil").prefix(8)), privacy: .public) atBottom=\(viewModel.badge.isAtBottom) userScrolled=\(userScrolled)")
                    guard viewModel.badge.isAtBottom, let newestId else { return }
                    chatViewLog.debug("auto-scroll to newest \(String(newestId.prefix(8)), privacy: .public)")
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(newestId, anchor: .top)
                    }
                }
                .onChange(of: viewModel.badge.isAtBottom) { old, new in
                    chatViewLog.debug("badge.isAtBottom \(old) -> \(new)")
                }
                .overlay(alignment: .bottomTrailing) {
                    JumpToBottomOverlay(
                        badge: viewModel.badge,
                        groupsViewModel: messageHandler.groupsViewModel,
                        groupId: group.id,
                        onTap: {
                            // Pill tap counts as "user took over" — any
                            // later initial-landing re-anchor must stay
                            // its hand.
                            userScrolled = true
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
            messageHandler.groupDetailViewModel = viewModel
            messageHandler.groupsViewModel?.openGroupId = group.id
            // Cache-first: only fetch when we have nothing to show.
            // WS pushes keep a warm cache current, so an unconditional
            // fetch on every open lands a re-diff right as the user
            // tries to scroll (the "бачу повідомлення але не можу
            // скролити" freeze).
            if viewModel.messages.isEmpty || viewModel.cacheAppearsStale {
                viewModel.loadMessages()
            }
            if viewModel.isJoined {
                viewModel.startLocationPolling()
            }
        }
        .onDisappear {
            // Flush the final badge value onto the groups-list cache
            // immediately on exit. JumpToBottomOverlay debounces the
            // live mirror at 200ms, so a fast exit could leave one
            // pending write uncommitted.
            if let gvm = messageHandler.groupsViewModel,
               let idx = gvm.myGroups.firstIndex(where: { $0.id == group.id }),
               gvm.myGroups[idx].unreadCount != viewModel.badge.unreadCount {
                gvm.myGroups[idx].unreadCount = viewModel.badge.unreadCount
            }
            viewModel.stopLocationPolling()
            messageHandler.groupDetailViewModel = nil
            if messageHandler.groupsViewModel?.openGroupId == group.id {
                messageHandler.groupsViewModel?.openGroupId = nil
            }
            locationViewModel.groupDevicesLocations = []
            locationViewModel.deselectDevice()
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
        .fullScreenCover(isPresented: $presentingProfile) {
            GroupProfileView(
                group: group,
                onLeaveConfirmed: {
                    viewModel.leaveGroup()
                    onBack()
                },
                onDismiss: { presentingProfile = false }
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

            Button { presentingProfile = true } label: {
                Text(group.name)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            Button { presentingProfile = true } label: {
                ZStack {
                    Circle()
                        .fill(Theme.groupIconBackground)
                        .frame(width: 34, height: 34)
                    Image(systemName: "person.3.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.groupIcon)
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
            if viewModel.isJoined {
                HStack(spacing: 10) {
                    TextField("Message...", text: $viewModel.messageText)
                        .focused($inputFocused)
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Theme.backgroundInput)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .accessibilityIdentifier("chat.input")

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
                    .accessibilityIdentifier("chat.send")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.background)
            } else {
                Button {
                    viewModel.joinGroup()
                } label: {
                    Text("Join Group")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Theme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Theme.background)
            }
        }
    }

    // MARK: - Helpers

    private func makeContactTarget(forUserId uid: String, fallbackName: String?) -> ContactDetailTarget {
        if let existing = contactsViewModel.contacts.first(where: { $0.userId == uid }) {
            return .contact(existing)
        }
        let loc = locationViewModel.groupDevicesLocations.first(where: { $0.userId == uid })
        let name = fallbackName ?? loc?.deviceName ?? String(uid.prefix(8))
        let color = loc?.deviceColor ?? ""
        return .user(UserLiteDTO(userId: uid, username: String(uid.prefix(8)), name: name, color: color))
    }

    private var bottomSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?
            .safeAreaInsets.bottom ?? 0
    }

    /// Flipped layout: `anchor: .top` pre-flip = visual bottom after
    /// flip. Target is the newest message (DESC idx 0).
    ///
    /// Also writes `scrollAnchor.id` manually because `proxy.scrollTo`
    /// is an imperative scroll that does NOT propagate through the
    /// `.scrollPosition(id:)` binding. Without this, the binding still
    /// holds the PREVIOUS anchor (e.g. firstUnreadId from the initial
    /// landing); any subsequent body re-render re-applies
    /// `.scrollPosition(id: oldId, anchor: .bottom)` and snaps scroll
    /// back to where we started — the "pill scrolls down then bounces
    /// back" bug.
    private func scrollToBottom(proxy: ScrollViewProxy) {
        guard let newestId = viewModel.messages.first?.id else { return }
        scrollAnchor.id = newestId
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(newestId, anchor: .top)
        }
    }
}

/// Composite id for the initial-landing `.task(id:)`. Hashable so
/// SwiftUI can diff it. We want the task body to re-run when EITHER
/// `didLoadInitialPage` flips (cold-cache server page arrived) OR
/// `landingTargetVersion` bumps (warm cache had no unread but server
/// page later produced a non-nil firstUnreadId).
private struct LandingKey: Hashable {
    let didLoadInitialPage: Bool
    let landingTargetVersion: Int
}


// MARK: - Jump-to-bottom overlay

/// Telegram-style floating pill. Observes `ChatUnreadBadge` directly so
/// live-decrementing unread count re-renders only this 40x40 subview —
/// never the parent chat body with its 500+ row ForEach.
///
/// Also owns the debounced mirror to `GroupsViewModel.myGroups` so the
/// groups-list badge tracks without triggering the parent's
/// `didSet { persistCache() }` UserDefaults write per tick.
private struct JumpToBottomOverlay: View {
    @ObservedObject var badge: ChatUnreadBadge
    let groupsViewModel: GroupsViewModel?
    let groupId: String
    let onTap: () -> Void

    @State private var mirrorTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            // Show pill when user is scrolled up OR there's still
            // unread to walk through (covers the "all unread fit on
            // screen with newest" edge case).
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
                                .accessibilityIdentifier("chat.jumpToBottom.badge")
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
                .transition(.opacity)
                .accessibilityIdentifier("chat.jumpToBottom")
            }
        }
        .animation(.easeInOut(duration: 0.18), value: badge.isAtBottom)
        .animation(.easeInOut(duration: 0.18), value: badge.unreadCount)
        .onChange(of: badge.unreadCount) { _, newCount in
            mirrorTask?.cancel()
            mirrorTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                if let gvm = groupsViewModel,
                   let idx = gvm.myGroups.firstIndex(where: { $0.id == groupId }),
                   gvm.myGroups[idx].unreadCount != newCount {
                    gvm.myGroups[idx].unreadCount = newCount
                }
            }
        }
    }
}

// MARK: - Unread separator

/// "Unread messages" banner rendered above the oldest unread message
/// at session start. Frozen for the VM's lifetime — does not chase the
/// marker as the user reads. See `GroupDetailViewModel.separatorAnchorId`.
private struct UnreadSeparator: View {
    var body: some View {
        HStack(spacing: 8) {
            Theme.separator.frame(height: 0.5)
            Text("Unread messages")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Theme.backgroundInput)
                .clipShape(Capsule())
            Theme.separator.frame(height: 0.5)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Message bubble

struct MessageBubble: View {
    let message: GroupMessageDTO
    let isCurrentUser: Bool
    var onAvatarTap: (() -> Void)? = nil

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

            if !isCurrentUser {
                ZStack {
                    Circle()
                        .fill(Theme.groupIconBackground)
                        .frame(width: 30, height: 30)

                    Text(String((message.authorName ?? message.authorUserId).prefix(1)).uppercased())
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.textAccent)
                }
                .onTapGesture { onAvatarTap?() }
            }

            VStack(alignment: isCurrentUser ? .trailing : .leading, spacing: 2) {
                if !isCurrentUser {
                    Text(message.authorName ?? String(message.authorUserId.prefix(8)))
                        .font(.caption2)
                        .foregroundStyle(Theme.textAccent)
                        .padding(.leading, 4)
                }

                HStack(alignment: .bottom, spacing: 6) {
                    Text(message.message)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(timeLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textPrimary.opacity(0.55))
                        .padding(.bottom, 1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(isCurrentUser ? Theme.bubbleOutgoing : Theme.bubbleIncoming)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .opacity(message.isPending ? 0.55 : 1.0)
            }

            if !isCurrentUser { Spacer(minLength: 60) }
        }
    }
}
