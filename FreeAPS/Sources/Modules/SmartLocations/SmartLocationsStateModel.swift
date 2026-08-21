import Combine
import CoreLocation
import Foundation
import SwiftUI

extension SmartLocations {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() private var locationManager: LocationManager!
        @Injected() private var anchorsStorage: LocationAnchorsStorage!

        @Published var anchors: [GeoLocationAnchor] = []
        @Published var radiusFeet: Double = 35
        @Published var newAnchorName = ""
        @Published var saving = false
        @Published var message: String?

        override func subscribe() {
            radiusFeet = anchorsStorage.defaultRadiusFeet()
            anchors = anchorsStorage.anchors()
        }

        func updateRadius(_ feet: Double) {
            let clamped = min(max(feet, 20), 100)
            radiusFeet = clamped
            anchorsStorage.setDefaultRadiusFeet(clamped)
        }

        func saveCurrentLocation() {
            let name = newAnchorName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                message = "Enter a name for this place"
                return
            }
            saving = true
            message = nil
            locationManager.requestCurrentLocation()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] completion in
                    guard let self else { return }
                    self.saving = false
                    if case let .failure(error) = completion {
                        self.message = error.localizedDescription
                    }
                } receiveValue: { [weak self] location in
                    guard let self else { return }
                    let anchor = GeoLocationAnchor(
                        id: UUID(),
                        latitude: location.coordinate.latitude,
                        longitude: location.coordinate.longitude,
                        radiusFeet: self.radiusFeet,
                        semanticName: name,
                        historicalMealIds: []
                    )
                    self.anchorsStorage.add(anchor)
                    self.anchors = self.anchorsStorage.anchors()
                    self.newAnchorName = ""
                    self.message = "Saved \"\(name)\""
                }
                .store(in: &lifetime)
        }

        func delete(_ anchor: GeoLocationAnchor) {
            anchorsStorage.delete(anchor)
            anchors = anchorsStorage.anchors()
        }
    }
}
