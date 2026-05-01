import Foundation
import Combine
import CoreLocation

enum ZoomAction { case zoomIn, zoomOut }

final class LocationViewModel: ObservableObject {
    @Published var groupDevicesLocations: [DeviceLocationDTO] = []
    /// One-off device locations rendered on the map outside of any group
    /// context — e.g. a contact tapped "View on map" from the Contacts tab
    /// or from a non-mutual group's member sheet. Cleared by
    /// `deselectDevice()` so poking around the map tidies up after itself.
    /// Merged with `groupDevicesLocations` at render time in `MapView`.
    @Published var adHocLocations: [DeviceLocationDTO] = []
    @Published var historyVersion: Int = 0
    @Published var selectedDeviceId: String? = nil
    @Published var selectedDeviceHistory: [DeviceLocationDTO] = []
    @Published var focusOnDeviceId: String? = nil
    @Published var trackingDeviceId: String? = nil
    @Published var showOwnPolyline: Bool = true
    @Published var pendingZoom: ZoomAction? = nil

    /// Non-owned reference to the current session's sender. Set via
    /// `attach(messageSender:)` on every connect so subscribe/unsub
    /// calls route through the live socket. Weak to avoid retain
    /// cycles: MessageSender is owned by WalkerApp's @State.
    private weak var messageSender: MessageSender?
    /// Device id we currently have a live location subscription for,
    /// or nil. Tracked separately from `selectedDeviceId` because only
    /// ad-hoc pins (Contacts → View on map) need the push stream;
    /// group-scope markers get fresh data via group polling.
    private var activeSubscriptionDeviceId: String?
    private var reconnectCancellable: AnyCancellable?

    func notifyHistoryUpdated() {
        historyVersion += 1
    }

    /// Wire up the sender for live device-location subscriptions. Called
    /// from WalkerApp on each (re)connect; the previous sender's
    /// reconnect subscription is cancelled before the new one is taken.
    func attach(messageSender: MessageSender) {
        self.messageSender = messageSender
        reconnectCancellable?.cancel()
        reconnectCancellable = messageSender.reconnectFlushed
            .sink { [weak self] in self?.resubscribeActive() }
    }

    /// Open a live push stream for one device and remember it so we
    /// can tear it down / re-open it across reconnects. Always re-sends
    /// the subscribe even for the same deviceId — the ack carries the
    /// freshest position, which viewOnMap relies on to update the
    /// marker from a stale ContactDTO snapshot.
    func subscribeToDevice(_ deviceId: String) {
        if let current = activeSubscriptionDeviceId, current != deviceId {
            messageSender?.unsubscribeDeviceLocation(deviceId: current)
        }
        activeSubscriptionDeviceId = deviceId
        messageSender?.subscribeDeviceLocation(deviceId: deviceId)
    }

    /// Drop any live subscription we currently hold. Safe to call when
    /// no subscription is active.
    func unsubscribeActive() {
        if let current = activeSubscriptionDeviceId {
            messageSender?.unsubscribeDeviceLocation(deviceId: current)
            activeSubscriptionDeviceId = nil
        }
    }

    /// Re-issue the current subscription on a WS reconnect. Server
    /// subscription state is per-socket, so a reconnect resets it and
    /// we'd go silent until the user manually re-opened the pin.
    private func resubscribeActive() {
        guard let current = activeSubscriptionDeviceId else { return }
        messageSender?.subscribeDeviceLocation(deviceId: current)
    }

    func selectDevice(_ deviceId: String) {
        // Clear stale history eagerly on switch — otherwise the previous
        // device's polyline is briefly drawn in the new device's color
        // (using its marker coord for the tail) until the history
        // round-trip lands, which looks like a ~500ms artifact.
        if selectedDeviceId != deviceId {
            selectedDeviceHistory = []
        }
        selectedDeviceId = deviceId
        trackingDeviceId = deviceId
    }

    func deselectDevice() {
        unsubscribeActive()
        selectedDeviceId = nil
        selectedDeviceHistory = []
        trackingDeviceId = nil
        adHocLocations = []
    }

    func stopTracking() {
        trackingDeviceId = nil
    }

    func navigateToDevice(_ deviceId: String) {
        focusOnDeviceId = deviceId
    }

    /// Apply a server-pushed device location update to whichever list
    /// currently hosts the pin. Mutating the element in place (not
    /// replacing the whole array slot) still fires the @Published
    /// edge, so MapView.updateUIView re-runs and setCenter keeps the
    /// camera on the tracked marker.
    func applyLiveLocationUpdate(_ update: DeviceLocationDTO) {
        if let idx = adHocLocations.firstIndex(where: { $0.deviceId == update.deviceId }) {
            adHocLocations[idx] = merge(existing: adHocLocations[idx], update: update)
        }
        if let idx = groupDevicesLocations.firstIndex(where: { $0.deviceId == update.deviceId }) {
            groupDevicesLocations[idx] = merge(existing: groupDevicesLocations[idx], update: update)
        }

        // Append to the history trail so the polyline grows with each
        // live ping instead of drawing a straight line from the last
        // fetched history point to the current marker position.
        if update.deviceId == selectedDeviceId {
            selectedDeviceHistory.append(update)
        }
    }

    /// Keep any fields the server omits on update frames (name/color
    /// are joined, but defensively preserve existing values if the
    /// frame ever ships without them).
    private func merge(existing: DeviceLocationDTO, update: DeviceLocationDTO) -> DeviceLocationDTO {
        var merged = update
        if merged.deviceName == nil { merged.deviceName = existing.deviceName }
        if merged.deviceColor == nil { merged.deviceColor = existing.deviceColor }
        if merged.userId == nil { merged.userId = existing.userId }
        return merged
    }

    /// Reflect a server-pushed presence edge on every marker this user
    /// owns in the live map caches. Without this, `isOnline` on the
    /// DeviceLocationDTO rows only refreshes on the next cold
    /// `group_devices_locations` fetch — a user who just closed the
    /// app keeps a fully-lit pin until you re-enter the group. The map
    /// pin renderer reads `annotation.isOnline` on every redraw and
    /// dims the dot + pill border when false, so flipping the field
    /// here is enough to trigger the visual state change.
    func applyPresence(userId: String, online: Bool) {
        var touched = false
        for i in adHocLocations.indices where adHocLocations[i].userId == userId {
            if adHocLocations[i].isOnline != online {
                adHocLocations[i].isOnline = online
                touched = true
            }
        }
        for i in groupDevicesLocations.indices where groupDevicesLocations[i].userId == userId {
            if groupDevicesLocations[i].isOnline != online {
                groupDevicesLocations[i].isOnline = online
                touched = true
            }
        }
        // @Published element-level mutations already trigger objectWillChange
        // via the array, but keep the guard to avoid emitting a no-op edge
        // on every duplicate presence frame (e.g. reconnect storms).
        _ = touched
    }

    /// Resolve a userId to a deviceId via the currently-cached group device
    /// locations. Prefers an online device when multiple are present for the
    /// same user. Returns nil if the user isn't represented in the cache yet
    /// (caller should silently no-op until a fresh group_devices_locations
    /// payload arrives).
    func deviceId(forUserId userId: String) -> String? {
        let matches = groupDevicesLocations.filter { $0.userId == userId }
        if let online = matches.first(where: { $0.isOnline == true }) {
            return online.deviceId
        }
        return matches.first?.deviceId
    }
}
