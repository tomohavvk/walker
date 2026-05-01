import Foundation
import Combine

final class ContactsViewModel: ObservableObject {
    @Published var contacts: [ContactDTO] = [] {
        didSet { persistCache() }
    }

    /// Per-userId timestamp captured locally when we observe an
    /// online→offline presence edge. `ContactDTO.latestLocationAt` only
    /// reflects the last *persisted GPS ping*, which lags actual
    /// presence whenever the contact is stationary (distance filter
    /// dropping sub-5m moves) or paused location updates. Without this
    /// overlay, a contact who just closed the app while sitting at a
    /// desk shows "last seen 13m ago" the instant they go offline —
    /// stale and confusing. When the edge is fresher than
    /// `latestLocationAt`, UI helpers below prefer this stamp so the
    /// user sees "just now" right after the disconnect.
    @Published private(set) var lastSeenAt: [String: Date] = [:]

    /// Current active search query (trimmed, lowercased). Empty means no
    /// active search — list falls back to plain contacts.
    @Published var searchQuery: String = ""
    /// Latest server-side search results. Filtered to exclude existing
    /// contacts at render time in the View.
    @Published var searchResults: [UserLiteDTO] = []
    /// True while the last page returned fewer rows than requested — no
    /// further `loadMoreSearchResults` calls fire.
    @Published private(set) var searchExhausted: Bool = false
    /// True between the moment a page request is sent and its echo arrives.
    /// Prevents duplicate loadMore while scrolling fast.
    @Published private(set) var isSearchLoading: Bool = false
    /// Offset of the next page to request.
    private var searchOffset: Int = 0
    private let searchPageSize: Int = AppConfig.defaultPageSize

    private let messageSender: MessageSender
    private var cancellables = Set<AnyCancellable>()
    private static let cacheKey = "ContactsViewModel.contacts.v1"

    /// Sort: online first, then most-recently-seen, then name/username.
    /// Includes rows of all statuses; most call sites want one of the
    /// partitioned helpers below instead.
    var sortedContacts: [ContactDTO] {
        contacts.sorted { a, b in
            if a.online != b.online { return a.online && !b.online }
            let da = a.latestLocationAtDate ?? .distantPast
            let db = b.latestLocationAtDate ?? .distantPast
            if da != db { return da > db }
            let ka = (a.name.isEmpty ? a.username : a.name).lowercased()
            let kb = (b.name.isEmpty ? b.username : b.name).lowercased()
            return ka < kb
        }
    }

    /// Rows with status=accepted. Default source for the main contacts list.
    var acceptedContacts: [ContactDTO] {
        sortedContacts.filter { $0.isAccepted }
    }

    /// Incoming requests awaiting this user's accept/decline.
    var incomingRequests: [ContactDTO] {
        contacts.filter { $0.isPendingIncoming }.sorted {
            ($0.updatedAtDate ?? .distantPast) > ($1.updatedAtDate ?? .distantPast)
        }
    }

    /// Requests this user sent, waiting on the other side to accept.
    var outgoingRequests: [ContactDTO] {
        contacts.filter { $0.isPendingOutgoing }.sorted {
            ($0.updatedAtDate ?? .distantPast) > ($1.updatedAtDate ?? .distantPast)
        }
    }

    init(messageSender: MessageSender) {
        self.messageSender = messageSender
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode([ContactDTO].self, from: data) {
            self.contacts = cached
        }

        // getContacts isn't queueable; retry on every reconnect so an
        // initial-load race with the WS handshake doesn't strand us.
        messageSender.reconnectFlushed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    func refresh() {
        let since = contacts.isEmpty ? nil : contacts.map { $0.syncWatermark }.max()
        messageSender.getContacts(since: since)
    }

    func applyDelta(_ delta: [ContactDTO]) {
        var byId: [String: Int] = [:]
        for (i, c) in contacts.enumerated() { byId[c.id] = i }
        var next = contacts
        for c in delta {
            if let idx = byId[c.id] {
                next[idx] = c
            } else {
                next.append(c)
                byId[c.id] = next.count - 1
            }
        }
        contacts = next
    }

    func replaceAll(_ all: [ContactDTO]) {
        contacts = all
    }

    func addByUsername(_ username: String) {
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        messageSender.addContact(username: u)
    }

    /// userId-addressed contact request — used where the target's
    /// username isn't reliably known (e.g. group avatar tap, where group
    /// member data doesn't carry usernames). Server resolves and returns
    /// an ordinary `add_contact` response, so the rest of the state
    /// machine is unchanged.
    func addByUserId(_ userId: String) {
        let u = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        messageSender.addContactByUserId(userId: u)
    }

    func remove(userId: String) {
        messageSender.removeContact(contactUserId: userId)
        // Optimistic: drop locally; server echo confirms.
        contacts.removeAll { $0.userId == userId }
    }

    func acceptRequest(userId: String) {
        messageSender.acceptContactRequest(contactUserId: userId)
        // Optimistic: flip status locally so the row moves from Requests
        // to Contacts immediately. Server echo reconciles.
        if let idx = contacts.firstIndex(where: { $0.userId == userId }) {
            contacts[idx].status = "accepted"
        }
    }

    func declineRequest(userId: String) {
        messageSender.declineContactRequest(contactUserId: userId)
        // Optimistic removal — server echo confirms.
        contacts.removeAll { $0.userId == userId }
    }

    func toggleLocationHidden(userId: String) {
        guard let idx = contacts.firstIndex(where: { $0.userId == userId }) else { return }
        let next = !contacts[idx].locationHidden
        contacts[idx].locationHidden = next
        messageSender.setContactLocationHidden(contactUserId: userId, hidden: next)
    }

    func onAddResponse(_ contact: ContactDTO) {
        if let idx = contacts.firstIndex(where: { $0.userId == contact.userId }) {
            contacts[idx] = contact
        } else {
            contacts.append(contact)
        }
    }

    func onRemoveResponse(userId: String) {
        contacts.removeAll { $0.userId == userId }
    }

    /// Apply a server-pushed (or locally-inferred) presence change. No-op
    /// if the user isn't in our contacts or the value is unchanged.
    /// On an online→offline edge we capture the wall clock so the "last
    /// seen" UI doesn't fall back to a stale `latestLocationAt` (which
    /// can be many minutes old when the contact was stationary).
    func applyPresence(userId: String, online: Bool) {
        guard let idx = contacts.firstIndex(where: { $0.userId == userId }) else { return }
        let previous = contacts[idx].online
        if previous == online { return }
        contacts[idx].online = online
        if previous == true && online == false {
            lastSeenAt[userId] = Date()
        }
    }

    /// Best effort "when was this contact last visible" — newer of the
    /// server-reported `latestLocationAt` and the locally-observed
    /// online→offline edge. Prefer this over `latestLocationAtDate`
    /// directly in UI so a just-disconnected contact reads as "just now"
    /// instead of inheriting a half-hour-stale GPS ping timestamp.
    func effectiveLastSeen(for userId: String) -> Date? {
        let contactTs = contacts.first(where: { $0.userId == userId })?.latestLocationAtDate
        let presenceTs = lastSeenAt[userId]
        switch (contactTs, presenceTs) {
        case (let a?, let b?): return max(a, b)
        case (let a?, nil):    return a
        case (nil, let b?):    return b
        case (nil, nil):       return nil
        }
    }

    /// Apply search results only if the query they were for is still the
    /// active one — protects against out-of-order WS replies. Appends for
    /// pagination; caller resets via `startSearch` when query changes.
    func applySearchResults(_ users: [UserLiteDTO], forQuery query: String?) {
        if let q = query, q != searchQuery { return }
        isSearchLoading = false
        // Dedupe by userId in case server paging overlaps.
        let existing = Set(searchResults.map { $0.userId })
        let fresh = users.filter { !existing.contains($0.userId) }
        searchResults.append(contentsOf: fresh)
        searchOffset += users.count
        if users.count < searchPageSize {
            searchExhausted = true
        }
    }

    /// Fire the first page for a new query. The View calls this from its
    /// debounced onChange.
    func startSearch(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        searchQuery = q
        searchResults = []
        searchOffset = 0
        searchExhausted = false
        isSearchLoading = false
        guard q.count >= 2 else { return }
        isSearchLoading = true
        messageSender.searchUsers(query: q, limit: searchPageSize, offset: 0)
    }

    /// Request next page for the current query. Called from the last row's
    /// onAppear.
    func loadMoreSearchResults() {
        guard !searchExhausted, !isSearchLoading else { return }
        guard searchQuery.count >= 2 else { return }
        isSearchLoading = true
        messageSender.searchUsers(query: searchQuery, limit: searchPageSize, offset: searchOffset)
    }

    func clearSearch() {
        searchQuery = ""
        searchResults = []
        searchOffset = 0
        searchExhausted = false
        isSearchLoading = false
    }

    func contains(userId: String) -> Bool {
        contacts.contains { $0.userId == userId }
    }

    private func persistCache() {
        if let data = try? JSONEncoder().encode(contacts) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }
}
