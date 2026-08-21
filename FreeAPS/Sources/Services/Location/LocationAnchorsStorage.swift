import Foundation
import Swinject

protocol LocationAnchorsStorage {
    func anchors() -> [GeoLocationAnchor]
    func add(_ anchor: GeoLocationAnchor)
    func delete(_ anchor: GeoLocationAnchor)
    func recordMeal(id: String, at anchorID: UUID)
    func defaultRadiusFeet() -> Double
    func setDefaultRadiusFeet(_ feet: Double)
}

final class BaseLocationAnchorsStorage: LocationAnchorsStorage, Injectable {
    @Injected() private var storage: FileStorage!
    private let processQueue = DispatchQueue(label: "BaseLocationAnchorsStorage.processQueue")
    private let radiusKey = "iAPS.geo.defaultRadiusFeet"
    private let defaultRadius: Double = 35

    init(resolver: Resolver) {
        injectServices(resolver)
    }

    func anchors() -> [GeoLocationAnchor] {
        processQueue.sync {
            storage.retrieve(OpenAPS.FreeAPS.geoAnchors, as: [GeoLocationAnchor].self) ?? []
        }
    }

    func add(_ anchor: GeoLocationAnchor) {
        processQueue.sync {
            var current = storage.retrieve(OpenAPS.FreeAPS.geoAnchors, as: [GeoLocationAnchor].self) ?? []
            current.removeAll { $0.id == anchor.id }
            current.append(anchor)
            storage.save(current, as: OpenAPS.FreeAPS.geoAnchors)
        }
    }

    func delete(_ anchor: GeoLocationAnchor) {
        processQueue.sync {
            var current = storage.retrieve(OpenAPS.FreeAPS.geoAnchors, as: [GeoLocationAnchor].self) ?? []
            current.removeAll { $0.id == anchor.id }
            storage.save(current, as: OpenAPS.FreeAPS.geoAnchors)
        }
    }

    func recordMeal(id: String, at anchorID: UUID) {
        processQueue.sync {
            var current = storage.retrieve(OpenAPS.FreeAPS.geoAnchors, as: [GeoLocationAnchor].self) ?? []
            guard let index = current.firstIndex(where: { $0.id == anchorID }) else { return }
            current[index].historicalMealIds.append(id)
            storage.save(current, as: OpenAPS.FreeAPS.geoAnchors)
        }
    }

    func defaultRadiusFeet() -> Double {
        let stored = UserDefaults.standard.double(forKey: radiusKey)
        return stored > 0 ? stored : defaultRadius
    }

    func setDefaultRadiusFeet(_ feet: Double) {
        UserDefaults.standard.set(feet, forKey: radiusKey)
    }
}
