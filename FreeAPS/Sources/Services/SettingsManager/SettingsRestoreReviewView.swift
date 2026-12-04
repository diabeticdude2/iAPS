import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
    /// Text at the top of the screen; nil = the launch-repair wording.
    var intro: String? = nil

    /// "eventID|key" for every field the user has undone on this screen.
    @State private var undone: Set<String> = []
    @State private var undoFailed = false

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(
                        intro ??
                            "Some settings were missing or had been reset to factory defaults. iAPS restored them from your last backup, and the restored values are already in use.\n\nKeep them, or undo any you don't want."
                    )
                    .font(.callout)
                }

                ForEach(events) { event in
                    Section(
                        header: Text("\(Self.fileTitle(event.file)) — \(shortReason(event.reason))"),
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
                Text(field.key.isEmpty ? "Entire file" : Self.displayName(field.key))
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
                    Text("\(field.before.map(Self.cleanNumber) ?? "missing")  →  \(Self.cleanNumber(field.after))")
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
    static func cleanNumber(_ text: String) -> String {
        guard let value = Double(text), value.isFinite else { return text }
        return "\(value)".replacingOccurrences(of: ".0", with: "", options: [.anchored, .backwards])
    }

    private func shortReason(_ reason: String) -> String {
        switch reason {
        case "missing": return "file was missing"
        case "unreadable": return "file unreadable"
        case "manual-import": return "imported from file"
        default: return "values reset"
        }
    }

    private func footer(for event: SettingsBackupService.RestoreEvent) -> String {
        let reason: String
        switch event.reason {
        case "missing": reason = "File was missing"
        case "unreadable": reason = "File could not be read"
        case "manual-import":
            let check = event.source == "file-unverified" ? " The file's signature could not be verified." : ""
            return "Imported from a backup file saved \(event.backupSavedAt.formatted(date: .abbreviated, time: .shortened)).\(check)"
        default: reason = "Values had been reset to factory defaults"
        }
        let from = event.source == "iCloud" ? "the iCloud backup" : "the backup"
        return "\(reason). Restored from \(from) saved \(event.backupSavedAt.formatted(date: .abbreviated, time: .shortened))."
    }

    static func fileTitle(_ file: String) -> String {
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

    static func displayName(_ key: String) -> String {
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
            "low": "Statistics low limit",
            "insulin_action_curve": "Insulin action time (DIA)",
            "insulinPeakTime": "Insulin peak time",
            "useCustomPeakTime": "Use custom peak time",
            "curve": "Insulin curve",
            "ketoProtectBasalPercent": "Keto protection basal %",
            "ketoProtectBasalAbsolut": "Keto protection basal U/hr"
        ]
        return names[key] ?? key
    }
}

/// Fork addition (weekly-report branch): "Import Settings from File".
///
/// Pick an `iAPS-settings-….json` backup in Files (iCloud Drive → iAPS Settings Backups, or any copy).
/// Every difference against the current settings is listed old → new. Values outside a known limit are
/// never applied; they are listed at the end with the allowed range and a suggested value.
struct SettingsImportView: View {
    /// Called for every settings file the import (or a later undo) rewrote, so in-memory copies reload.
    let onFileChanged: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var preview: SettingsBackupService.ImportPreview?
    @State private var selected: Set<String> = []
    @State private var errorText: String?
    @State private var confirmApply = false
    @State private var appliedEvents: [SettingsBackupService.RestoreEvent] = []
    @State private var applied = false
    @State private var showReview = false
    @State private var copied = false

    var body: some View {
        NavigationView {
            List {
                if let preview {
                    previewSections(preview)
                } else {
                    Section {
                        Text(
                            "Choose an iAPS settings backup file (iAPS-settings-….json). You will see every setting that differs from what is on this phone before anything changes."
                        )
                        .font(.callout)
                        Button("Choose Backup File…") { showPicker = true }
                    }
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Import Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.json]) { result in
                load(result)
            }
            .alert("Apply \(selected.count) settings?", isPresented: $confirmApply) {
                Button("Apply", role: .destructive) { apply() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The loop uses the new values right away. You can undo them on the next screen.")
            }
            .sheet(isPresented: $showReview) {
                SettingsRestoreReviewView(
                    events: appliedEvents,
                    onFileChanged: onFileChanged,
                    onFinished: { showReview = false },
                    intro: "These settings were imported from the backup file and are already in use.\n\nKeep them, or undo any you don't want."
                )
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder private func previewSections(_ preview: SettingsBackupService.ImportPreview) -> some View {
        Section(header: Text("Backup file")) {
            Text("Made \(preview.createdAt.formatted(date: .abbreviated, time: .shortened)) by iAPS \(preview.appVersion)")
                .font(.callout)
            if !applied {
                Button("Choose a Different File…") { showPicker = true }
            }
        }

        ForEach(preview.files) { importFile in
            Section(
                header: Text(SettingsRestoreReviewView.fileTitle(importFile.file)),
                footer: Text(importFooter(importFile))
                    .foregroundStyle(importFile.verified ? Color.secondary : Color.orange)
            ) {
                if importFile.changes.isEmpty {
                    Text("Same as this phone — nothing to import").foregroundStyle(.secondary)
                } else {
                    ForEach(importFile.changes) { change in
                        changeRow(change)
                    }
                    let selectable = importFile.changes.filter { !$0.outOfRange }.map(\.id)
                    if !applied, selectable.count > 1 {
                        Button(selectable.allSatisfy { selected.contains($0) } ? "Select None" : "Select All") {
                            if selectable.allSatisfy({ selected.contains($0) }) {
                                selected.subtract(selectable)
                            } else {
                                selected.formUnion(selectable)
                            }
                        }
                    }
                }
            }
        }

        if preview.problems.isNotEmpty {
            Section(header: Text("Could not be read")) {
                ForEach(preview.problems, id: \.self) { file in
                    Text(SettingsRestoreReviewView.fileTitle(file)).foregroundStyle(.red)
                }
            }
        }

        if applied {
            Section {
                Text("Imported \(appliedEvents.flatMap(\.fields).count) settings.").font(.headline)
                Button("Review or Undo") { showReview = true }
            }
        } else {
            Section {
                Button("Apply \(selected.count) Selected Settings") { confirmApply = true }
                    .disabled(selected.isEmpty)
            }
        }

        let outOfRange = preview.outOfRange
        if outOfRange.isNotEmpty {
            Section(
                header: Text("Not applied — out of range"),
                footer: Text("These values were NOT imported. Enter them by hand in Settings if you really want them.")
            ) {
                ForEach(outOfRange) { change in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name(change)).font(.headline)
                        Text("In file: \(clean(change.imported))")
                        Text("Allowed: \(change.limit?.text ?? "") (\(change.limit?.source ?? ""))")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Suggested: \(change.suggested ?? "")").foregroundStyle(.orange)
                    }
                }
                Button(copied ? "Copied" : "Copy This List") {
                    UIPasteboard.general.string = outOfRangeText(outOfRange)
                    copied = true
                }
            }
        }
    }

    @ViewBuilder private func changeRow(_ change: SettingsBackupService.ImportChange) -> some View {
        let label = VStack(alignment: .leading, spacing: 3) {
            Text(name(change))
            Text("\(change.current.map(clean) ?? "missing")  →  \(clean(change.imported))")
                .font(.callout)
                .foregroundStyle(change.outOfRange ? Color.red : Color.secondary)
            if change.outOfRange {
                Text("Out of range (\(change.limit?.text ?? "")) — not applied").font(.caption).foregroundStyle(.red)
            }
        }
        if change.outOfRange || applied {
            label
        } else {
            Toggle(isOn: Binding(
                get: { selected.contains(change.id) },
                set: { isOn in
                    if isOn { selected.insert(change.id) } else { selected.remove(change.id) }
                }
            )) { label }
        }
    }

    // MARK: - Actions

    private func load(_ result: Result<URL, Error>) {
        errorText = nil
        switch result {
        case let .success(url):
            do {
                let newPreview = try SettingsBackupService.shared.previewImport(from: url)
                preview = newPreview
                applied = false
                appliedEvents = []
                copied = false
                // Pre-select in-range changes only from backups this iAPS verified.
                selected = Set(
                    newPreview.files.filter(\.verified).flatMap(\.changes).filter { !$0.outOfRange }.map(\.id)
                )
            } catch {
                preview = nil
                errorText = error.localizedDescription
            }
        case let .failure(error):
            errorText = error.localizedDescription
        }
    }

    private func apply() {
        guard let preview else { return }
        let events = SettingsBackupService.shared.applyImport(preview, selected: selected)
        appliedEvents = events
        applied = true
        for file in Set(events.map(\.file)) {
            onFileChanged(file)
        }
        if events.isEmpty {
            errorText = "Nothing was imported."
        } else {
            showReview = true
        }
    }

    // MARK: - Labels

    /// Verified / not verified note, only for files that have something to import.
    private func importFooter(_ importFile: SettingsBackupService.ImportFile) -> String {
        guard importFile.changes.isNotEmpty else { return "" }
        var text = importFile.verified ?
            "Verified: this backup was made by this iAPS." :
            "NOT verified: this backup was made by another phone or app, or was changed. Check every value before you select it."
        if importFile.file == OpenAPS.Settings.settings {
            text +=
                "\n\nAfter importing pump settings, open Settings → Pump Settings and tap Save so the pump gets the new limits."
        }
        return text
    }

    private func name(_ change: SettingsBackupService.ImportChange) -> String {
        change.key.isEmpty ? "Entire file" : SettingsRestoreReviewView.displayName(change.key)
    }

    private func clean(_ text: String) -> String {
        SettingsRestoreReviewView.cleanNumber(text)
    }

    private func outOfRangeText(_ changes: [SettingsBackupService.ImportChange]) -> String {
        "iAPS settings NOT imported (out of range):\n" + changes.map { change in
            "- \(SettingsRestoreReviewView.fileTitle(change.file)) / \(name(change)): in file \(clean(change.imported)), allowed \(change.limit?.text ?? ""), suggested \(change.suggested ?? "")"
        }.joined(separator: "\n")
    }
}
