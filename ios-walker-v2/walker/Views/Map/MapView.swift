import SwiftUI
import MapKit
import os

class DeviceAnnotation: MKPointAnnotation {
    var deviceId: String = ""
    var isOnline: Bool = true
    var colorHex: String = "#45B7D1"
}

// MARK: - Smooth camera glide

/// Glides the map center towards a target at ~60fps via CADisplayLink.
///
/// `MKMapView.setCenter(animated: true)` has a fixed ~300ms duration.
/// At a 1Hz tracking feed that produces 300ms motion + 700ms stillness
/// per tick — visible stepping. This animator spreads the motion over
/// the estimated inter-update interval so the camera is always mid-
/// glide when the next update arrives → continuous, smooth follow.
///
/// Calling `glide(to:duration:)` mid-flight restarts from the CURRENT
/// camera center, keeping motion monotonic even when updates are
/// slightly early or late.
final class CoordinateAnimator {
    private weak var mapView: MKMapView?
    private var link: CADisplayLink?
    private var startCoord = CLLocationCoordinate2D()
    private var targetCoord = CLLocationCoordinate2D()
    private var startTime: CFTimeInterval = 0
    private var duration: CFTimeInterval = 1.0

    func glide(mapView: MKMapView,
               to target: CLLocationCoordinate2D,
               duration: CFTimeInterval) {
        self.mapView = mapView
        self.startCoord = mapView.centerCoordinate
        self.targetCoord = target
        self.startTime = CACurrentMediaTime()
        self.duration = max(0.05, duration)
        if link == nil {
            let dl = CADisplayLink(target: self, selector: #selector(tick))
            dl.add(to: .main, forMode: .common)
            link = dl
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() {
        guard let mv = mapView else { stop(); return }
        let t = min(1.0, (CACurrentMediaTime() - startTime) / duration)
        let lat = startCoord.latitude  + (targetCoord.latitude  - startCoord.latitude)  * t
        let lon = startCoord.longitude + (targetCoord.longitude - startCoord.longitude) * t
        mv.centerCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        if t >= 1.0 { stop() }
    }

    deinit { stop() }
}

struct MapView: UIViewRepresentable {
    @ObservedObject var locationViewModel: LocationViewModel
    let persistenceController: PersistenceController
    let messageSender: MessageSender
    @AppStorage("map_style") private var mapStyle: String = "satellite"

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.mapType = mapTypeFrom(mapStyle)
        mapView.showsUserLocation = true
        mapView.showsUserTrackingButton = true
        mapView.showsScale = true
        mapView.isPitchEnabled = true
        mapView.setUserTrackingMode(.followWithHeading, animated: true)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        _ = locationViewModel.historyVersion
        _ = locationViewModel.selectedDeviceHistory
        _ = locationViewModel.trackingDeviceId
        _ = locationViewModel.showOwnPolyline
        _ = locationViewModel.adHocLocations
        _ = locationViewModel.pendingZoom

        // +/- zoom buttons.
        //
        // When a device is being tracked, the centerAnimator ticks
        // `mapView.centerCoordinate` directly on a CADisplayLink — that
        // assignment cancels any in-flight MapKit camera animation,
        // which is exactly what `setCamera(animated: true)` kicks off
        // for the altitude change. Net effect: zoom taps looked dead
        // while tracking, because the animation got cut off almost
        // immediately and altitude froze wherever it was.
        //
        // Apply the altitude change synchronously when tracking (no
        // animation to fight), and keep the smooth animated path for
        // the untracked case where the user expects a visual zoom.
        if let zoom = locationViewModel.pendingZoom {
            let factor: Double = zoom == .zoomIn ? 0.5 : 2.0
            let camera = mapView.camera.copy() as! MKMapCamera
            camera.centerCoordinateDistance *= factor
            let tracking = locationViewModel.trackingDeviceId != nil
            mapView.setCamera(camera, animated: !tracking)
            DispatchQueue.main.async {
                self.locationViewModel.pendingZoom = nil
            }
        }

        let desiredType = mapTypeFrom(mapStyle)
        if mapView.mapType != desiredType {
            mapView.mapType = desiredType
        }

        // Merge group locations with ad-hoc contact pins. Group entries win
        // on deviceId collision — they're fed from the live subscription so
        // they're fresher than a static ContactDTO snapshot.
        let mergedLocations = Self.mergeLocations(
            group: locationViewModel.groupDevicesLocations,
            adHoc: locationViewModel.adHocLocations
        )

        context.coordinator.updateOverlays(
            mapView: mapView,
            deviceLocations: mergedLocations,
            selectedDeviceId: locationViewModel.selectedDeviceId,
            selectedDeviceHistory: locationViewModel.selectedDeviceHistory,
            trackingDeviceId: locationViewModel.trackingDeviceId,
            persistenceController: persistenceController
        )

        // Navigate to device if requested. For cross-city jumps we
        // snap instantly instead of animating — MapKit's animated
        // setCamera keeps the CURRENT zoom level while panning, so
        // jumping from a street-level view to a device in another
        // city literally flies the camera across the landscape at
        // street zoom, loading tiles along the way. A 500km trip at
        // that scale takes 3–5 seconds of "flight". Distance-gated
        // snap avoids that without losing the nice in-city pan.
        //
        // We use setCamera (not setRegion) so the resulting zoom is
        // driven by an explicit altitude matching native follow-me
        // tracking, rather than a latitude-span that renders slightly
        // wider. Pitch/heading are zeroed — when the user taps "View
        // on map" they want a top-down, north-up view of the target,
        // not the previous orientation carried over.
        if let focusId = locationViewModel.focusOnDeviceId,
           let location = mergedLocations.first(where: { $0.deviceId == focusId }) {
            let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
            let camera = MKMapCamera(
                lookingAtCenter: coordinate,
                fromDistance: AppConfig.deviceFocusCameraAltitude,
                pitch: 0,
                heading: 0
            )
            let shouldAnimate = !Self.isFar(from: mapView.centerCoordinate, to: coordinate)
            mapView.setCamera(camera, animated: shouldAnimate)
            DispatchQueue.main.async {
                self.locationViewModel.focusOnDeviceId = nil
            }
        }
    }

    /// Haversine distance in meters between two coordinates.
    static func haversineMeters(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let R = 6_371_000.0
        let dLat = (b.latitude  - a.latitude)  * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) +
                cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return R * 2 * atan2(sqrt(h), sqrt(1 - h))
    }

    /// True when two coordinates are far enough apart that `animated: true`
    /// on setRegion/setCenter would visibly "fly" across the landscape at
    /// the current zoom. 5km threshold matches typical in-city distances.
    static func isFar(from current: CLLocationCoordinate2D, to target: CLLocationCoordinate2D) -> Bool {
        haversineMeters(from: current, to: target) > 5_000
    }

    func makeCoordinator() -> MapCoordinator {
        MapCoordinator(locationViewModel: locationViewModel, messageSender: messageSender)
    }

    private static func mergeLocations(group: [DeviceLocationDTO], adHoc: [DeviceLocationDTO]) -> [DeviceLocationDTO] {
        if adHoc.isEmpty { return group }
        let existing = Set(group.map { $0.deviceId })
        return group + adHoc.filter { !existing.contains($0.deviceId) }
    }

    private func mapTypeFrom(_ style: String) -> MKMapType {
        switch style {
        case "standard": return .standard
        case "satellite": return .satellite
        case "hybrid": return .hybrid
        case "mutedStandard": return .mutedStandard
        default: return .satellite
        }
    }
}

final class MapCoordinator: NSObject, MKMapViewDelegate {
    private var currentAnnotations: [String: DeviceAnnotation] = [:]
    private var polylineColorHex: String? = nil
    private weak var locationViewModel: LocationViewModel?
    private let messageSender: MessageSender
    private var isUserInteracting = false
    /// Last device id we called setCenter on, used to distinguish "user
    /// just switched to a new target" (worth animating) from "live
    /// location update on the already-tracked device" (just snap so we
    /// don't restart a 500ms animation every time a ping arrives and
    /// make the camera look perpetually laggy).
    private var lastCenteredDeviceId: String?
    /// Timestamp of last live-tracking update routed to the animator.
    /// Used to estimate glide duration for the next tick.
    private var lastTrackTime: CFTimeInterval = 0
    /// Last coord we started a glide towards. Prevents re-triggering
    /// the animator when updateOverlays fires for an unrelated reason
    /// (polyline rebuild, another device's location) but the tracked
    /// device hasn't actually moved.
    private var lastTrackCoord: CLLocationCoordinate2D?
    private let centerAnimator = CoordinateAnimator()

    /// Render-path logger. `.info`-level messages document the funnel
    /// from CoreData rows → dwell-collapsed coords → polyline segments
    /// so a "thousand-points-on-screen" complaint can be diagnosed
    /// without re-running the app under a profiler.
    private let renderLog = Logger(subsystem: "com.tomohavvk.walker", category: "MapRender")

    init(locationViewModel: LocationViewModel, messageSender: MessageSender) {
        self.locationViewModel = locationViewModel
        self.messageSender = messageSender
    }

    func updateOverlays(mapView: MKMapView, deviceLocations: [DeviceLocationDTO], selectedDeviceId: String?, selectedDeviceHistory: [DeviceLocationDTO], trackingDeviceId: String?, persistenceController: PersistenceController) {
        if mapView.overlays.count > AppConfig.maxOverlayCount {
            mapView.removeOverlays(mapView.overlays)
        }

        // Track device: glide the camera to the tracked device's latest
        // position using a CADisplayLink-driven interpolator. This
        // produces continuous motion instead of the step-rest-step
        // pattern that `setCenter(animated: true)` at 1Hz gives.
        //
        // Cases:
        //   • New target, far (>5km)  → snap instantly.
        //   • New target, near        → single MapKit animated pan.
        //   • Live update, same coord → skip (unrelated re-render).
        //   • Live update, big jump   → snap (GPS teleport / backlog).
        //   • Live update, small delta→ glide over estimated interval.
        if !isUserInteracting, let trackId = trackingDeviceId,
           let location = deviceLocations.first(where: { $0.deviceId == trackId }) {
            let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
            let isNewTarget = lastCenteredDeviceId != trackId
            let now = CACurrentMediaTime()

            if isNewTarget {
                // Switching to a different device — reset glide state.
                centerAnimator.stop()
                let far = MapView.isFar(from: mapView.centerCoordinate, to: coordinate)
                mapView.setCenter(coordinate, animated: !far)
                lastTrackTime = now
                lastTrackCoord = coordinate
            } else if let prev = lastTrackCoord,
                      prev.latitude == coordinate.latitude,
                      prev.longitude == coordinate.longitude {
                // Exact same coord — updateOverlays fired for another
                // reason (polyline, other device). Let the running
                // glide finish, don't restart it.
            } else {
                // Live update on already-tracked device.
                let dist = MapView.haversineMeters(
                    from: mapView.centerCoordinate, to: coordinate)
                if dist > 5_000 {
                    // Huge jump — snap.
                    centerAnimator.stop()
                    mapView.setCenter(coordinate, animated: false)
                } else {
                    // Smooth glide. Duration = time since previous
                    // update, clamped 0.3–3s so the first tick and
                    // delayed pings don't produce glacial or snappy
                    // motion.
                    let elapsed = lastTrackTime > 0
                        ? now - lastTrackTime : 1.0
                    let dur = max(0.3, min(3.0, elapsed))
                    centerAnimator.glide(
                        mapView: mapView,
                        to: coordinate,
                        duration: dur)
                }
                lastTrackTime = now
                lastTrackCoord = coordinate
            }
            lastCenteredDeviceId = trackId
        } else if trackingDeviceId == nil {
            centerAnimator.stop()
            lastCenteredDeviceId = nil
            lastTrackCoord = nil
            lastTrackTime = 0
        }

        // Diff-based annotation update
        let newIds = Set(deviceLocations.map { $0.deviceId })
        let oldIds = Set(currentAnnotations.keys)

        for id in oldIds.subtracting(newIds) {
            if let annotation = currentAnnotations.removeValue(forKey: id) {
                mapView.removeAnnotation(annotation)
            }
        }

        for location in deviceLocations {
            let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
            let name = location.deviceName ?? String(location.deviceId.prefix(8))
            let isOnline = location.isOnline ?? true
            let color = location.deviceColor ?? "#45B7D1"

            if let existing = currentAnnotations[location.deviceId] {
                let needsRedraw = existing.isOnline != isOnline || existing.title != name || existing.colorHex != color
                existing.coordinate = coordinate
                if needsRedraw {
                    existing.isOnline = isOnline
                    existing.title = name
                    existing.colorHex = color
                    mapView.removeAnnotation(existing)
                    mapView.addAnnotation(existing)
                }
            } else {
                let annotation = DeviceAnnotation()
                annotation.deviceId = location.deviceId
                annotation.coordinate = coordinate
                annotation.title = name
                annotation.isOnline = isOnline
                annotation.colorHex = color
                currentAnnotations[location.deviceId] = annotation
                mapView.addAnnotation(annotation)
            }
        }

        // Polylines
        let polylinesToRemove = mapView.overlays.filter { $0 is MKPolyline }
        mapView.removeOverlays(polylinesToRemove)

        if let deviceId = selectedDeviceId {
            // Show selected device's history — use that device's color.
            // We collapse stationary clusters here too: the server's
            // history may contain pre-detector jitter (uploaded before
            // the live filter existed), and even with the filter on
            // both ends we want a uniform render path.
            polylineColorHex = currentAnnotations[deviceId]?.colorHex
            let sorted = selectedDeviceHistory.sorted { $0.time < $1.time }
            let (collapsed, stats) = StationaryDetector.collapseHistory(sorted)
            renderLog.info(
                "selectedDevice=\(String(deviceId.prefix(8)), privacy: .public) history loaded=\(sorted.count) collapsed=\(collapsed.count) drops=\(sorted.count - collapsed.count) dwells=\(stats.dwellsDetected) stationaryMin=\(stats.totalStationarySeconds / 60, format: .fixed(precision: 1)) largestCluster=\(stats.largestDwellSamples)"
            )
            var coords = collapsed.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            // Append current real-time position so polyline ends at the marker
            if let currentLocation = deviceLocations.first(where: { $0.deviceId == deviceId }) {
                let currentCoord = CLLocationCoordinate2D(latitude: currentLocation.latitude, longitude: currentLocation.longitude)
                coords.append(currentCoord)
            }
            let polylines = buildPolylinesFromCoords(coords)
            renderLog.info("selectedDevice polylines built segments=\(polylines.count) coords=\(coords.count)")
            for polyline in polylines {
                mapView.addOverlay(polyline)
            }
        } else if locationViewModel?.showOwnPolyline ?? true {
            // Show own history — use own saved color. The fetch caps at
            // 20k rows; with the typical cadence and the live detector
            // dropping in-place jitter, that's roughly several days of
            // walking. For the historical mess saved BEFORE the live
            // detector existed, the dwell collapser below is what makes
            // the line readable instead of a tangled blob around home.
            polylineColorHex = UserDefaults.standard.string(forKey: "device_color")
            let history = persistenceController.fetchLocationHistory(limit: 20000)
            // fetchLocationHistory returns DESC by time; collapser needs ascending.
            let asc = history.sorted { $0.time < $1.time }
            let (collapsed, stats) = StationaryDetector.collapseHistory(asc)
            renderLog.info(
                "ownPolyline loaded=\(history.count) collapsed=\(collapsed.count) drops=\(history.count - collapsed.count) dwells=\(stats.dwellsDetected) stationaryMin=\(stats.totalStationarySeconds / 60, format: .fixed(precision: 1)) largestCluster=\(stats.largestDwellSamples)"
            )
            let polylines = buildPolylines(from: collapsed)
            renderLog.info("ownPolyline polylines built segments=\(polylines.count) coords=\(collapsed.count)")
            for polyline in polylines {
                mapView.addOverlay(polyline)
            }
        }
    }

    // MARK: - User interaction detection

    func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
        // Check if the change is driven by a user gesture (pan, pinch, etc.)
        if let gestureRecognizers = mapView.subviews.first?.gestureRecognizers {
            for recognizer in gestureRecognizers {
                if recognizer.state == .began || recognizer.state == .changed {
                    isUserInteracting = true
                    locationViewModel?.stopTracking()
                    return
                }
            }
        }
    }

    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        isUserInteracting = false
    }

    // MARK: - Annotation tap

    func mapView(_ mapView: MKMapView, didSelect annotation: MKAnnotation) {
        // Tap on own location (blue dot) — toggle own polyline, deselect other device if selected
        if annotation is MKUserLocation {
            mapView.deselectAnnotation(annotation, animated: false)
            if locationViewModel?.selectedDeviceId != nil {
                locationViewModel?.deselectDevice()
                locationViewModel?.showOwnPolyline = true
            } else {
                locationViewModel?.showOwnPolyline.toggle()
            }
            return
        }

        guard let deviceAnnotation = annotation as? DeviceAnnotation else { return }
        mapView.deselectAnnotation(annotation, animated: false)

        if locationViewModel?.selectedDeviceId == deviceAnnotation.deviceId {
            locationViewModel?.deselectDevice()
        } else {
            locationViewModel?.selectDevice(deviceAnnotation.deviceId)
            messageSender.getDeviceLocationHistory(deviceId: deviceAnnotation.deviceId)
        }
    }

    // Stop custom device tracking when user activates native "follow me" tracking
    func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
        if mode == .follow || mode == .followWithHeading {
            locationViewModel?.stopTracking()
        }
    }

    // MARK: - Annotation view

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard let deviceAnnotation = annotation as? DeviceAnnotation else { return nil }

        let identifier = "DeviceAnnotation"
        var view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)

        if view == nil {
            view = MKAnnotationView(annotation: deviceAnnotation, reuseIdentifier: identifier)
            view?.canShowCallout = false
        } else {
            view?.annotation = deviceAnnotation
        }

        let isOnline = deviceAnnotation.isOnline
        let name = deviceAnnotation.title ?? ""
        let deviceColor = UIColor.fromHex(deviceAnnotation.colorHex)
        let dotColor: UIColor = isOnline ? deviceColor : deviceColor.withAlphaComponent(0.4)

        let dotSize: CGFloat = 14
        let glowColor = dotColor.withAlphaComponent(0.45)

        let font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        let textAttributes: [NSAttributedString.Key: Any] = [.font: font]
        let textSize = (name as NSString).size(withAttributes: textAttributes)
        let hPad: CGFloat = 8
        let vPad: CGFloat = 4
        let pillW = textSize.width + hPad * 2
        let pillH = textSize.height + vPad * 2
        let pillRadius = pillH / 2

        let arrowH: CGFloat = 6
        let arrowW: CGFloat = 10
        let gap: CGFloat = 2

        let totalW = max(pillW, dotSize + 8)
        let totalH = pillH + arrowH + gap + dotSize + 4
        let canvasSize = CGSize(width: totalW + 8, height: totalH + 4)

        UIGraphicsBeginImageContextWithOptions(canvasSize, false, 0)
        guard let ctx = UIGraphicsGetCurrentContext() else { return view }

        let centerX = canvasSize.width / 2

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 4, color: UIColor.black.withAlphaComponent(0.35).cgColor)

        let pillRect = CGRect(x: centerX - pillW / 2, y: 2, width: pillW, height: pillH)
        let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: pillRadius)
        UIColor(red: 0.10, green: 0.12, blue: 0.18, alpha: 0.95).setFill()
        pillPath.fill()

        ctx.restoreGState()

        let borderColor = dotColor.withAlphaComponent(isOnline ? 0.7 : 0.4)
        borderColor.setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        let textOrigin = CGPoint(x: centerX - textSize.width / 2, y: 2 + vPad)
        (name as NSString).draw(at: textOrigin, withAttributes: [
            .font: font,
            .foregroundColor: UIColor.white
        ])

        let arrowTop = pillRect.maxY
        let arrowPath = UIBezierPath()
        arrowPath.move(to: CGPoint(x: centerX - arrowW / 2, y: arrowTop))
        arrowPath.addLine(to: CGPoint(x: centerX, y: arrowTop + arrowH))
        arrowPath.addLine(to: CGPoint(x: centerX + arrowW / 2, y: arrowTop))
        arrowPath.close()
        UIColor(red: 0.10, green: 0.12, blue: 0.18, alpha: 0.95).setFill()
        arrowPath.fill()

        let dotCenterY = arrowTop + arrowH + gap + dotSize / 2
        let glowRect = CGRect(x: centerX - dotSize, y: dotCenterY - dotSize, width: dotSize * 2, height: dotSize * 2)
        let glowPath = UIBezierPath(ovalIn: glowRect)
        glowColor.setFill()
        glowPath.fill()

        let dotRect = CGRect(x: centerX - dotSize / 2, y: dotCenterY - dotSize / 2, width: dotSize, height: dotSize)
        let dotPath = UIBezierPath(ovalIn: dotRect)
        dotColor.setFill()
        dotPath.fill()

        let highlightRect = dotRect.insetBy(dx: 3, dy: 3)
        let highlight = UIBezierPath(ovalIn: highlightRect)
        dotColor.withAlphaComponent(0.5).setStroke()
        highlight.lineWidth = 1
        UIColor.white.withAlphaComponent(0.3).setFill()
        highlight.fill()

        let image = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()

        view?.image = image
        view?.centerOffset = CGPoint(x: 0, y: canvasSize.height / 2 - dotCenterY)

        return view
    }

    // MARK: - Overlay renderer

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let polyline = overlay as? MKPolyline {
            let renderer = MKPolylineRenderer(polyline: polyline)
            let color = UIColor.fromHex(polylineColorHex ?? "#45B7D1")
            renderer.strokeColor = color.withAlphaComponent(0.9)
            renderer.lineWidth = 3.5
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        return MKOverlayRenderer(overlay: overlay)
    }

    // MARK: - Polyline builders

    private func buildPolylines(from locations: [LocationDTO]) -> [MKPolyline] {
        guard locations.count >= 2 else { return [] }

        let sorted = locations.sorted { $0.time < $1.time }
        let coords = sorted.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        return buildPolylinesFromCoords(coords)
    }

    private func buildPolylinesFromCoords(_ coords: [CLLocationCoordinate2D]) -> [MKPolyline] {
        guard coords.count >= 2 else { return [] }

        var polylines: [MKPolyline] = []
        var currentSegment: [CLLocationCoordinate2D] = []

        for coord in coords {
            if currentSegment.isEmpty {
                currentSegment.append(coord)
                continue
            }

            let prev = currentSegment.last!
            let distance = haversineDistance(from: prev, to: coord)

            if distance > AppConfig.polylineSplitDistance {
                if currentSegment.count >= 2 {
                    polylines.append(MKPolyline(coordinates: currentSegment, count: currentSegment.count))
                }
                currentSegment = [coord]
            } else {
                currentSegment.append(coord)
            }
        }

        if currentSegment.count >= 2 {
            polylines.append(MKPolyline(coordinates: currentSegment, count: currentSegment.count))
        }

        return polylines
    }

    private func haversineDistance(from c1: CLLocationCoordinate2D, to c2: CLLocationCoordinate2D) -> Double {
        let earthRadius = 6371000.0
        let dLat = (c2.latitude - c1.latitude) * .pi / 180
        let dLon = (c2.longitude - c1.longitude) * .pi / 180
        let lat1 = c1.latitude * .pi / 180
        let lat2 = c2.latitude * .pi / 180

        let a = sin(dLat / 2) * sin(dLat / 2) +
                cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))

        return earthRadius * c
    }
}

extension UIColor {
    static func fromHex(_ hex: String) -> UIColor {
        var hexString = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if hexString.hasPrefix("#") { hexString.removeFirst() }
        guard hexString.count == 6, let rgb = UInt64(hexString, radix: 16) else {
            return UIColor(red: 0.27, green: 0.72, blue: 0.82, alpha: 1)
        }
        return UIColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension Color {
    init(hex: String) {
        var hexString = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if hexString.hasPrefix("#") { hexString.removeFirst() }
        let rgb = UInt64(hexString, radix: 16) ?? 0x45B7D1
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }

    func toHex() -> String {
        let uiColor = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        uiColor.getRed(&r, green: &g, blue: &b, alpha: nil)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}
