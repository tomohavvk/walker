import SwiftUI

struct GroupsListView: View {
    @ObservedObject var groupsViewModel: GroupsViewModel
    let messageSender: MessageSender
    let deviceId: String
    var onSelect: (GroupDTO) -> Void

    var body: some View {
        let items = groupsViewModel.groupsToShow
        if items.isEmpty {
            emptyState
        } else {
            // Match the Contacts list pattern: row owns its own padding,
            // list row insets are zeroed, row background blends with the
            // surrounding sheet background (no lighter "card" strip).
            List {
                ForEach(items) { group in
                    GroupRowView(group: group)
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(group) }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Theme.background)
                        .accessibilityIdentifier("groupRow.\(group.id)")
                }
            }
            .listStyle(.plain)
            .background(Theme.background)
        }
    }

    /// Mirrors the Contacts tab empty state so an account with zero groups
    /// (fresh signup, post-DB-wipe, or a search with no hits) sees an
    /// explanatory prompt instead of a blank pane.
    @ViewBuilder
    private var emptyState: some View {
        if groupsViewModel.isSearching {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textSecondary)
                Text("No groups found for “\(groupsViewModel.searchText)”")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "person.3.fill")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textSecondary)
                Text("No groups yet")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                Text("Create a new group or search for a public one above.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        }
    }
}
