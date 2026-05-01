import SwiftUI

struct ContactsListView: View {
    @ObservedObject var viewModel: ContactsViewModel
    let messageSender: MessageSender
    let locationViewModel: LocationViewModel
    @ObservedObject var directChatsViewModel: DirectChatsViewModel
    /// The app's custom bottom-sheet expansion state — forwarded to
    /// `ContactDetailSheet` so its "View on map" action can collapse the
    /// sheet after focusing the map.
    @Binding var sheetExpanded: Bool

    @State private var searchText: String = ""
    @State private var debounceTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    /// Active sheet target (tap on a contact row, a search-hit row, or an
    /// incoming-request row). nil == sheet dismissed.
    @State private var presentedTarget: ContactDetailTarget?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Contacts")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 8)

            searchBar
                .padding(.horizontal)
                .padding(.bottom, 8)

            Theme.separator.frame(height: 0.5)

            list
        }
        .background(Theme.background)
        .onAppear { viewModel.refresh() }
        // fullScreenCover instead of sheet — prevents seeing the app's own
        // bottom-sheet behind due to mismatched corner radius / top inset.
        .fullScreenCover(item: $presentedTarget) { target in
            ContactDetailSheet(
                target: target,
                contactsViewModel: viewModel,
                messageSender: messageSender,
                locationViewModel: locationViewModel,
                directChatsViewModel: directChatsViewModel,
                sheetExpanded: $sheetExpanded,
                onDismiss: { presentedTarget = nil }
            )
        }
    }

    // MARK: - Search bar

    @ViewBuilder
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.textSecondary)
                .font(.subheadline)
            TextField("Search by username…", text: $searchText)
                .foregroundStyle(Theme.textPrimary)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($searchFocused)
                .onChange(of: searchText) { _, newValue in
                    scheduleSearch(for: newValue)
                }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    viewModel.clearSearch()
                    searchFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.backgroundInput)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func scheduleSearch(for value: String) {
        debounceTask?.cancel()
        var norm = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if norm.hasPrefix("@") { norm.removeFirst() }
        viewModel.searchQuery = norm
        if norm.isEmpty {
            viewModel.clearSearch()
            return
        }
        if norm.count < 2 {
            viewModel.searchResults = []
            return
        }
        debounceTask = Task { [norm] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                guard viewModel.searchQuery == norm else { return }
                viewModel.startSearch(norm)
            }
        }
    }

    // MARK: - List

    @ViewBuilder
    private var list: some View {
        if viewModel.searchQuery.isEmpty {
            contactsOnlyList
        } else {
            mergedSearchList
        }
    }

    @ViewBuilder
    private var contactsOnlyList: some View {
        let accepted = viewModel.acceptedContacts
        let incoming = viewModel.incomingRequests
        let outgoing = viewModel.outgoingRequests

        if accepted.isEmpty && incoming.isEmpty && outgoing.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textSecondary)
                Text("No contacts yet")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                Text("Search for a username above to send a request.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        } else {
            List {
                if !incoming.isEmpty {
                    Section {
                        ForEach(incoming) { contact in
                            incomingRequestRow(contact)
                        }
                    } header: {
                        Text("Requests (\(incoming.count))")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                if !accepted.isEmpty {
                    Section {
                        ForEach(accepted) { contact in
                            contactRow(contact)
                        }
                    } header: {
                        Text("Contacts")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                if !outgoing.isEmpty {
                    Section {
                        ForEach(outgoing) { contact in
                            outgoingRequestRow(contact)
                        }
                    } header: {
                        Text("Sent requests")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .listStyle(.plain)
            .background(Theme.background)
        }
    }

    @ViewBuilder
    private var mergedSearchList: some View {
        let q = viewModel.searchQuery
        // Search over the full contact set (any status) so pending rows
        // surface too — user might be looking to accept or cancel.
        let filteredContacts = viewModel.sortedContacts.filter {
            $0.username.lowercased().contains(q) || $0.name.lowercased().contains(q)
        }
        let existingIds = Set(viewModel.contacts.map { $0.userId })
        let remoteOnly = viewModel.searchResults.filter { !existingIds.contains($0.userId) }

        if filteredContacts.isEmpty && remoteOnly.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textSecondary)
                Text("No users found for “\(q)”")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        } else {
            List {
                if !filteredContacts.isEmpty {
                    Section {
                        ForEach(filteredContacts) { contact in
                            contactRow(contact)
                        }
                    } header: {
                        Text("Contacts").font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
                if !remoteOnly.isEmpty {
                    Section {
                        ForEach(Array(remoteOnly.enumerated()), id: \.element.userId) { idx, user in
                            UserSearchRow(user: user) {
                                // + tap: send a request. Server echoes
                                // status=pending_out; row will reappear
                                // under "Sent requests" after user
                                // clears the search.
                                viewModel.addByUsername(user.username)
                                viewModel.searchResults.removeAll { $0.userId == user.userId }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                presentedTarget = .user(user)
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Theme.background)
                            .onAppear {
                                if idx >= remoteOnly.count - 5 {
                                    viewModel.loadMoreSearchResults()
                                }
                            }
                        }
                        if viewModel.isSearchLoading {
                            HStack {
                                Spacer()
                                ProgressView().scaleEffect(0.8)
                                Spacer()
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Theme.background)
                        }
                    } header: {
                        Text("Found users").font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .listStyle(.plain)
            .background(Theme.background)
        }
    }

    // MARK: - Row builders

    @ViewBuilder
    private func contactRow(_ contact: ContactDTO) -> some View {
        ContactRow(contact: contact,
                   lastSeen: viewModel.effectiveLastSeen(for: contact.userId),
                   onToggleHidden: { viewModel.toggleLocationHidden(userId: contact.userId) })
            .contentShape(Rectangle())
            .onTapGesture { presentedTarget = .contact(contact) }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Theme.background)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    viewModel.remove(userId: contact.userId)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private func incomingRequestRow(_ contact: ContactDTO) -> some View {
        IncomingRequestRow(
            contact: contact,
            onAccept: { viewModel.acceptRequest(userId: contact.userId) },
            onDecline: { viewModel.declineRequest(userId: contact.userId) }
        )
        .contentShape(Rectangle())
        .onTapGesture { presentedTarget = .contact(contact) }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Theme.background)
    }

    @ViewBuilder
    private func outgoingRequestRow(_ contact: ContactDTO) -> some View {
        OutgoingRequestRow(contact: contact)
            .contentShape(Rectangle())
            .onTapGesture { presentedTarget = .contact(contact) }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Theme.background)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    viewModel.remove(userId: contact.userId)
                } label: {
                    Label("Cancel", systemImage: "xmark")
                }
            }
    }
}

private struct UserSearchRow: View {
    let user: UserLiteDTO
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(avatarColor)
                    .frame(width: 44, height: 44)
                Text(String((user.name.isEmpty ? user.username : user.name).prefix(1)).uppercased())
                    .font(.headline)
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(user.name.isEmpty ? user.username : user.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text("@\(user.username)")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(action: onAdd) {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var avatarColor: Color {
        var s = user.color.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return Theme.groupIconBackground }
        return Color(
            red: Double((v >> 16) & 0xff) / 255.0,
            green: Double((v >> 8) & 0xff) / 255.0,
            blue: Double(v & 0xff) / 255.0
        )
    }
}

private struct IncomingRequestRow: View {
    let contact: ContactDTO
    let onAccept: () -> Void
    let onDecline: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(avatarColor(for: contact.color))
                    .frame(width: 44, height: 44)
                Text(String((contact.name.isEmpty ? contact.username : contact.name).prefix(1)).uppercased())
                    .font(.headline)
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name.isEmpty ? contact.username : contact.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text("@\(contact.username) • wants to connect")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            // Icon-only CTAs — mirrors the inline plus.circle.fill used
            // in UserSearchRow. Accessibility labels keep screen readers
            // honest now that the action text is gone.
            HStack(spacing: 14) {
                Button(action: onAccept) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(Theme.accentGreen)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Accept")
                Button(action: onDecline) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(Theme.destructive)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Decline")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct OutgoingRequestRow: View {
    let contact: ContactDTO

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(avatarColor(for: contact.color))
                    .frame(width: 44, height: 44)
                    .opacity(0.6)
                Text(String((contact.name.isEmpty ? contact.username : contact.name).prefix(1)).uppercased())
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.85))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name.isEmpty ? contact.username : contact.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Text("@\(contact.username)")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Text("Pending")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Theme.backgroundInput))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .opacity(0.85)
    }
}

private struct ContactRow: View {
    let contact: ContactDTO
    /// Effective "last seen" from ContactsViewModel — newer of
    /// `latestLocationAt` and the local online→offline presence edge.
    /// Nil when we have neither.
    let lastSeen: Date?
    let onToggleHidden: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle()
                        .fill(avatarColor(for: contact.color))
                        .frame(width: 44, height: 44)
                    Text(String((contact.name.isEmpty ? contact.username : contact.name).prefix(1)).uppercased())
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                if contact.online {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().stroke(Theme.background, lineWidth: 2))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(contact.name.isEmpty ? contact.username : contact.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if contact.locationHidden {
                        Image(systemName: "eye.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Text("@\(contact.username)")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                subtitle
            }

            Spacer()

            Button(action: onToggleHidden) {
                Image(systemName: contact.locationHidden ? "eye.slash" : "eye")
                    .font(.subheadline)
                    .foregroundStyle(contact.locationHidden ? Theme.accent : Theme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var subtitle: some View {
        if contact.online {
            Text("online")
                .font(.caption2)
                .foregroundStyle(.green)
        } else if let d = lastSeen {
            Text("last seen \(relativeString(d))")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
        } else {
            Text(" ")
                .font(.caption2)
        }
    }

    private func relativeString(_ date: Date) -> String {
        let elapsed = Date().timeIntervalSince(date)
        if elapsed < 60 { return "just now" }
        if elapsed < 3600 { return "\(Int(elapsed / 60))m ago" }
        if elapsed < 86_400 { return "\(Int(elapsed / 3600))h ago" }
        return "\(Int(elapsed / 86_400))d ago"
    }
}

// Shared hex → Color helper for contact rows. File-private so it lives next
// to the only views that use it.
private func avatarColor(for hex: String) -> Color {
    var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return Theme.groupIconBackground }
    return Color(
        red: Double((v >> 16) & 0xff) / 255.0,
        green: Double((v >> 8) & 0xff) / 255.0,
        blue: Double(v & 0xff) / 255.0
    )
}
