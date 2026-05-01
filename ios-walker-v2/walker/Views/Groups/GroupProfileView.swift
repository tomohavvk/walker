import SwiftUI

/// Group detail / profile page. Reached from inside the group chat by
/// tapping either the title or the `info.circle` button in the nav bar.
/// Presents identity (name, public id, description, visibility) and
/// exposes the destructive "Leave group" action behind a confirmation
/// alert so a stray thumb doesn't drop the user out of a chat mid-read.
struct GroupProfileView: View {
    let group: GroupDTO
    /// Fires after the user confirms "Leave" in the alert. Caller is
    /// expected to call `messageSender.leaveGroup` and then pop the
    /// underlying chat view so the user lands on the groups list.
    var onLeaveConfirmed: () -> Void
    var onDismiss: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingLeave = false
    @State private var publicIdCopied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                        .padding(.top, 20)
                        .padding(.bottom, 20)

                    Theme.separator.frame(height: 0.5)

                    infoSection
                        .padding(.vertical, 4)

                    Theme.separator.frame(height: 0.5)

                    leaveRow

                    Spacer(minLength: 20)
                }
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                        onDismiss()
                    }
                    .foregroundStyle(Theme.accent)
                }
            }
            .alert("Leave group?", isPresented: $confirmingLeave) {
                Button("Leave", role: .destructive) {
                    onLeaveConfirmed()
                    dismiss()
                    onDismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You'll stop receiving messages and locations from \"\(group.name)\".\(group.isPublic ? " You can rejoin later from search." : "")")
            }
        }
        .presentationBackground(Theme.background)
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Theme.groupIconBackground)
                    .frame(width: 92, height: 92)
                Image(systemName: "person.3.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(Theme.groupIcon)
            }
            Text(group.name)
                .font(.title2.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            // Publicly-findable groups expose @publicId; make it the
            // tap-to-copy equivalent of a user handle.
            if let pid = group.publicId, !pid.isEmpty {
                Button {
                    UIPasteboard.general.string = pid
                    publicIdCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        publicIdCopied = false
                    }
                } label: {
                    Text(publicIdCopied ? "Copied" : "@\(pid)")
                        .font(publicIdCopied ? .caption.weight(.semibold) : .subheadline)
                        .foregroundStyle(publicIdCopied ? Theme.accentGreen : Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Info section

    @ViewBuilder
    private var infoSection: some View {
        VStack(spacing: 0) {
            infoRow(label: "Visibility", value: group.isPublic ? "Public" : "Private")

            if let desc = group.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                Theme.separator.frame(height: 0.5).padding(.leading, 16)
                descriptionRow(desc)
            }
        }
    }

    @ViewBuilder
    private func infoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func descriptionRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("About")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textAccent)
            Text(text)
                .font(.body)
                .foregroundStyle(Theme.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Leave

    @ViewBuilder
    private var leaveRow: some View {
        Button {
            confirmingLeave = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.body)
                    .frame(width: 28)
                Text("Leave group")
                Spacer()
            }
            .foregroundStyle(Theme.destructive)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
