import SwiftUI

/// Unified detail sheet for any user-ish target:
///  • an existing ContactDTO (any status — accepted / pending in / pending out)
///  • a bare UserLiteDTO (user discovered via a group avatar tap who isn't a
///    contact yet).
///
/// The sheet presents a consistent header + context actions; which CTAs render
/// depends on the relationship state we can derive from `contactsViewModel`.
enum ContactDetailTarget: Identifiable, Hashable {
    case contact(ContactDTO)
    case user(UserLiteDTO)

    var id: String {
        switch self {
        case .contact(let c): return "c:" + c.userId
        case .user(let u): return "u:" + u.userId
        }
    }

    var userId: String {
        switch self {
        case .contact(let c): return c.userId
        case .user(let u): return u.userId
        }
    }

    var name: String {
        switch self {
        case .contact(let c): return c.name.isEmpty ? c.username : c.name
        case .user(let u): return u.name.isEmpty ? u.username : u.name
        }
    }

    var username: String {
        switch self {
        case .contact(let c): return c.username
        case .user(let u): return u.username
        }
    }

    var color: String {
        switch self {
        case .contact(let c): return c.color
        case .user(let u): return u.color
        }
    }
}

struct ContactDetailSheet: View {
    let target: ContactDetailTarget
    @ObservedObject var contactsViewModel: ContactsViewModel
    let messageSender: MessageSender
    let locationViewModel: LocationViewModel
    @ObservedObject var directChatsViewModel: DirectChatsViewModel
    /// Binding to the app's custom bottom-sheet expansion state. "View on
    /// map" needs to collapse it so the freshly-focused pin isn't buried
    /// under the sheet. Optional because some call sites (previews) may
    /// not need it.
    @Binding var sheetExpanded: Bool
    var onDismiss: () -> Void

    @Environment(\.dismiss) private var dismiss

    /// Live contact row, if this user exists in our contacts list. Recomputed
    /// on every body eval so the sheet reacts to status changes (pending_out
    /// → accepted after a server echo).
    private var liveContact: ContactDTO? {
        contactsViewModel.contacts.first(where: { $0.userId == target.userId })
    }

    /// Display-only snapshot. Prefers the live contact (freshest online
    /// status + location), falls back to whatever was passed in.
    private var displayName: String {
        liveContact.map { $0.name.isEmpty ? $0.username : $0.name } ?? target.name
    }

    private var displayUsername: String { liveContact?.username ?? target.username }
    private var displayColor: String { liveContact?.color ?? target.color }
    private var isOnline: Bool { liveContact?.online ?? false }
    /// "Last seen" timestamp. Prefers the locally-observed online→offline
    /// edge (captured by `ContactsViewModel.applyPresence`) when it's
    /// fresher than the server-reported `latestLocationAt`, so a contact
    /// who just disconnected reads as "just now" rather than inheriting
    /// an hours-old GPS ping timestamp.
    private var latestLocationAt: Date? {
        contactsViewModel.effectiveLastSeen(for: target.userId)
    }
    private var latestDeviceId: String? { liveContact?.latestDeviceId }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                        .padding(.top, 20)
                        .padding(.bottom, 20)

                    Theme.separator.frame(height: 0.5)

                    VStack(spacing: 0) {
                        // Explicitly gate on isAccepted — server already
                        // masks latest_* columns for non-accepted rows,
                        // but this keeps the UI honest even if a stale
                        // cached ContactDTO leaks through on a delta
                        // sync race.
                        if liveContact?.isAccepted == true, latestDeviceId != nil {
                            actionRow(systemImage: "location.fill", title: "View on map") {
                                viewOnMap()
                            }
                            Theme.separator.frame(height: 0.5).padding(.leading, 52)
                        }

                        sendMessageRow
                        Theme.separator.frame(height: 0.5).padding(.leading, 52)

                        contextCTA
                    }

                    if let c = liveContact, c.isAccepted {
                        Theme.separator.frame(height: 0.5).padding(.top, 20)
                        Toggle(isOn: Binding(
                            get: { c.locationHidden },
                            set: { _ in contactsViewModel.toggleLocationHidden(userId: c.userId) }
                        )) {
                            Label("Hide my location", systemImage: c.locationHidden ? "eye.slash.fill" : "eye")
                                .foregroundStyle(Theme.textPrimary)
                        }
                        .tint(Theme.accent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }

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
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.background)
        .presentationCornerRadius(16)
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle()
                        .fill(avatarColor)
                        .frame(width: 92, height: 92)
                    Text(String(displayName.prefix(1)).uppercased())
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(.white)
                }
                if isOnline {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 20, height: 20)
                        .overlay(Circle().stroke(Theme.background, lineWidth: 3))
                }
            }

            Text(displayName)
                .font(.title2.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            // Only show @handle when we have a real ContactDTO. Group /
            // direct-chat payloads don't ship usernames, so the synthetic
            // UserLiteDTO produced for a group-avatar tap uses
            // `String(userId.prefix(8))` as a placeholder — that string
            // reads as a fake ID to the user. Once the contact request
            // round-trips (any status: pending_out after send, pending_in
            // on receive, accepted after the other side confirms), the
            // server echoes a full ContactDTO with the real username and
            // `liveContact` resolves it.
            if liveContact != nil {
                Text("@\(displayUsername)")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }

            statusLine
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var statusLine: some View {
        // Presence + "last seen" leak contact's whereabouts; both are
        // only meaningful once the request has been accepted. The
        // server masks `latestLocationAt` for non-accepted contacts,
        // but gating on isAccepted here also suppresses the green
        // "online" indicator for pending requests, which otherwise
        // reveals that the target is currently using the app.
        if liveContact?.isAccepted == true {
            if isOnline {
                Text("online")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if let d = latestLocationAt {
                Text("last seen \(Self.relativeString(d))")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text(" ").font(.caption)
            }
        } else {
            Text(" ").font(.caption)
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private var sendMessageRow: some View {
        let enabled = liveContact?.isAccepted == true
        Button {
            guard enabled else { return }
            messageSender.openDirectConversation(otherUserId: target.userId)
            dismiss()
            onDismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.fill")
                    .font(.body)
                    .frame(width: 28)
                    .foregroundStyle(enabled ? Theme.accent : Theme.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send message")
                        .foregroundStyle(enabled ? Theme.textPrimary : Theme.textSecondary)
                    if !enabled {
                        Text("Add as contact first")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    @ViewBuilder
    private var contextCTA: some View {
        if let c = liveContact {
            if c.isAccepted {
                actionRow(systemImage: "person.crop.circle.badge.minus", title: "Remove contact", destructive: true) {
                    contactsViewModel.remove(userId: c.userId)
                    dismiss()
                    onDismiss()
                }
            } else if c.isPendingIncoming {
                HStack(spacing: 10) {
                    Button {
                        contactsViewModel.acceptRequest(userId: c.userId)
                    } label: {
                        Text("Accept")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Theme.accentGreen)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    Button {
                        contactsViewModel.declineRequest(userId: c.userId)
                        dismiss()
                        onDismiss()
                    } label: {
                        Text("Decline")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Theme.destructive)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            } else if c.isPendingOutgoing {
                actionRow(systemImage: "xmark.circle", title: "Cancel request", destructive: true) {
                    contactsViewModel.remove(userId: c.userId)
                    dismiss()
                    onDismiss()
                }
            }
        } else {
            // Use userId rather than username — group avatar taps open
            // this sheet with a synthetic UserLiteDTO whose username is a
            // placeholder (group payloads don't ship usernames), so an
            // addByUsername call would hit "user not found" on the server.
            // userId is always reliable regardless of how the sheet was
            // invoked (Contacts search, group avatar, future QR scan).
            actionRow(systemImage: "person.crop.circle.badge.plus", title: "Send contact request") {
                contactsViewModel.addByUserId(target.userId)
            }
        }
    }

    @ViewBuilder
    private func actionRow(systemImage: String, title: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.body)
                    .frame(width: 28)
                    .foregroundStyle(destructive ? Theme.destructive : Theme.accent)
                Text(title)
                    .foregroundStyle(destructive ? Theme.destructive : Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func viewOnMap() {
        guard let c = liveContact,
              let deviceId = c.latestDeviceId,
              let lat = c.latestLat,
              let lng = c.latestLng else { return }

        // If this contact isn't already on the map via a shared group,
        // inject an ad-hoc pin built from the contact row snapshot so the
        // marker actually renders. MapView merges group + ad-hoc at draw
        // time; `deselectDevice()` clears the ad-hoc bucket.
        let alreadyOnMap = locationViewModel.groupDevicesLocations.contains { $0.deviceId == deviceId }
        let alreadyAdHoc = locationViewModel.adHocLocations.contains { $0.deviceId == deviceId }
        if !alreadyOnMap && !alreadyAdHoc {
            // First open — place a pin from the ContactDTO snapshot so
            // name/color are visible while we wait for the subscribe ack
            // with fresh coords. On repeat opens the ad-hoc bucket
            // already holds a live-updated position — don't overwrite it
            // with stale data.
            let pin = DeviceLocationDTO(
                deviceId: deviceId,
                userId: c.userId,
                deviceName: c.name.isEmpty ? c.username : c.name,
                deviceColor: c.color,
                latitude: lat,
                longitude: lng,
                accuracy: 0,
                speed: 0,
                time: c.latestLocationAt ?? "",
                altitude: nil,
                altitudeAccuracy: nil,
                bearing: nil,
                isOnline: c.online
            )
            locationViewModel.adHocLocations = [pin]
        }

        // Don't navigateToDevice here — the ad-hoc pin uses a stale
        // ContactDTO snapshot, so focusing the camera on it would show
        // the marker at an old position (often mid-polyline) and then
        // visibly jump when the subscribe ack arrives with fresh coords.
        // Instead, selectDevice starts tracking and the subscribe ack
        // handler will trigger focusOnDeviceId with the real position.
        locationViewModel.selectDevice(deviceId)
        locationViewModel.subscribeToDevice(deviceId)
        messageSender.getDeviceLocationHistory(deviceId: deviceId)

        // Tear down the cover first, collapse the app's bottom-sheet
        // on the next runloop tick. When this sheet is presented from
        // inside a chat (DirectChatView / GroupDetailView), the chat
        // view's own container is sized by `expanded` (maxHeight 0
        // when collapsed). Writing `sheetExpanded = false` in the
        // same frame as `dismiss()` races the cover's own dismissal
        // transition with the presenter's bounds collapse — the end
        // result is the cover tears down but the bottom-sheet stays
        // expanded. Deferring the collapse one tick lets the cover's
        // dismissal begin cleanly, then the spring on `expanded`
        // plays uninterrupted.
        dismiss()
        onDismiss()
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                sheetExpanded = false
            }
        }
    }

    // MARK: - Helpers

    private var avatarColor: Color {
        var s = displayColor.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return Theme.groupIconBackground }
        return Color(
            red: Double((v >> 16) & 0xff) / 255.0,
            green: Double((v >> 8) & 0xff) / 255.0,
            blue: Double(v & 0xff) / 255.0
        )
    }

    private static func relativeString(_ date: Date) -> String {
        let elapsed = Date().timeIntervalSince(date)
        if elapsed < 60 { return "just now" }
        if elapsed < 3600 { return "\(Int(elapsed / 60))m ago" }
        if elapsed < 86_400 { return "\(Int(elapsed / 3600))h ago" }
        return "\(Int(elapsed / 86_400))d ago"
    }
}
