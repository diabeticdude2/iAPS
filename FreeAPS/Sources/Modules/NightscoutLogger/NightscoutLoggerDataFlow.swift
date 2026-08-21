import Combine
import Foundation

enum NightscoutLogger {
    enum Config {
        static let enteredBy = "iAPS-CustomLogger"
    }

    static let bodySites = [
        "Abdomen",
        "Left Arm",
        "Right Arm",
        "Lower Back",
        "Upper Buttock"
    ]

    static func composeNotes(location: String?, notes: String?) -> String? {
        let loc = (location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if loc.isEmpty {
            let trimmed = (notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let notes, !notes.isEmpty {
            return "Location: \(loc); \(notes)"
        }
        return "Location: \(loc)"
    }
}

enum SensorEvent: String, CaseIterable, Identifiable {
    case change = "Sensor Change"
    case start = "Sensor Start"
    case stop = "Sensor Stop"

    var id: String { rawValue }

    var eventType: EventType {
        switch self {
        case .change: return .nsSensorChangeEvent
        case .start: return .nsSensorChange
        case .stop: return .nsSensorStop
        }
    }
}

enum LogStatus: Equatable {
    case idle
    case uploading
    case success(String)
    case failure(String)
}

protocol NightscoutLoggerProvider: Provider {}
