#if os(iOS) && canImport(CoreLocation)
import Foundation
import CoreLocation

/// Lightweight on-demand GPS location provider for geotagging downloaded camera photos
/// via `PHAssetCreationRequest.location` without re-encoding originals.
@MainActor
final class PhoneLocationProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var latestLocation: CLLocation?
    @Published private(set) var authorizationStatus: CLAuthorizationStatus

    private let manager = CLLocationManager()
    private var lastFixAt: Date = .distantPast
    private let cacheFreshnessSeconds: TimeInterval = 180

    override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 50
    }

    /// On-demand GPS fetch: reuses a fresh fix (< 3 min) and shuts down the GPS radio immediately once locked.
    func startUpdating() {
        if let loc = latestLocation,
           loc.horizontalAccuracy > 0,
           loc.horizontalAccuracy <= 100,
           Date().timeIntervalSince(lastFixAt) < cacheFreshnessSeconds {
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            break
        }
    }

    func stopUpdating() {
        manager.stopUpdatingLocation()
    }

    var coordinateSummary: String {
        guard let loc = latestLocation else {
            switch authorizationStatus {
            case .denied, .restricted:
                return "定位权限被拒绝"
            case .notDetermined:
                return "未授权定位"
            default:
                return "正在获取 GPS..."
            }
        }
        return String(format: "%.5f, %.5f (±%.0fm)",
                      loc.coordinate.latitude,
                      loc.coordinate.longitude,
                      max(0, loc.horizontalAccuracy))
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.startUpdating()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            self.latestLocation = loc
            self.lastFixAt = Date()
            // Immediately power down GPS radio once we have an accurate fix to avoid continuous thermal drain.
            if loc.horizontalAccuracy > 0 && loc.horizontalAccuracy <= 100 {
                self.manager.stopUpdatingLocation()
            }
        }
    }
}
#endif
