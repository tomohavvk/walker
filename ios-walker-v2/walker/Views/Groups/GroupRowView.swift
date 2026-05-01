import SwiftUI

struct GroupRowView: View {
    let group: GroupDTO

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Theme.groupIconBackground)
                    .frame(width: 50, height: 50)

                Image(systemName: "person.3.fill")
                    .font(.body)
                    .foregroundStyle(Theme.groupIcon)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(group.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                if let preview = group.lastMessagePreview, !preview.isEmpty {
                    HStack(spacing: 4) {
                        if let author = group.lastMessageAuthorName, !author.isEmpty {
                            Text("\(author):")
                                .font(.caption)
                                .foregroundStyle(Theme.textAccent)
                                .lineLimit(1)
                        }
                        Text(preview)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(group.isPublic ? "Public" : "Private")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)

                        if let publicId = group.publicId {
                            Text("@\(publicId)")
                                .font(.caption)
                                .foregroundStyle(Theme.textAccent)
                        }
                    }
                }
            }

            Spacer()

            if let unread = group.unreadCount, unread > 0 {
                Text(unread > 99 ? "99+" : "\(unread)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Theme.accent)
                    .clipShape(Capsule())
            } else {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary.opacity(0.5))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}
