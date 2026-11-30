import CoreLocation

/// One GPS fix plus a street address to tag a finished sweep. Returns nil when permission is
/// denied or no fix arrives in time: tagging must never block or fail a save.
@MainActor
final class SweepLocator: NSObject, CLLocationManagerDelegate {
    private static let timeoutNanoseconds: UInt64 = 10_000_000_000
    private let manager = CLLocationManager()
    private var pending: CheckedContinuation<CLLocation?, Never>?

    static func current() async -> SavedLocation? {
        let locator = SweepLocator()
        guard let fix = await locator.fix() else { return nil }
        // Reverse geocoding asks Apple Maps for the address; without a network the coordinates still save.
        let place = try? await CLGeocoder().reverseGeocodeLocation(fix).first
        let address = place.map { [$0.name, $0.locality, $0.postalCode].compactMap { $0 }.joined(separator: ", ") }
        return SavedLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                             accuracy: fix.horizontalAccuracy, address: address?.isEmpty == false ? address : nil)
    }

    private func fix() async -> CLLocation? {
        await withCheckedContinuation { continuation in
            pending = continuation
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyBest
            respond(to: manager.authorizationStatus)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.timeoutNanoseconds)
                self?.finish(nil)
            }
        }
    }

    private func respond(to status: CLAuthorizationStatus) {
        switch status {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways: manager.requestLocation()
        default: finish(nil)
        }
    }

    private func finish(_ location: CLLocation?) {
        pending?.resume(returning: location)
        pending = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in if status != .notDetermined { self.respond(to: status) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        Task { @MainActor in self.finish(location) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
}
