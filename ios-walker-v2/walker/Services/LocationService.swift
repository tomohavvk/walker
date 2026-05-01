import Foundation
import CoreLocation
import Combine
import os

final class LocationService: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var lastLocation: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    /// Every batch iOS hands us, in chronological order. Separate from
    /// `lastLocation` because CoreLocation can deliver multiple points
    /// in one callback (backgrounded apps, after a GPS re-fix, slow
    /// fixes while driving) and taking only `.last` punches gaps in
    /// the recorded polyline. UI that only cares about "where am I
    /// right now" still reads `lastLocation`.
    let locationBatch = PassthroughSubject<[CLLocation], Never>()

    private let locationManager = CLLocationManager()
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "LocationService")

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = AppConfig.locationDistanceFilter
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.showsBackgroundLocationIndicator = true
    }

    func requestPermissions() {
        let status = locationManager.authorizationStatus
        switch status {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    func startUpdating() {
        guard CLLocationManager.locationServicesEnabled() else {
            logger.warning("Location services disabled")
            return
        }

        let status = locationManager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            logger.info("Location not authorized yet, skipping start")
            return
        }

        locationManager.startUpdatingLocation()
        locationManager.startUpdatingHeading()
    }

    func stopUpdating() {
        locationManager.stopUpdatingLocation()
        locationManager.stopUpdatingHeading()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !locations.isEmpty else { return }
        // Publish the whole batch first so the recorder can persist every
        // point; then assign the newest to `lastLocation` for the map.
        locationBatch.send(locations)
        lastLocation = locations.last

        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        } else {
            locationManager.desiredAccuracy = kCLLocationAccuracyBest
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        logger.info("Authorization status changed: \(String(describing: manager.authorizationStatus.rawValue))")

        switch manager.authorizationStatus {
        case .authorizedWhenInUse:
            startUpdating()
            locationManager.requestAlwaysAuthorization()
        case .authorizedAlways:
            startUpdating()
        case .denied, .restricted:
            stopUpdating()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        logger.error("Location error: \(error.localizedDescription)")
    }
}
