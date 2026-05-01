import SwiftUI

private struct MapStyleOption {
    let value: String
    let label: String
    let icon: String
}

private let mapStyleOptions = [
    MapStyleOption(value: "standard", label: "Standard", icon: "map"),
    MapStyleOption(value: "satellite", label: "Satellite", icon: "globe.americas"),
    MapStyleOption(value: "hybrid", label: "Hybrid", icon: "square.on.square"),
    MapStyleOption(value: "mutedStandard", label: "Muted", icon: "map.fill"),
]

/// Mirrors the backend palette in `auth_service.go` / user color updates.
private let userColorPalette: [String] = [
    "#FF6B6B", "#4ECDC4", "#45B7D1", "#96CEB4", "#FFEAA7",
    "#DDA0DD", "#98D8C8", "#F7DC6F", "#BB8FCE", "#85C1E9",
    "#F0B27A", "#76D7C4", "#F1948A", "#82E0AA", "#D7BDE2",
]

struct SettingsView: View {
    let deviceId: String
    let messageSender: MessageSender
    let persistenceController: PersistenceController
    /// Used to bump `historyVersion` after archive/unarchive so MapView
    /// re-renders the polyline immediately instead of waiting for the
    /// next location ping.
    let locationViewModel: LocationViewModel

    @AppStorage("map_style") private var mapStyle: String = "satellite"
    @AppStorage("user_color") private var userColor: String = ""
    @State private var nameText: String = ""
    @State private var username: String = ""
    @State private var usernameCopied: Bool = false
    @State private var saved: Bool = false
    /// Mirror of `persistenceController.archiveCutoffMs()` so the UI
    /// rebuilds when archive/restore fires. Loaded `onAppear`.
    @State private var archiveCutoffMs: Int64? = nil
    @State private var archiveActionResult: String? = nil
    private let credentialStore = CredentialStore()

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Settings")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 8)

            Theme.separator.frame(height: 0.5)

            ScrollView {
                VStack(spacing: 20) {
                    // Identity header: circular avatar placeholder + the
                    // tap-to-copy @handle below. Avatar uses the user's
                    // picked marker color as fill and the first letter of
                    // the device name (falling back to the username) as
                    // the glyph — mirrors the avatar rendering in
                    // ContactDetailSheet / ContactRow.
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(avatarFill)
                                .frame(width: 88, height: 88)
                            Text(avatarLetter)
                                .font(.system(size: 38, weight: .semibold))
                                .foregroundStyle(.white)
                        }

                        if !username.isEmpty {
                            Button {
                                UIPasteboard.general.string = username
                                usernameCopied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                    usernameCopied = false
                                }
                            } label: {
                                Text(usernameCopied ? "Copied" : "@\(username)")
                                    .font(usernameCopied ? .subheadline.weight(.semibold) : .title3.weight(.bold))
                                    .foregroundStyle(usernameCopied ? Theme.accentGreen : Theme.textPrimary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Copy username")
                        }
                    }
                    .frame(maxWidth: .infinity)

                    // Device Name
                    VStack(alignment: .leading, spacing: 8) {
                        Text("DEVICE NAME")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        TextField("Enter name", text: $nameText)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .onChange(of: nameText) {
                                if nameText.count > 64 {
                                    nameText = String(nameText.prefix(64))
                                }
                            }

                        Text("This name will be visible to other group members")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }

                    // Marker color (user-level attribute)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("MARKER COLOR")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 10) {
                            ForEach(userColorPalette, id: \.self) { hex in
                                Button {
                                    userColor = hex
                                    messageSender.updateUserColor(color: hex)
                                } label: {
                                    Circle()
                                        .fill(Color(hex: hex))
                                        .frame(width: 32, height: 32)
                                        .overlay(
                                            Circle()
                                                .stroke(userColor == hex ? Theme.textPrimary : .clear, lineWidth: 2)
                                        )
                                }
                            }
                        }
                    }

//                    Theme.separator.frame(height: 0.5)
//
//                    Button {
//                        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
//                        guard !name.isEmpty else { return }
//                        credentialStore.updateDeviceName(name)
//                        messageSender.updateDeviceName(name: name)
//                        saved = true
//                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
//                            saved = false
//                        }
//                    } label: {
//                        HStack {
//                            if saved {
//                                Image(systemName: "checkmark")
//                                Text("Saved")
//                            } else {
//                                Text("Save")
//                            }
//                        }
//                        .font(.body.weight(.semibold))
//                        .foregroundStyle(.white)
//                        .frame(maxWidth: .infinity)
//                        .padding(.vertical, 12)
//                        .background(saved ? Theme.accentGreen : Theme.accent)
//                        .clipShape(RoundedRectangle(cornerRadius: 12))
//                    }
//                    .disabled(nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Theme.separator.frame(height: 0.5)

                    // Map Style
                    VStack(alignment: .leading, spacing: 8) {
                        Text("MAP STYLE")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
                            ForEach(mapStyleOptions, id: \.value) { option in
                                Button {
                                    mapStyle = option.value
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: option.icon)
                                            .font(.body)
                                            .frame(width: 24)
                                        Text(option.label)
                                            .font(.subheadline.weight(.medium))
                                    }
                                    .foregroundStyle(mapStyle == option.value ? .white : Theme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(mapStyle == option.value ? Theme.accent : Theme.backgroundInput)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                    }

                    Theme.separator.frame(height: 0.5)

                    // Location history archive
                    //
                    // Soft-archive — flips a UserDefaults cutoff so the
                    // map's own-polyline render skips everything up to
                    // "now". Rows stay on disk so the planned
                    // "render by time range" view can pull them later.
                    // Restore brings them back instantly.
                    VStack(alignment: .leading, spacing: 8) {
                        Text("LOCATION HISTORY")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        if let cutoffMs = archiveCutoffMs {
                            HStack(spacing: 8) {
                                Image(systemName: "archivebox.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                Text("Archived up to \(formattedCutoff(cutoffMs))")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }

                        Button {
                            let count = persistenceController.archiveLocationHistoryNow()
                            archiveCutoffMs = persistenceController.archiveCutoffMs()
                            archiveActionResult = "Archived \(count) points"
                            locationViewModel.notifyHistoryUpdated()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                                archiveActionResult = nil
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "archivebox")
                                Text("Archive history up to now")
                            }
                            .font(.body.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }

                        if archiveCutoffMs != nil {
                            Button {
                                persistenceController.unarchiveAll()
                                archiveCutoffMs = nil
                                archiveActionResult = "Restored — all points visible"
                                locationViewModel.notifyHistoryUpdated()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                                    archiveActionResult = nil
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.uturn.backward")
                                    Text("Restore archived")
                                }
                                .font(.body.weight(.medium))
                                .foregroundStyle(Theme.accent)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Theme.backgroundInput)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }

                        if let result = archiveActionResult {
                            Text(result)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.accentGreen)
                                .transition(.opacity)
                        } else {
                            Text("Hides old GPS points from the map without deleting them. They'll come back via a future time-range view.")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }

                    Theme.separator.frame(height: 0.5)

                    // Device Info
                    VStack(alignment: .leading, spacing: 8) {
                        Text("DEVICE ID")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        Text(deviceId)
                            .font(.caption.monospaced())
                            .foregroundStyle(Theme.textSecondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
            }
        }
        .background(Theme.background)
        .onAppear {
            let stored = credentialStore.readDeviceName() ?? ""
            nameText = stored.isEmpty ? deviceId : stored
            username = credentialStore.readUsername() ?? ""
            archiveCutoffMs = persistenceController.archiveCutoffMs()
        }
    }

    /// Format a ms-epoch cutoff as a short, human-readable timestamp
    /// for the "Archived up to ..." badge. Locale-aware via
    /// `DateFormatter.shortStyle` rather than ISO-8601 since this is
    /// user-facing.
    private func formattedCutoff(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let fmt = DateFormatter()
        fmt.dateStyle = .short
        fmt.timeStyle = .short
        return fmt.string(from: date)
    }

    /// Avatar fill — user's picked marker color, falling back to the
    /// neutral group-icon background so the placeholder never renders
    /// transparent before the color palette has been touched.
    private var avatarFill: Color {
        let trimmed = userColor.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Theme.groupIconBackground : Color(hex: trimmed)
    }

    /// First letter shown inside the circle. Prefers the device name
    /// (the human-facing label the user actually types), falls back to
    /// the username, and finally "?" so we never show an empty avatar.
    private var avatarLetter: String {
        let source = nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? username
            : nameText
        return String(source.prefix(1)).uppercased().ifEmpty("?")
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
