import Foundation
import SwiftUI

/// Fork addition (weekly-report branch): pod and Dexcom sensor site log.
///
/// Ported from the Aug 2026 fork's Nightscout Logger, but saved ON THE PHONE (Application Support/SiteLog),
/// not only sent to Nightscout. Every daily file and report includes the entries, and reports work out how
/// long each pod and sensor lasted. Plain JSON file, no Core Data change, so no database migration risk.
/// Nothing here changes dosing.
struct SiteLogEntry: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case pod, sensor }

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
}

final class SiteLogStore {
    static let shared = SiteLogStore()

    static let bodySites = ["Abdomen", "Left Arm", "Right Arm", "Lower Back", "Upper Buttock"]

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
            return row
        }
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
                    if entries.isEmpty {
                        Text("Nothing logged yet.").foregroundStyle(.secondary)
                    }
                    ForEach(entries.suffix(20).reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(entry.event)\(entry.site.map { " · \($0)" } ?? "")")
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
            .navigationTitle("Site Log")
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

    private func log(kind: SiteLogEntry.Kind, event: String, site: String?, notes: String, at: Date) {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = SiteLogEntry(
            id: UUID(), kind: kind, event: event, site: site,
            notes: trimmed.isEmpty ? nil : trimmed, at: min(at, Date()), loggedAt: Date()
        )
        SiteLogStore.shared.add(entry)
        entries = SiteLogStore.shared.all()
        message = "Logged: \(event)\(site.map { " · \($0)" } ?? "")"
        if kind == .pod {
            podSite = nil
            podNotes = ""
            podTime = Date()
        } else {
            sensorSite = nil
            sensorNotes = ""
            sensorTime = Date()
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
