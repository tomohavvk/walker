import Foundation
import Combine
import SwiftUI
import os

private let chatLog = Logger(subsystem: "com.tomohavvk.walker", category: "GroupChat")

// MARK: - Hot-path UI state (isolated from the VM)

/// Per-chat jump-to-bottom pill state. Lives on its own ObservableObject
/// so per-scroll-tick mutations (isAtBottom flip, live unreadCount
/// decrement) only invalidate the small overlay subview that reads
/// them — never the parent chat body with its 500+ row LazyVStack.
final class ChatUnreadBadge: ObservableObject {
    @Published var unreadCount: Int = 0
    @Published var isAtBottom: Bool = true
}

/// Non-observed holder for the ScrollView's currently-anchored id. Used
/// through a manual `Binding` on `.scrollPosition(id:)` — SwiftUI writes
/// the anchored id on every scroll frame; routing through a plain class
/// keeps those writes from invalidating the parent view body.
final class ScrollAnchor {
    var id: String?
    init(id: String? = nil) { self.id = id }
}

/// Distance-from-visual-bottom (in pt) below which the chat is "at
/// bottom". Threshold absorbs keyboard inset, scroll-bounce inertia,
/// and ~one row of slack so a user parked just above the newest row
/// still counts as caught up. See spec §"Detect At Bottom".
let chatAtBottomThreshold: CGFloat = 50

// MARK: - Event-driven reducer

/// Every state mutation goes through `GroupDetailViewModel.handle(_:)`.
/// Dispatchable from any thread via the main-actor hop inside handle;
/// callers don't need to think about ordering.
enum GroupChatEvent {
    /// Server's first `get_group_messages` page landed (or a reconnect
    /// refetch did). Distinct from `olderPageLoaded` because it can
    /// contain newer messages than what we have + it flips the
    /// "server answered" flag used to release the cold-start badge
    /// floor.
    case initialPageLoaded([GroupMessageDTO])
    /// Cursor-paginated older-history page. Always strictly older than
    /// the current oldest loaded message.
    case olderPageLoaded([GroupMessageDTO])
    /// Inbound WS push — either from another user or the server's
    /// echo of our own send (which gets reconciled with any pending
    /// placeholder).
    case incomingMessage(GroupMessageDTO)
    /// Optimistic placeholder inserted by `sendMessage`.
    case placeholderInserted(GroupMessageDTO)
    /// Scroll geometry tick from the view. Pre-computed distance
    /// between the newest row and the viewport's visual bottom.
    case scrollGeometryChanged(distanceFromBottom: CGFloat)
    /// A foreign message row just became visible during active user
    /// scroll — advances the marker through unread so the badge
    /// live-decrements Telegram-style.
    case rowAppearedDuringScroll(GroupMessageDTO)
    /// User tapped the floating jump-to-bottom pill.
    case jumpToBottomTapped
    /// Scroll-phase transitions emitted by `.onScrollPhaseChange`.
    /// `isActive == true` when the user is actively driving scroll
    /// (tracking / interacting / decelerating). We buffer foreign
    /// incoming messages in this window so a mid-scroll
    /// `messages.insert(..., at: 0)` doesn't force a LazyVStack
    /// re-diff on the main thread while layout & scroll physics are
    /// already saturating it — the "freezes when scrolling + new
    /// messages arriving" bug.
    case scrollPhaseChanged(isActive: Bool)
}

// MARK: - View model

final class GroupDetailViewModel: ObservableObject {
    // MARK: Published view-bound state
    @Published var messages: [GroupMessageDTO] = []
    @Published var messageText: String = ""
    @Published var isJoined: Bool
    @Published var hasMoreHistory: Bool = true
    /// True once *some* messages snapshot is available — warm cache
    /// (hydrated in init) or the server's first page landed. View uses
    /// this to gate the initial scroll anchoring.
    @Published var didLoadInitialPage: Bool = false

    // MARK: Hot-path (isolated ObservableObject)
    let badge = ChatUnreadBadge()

    // MARK: Derived (recomputed on every state transition)
    /// Oldest foreign message newer than the marker. View reads this
    /// for initial scroll landing. Non-Published: read at discrete
    /// moments (initial mount, post-initialPageLoaded), no reactive
    /// subscribers.
    private(set) var firstUnreadId: String?
    /// Bumped every time `firstUnreadId` transitions nil → non-nil
    /// (initial landing target became known). View `.task(id:)`
    /// watches this to re-anchor scroll when the server page lands
    /// later than the initial render — the warm-cache-plus-stale-
    /// server case where `didLoadInitialPage` was already true at
    /// mount and wouldn't trigger on its own.
    @Published private(set) var landingTargetVersion: Int = 0

    /// True when the server's `unreadCount` exceeds what we've
    /// derived locally — indicates the cache is stale wrt the
    /// server. View's `onAppear` uses this to decide whether to fire
    /// `loadMessages` on a warm-cache open (without it, a user who
    /// had the chat fully cached + got N new messages while offline
    /// never refetches and lands on the newest cached row instead of
    /// the first unread on the server).
    var cacheAppearsStale: Bool {
        (group.unreadCount ?? 0) > badge.unreadCount
    }

    // MARK: Identity / dependencies
    let group: GroupDTO
    let userId: String
    private let messageSender: MessageSender
    private weak var locationViewModel: LocationViewModel?

    // MARK: Private state
    /// The single source of truth for read state. Everything else is
    /// derived from (messages, marker). Nil = first-ever visit on
    /// this device.
    private var marker: LastReadMarker?

    /// Snapshot of `marker` taken at VM init — i.e. the moment the
    /// user opened this chat. Never mutated. Drives the visual "Unread
    /// messages" separator so it pins at the session-entry boundary
    /// even as `marker` advances (walk-up live decrement, markAtBottom,
    /// new foreign messages arriving at bottom). The separator is the
    /// visual reference point the user cares about while reading —
    /// moving it mid-session is disorienting. Ends when VM deinits
    /// (leave group, switch tab, app kill) — next open takes a fresh
    /// snapshot.
    private let sessionSeparatorMarker: LastReadMarker?
    /// Id of the oldest foreign message with createdAt >
    /// sessionSeparatorMarker.createdAt. Rendered with an "Unread
    /// messages" banner above it. Computed once from cache at init,
    /// re-computed once when the authoritative server page lands
    /// (`separatorFinalized` flips true), then FROZEN for the VM's
    /// lifetime. View observes via `@Published`.
    @Published private(set) var separatorAnchorId: String?
    /// Latches true after `.initialPageLoaded` recomputes the
    /// separator from the merged server page (or in init for fresh
    /// caches). All subsequent state transitions leave
    /// `separatorAnchorId` alone. `@Published` so the view can gate
    /// its opacity-reveal on it — lift the scroll-ready curtain only
    /// after finalize so the user never sees the pre-landing natural
    /// offset (newest at bottom) during the stale-cache window.
    @Published private(set) var separatorFinalized: Bool = false

    #if DEBUG
    /// UI-test-only read-through. Exposed so `GroupDetailView` can
    /// surface it as a hidden accessibility label — no other
    /// mechanism exists to inspect VM state from the XCUITest
    /// bundle (separate process, no `@testable import`).
    var debug_markerMessageId: String? { marker?.messageId }
    #endif
    /// Flipped true by `.initialPageLoaded`. While false and `marker
    /// == nil`, we fall back to the server's `group.unreadCount` so
    /// the badge doesn't under-report before the full unread tail has
    /// been fetched.
    private var serverPageLanded: Bool = false
    /// Actual limit of the most recent `getGroupMessages` request.
    /// `applyMessagesPage` uses it to detect "short page = end of
    /// history" symmetrically with our asks (the caller-supplied
    /// pageSize argument always defaults to 20 and would mis-trip on
    /// a larger initial ask).
    private var lastRequestedLimit: Int = AppConfig.defaultPageSize
    var isLoadingOlder: Bool = false
    /// True while the user is driving scroll (tracking / interacting /
    /// decelerating). Toggled by `.scrollPhaseChanged`. Gates the
    /// foreign-incoming buffer.
    private var isActivelyScrolling: Bool = false
    /// Foreign messages that arrived during an active scroll phase.
    /// Held back from the `messages` array so SwiftUI's LazyVStack
    /// isn't forced into a re-diff mid-scroll. Flushed in one batch
    /// when scroll ends. Cache is still written inline on arrival so
    /// an app kill mid-scroll doesn't lose them.
    private var pendingForeignIncoming: [GroupMessageDTO] = []
    /// Older-history pages that landed while a scroll was active. Same
    /// rationale as `pendingForeignIncoming` — appending 20+ rows to
    /// `messages` during the scroll physics forces a LazyVStack re-diff
    /// of the full id array and produces visible hitching. Drained on
    /// phase → idle. One array of pages (not flattened) so the
    /// `hasMoreHistory` / short-page guard in `appendOlderPage` runs
    /// correctly against each page's actual size.
    private var pendingOlderPages: [[GroupMessageDTO]] = []

    private var locationTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(group: GroupDTO, messageSender: MessageSender, userId: String, locationViewModel: LocationViewModel) {
        self.group = group
        self.userId = userId
        self.messageSender = messageSender
        self.locationViewModel = locationViewModel
        self.isJoined = group.isJoined
        let loadedMarker = ChatReadState.lastReadGroup(group.id)
        self.marker = loadedMarker
        self.sessionSeparatorMarker = loadedMarker
        chatLog.debug("VM INIT groupId=\(group.id, privacy: .public) ptr=\(ObjectIdentifier(self).hashValue)")
        // Synchronous hydrate from CoreData. Offline opens show the
        // cached messages instantly; WS pushes keep the cache current
        // while online, so a redundant fetch on every chat open
        // (which used to stutter scroll by landing right as the user
        // tried to drag) is gated away in the view's `.onAppear`.
        self.messages = messageSender.messageCache.hydrateGroup(groupId: group.id)
        self.didLoadInitialPage = !self.messages.isEmpty
        self.recomputeDerivedState()
        // Best-effort separator anchor from cache. Authoritative
        // value lands after `.initialPageLoaded` (which may pull an
        // older oldest-unread the cache didn't have). Safe to set
        // twice — once here, once on finalize — the view just
        // re-renders the banner against the new row id.
        // Separator landing policy:
        //  - Fresh cache (not stale wrt server): finalize & bump
        //    landing version immediately — one clean scroll to the
        //    authoritative position.
        //  - Stale cache: leave `separatorAnchorId = nil` and
        //    `separatorFinalized = false`. View stays at natural
        //    content offset (newest at visual bottom) until
        //    `.initialPageLoaded` lands, at which point finalize bumps
        //    the version and the view scrolls exactly once to the
        //    authoritative anchor. Prevents the double-scroll jump
        //    where a cache-anchor landing fires, then gets overridden
        //    by the authoritative anchor 300ms later when the server
        //    page arrives with older unread the cache didn't have.
        if !self.cacheAppearsStale {
            self.separatorAnchorId = Self.computeSeparatorAnchor(
                messages: self.messages,
                marker: self.sessionSeparatorMarker,
                userId: userId
            )
            self.separatorFinalized = true
            if self.separatorAnchorId != nil {
                self.landingTargetVersion &+= 1
            }
            chatLog.debug("separator FINALIZED-in-init anchor=\(String((self.separatorAnchorId ?? "nil").prefix(8)), privacy: .public)")
        } else {
            chatLog.debug("separator DEFERRED (cache stale)")
        }
        // badge.isAtBottom starts optimistically true; the view's
        // first scrollGeometry tick corrects it if we landed on
        // firstUnread (not at visual bottom).
        self.badge.isAtBottom = (self.firstUnreadId == nil)
        // Reconnect flush: server's bulk-reply to getGroupMessages
        // purges pending placeholders whose broadcast missed our
        // socket.
        messageSender.reconnectFlushed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.loadMessages() }
            .store(in: &cancellables)
    }

    deinit {
        chatLog.debug("VM DEINIT groupId=\(self.group.id, privacy: .public) ptr=\(ObjectIdentifier(self).hashValue)")
    }

    // MARK: - Reducer

    /// Single entry point for every state mutation. Routing through
    /// one function keeps ordering of side effects (marker advance →
    /// derived recompute → server markGroupRead) in one place instead
    /// of scattered through 6 call-sites. Must be called on the main
    /// thread — all callers (view, MessageHandler adapters) already
    /// are.
    func handle(_ event: GroupChatEvent) {
        switch event {
        case .initialPageLoaded(let page):
            mergeInitialPage(page)
            serverPageLanded = true
            recomputeDerivedState()
            // Sync `badge.isAtBottom` to the landing intent BEFORE the
            // view observes `messages.first?.id` changing. If we're
            // going to scroll to firstUnread (landing above newest),
            // isAtBottom must be false — otherwise the view's
            // `onChange(of: messages.first?.id)` gated on `isAtBottom`
            // would race the `.task(id: didLoadInitialPage)` landing
            // and yank the scroll to newest. Both triggers fire off
            // the same synchronous state update after this handle
            // call returns, so their relative order in SwiftUI is
            // undefined — we must make `onChange` a no-op ahead of
            // time.
            badge.isAtBottom = (firstUnreadId == nil)
            if !didLoadInitialPage { didLoadInitialPage = true }
            // Finalize the session separator against the authoritative
            // merged state, once. After this point the anchor is
            // frozen — live reads, new foreign messages, and marker
            // advances leave it alone so the banner stays visually
            // pinned where the user started reading.
            if !separatorFinalized {
                // Stale-cache path: init deferred computing the
                // separator. Authoritative merged state is now
                // available — compute, finalize, and bump landing
                // version so the view's `.task(id:)` fires its single
                // landing scroll to the correct row.
                separatorAnchorId = Self.computeSeparatorAnchor(
                    messages: messages,
                    marker: sessionSeparatorMarker,
                    userId: userId
                )
                separatorFinalized = true
                if separatorAnchorId != nil {
                    landingTargetVersion &+= 1
                }
                chatLog.debug("separator FINALIZED-on-server anchor=\(String((self.separatorAnchorId ?? "nil").prefix(8)), privacy: .public)")
            }
            reconcileAuthorNames(from: page)

        case .olderPageLoaded(let page):
            // Defer mid-scroll older-page appends. Appending 20 rows to
            // a 600+ element `messages` array while the user is
            // actively dragging forces SwiftUI to re-diff the full
            // ForEach id list on the main thread, which is already
            // saturated by the scroll physics pipeline → visible
            // hitching. Stash and drain on phase idle. hasMoreHistory
            // is NOT flipped here so the view doesn't prematurely
            // decide "end of history" and stop firing loadOlder.
            if isActivelyScrolling {
                pendingOlderPages.append(page)
                return
            }
            appendOlderPage(page)
            // Older-cursor pages add messages strictly older than the
            // marker — derived unread doesn't change, but author-name
            // bindings might need to retcon existing rows.
            reconcileAuthorNames(from: page)

        case .incomingMessage(let msg):
            // Own-send echo: reconcile pending placeholder regardless
            // of scroll phase. It replaces an existing row (no
            // insertion, no ordering change) so SwiftUI diff is cheap
            // and safe to run mid-scroll.
            if reconcilePending(with: msg) { return }
            // Foreign message during active scroll: stash, defer the
            // `messages` mutation and all derived-state work until
            // scroll settles. Cache still writes inline so the msg
            // survives an app kill. Badge count stays stale for the
            // duration of the scroll — user sees it catch up on
            // release (sub-second for typical flings).
            if isActivelyScrolling, msg.authorUserId != userId {
                pendingForeignIncoming.append(msg)
                messageSender.messageCache.upsertGroup([msg], groupId: group.id)
                chatLog.debug("incoming BUFFERED id=\(String(msg.id.prefix(8)), privacy: .public) pending=\(self.pendingForeignIncoming.count) atBottom=\(self.badge.isAtBottom)")
                return
            }
            chatLog.debug("incoming LIVE ptr=\(ObjectIdentifier(self).hashValue) id=\(String(msg.id.prefix(8)), privacy: .public) msgsBefore=\(self.messages.count) atBottom=\(self.badge.isAtBottom) firstUnread=\(self.firstUnreadId.map { String($0.prefix(8)) } ?? "nil", privacy: .public)")
            insertIncoming(msg)
            reconcileAuthorNames(from: [msg])
            // Marker advance decision: at-bottom → mark read
            // immediately so no phantom unread accrues; otherwise
            // leave marker where it is and recompute will bump the
            // derived unread count.
            if badge.isAtBottom, msg.authorUserId != userId {
                advanceMarkerTo(msg)
                messageSender.markGroupRead(groupId: group.id)
            }
            recomputeDerivedState()

        case .placeholderInserted(let msg):
            messages.insert(msg, at: 0)
            messageSender.messageCache.upsertGroup([msg], groupId: group.id)
            // Own pending placeholder never moves unread.

        case .scrollGeometryChanged(let distance):
            let atBottom = distance < chatAtBottomThreshold
            if atBottom, !badge.isAtBottom {
                badge.isAtBottom = true
                markAtBottom()
            } else if !atBottom, badge.isAtBottom {
                badge.isAtBottom = false
            }

        case .rowAppearedDuringScroll(let msg):
            // Live-decrement path as the user walks up through unread.
            // Own sends don't count. Skip rows that aren't strictly
            // newer than the marker (already-seen).
            guard msg.authorUserId != userId else { return }
            guard let d = msg.createdAtDate else { return }
            if let m = marker, d <= m.createdAt { return }
            advanceMarkerTo(msg)
            recomputeDerivedState()

        case .jumpToBottomTapped:
            badge.isAtBottom = true
            markAtBottom()

        case .scrollPhaseChanged(let active):
            if active == isActivelyScrolling { return }
            isActivelyScrolling = active
            // Scroll settled — flush any foreign incoming we held
            // back. Build the new array in a local, assign once,
            // wrapped in an animation-disabling transaction. N tiny
            // `messages.insert(at: 0)` mutations can coalesce badly
            // with SwiftUI's implicit animations and produce a brief
            // horizontal layout hiccup on the LazyVStack (avatar
            // snapping to the edge, losing the 8pt container pad).
            // One assignment + no animation sidesteps it cleanly.
            if !active, !pendingForeignIncoming.isEmpty {
                let batch = pendingForeignIncoming
                pendingForeignIncoming.removeAll()
                var newMessages = messages
                var known = Set(newMessages.map(\.id))
                let sortedAsc = batch.sorted {
                    ($0.createdAtDate ?? .distantPast)
                        < ($1.createdAtDate ?? .distantPast)
                }
                for m in sortedAsc where !known.contains(m.id) {
                    // ASC arrival → insert-at-0 → DESC order in the
                    // final array (last inserted = newest = idx 0).
                    // No re-sort needed.
                    newMessages.insert(m, at: 0)
                    known.insert(m.id)
                }
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    messages = newMessages
                    reconcileAuthorNames(from: batch)
                    if badge.isAtBottom, let newest = sortedAsc.last {
                        advanceMarkerTo(newest)
                        messageSender.markGroupRead(groupId: group.id)
                    }
                    recomputeDerivedState()
                }
            }
            // Drain deferred older-history pages. Processed in arrival
            // order so hasMoreHistory + the short-page guard see each
            // page's real size.
            if !active, !pendingOlderPages.isEmpty {
                let pages = pendingOlderPages
                pendingOlderPages.removeAll()
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    for page in pages {
                        appendOlderPage(page)
                        reconcileAuthorNames(from: page)
                    }
                }
            }
        }
    }

    // MARK: - Session separator

    /// Pure function — finds the oldest foreign message (by createdAt)
    /// strictly newer than `marker`. Nil marker ⇒ first foreign
    /// message in history (everything counts as unread for this
    /// session). Messages array is DESC (newest first), so we scan
    /// reversed to walk oldest → newest and return on first match.
    private static func computeSeparatorAnchor(
        messages: [GroupMessageDTO],
        marker: LastReadMarker?,
        userId: String
    ) -> String? {
        for m in messages.reversed() {
            guard m.authorUserId != userId else { continue }
            guard let d = m.createdAtDate else { continue }
            if let mk = marker {
                if d > mk.createdAt { return m.id }
            } else {
                return m.id
            }
        }
        return nil
    }

    // MARK: - Derived state

    /// Recompute `firstUnreadId` and `badge.unreadCount` from the
    /// authoritative (messages, marker) pair. Single formula, no
    /// branching accumulators. Runs after any state change that
    /// touches either input.
    private func recomputeDerivedState() {
        // Foreign messages are the only ones that count as unread —
        // own sends don't self-notify. `messages` is DESC-ordered
        // (newest first).
        var foreignOldestToNewest: [GroupMessageDTO] = []
        foreignOldestToNewest.reserveCapacity(messages.count)
        for m in messages.reversed() where m.authorUserId != userId {
            foreignOldestToNewest.append(m)
        }
        // Pure derivation: unread = foreign messages with createdAt >
        // marker.createdAt. Nil marker ⇒ "everything foreign is
        // unread" (first-ever visit).
        let unread: [GroupMessageDTO]
        if let m = marker {
            unread = foreignOldestToNewest.filter {
                ($0.createdAtDate ?? .distantPast) > m.createdAt
            }
        } else {
            unread = foreignOldestToNewest
        }
        let localCount = unread.count
        // Cold-start floor: server's count is authoritative while we
        // haven't materialized the full unread tail yet. Once the
        // server's first page lands we trust the local derivation
        // even if it's smaller (e.g. marker was advanced by inline
        // row visibility during the load).
        let serverCount = group.unreadCount ?? 0
        let effective: Int = {
            if marker == nil && !serverPageLanded {
                return max(localCount, serverCount)
            }
            return localCount
        }()
        badge.unreadCount = effective
        // firstUnreadId = oldest unread. If the server count outran
        // what we have loaded, fall back to the oldest loaded foreign.
        let previous = firstUnreadId
        if effective == 0 {
            firstUnreadId = nil
        } else if let oldestUnread = unread.first {
            firstUnreadId = oldestUnread.id
        } else {
            firstUnreadId = foreignOldestToNewest.first?.id
        }
        // `landingTargetVersion` is no longer driven by firstUnreadId
        // changes — landing is gated on the frozen `separatorAnchorId`
        // which gets finalized (and bumps the version) exactly once
        // per session, either in init (fresh cache) or on the first
        // `.initialPageLoaded` (stale cache). Eliminates the
        // double-scroll jump where cache's guess triggered a scroll
        // that server's authoritative anchor then overrode.
        if previous != firstUnreadId {
            chatLog.debug("firstUnreadId \(String((previous ?? "nil").prefix(8)), privacy: .public) -> \(String((self.firstUnreadId ?? "nil").prefix(8)), privacy: .public) unread=\(effective)")
        }
    }

    /// Advance the marker to `message`'s timestamp (monotonic guarded
    /// inside ChatReadState). No recompute here — caller decides when
    /// derived state needs refreshing.
    private func advanceMarkerTo(_ message: GroupMessageDTO) {
        guard let d = message.createdAtDate else { return }
        if let m = marker, d <= m.createdAt { return }
        let next = LastReadMarker(messageId: message.id, createdAt: d)
        marker = next
        ChatReadState.setLastReadGroup(group.id, next)
        chatLog.debug("marker ADVANCE -> \(String(message.id.prefix(8)), privacy: .public)")
    }

    /// User caught up to the newest message — advance marker all the
    /// way, zero derived state, notify server. Only called from the
    /// reducer (scrollGeometryChanged cross / jumpToBottomTapped).
    private func markAtBottom() {
        chatLog.debug("markAtBottom called")
        guard let newest = messages.first else {
            badge.unreadCount = 0
            firstUnreadId = nil
            return
        }
        advanceMarkerTo(newest)
        badge.unreadCount = 0
        firstUnreadId = nil
        messageSender.markGroupRead(groupId: group.id)
    }

    // MARK: - Merges

    private func mergeInitialPage(_ page: [GroupMessageDTO]) {
        // Additive merge keyed by id. Avoids reassigning `messages`
        // when the server's page is a subset of what we already have
        // (reconnect refetch) — SwiftUI skips the LazyVStack re-diff.
        var byId: [String: GroupMessageDTO] = [:]
        byId.reserveCapacity(messages.count + page.count)
        for m in messages { byId[m.id] = m }
        for m in page { byId[m.id] = m }
        // Purge optimistic pendings whose server twin is in this
        // page (bulk replies skip reconcilePending).
        let pendingPurge: [String] = byId.values
            .filter { $0.isPending }
            .compactMap { pending in
                page.contains { !$0.isPending
                    && $0.authorUserId == pending.authorUserId
                    && $0.message == pending.message } ? pending.id : nil
            }
        for pid in pendingPurge { byId.removeValue(forKey: pid) }
        if !pendingPurge.isEmpty {
            messageSender.messageCache.deleteGroup(ids: pendingPurge)
        }
        messages = byId.values.sorted {
            ($0.createdAtDate ?? .distantPast) > ($1.createdAtDate ?? .distantPast)
        }
        // Short-page detection — symmetric with our ask (see
        // lastRequestedLimit docs).
        if page.count < max(AppConfig.defaultPageSize, lastRequestedLimit) {
            hasMoreHistory = false
        }
        messageSender.messageCache.upsertGroup(page, groupId: group.id)
    }

    private func appendOlderPage(_ page: [GroupMessageDTO]) {
        defer { isLoadingOlder = false }
        let known = Set(messages.map { $0.id })
        let fresh = page.filter { !known.contains($0.id) }
        if !fresh.isEmpty {
            messages.append(contentsOf: fresh)
        }
        if page.count < max(AppConfig.defaultPageSize, lastRequestedLimit) {
            hasMoreHistory = false
        }
        messageSender.messageCache.upsertGroup(page, groupId: group.id)
    }

    /// If `msg` is the server echo of our optimistic placeholder,
    /// swap it in place and return true. Match heuristic: own author
    /// + identical text (no clientMsgId round-trip yet).
    private func reconcilePending(with msg: GroupMessageDTO) -> Bool {
        guard msg.authorUserId == userId,
              let idx = messages.firstIndex(where: {
                  $0.isPending && $0.authorUserId == userId && $0.message == msg.message
              }) else { return false }
        let pendingId = messages[idx].id
        messages[idx] = msg
        messageSender.messageCache.reconcilePendingGroup(pendingId: pendingId, with: msg)
        return true
    }

    private func insertIncoming(_ msg: GroupMessageDTO) {
        if !messages.contains(where: { $0.id == msg.id }) {
            messages.insert(msg, at: 0)
        }
        messageSender.messageCache.upsertGroup([msg], groupId: group.id)
    }

    /// A device's display name is global state — retcon historical
    /// rows when a freshly-fetched page carries a new authorName for
    /// a userId we already have messages from. Cache is updated too
    /// so the repaint survives restart.
    private func reconcileAuthorNames(from page: [GroupMessageDTO]) {
        var latest: [String: String?] = [:]
        for m in page { latest[m.authorUserId] = m.authorName }
        guard !latest.isEmpty else { return }
        var mutated = false
        for i in messages.indices {
            if let newName = latest[messages[i].authorUserId],
               messages[i].authorName != newName {
                messages[i].authorName = newName
                mutated = true
            }
        }
        if mutated {
            for (uid, name) in latest {
                messageSender.messageCache.renameGroupAuthor(
                    groupId: group.id, authorUserId: uid, newName: name
                )
            }
        }
    }

    // MARK: - Network / actions

    /// Fetch newest page. Unconditional — caller decides (view gates
    /// on empty cache; reconnectFlushed always fires for pending
    /// reconciliation).
    ///
    /// Initial-page size is `max(pageSize, unreadCount + buffer)` so
    /// that landing-on-firstUnread can anchor to the *actual* oldest
    /// unread rather than the oldest message the server happened to
    /// fit in a 20-row page. Without this, a user with 95 unread
    /// messages lands on msg 81 (the oldest of the newest 20) instead
    /// of msg 6 (the first unread after the marker) — the production
    /// "opens at newest, not last-read" bug. Capped to avoid
    /// pathological multi-thousand-row fetches.
    func loadMessages() {
        let serverUnread = group.unreadCount ?? 0
        let ceiling = AppConfig.groupChatMaxInitialFetch
        let desired = min(ceiling, max(AppConfig.defaultPageSize, serverUnread + 5))
        lastRequestedLimit = desired
        messageSender.getGroupMessages(groupId: group.id, limit: desired)
    }

    func loadOlder() {
        guard hasMoreHistory, !isLoadingOlder,
              let oldest = messages.last?.createdAtDate else { return }
        isLoadingOlder = true
        lastRequestedLimit = AppConfig.defaultPageSize
        messageSender.getGroupMessages(groupId: group.id, before: oldest)
    }

    func sendMessage() {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let placeholder = GroupMessageDTO(
            groupId: group.id,
            authorUserId: userId,
            authorName: nil,
            message: text,
            createdAt: f.string(from: Date()),
            isPending: true
        )
        handle(.placeholderInserted(placeholder))
        messageSender.createGroupMessage(groupId: group.id, message: text)
        messageText = ""
    }

    func joinGroup() { messageSender.joinGroup(groupId: group.id) }
    func leaveGroup() { messageSender.leaveGroup(groupId: group.id) }

    func onJoined() {
        isJoined = true
        loadMessages()
        startLocationPolling()
    }

    func startLocationPolling() {
        fetchLocations()
        locationTimer = Timer.scheduledTimer(
            withTimeInterval: AppConfig.locationPollingInterval,
            repeats: true
        ) { [weak self] _ in self?.fetchLocations() }
    }

    func stopLocationPolling() {
        locationTimer?.invalidate()
        locationTimer = nil
    }

    private func fetchLocations() {
        messageSender.fetchGroupDevicesLocations(groupId: group.id)
        if let selectedId = locationViewModel?.selectedDeviceId {
            messageSender.getDeviceLocationHistory(deviceId: selectedId)
        }
    }

    // MARK: - MessageHandler adapters
    //
    // Thin wrappers translating external "push" callbacks into reducer
    // events. Keeps MessageHandler's existing call-sites unchanged.

    func applyMessagesPage(_ page: [GroupMessageDTO], pageSize _: Int) {
        if isLoadingOlder {
            handle(.olderPageLoaded(page))
        } else {
            handle(.initialPageLoaded(page))
        }
    }

    func onMessageReceived(_ msg: GroupMessageDTO) {
        guard msg.groupId == group.id else { return }
        handle(.incomingMessage(msg))
    }
}
