import SwiftUI

/// Fork addition (weekly-report branch).
///
/// Shown after `SettingsBackupService` repaired settings at launch. The restored values are ALREADY
/// active — the loop never runs on factory defaults while this screen waits. The user can keep the
/// restore or undo it, per setting or all at once.
struct SettingsRestoreReviewView: View {
    @State var events: [SettingsBackupService.RestoreEvent]
    /// Called after an undo changed a file on disk, so in-memory copies can be reloaded.
    let onFileChanged: (String) -> Void
    let onFinished: () -> Void

    /// "eventID|key" for every field the user has undone on this screen.
    @State private var undone: Set<String> = []
    @State private var undoFailed = false

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(
                        "Some settings were missing or had been reset to factory defaults. iAPS restored them from your last backup, and the restored values are already in use.\n\nKeep them, or undo any you don't want."
                    )
                    .font(.callout)
                }

                ForEach(events) { event in
                    Section(
                        header: Text("\(fileTitle(event.file)) — \(shortReason(event.reason))"),
                        footer: Text(footer(for: event))
                    ) {
                        ForEach(event.fields, id: \.key) { field in
                            row(event: event, field: field)
                        }
                    }
                }
            }
            .navigationTitle("Settings Restored")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Undo All", role: .destructive) { undoAll() }
                        .disabled(!hasUndoableFields)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { finish() }
                }
            }
            .alert("Undo failed", isPresented: $undoFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The restored value is still in use. Change it by hand in Settings if needed.")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .interactiveDismissDisabled()
    }

    // MARK: - Rows

    @ViewBuilder private func row(
        event: SettingsBackupService.RestoreEvent,
        field: SettingsBackupService.RestoredField
    ) -> some View {
        let id = "\(event.id.uuidString)|\(field.key)"
        let isUndone = undone.contains(id)
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(field.key.isEmpty ? "Entire file" : displayName(field.key))
                    .font(.body)
                if field.key.isEmpty {
                    Text(
                        field
                            .before == nil ? "File was missing — restored from backup" :
                            "File was unreadable — restored from backup"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text("\(field.before.map(cleanNumber) ?? "missing")  →  \(cleanNumber(field.after))")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(isUndone ? .secondary : .primary)
                }
            }
            Spacer()
            if isUndone {
                Text("Undone").font(.caption).foregroundStyle(.secondary)
            } else if canUndo(field) {
                Button("Undo") { undo(event: event, keys: [field.key]) }
                    .buttonStyle(.bordered)
            } else {
                Text("Kept").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// A whole file that was missing has no "before" state; undoing it would only mean going back to
    /// factory defaults, which is what the repair exists to prevent. That case is keep-only.
    private func canUndo(_ field: SettingsBackupService.RestoredField) -> Bool {
        !(field.key.isEmpty && field.before == nil)
    }

    private var hasUndoableFields: Bool {
        events.contains { event in
            event.fields.contains { canUndo($0) && !undone.contains("\(event.id.uuidString)|\($0.key)") }
        }
    }

    // MARK: - Actions

    private func undo(event: SettingsBackupService.RestoreEvent, keys: Set<String>) {
        if SettingsBackupService.shared.undo(event.id, keys: keys) {
            for key in keys { undone.insert("\(event.id.uuidString)|\(key)") }
            onFileChanged(event.file)
        } else {
            undoFailed = true
        }
    }

    private func undoAll() {
        for event in events {
            let keys = Set(
                event.fields.filter { canUndo($0) && !undone.contains("\(event.id.uuidString)|\($0.key)") }
                    .map(\.key)
            )
            if keys.isNotEmpty { undo(event: event, keys: keys) }
        }
    }

    private func finish() {
        for event in events {
            let undoneCount = event.fields.filter { undone.contains("\(event.id.uuidString)|\($0.key)") }.count
            let resolution = undoneCount == 0 ? "kept" : (undoneCount == event.fields.count ? "undone" : "partly undone")
            SettingsBackupService.shared.resolve(event.id, as: resolution)
        }
        onFinished()
    }

    // MARK: - Labels

    /// Older log entries stored numbers as 2.2000000000000002; show the shortest form (2.2).
    private func cleanNumber(_ text: String) -> String {
        guard let value = Double(text), value.isFinite else { return text }
        return "\(value)".replacingOccurrences(of: ".0", with: "", options: [.anchored, .backwards])
    }

    private func shortReason(_ reason: String) -> String {
        switch reason {
        case "missing": return "file was missing"
        case "unreadable": return "file unreadable"
        default: return "values reset"
        }
    }

    private func footer(for event: SettingsBackupService.RestoreEvent) -> String {
        let reason: String
        switch event.reason {
        case "missing": reason = "File was missing"
        case "unreadable": reason = "File could not be read"
        default: reason = "Values had been reset to factory defaults"
        }
        let from = event.source == "iCloud" ? "the iCloud backup" : "the backup"
        return "\(reason). Restored from \(from) saved \(event.backupSavedAt.formatted(date: .abbreviated, time: .shortened))."
    }

    private func fileTitle(_ file: String) -> String {
        switch file {
        case OpenAPS.FreeAPS.settings: return "App settings (Auto ISF, UI/UX, Nightscout)"
        case OpenAPS.Settings.settings: return "Pump settings"
        case OpenAPS.Settings.preferences: return "OpenAPS preferences"
        case OpenAPS.Settings.basalProfile: return "Basal profile"
        case OpenAPS.Settings.insulinSensitivities: return "Insulin sensitivities"
        case OpenAPS.Settings.carbRatios: return "Carb ratios"
        case OpenAPS.Settings.bgTargets: return "Target glucose"
        default: return file
        }
    }

    private func displayName(_ key: String) -> String {
        let names: [String: String] = [
            "autoisf": "Enable Auto ISF",
            "autocr": "Enable Auto CR",
            "autoisf_max": "Auto ISF Max",
            "autoisf_min": "Auto ISF Min",
            "smbDeliveryRatioMin": "SMB Delivery Ratio Minimum",
            "smbDeliveryRatioMax": "SMB Delivery Ratio Maximum",
            "smbDeliveryRatioBGrange": "SMB Delivery Ratio BG Range",
            "higherISFrangeWeight": "ISF weight for higher BG (bg)",
            "lowerISFrangeWeight": "ISF weight for lower BG",
            "postMealISFweight": "ISF weight for postprandial rise (pp)",
            "autoISFhourlyChange": "Duration weight (dura)",
            "enableBGacceleration": "Enable BG acceleration",
            "bgAccelISFweight": "ISF weight while BG accelerates (acce)",
            "bgBrakeISFweight": "ISF weight while BG decelerates",
            "iobThresholdPercent": "Max IOB Threshold Percent",
            "use_B30": "Activate B30",
            "ketoProtect": "Keto Protection",
            "nightTime": "Disable during nighttime",
            "maxBasal": "Max Basal",
            "maxBolus": "Max Bolus",
            "insulinActionCurve": "Insulin action curve (DIA)",
            "maxIOB": "Max IOB",
            "isUploadEnabled": "Nightscout upload",
            "nightscoutFetchEnabled": "Nightscout fetch",
            "skipBolusScreenAfterCarbs": "Skip bolus screen after carbs",
            "useTargetButton": "Temp Targets button",
            "closedLoop": "Closed loop",
            "high": "Statistics high limit",
            "low": "Statistics low limit"
        ]
        return names[key] ?? key
    }
}
