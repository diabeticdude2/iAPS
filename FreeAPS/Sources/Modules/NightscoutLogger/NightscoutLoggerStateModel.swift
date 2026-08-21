import Combine
import Foundation
import SwiftUI

extension NightscoutLogger {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() private var nightscoutManager: NightscoutManager!

        @Published var podLocation: String?
        @Published var podNotes = ""
        @Published var sensorLocation: String?
        @Published var sensorNotes = ""
        @Published var status: LogStatus = .idle

        override func subscribe() {}

        func logSiteChange() {
            log(eventType: .nsSiteChange, location: podLocation, notes: podNotes)
        }

        func logSensor(_ event: SensorEvent) {
            log(eventType: event.eventType, location: sensorLocation, notes: sensorNotes)
        }

        private func log(eventType: EventType, location: String?, notes: String) {
            guard status != .uploading else { return }
            status = .uploading
            let composed = NightscoutLogger.composeNotes(location: location, notes: notes)
            nightscoutManager
                .uploadManualTreatment(eventType: eventType, notes: composed, enteredBy: NightscoutLogger.Config.enteredBy)
                .receive(on: DispatchQueue.main)
                .sink { completion in
                    switch completion {
                    case .finished:
                        self.status = .success(eventType.rawValue)
                    case let .failure(error):
                        self.status = .failure(error.localizedDescription)
                    }
                } receiveValue: {}
                .store(in: &lifetime)
        }
    }
}
