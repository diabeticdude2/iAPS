import SwiftUI

/// Fork addition (weekly-report branch): Settings > Create Report.
/// Builds an on-demand report (raw data + summary, plus a small summary-only file) and shares it.
struct CreateReportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var range: DailyExportService.ReportRange = .last7
    @State private var working = false
    @State private var files: DailyExportService.ReportFiles?
    @State private var errorText: String?
    @State private var shareItems: [URL] = []
    @State private var showShare = false
    @State private var healthMessage: String?
    @AppStorage(DoctorPDF.nameKey) private var nameOnReport = ""

    var body: some View {
        NavigationView {
            List {
                Section {
                    Picker("Period", selection: $range) {
                        ForEach(DailyExportService.ReportRange.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Period")
                } footer: {
                    Text(
                        "A weekly report (Friday 9 AM to Friday 9 AM) is also made automatically every Friday and saved to iCloud Drive in the Weekly Reports folder."
                    )
                }

                Section {
                    Button {
                        create()
                    } label: {
                        HStack {
                            Text(working ? "Creating report…" : "Create Report")
                            if working {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(working)
                }

                if let files {
                    Section {
                        Button("Share Summary (small, for a chat)") { share([files.summary]) }
                        Button("Share Full Report (raw data + summary)") { share([files.raw]) }
                        Button("Share Both") { share([files.summary, files.raw]) }
                        if let pdf = files.pdf {
                            Button("Share PDF for Doctor") { share([pdf]) }
                        }
                    } header: {
                        Text("Report ready")
                    } footer: {
                        Text("Also saved to iCloud Drive in the Reports folder. On-demand reports are deleted after 90 days.")
                    }
                }

                Section {
                    TextField("Name on the PDF (optional)", text: $nameOnReport)
                        .textInputAutocapitalization(.words)
                } header: { Text("Doctor PDF") } footer: {
                    Text(
                        "Every report also makes a PDF for doctor visits (summary, glucose by time of day, daily table, lows, settings). Last 90 days is the usual choice for a visit."
                    )
                }

                Section {
                    Button("Allow Heart Rate, Workouts & Sleep") {
                        HealthReader.shared.requestAccess { ok, error in
                            healthMessage = error ?? (
                                ok
                                    ?
                                    "Done. Apple Health does not tell apps what you allowed; check Health > Sharing > Apps if reports show no data."
                                    : "Not allowed."
                            )
                        }
                    }
                    if let healthMessage { Text(healthMessage).font(.caption).foregroundStyle(.secondary) }
                } header: { Text("Apple Health") } footer: {
                    Text(
                        "Read only. Reports include heart rate (per hour), resting heart rate, workouts and sleep (asleep/awake times). Nothing is written to Apple Health."
                    )
                }

                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Create Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(activityItems: shareItems)
            }
        }
    }

    private func create() {
        working = true
        files = nil
        errorText = nil
        DailyExportService.shared.makeReport(range) { result in
            working = false
            switch result {
            case let .success(made): files = made
            case let .failure(error): errorText = error.localizedDescription
            }
        }
    }

    private func share(_ urls: [URL]) {
        shareItems = urls
        showShare = true
    }
}
