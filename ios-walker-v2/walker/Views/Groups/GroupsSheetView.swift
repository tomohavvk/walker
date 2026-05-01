import SwiftUI

enum SheetTab {
    case contacts
    case groups
    case chats
    case settings
}

enum SheetScreen: Equatable {
    case list
    case detail(GroupDTO)
    case create
}

enum ChatsScreen: Equatable {
    case list
    case detail(DirectConversationDTO)
}

struct GroupsSheetView: View {
    @ObservedObject var groupsViewModel: GroupsViewModel
    @ObservedObject var directChatsViewModel: DirectChatsViewModel
    @ObservedObject var contactsViewModel: ContactsViewModel
    let locationViewModel: LocationViewModel
    let messageSender: MessageSender
    let messageHandler: MessageHandler
    let persistenceController: PersistenceController
    let userId: String
    let deviceId: String
    @Binding var expanded: Bool

    @Binding var isInChat: Bool
    @State private var screen: SheetScreen = .list
    @State private var chatsScreen: ChatsScreen = .list
    @State private var activeTab: SheetTab = .contacts
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Detail screens show their title row at the top while collapsed.
            // On list screens the tab bar takes that slot — but it lives at
            // the bottom of the VStack so it stays pinned to the bottom edge
            // when the sheet expands rather than riding up with the content.
            if !shouldShowTabBar && !expanded {
                collapsedDetailHeader
            }

            Group {
                switch activeTab {
                case .contacts:
                    ContactsListView(
                        viewModel: contactsViewModel,
                        messageSender: messageSender,
                        locationViewModel: locationViewModel,
                        directChatsViewModel: directChatsViewModel,
                        sheetExpanded: $expanded
                    )
                    .ignoresSafeArea(.keyboard)
                case .groups:
                    groupsTabContent
                case .chats:
                    chatsTabContent
                case .settings:
                    SettingsView(
                        deviceId: deviceId,
                        messageSender: messageSender,
                        persistenceController: persistenceController,
                        locationViewModel: locationViewModel
                    )
                    .ignoresSafeArea(.keyboard)
                }
            }
            .frame(maxHeight: expanded ? .infinity : 0)
            .clipped()
            .opacity(expanded ? 1 : 0)

            // Tab bar pinned to the bottom on list-level screens.
            if shouldShowTabBar {
                tabBar
            }
        }
        .onChange(of: directChatsViewModel.pendingOpenedConversation) { _, conv in
            guard let conv else { return }
            activeTab = .chats
            chatsScreen = .detail(conv)
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                expanded = true
            }
            // One-shot; clear so re-opening the same conversation works.
            directChatsViewModel.pendingOpenedConversation = nil
        }
    }

    @ViewBuilder
    private var collapsedDetailHeader: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                expanded = true
            }
        } label: {
            HStack(spacing: 10) {
                if case .detail(let group) = screen, activeTab == .groups {
                    ZStack {
                        Circle()
                            .fill(Theme.groupIconBackground)
                            .frame(width: 28, height: 28)
                        Image(systemName: "person.3.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.groupIcon)
                    }
                    Text(group.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                } else if case .detail(let conv) = chatsScreen, activeTab == .chats {
                    ZStack {
                        Circle()
                            .fill(Theme.groupIconBackground)
                            .frame(width: 28, height: 28)
                        Text(String(conv.otherUserName.prefix(1)).uppercased())
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.textAccent)
                    }
                    Text(conv.otherUserName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var shouldShowTabBar: Bool {
        switch activeTab {
        case .contacts:
            return true
        case .groups:
            return screen == .list
        case .chats:
            return chatsScreen == .list
        case .settings:
            return true
        }
    }

    @ViewBuilder
    private var groupsTabContent: some View {
        switch screen {
        case .list:
            groupsListContent
                .ignoresSafeArea(.keyboard)
        case .detail(let group):
            // Pass the stored `group` directly — NOT a freshly-resolved
            // copy from `groupsViewModel.myGroups`. Looking up the latest
            // on every body tick made this branch re-render on every
            // `groupsViewModel` @Published change (incl. the debounced
            // badge-mirror write that lands on every incoming message),
            // which re-init'd GroupDetailView, eagerly allocated a new
            // GroupDetailViewModel (discarded by StateObject but still
            // expensive), re-ran the body, and re-applied
            // `.scrollPosition(id:)` → visible scroll jump when parked
            // at first-unread. The VM owns its own fresh state (messages,
            // badge, marker) and doesn't need the parent's `group`
            // struct to refresh mid-session.
            GroupDetailView(
                group: group,
                messageSender: messageSender,
                messageHandler: messageHandler,
                locationViewModel: locationViewModel,
                contactsViewModel: contactsViewModel,
                directChatsViewModel: directChatsViewModel,
                userId: userId,
                deviceId: deviceId,
                expanded: $expanded,
                onBack: { screen = .list },
                onNavigateToDevice: { userId in
                    // Resolve user → device via the cached groupDevicesLocations.
                    // If the user isn't in the cache yet (just joined, no location
                    // pushed), silently no-op — proactive resolution lands later.
                    guard let resolvedDeviceId = locationViewModel.deviceId(forUserId: userId) else {
                        return
                    }
                    locationViewModel.navigateToDevice(resolvedDeviceId)
                    locationViewModel.selectDevice(resolvedDeviceId)
                    messageSender.getDeviceLocationHistory(deviceId: resolvedDeviceId)
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        expanded = false
                    }
                }
            )
        case .create:
            CreateGroupView(
                messageSender: messageSender,
                messageHandler: messageHandler,
                onBack: { screen = .list }
            )
            .ignoresSafeArea(.keyboard)
        }
    }

    @ViewBuilder
    private var chatsTabContent: some View {
        switch chatsScreen {
        case .list:
            VStack(spacing: 0) {
                HStack {
                    Text("Chats")
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 8)

                Theme.separator.frame(height: 0.5)

                DirectChatsListView(viewModel: directChatsViewModel) { conv in
                    chatsScreen = .detail(conv)
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        expanded = true
                    }
                }
            }
            .background(Theme.background)
        case .detail(let conv):
            let freshConv = directChatsViewModel.conversations.first(where: { $0.id == conv.id }) ?? conv
            DirectChatView(
                conversation: freshConv,
                messageSender: messageSender,
                messageHandler: messageHandler,
                contactsViewModel: contactsViewModel,
                directChatsViewModel: directChatsViewModel,
                locationViewModel: locationViewModel,
                userId: userId,
                expanded: $expanded,
                onBack: { chatsScreen = .list }
            )
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            tabButton(title: "Contacts", icon: "person.2.fill", tab: .contacts, badge: contactsViewModel.incomingRequests.count)
            tabButton(title: "Groups", icon: "person.3.fill", tab: .groups, badge: groupsViewModel.totalUnread)
            tabButton(title: "Chats", icon: "bubble.left.fill", tab: .chats, badge: directChatsViewModel.totalUnread)
            tabButton(title: "Settings", icon: "gearshape.fill", tab: .settings, badge: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func tabButton(title: String, icon: String, tab: SheetTab, badge: Int) -> some View {
        Button {
            // Tapping the already-active tab while expanded collapses the
            // sheet — saves the user reaching up to the drag handle. Any
            // other tap switches tab and expands.
            if activeTab == tab && expanded {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expanded = false
                }
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            } else {
                withAnimation(.easeInOut(duration: 0.2)) {
                    activeTab = tab
                }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expanded = true
                }
            }
        } label: {
            VStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon)
                        .font(.subheadline)
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : "\(badge)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Theme.destructive)
                            .clipShape(Capsule())
                            .offset(x: 10, y: -6)
                    }
                }
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(activeTab == tab ? Theme.accent : Theme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .accessibilityIdentifier("tabBar.\(tab)")
    }

    private var groupsListContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Groups")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 8)

            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Theme.textSecondary)
                        .font(.subheadline)

                    TextField("Search groups...", text: $groupsViewModel.searchText)
                        .foregroundStyle(Theme.textPrimary)
                        .autocorrectionDisabled()
                        .focused($searchFocused)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.backgroundInput)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                Button {
                    screen = .create
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        expanded = true
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            Theme.separator.frame(height: 0.5)

            GroupsListView(
                groupsViewModel: groupsViewModel,
                messageSender: messageSender,
                deviceId: deviceId,
                onSelect: { group in
                    screen = .detail(group)
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        expanded = true
                    }
                }
            )
        }
        .background(Theme.background)
        .onChange(of: searchFocused) {
            if searchFocused {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expanded = true
                }
            }
        }
        .onChange(of: screen) {
            if case .detail = screen {
                isInChat = true
            } else {
                isInChat = false
            }
        }
    }
}
