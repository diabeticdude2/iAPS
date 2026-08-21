import SwiftUI
import Swinject

extension SmartLocations {
    struct RootView: BaseView {
        let resolver: Resolver
        @StateObject var state: StateModel

        init(resolver: Resolver) {
            self.resolver = resolver
            _state = StateObject(wrappedValue: StateModel(resolver: resolver))
        }

        var body: some View {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Slider(value: radiusBinding, in: 20 ... 100, step: 5) {
                            Text("Detection radius")
                        } minimumValueLabel: {
                            Text("20 ft")
                        } maximumValueLabel: {
                            Text("100 ft")
                        }
                        Text("Recognize venues within \(Int(state.radiusFeet)) ft")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: { Text("Detection radius") }

                Section {
                    TextField("Place name (e.g., McAlister's Deli)", text: $state.newAnchorName)
                    Button {
                        state.saveCurrentLocation()
                    } label: {
                        if state.saving {
                            HStack {
                                Text("Saving...")
                                Spacer()
                                ProgressView()
                            }
                        } else {
                            Text("Save current location")
                        }
                    }
                    .disabled(state.saving || state.newAnchorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: { Text("Add venue") } footer: {
                    Text("Stand at a venue and save it so iAPS can recognize it next time you log a meal.")
                }

                if let message = state.message {
                    Section {
                        Text(message)
                            .foregroundStyle(message.hasPrefix("Saved") ? .green : .red)
                    }
                }

                Section {
                    if state.anchors.isEmpty {
                        Text("No saved venues yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.anchors) { anchor in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(anchor.semanticName)
                                    Text("\(Int(anchor.radiusFeet)) ft · \(anchor.historicalMealIds.count) meals")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                        .onDelete(perform: delete)
                    }
                } header: { Text("Saved venues") }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .navigationBarTitle("Smart Locations")
            .navigationBarTitleDisplayMode(.automatic)
        }

        private var radiusBinding: Binding<Double> {
            Binding(
                get: { state.radiusFeet },
                set: { state.updateRadius($0) }
            )
        }

        private func delete(at offsets: IndexSet) {
            for index in offsets {
                state.delete(state.anchors[index])
            }
        }
    }
}
