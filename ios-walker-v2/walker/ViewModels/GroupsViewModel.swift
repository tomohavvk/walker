import Foundation
import Combine

final class GroupsViewModel: ObservableObject {
    @Published var myGroups: [GroupDTO] = [] {
        didSet { persistCache() }
    }
    @Published var searchResults: [GroupDTO] = []
    @Published var searchText: String = ""
    @Published var isSearching: Bool = false

    /// Id of the group currently visible in the detail view. Incoming
    /// broadcasts for this group don't bump the unread count — the user is
    /// already reading them.
    var openGroupId: String?

    private let messageSender: MessageSender
    private var cancellables = Set<AnyCancellable>()
    private static let cacheKey = "GroupsViewModel.myGroups.v1"

    var groupsToShow: [GroupDTO] {
        if isSearching {
            return searchResults
        }
        // `myGroups` is kept sorted at mutation time (see applyGroupsDelta,
        // replaceGroups, onGroupMessage). Doing the sort in a computed
        // property instead produced a SwiftUI `List` reorder bug: when the
        // underlying @Published array was mutated via subscript but the
        // sorted view was computed, List sometimes skipped the reorder
        // animation and kept stale visual order until a full rebuild
        // (i.e. until the next app launch). Mirrors the Direct chats
        // pattern which maintains order via explicit remove/insert.
        return myGroups
    }

    var totalUnread: Int {
        myGroups.reduce(0) { $0 + ($1.unreadCount ?? 0) }
    }

    init(messageSender: MessageSender) {
        self.messageSender = messageSender
        // Hydrate from disk before any network call so the list renders
        // instantly on app launch; the subsequent delta sync will top it
        // up from the server.
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode([GroupDTO].self, from: data) {
            self.myGroups = cached
        }

        // Initial refreshGroups from ContentView.onAppear may fire before
        // the WS handshake completes — getGroups isn't queueable, so it'd
        // just get dropped. Retry on every reconnect (including the first).
        messageSender.reconnectFlushed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshGroups() }
            .store(in: &cancellables)

        $searchText
            .debounce(for: .seconds(AppConfig.searchDebounceInterval), scheduler: RunLoop.main)
            .removeDuplicates()
            .sink { [weak self] text in
                guard let self = self else { return }
                if text.isEmpty {
                    self.isSearching = false
                    self.searchResults = []
                } else {
                    self.isSearching = true
                    self.messageSender.searchGroups(filter: text)
                }
            }
            .store(in: &cancellables)
    }

    /// Pulls groups from the server. If we already have a cache the call
    /// becomes a delta sync (only rows with activity strictly newer than
    /// our watermark come back), which keeps per-reconnect and foreground
    /// refresh cost near zero.
    func refreshGroups() {
        let since = myGroups.isEmpty ? nil : myGroups.map { $0.syncWatermark }.max()
        messageSender.getGroups(since: since)
    }

    /// Merge an incoming delta into the local cache. Server guarantees
    /// these are only changed rows — upsert by id; keep everything else.
    /// Re-sorts at the end so the `groupsToShow` invariant (sorted by
    /// activityDate DESC) holds after a delta that bumped existing rows'
    /// last_message_at.
    func applyGroupsDelta(_ delta: [GroupDTO]) {
        var byId: [String: Int] = [:]
        for (i, g) in myGroups.enumerated() { byId[g.id] = i }
        var next = myGroups
        for g in delta {
            if let idx = byId[g.id] {
                // Preserve locally-stored unread count if server didn't
                // override it (server computes unread against our
                // last_read_at, so generally we do trust it).
                next[idx] = g
            } else {
                next.append(g)
                byId[g.id] = next.count - 1
            }
        }
        next.sort { $0.activityDate > $1.activityDate }
        myGroups = next
    }

    /// Server returns rows already ordered by activity DESC, but we sort
    /// defensively in case that contract ever weakens.
    func replaceGroups(_ groups: [GroupDTO]) {
        myGroups = groups.sorted { $0.activityDate > $1.activityDate }
    }

    private func persistCache() {
        if let data = try? JSONEncoder().encode(myGroups) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }

    func markJoined(groupId: String) {
        if let idx = searchResults.firstIndex(where: { $0.id == groupId }) {
            searchResults[idx].isJoined = true
        }
        if let idx = myGroups.firstIndex(where: { $0.id == groupId }) {
            myGroups[idx].isJoined = true
        }
    }

    /// Apply a server-confirmed leave: drop the row from the user's group
    /// list and flip `isJoined` back on any search-result copy so the
    /// "Join" CTA reappears if the same public group is searched again.
    func removeGroup(groupId: String) {
        myGroups.removeAll { $0.id == groupId }
        if let idx = searchResults.firstIndex(where: { $0.id == groupId }) {
            searchResults[idx].isJoined = false
        }
        if openGroupId == groupId { openGroupId = nil }
    }

    /// A new group message arrived via broadcast. Update preview + bump
    /// unread unless the user is actively reading that group. Explicitly
    /// moves the row to index 0 (same pattern as DirectChatsViewModel) —
    /// relying on a computed-property sort over a subscript-mutated
    /// @Published array doesn't reliably trigger SwiftUI List reorder
    /// (the list kept stale order until app relaunch).
    func onGroupMessage(_ msg: GroupMessageDTO, currentUserId: String) {
        guard let idx = myGroups.firstIndex(where: { $0.id == msg.groupId }) else { return }
        var g = myGroups[idx]
        g.lastMessageAt = msg.createdAt
        g.lastMessagePreview = msg.message
        g.lastMessageAuthorUserId = msg.authorUserId
        g.lastMessageAuthorName = msg.authorName
        if msg.authorUserId != currentUserId && openGroupId != msg.groupId {
            g.unreadCount = (g.unreadCount ?? 0) + 1
        }
        myGroups.remove(at: idx)
        myGroups.insert(g, at: 0)
    }

    /// The user just opened a group — clear the local unread counter so the
    /// badge disappears immediately without waiting for the server round-trip.
    func clearUnread(groupId: String) {
        if let idx = myGroups.firstIndex(where: { $0.id == groupId }) {
            myGroups[idx].unreadCount = 0
        }
    }
}
