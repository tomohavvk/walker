import SwiftUI

struct DirectChatsListView: View {
    @ObservedObject var viewModel: DirectChatsViewModel
    let onSelect: (DirectConversationDTO) -> Void

    var body: some View {
        Group {
            if viewModel.conversations.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.largeTitle)
                        .foregroundStyle(Theme.textSecondary)
                    Text("No conversations yet")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                    Text("Tap a member's avatar in a group to start chatting.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.conversations) { conv in
                            Button {
                                onSelect(conv)
                            } label: {
                                DirectChatRow(conversation: conv)
                            }
                            .buttonStyle(.plain)
                            Theme.separator.frame(height: 0.5).padding(.leading, 68)
                        }
                    }
                }
                .background(Theme.background)
            }
        }
        .onAppear { viewModel.refresh() }
    }
}

private struct DirectChatRow: View {
    let conversation: DirectConversationDTO

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(avatarColor)
                    .frame(width: 44, height: 44)
                Text(String(conversation.otherUserName.prefix(1)).uppercased())
                    .font(.headline)
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.otherUserName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if let preview = conversation.lastMessagePreview {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                } else {
                    Text("No messages yet")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                        .italic()
                }
            }

            Spacer()

            if conversation.unreadCount > 0 {
                Text("\(conversation.unreadCount)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Theme.accent)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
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
