import SwiftUI
import Swinject

extension NightscoutLogger {
    struct RootView: BaseView {
        let resolver: Resolver
        @StateObject var state: StateModel

        init(resolver: Resolver) {
            self.resolver = resolver
            _state = StateObject(wrappedValue: StateModel(resolver: resolver))
        }

        var body: some View {
            Form {
                statusSection

                Section {
                    SiteChipSelector(sites: NightscoutLogger.bodySites, selection: $state.podLocation)
                    TextField("Notes (e.g., pod 3, prime ok)", text: $state.podNotes)
                    Button("Log Site Change") { state.logSiteChange() }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.status == .uploading)
                } header: { Text("Omnipod") }

                Section {
                    SiteChipSelector(sites: NightscoutLogger.bodySites, selection: $state.sensorLocation)
                    TextField("Notes (e.g., Sensor Code: 5931)", text: $state.sensorNotes)
                    HStack(spacing: 8) {
                        ForEach(SensorEvent.allCases) { event in
                            Button(event.rawValue) { state.logSensor(event) }
                                .buttonStyle(.bordered)
                                .font(.footnote)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(state.status == .uploading)
                } header: { Text("Dexcom Sensor") }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .navigationBarTitle("Nightscout Logger")
            .navigationBarTitleDisplayMode(.automatic)
        }

        @ViewBuilder private var statusSection: some View {
            switch state.status {
            case .idle:
                EmptyView()
            case .uploading:
                Section {
                    HStack {
                        Text("Uploading...")
                        Spacer()
                        ProgressView()
                    }
                }
            case let .success(event):
                Section {
                    Label("Logged: \(event)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            case let .failure(message):
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
    }
}

private struct SiteChipSelector: View {
    let sites: [String]
    @Binding var selection: String?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
            ForEach(sites, id: \.self) { site in
                let selected = selection == site
                Text(site)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(selected ? Color.loopGreen.opacity(0.25) : Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(selected ? Color.loopGreen : .clear, lineWidth: 1))
                    .contentShape(Capsule())
                    .onTapGesture {
                        selection = selected ? nil : site
                    }
            }
        }
        .buttonStyle(.plain)
    }
}
