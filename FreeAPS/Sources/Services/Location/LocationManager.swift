import Combine
import CoreLocation
import Foundation

protocol LocationManager {
    func authorizationStatus() -> CLAuthorizationStatus
    func requestCurrentLocation() -> AnyPublisher<CLLocation, Error>
}

final class BaseLocationManager: NSObject, LocationManager {
    private let manager = CLLocationManager()
    private var promise: Future<CLLocation, Error>.Promise?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func authorizationStatus() -> CLAuthorizationStatus {
        CLLocationManager.authorizationStatus()
    }

    func requestCurrentLocation() -> AnyPublisher<CLLocation, Error> {
        Future { [weak self] promise in
            self?.promise = promise
            self?.manager.requestWhenInUseAuthorization()
            self?.manager.requestLocation()
        }
        .eraseToAnyPublisher()
    }
}

extension BaseLocationManager: CLLocationManagerDelegate {
    func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        promise?(.success(location))
        promise = nil
    }

    func locationManager(_: CLLocationManager, didFailWithError error: Error) {
        promise?(.failure(error))
        promise = nil
    }
}
