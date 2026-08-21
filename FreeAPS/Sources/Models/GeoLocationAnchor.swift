import Foundation

struct GeoLocationAnchor: JSON, Equatable, Identifiable {
    let id: UUID
    let latitude: Double
    let longitude: Double
    let radiusFeet: Double
    let semanticName: String
    var historicalMealIds: [String]
}
