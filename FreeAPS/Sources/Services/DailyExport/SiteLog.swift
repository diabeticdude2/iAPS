import Foundation
import SwiftUI

/// Fork addition (weekly-report branch): pod and Dexcom sensor site log.
///
/// Ported from the Aug 2026 fork's Nightscout Logger, but saved ON THE PHONE (Application Support/SiteLog),
/// not only sent to Nightscout. Every daily file and report includes the entries, and reports work out how
/// long each pod and sensor lasted. Plain JSON file, no Core Data change, so no database migration risk.
/// Nothing here changes dosing.
struct SiteLogEntry: Codable, Identifiable, Equatable {
    /// pod / sensor = site changes; problem = equipment problem; rescue = rescue carbs; note = free-text note.
    enum Kind: String, Codable { case pod, sensor, problem, rescue, note }

    let id: UUID
    let kind: Kind
    /// "Pod Change", "Sensor Change", "Sensor Start" or "Sensor Stop"
    let event: String
    let site: String?
    let notes: String?
    /// When it happened (can be set back in time when logging after the fact).
    let at: Date
    /// When it was entered.
    let loggedAt: Date
    /// Rescue carbs only: grams eaten.
    var grams: Double? = nil
}

final class SiteLogStore {
    static let shared = SiteLogStore()

    static let bodySites = ["Abdomen", "Left Arm", "Right Arm", "Lower Back", "Upper Buttock"]

    static let problemTypes = [
        "Occlusion", "Pod Failure / Alarm", "Pod Pulled Early", "Sensor Failure / Signal Loss",
        "Sensor Pulled Early", "Site Problem (pain, bleeding, kink)", "Other"
    ]

    private let queue = DispatchQueue(label: "SiteLogStore.queue")
    private let fileManager = FileManager.default

    private init() {}

    private var fileURL: URL? {
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let folder = support.appendingPathComponent("SiteLog", isDirectory: true)
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("site-log.json")
    }

    private func load() -> [SiteLogEntry] {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SiteLogEntry].self, from: data)) ?? []
    }

    private func save(_ entries: [SiteLogEntry]) {
        guard let url = fileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries.sorted { $0.at < $1.at }) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func all() -> [SiteLogEntry] {
        queue.sync { load().sorted { $0.at < $1.at } }
    }

    func add(_ entry: SiteLogEntry) {
        queue.sync {
            var entries = load()
            entries.append(entry)
            save(entries)
        }
        info(.service, "SiteLog: \(entry.event) at \(entry.site ?? "no site")")
    }

    func delete(_ id: UUID) {
        queue.sync {
            save(load().filter { $0.id != id })
        }
    }

    // MARK: - For the daily export and reports

    private func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }

    /// Entries in [from, to) as JSON-ready dictionaries.
    func exportRows(from: Date, to: Date) -> [[String: Any]] {
        all().filter { $0.at >= from && $0.at < to }.map { e in
            var row: [String: Any] = ["at": iso(e.at), "kind": e.kind.rawValue, "event": e.event, "loggedAt": iso(e.loggedAt)]
            if let site = e.site { row["site"] = site }
            if let notes = e.notes, !notes.isEmpty { row["notes"] = notes }
            if let grams = e.grams { row["grams"] = NSDecimalNumber(string: String(format: "%.0f", grams)) }
            return row
        }
    }

    /// Totals for the report summary: rescue carbs (both kinds), equipment problems by type, notes.
    func eventSummary(from: Date, to: Date) -> [String: Any] {
        let list = all().filter { $0.at >= from && $0.at < to }
        let rescue = list.filter { $0.kind == .rescue }
        var problems: [String: Int] = [:]
        for p in list where p.kind == .problem { problems[p.event, default: 0] += 1 }
        func grams(_ entries: [SiteLogEntry]) -> NSDecimalNumber {
            NSDecimalNumber(string: String(format: "%.0f", entries.reduce(0) { $0 + ($1.grams ?? 0) }))
        }
        let viaHypo = rescue.filter { $0.event == "Hypo Treatment" }
        let logOnly = rescue.filter { $0.event != "Hypo Treatment" }
        return [
            "rescueCarbsCount": rescue.count,
            "rescueCarbsGrams": grams(rescue),
            "rescueViaHypoTreatmentCount": viaHypo.count,
            "rescueViaHypoTreatmentGrams": grams(viaHypo),
            "rescueLogOnlyCount": logOnly.count,
            "rescueLogOnlyGrams": grams(logOnly),
            "equipmentProblems": problems,
            "noteCount": list.filter { $0.kind == .note }.count
        ]
    }

    /// Each pod and each sensor that STARTED in [from, to): where, when, and how long it lasted (hours until the next
    /// change of the same kind; nil = still on). A sensor's life starts at "Sensor Change" or "Sensor Start".
    func lifetimes(from: Date, to: Date) -> [[String: Any]] {
        let entries = all()
        func starts(_ kind: SiteLogEntry.Kind) -> [SiteLogEntry] {
            entries
                .filter {
                    $0.kind == kind && ($0.event == "Pod Change" || $0.event == "Sensor Change" || $0.event == "Sensor Start") }
        }
        var rows: [[String: Any]] = []
        for kind in [SiteLogEntry.Kind.pod, .sensor] {
            let list = starts(kind)
            for (index, entry) in list.enumerated() where entry.at >= from && entry.at < to {
                var row: [String: Any] = ["kind": kind.rawValue, "start": iso(entry.at)]
                if let site = entry.site { row["site"] = site }
                // A sensor's life also ends at a "Sensor Stop".
                let end: Date? = {
                    let nextStart = index + 1 < list.count ? list[index + 1].at : nil
                    guard kind == .sensor else { return nextStart }
                    let stop = entries.first { $0.kind == .sensor && $0.event == "Sensor Stop" && $0.at > entry.at }?.at
                    switch (nextStart, stop) {
                    case let (a?, b?): return min(a, b)
                    case let (a?, nil): return a
                    case let (nil, b?): return b
                    default: return nil
                    }
                }()
                if let end {
                    row["end"] = iso(end)
                    row["hours"] = NSDecimalNumber(string: String(format: "%.1f", end.timeIntervalSince(entry.at) / 3600))
                } else {
                    row["stillOn"] = true
                    row["hoursSoFar"] = NSDecimalNumber(string: String(format: "%.1f", Date().timeIntervalSince(entry.at) / 3600))
                }
                rows.append(row)
            }
        }
        return rows.sorted { ($0["start"] as? String ?? "") < ($1["start"] as? String ?? "") }
    }
}

// MARK: - Screen (Settings > Site Log)

struct SiteLogView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var podSite: String?
    @State private var podNotes = ""
    @State private var podTime = Date()
    @State private var sensorSite: String?
    @State private var sensorNotes = ""
    @State private var sensorTime = Date()
    @State private var problemType = SiteLogStore.problemTypes[0]
    @State private var problemNotes = ""
    @State private var problemTime = Date()
    @State private var rescueGrams: Double = 15
    @State private var rescueNotes = ""
    @State private var rescueTime = Date()
    @State private var noteText = ""
    @State private var entries: [SiteLogEntry] = []
    @State private var message: String?
    @State private var pendingDelete: SiteLogEntry?

    var body: some View {
        NavigationView {
            Form {
                if let message {
                    Section { Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                }

                Section {
                    SiteChips(sites: SiteLogStore.bodySites, selection: $podSite)
                    TextField("Notes (optional)", text: $podNotes)
                    DatePicker("When", selection: $podTime, in: ...Date())
                    Button("Log Pod Change") { log(kind: .pod, event: "Pod Change", site: podSite, notes: podNotes, at: podTime) }
                } header: { Text("Pod") }

                Section {
                    SiteChips(sites: SiteLogStore.bodySites, selection: $sensorSite)
                    TextField("Notes (e.g. sensor code)", text: $sensorNotes)
                    DatePicker("When", selection: $sensorTime, in: ...Date())
                    HStack(spacing: 8) {
                        ForEach(["Sensor Change", "Sensor Start", "Sensor Stop"], id: \.self) { event in
                            Button(event.replacingOccurrences(of: "Sensor ", with: "")) {
                                log(kind: .sensor, event: event, site: sensorSite, notes: sensorNotes, at: sensorTime)
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                        }
                    }
                } header: { Text("Dexcom Sensor") } footer: {
                    Text("Change = new sensor on. Start = warm-up started. Stop = sensor ended or pulled.")
                }

                Section {
                    Picker("Problem", selection: $problemType) {
                        ForEach(SiteLogStore.problemTypes, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Notes (e.g. pod #, what happened)", text: $problemNotes)
                    DatePicker("When", selection: $problemTime, in: ...Date())
                    Button("Log Problem") {
                        log(kind: .problem, event: problemType, site: nil, notes: problemNotes, at: problemTime)
                    }
                } header: { Text("Equipment Problem") }

                Section {
                    HStack(spacing: 8) {
                        ForEach([4.0, 8.0, 15.0, 20.0], id: \.self) { g in
                            let selected = rescueGrams == g
                            Text("\(Int(g)) g")
                                .font(.subheadline)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                                .background(selected ? Color.orange.opacity(0.25) : Color.primary.opacity(0.06))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(selected ? Color.orange : .clear, lineWidth: 1))
                                .contentShape(Capsule())
                                .onTapGesture { rescueGrams = g }
                        }
                    }
                    Stepper("\(Int(rescueGrams)) g", value: $rescueGrams, in: 1 ... 100, step: 1)
                    TextField("What (e.g. juice, glucose tabs)", text: $rescueNotes)
                    DatePicker("When", selection: $rescueTime, in: ...Date())
                    Button("Log Rescue Carbs (log only)") {
                        log(
                            kind: .rescue, event: "Rescue Carbs (log only)", site: nil, notes: rescueNotes,
                            at: rescueTime, grams: rescueGrams
                        )
                    }
                } header: { Text("Rescue Carbs") } footer: {
                    Text(
                        "Log only: these carbs are NOT given to the loop. To enter rescue carbs into iAPS with SMBs paused, use Add Carbs > Hypo Treatment instead; those are marked as rescue carbs automatically."
                    )
                }

                Section {
                    TextField("Anything worth knowing for the review", text: $noteText, axis: .vertical)
                        .lineLimit(2 ... 6)
                    Button("Save Note") {
                        log(kind: .note, event: "Note", site: nil, notes: noteText, at: Date())
                    }
                    .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: { Text("Note") } footer: {
                    Text("Free-text notes for the weekly review: illness, travel, exercise, stress, anything unusual.")
                }

                Section {
                    if entries.isEmpty {
                        Text("Nothing logged yet.").foregroundStyle(.secondary)
                    }
                    ForEach(entries.suffix(20).reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                "\(entry.event)\(entry.site.map { " · \($0)" } ?? "")\(entry.grams.map { " · \(Int($0)) g" } ?? "")"
                            )
                            Text(
                                entry.at.formatted(date: .abbreviated, time: .shortened)
                                    + (entry.notes.map { $0.isEmpty ? "" : " · \($0)" } ?? "")
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { pendingDelete = entry }
                        }
                    }
                } header: { Text("Recent") } footer: {
                    Text("Saved on this phone and included in every daily export and report. Swipe left to delete a mistake.")
                }
            }
            .navigationTitle("Site & Event Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { entries = SiteLogStore.shared.all() }
            .alert(
                "Delete this entry?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                presenting: pendingDelete
            ) { entry in
                Button("Delete", role: .destructive) {
                    SiteLogStore.shared.delete(entry.id)
                    entries = SiteLogStore.shared.all()
                }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                Text("\(entry.event), \(entry.at.formatted(date: .abbreviated, time: .shortened))")
            }
        }
    }

    private func log(kind: SiteLogEntry.Kind, event: String, site: String?, notes: String, at: Date, grams: Double? = nil) {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = SiteLogEntry(
            id: UUID(), kind: kind, event: event, site: site,
            notes: trimmed.isEmpty ? nil : trimmed, at: min(at, Date()), loggedAt: Date(), grams: grams
        )
        SiteLogStore.shared.add(entry)
        entries = SiteLogStore.shared.all()
        message = "Logged: \(event)\(site.map { " · \($0)" } ?? "")\(grams.map { " · \(Int($0)) g" } ?? "")"
        switch kind {
        case .pod:
            podSite = nil
            podNotes = ""
            podTime = Date()
        case .sensor:
            sensorSite = nil
            sensorNotes = ""
            sensorTime = Date()
        case .problem:
            problemNotes = ""
            problemTime = Date()
        case .rescue:
            rescueNotes = ""
            rescueTime = Date()
            rescueGrams = 15
        case .note:
            noteText = ""
        }
    }
}

/// Body-site buttons (from the Aug 2026 fork's SiteChipSelector). Tap again to clear.
private struct SiteChips: View {
    let sites: [String]
    @Binding var selection: String?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
            ForEach(sites, id: \.self) { site in
                let selected = selection == site
                Text(site)
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(selected ? Color.green.opacity(0.25) : Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(selected ? Color.green : .clear, lineWidth: 1))
                    .contentShape(Capsule())
                    .onTapGesture { selection = selected ? nil : site }
            }
        }
        .buttonStyle(.plain)
    }
}
