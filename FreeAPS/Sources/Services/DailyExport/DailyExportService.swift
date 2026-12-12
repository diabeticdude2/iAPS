import CoreData
import Foundation

/// Fork addition (weekly-report branch): every iCloud Drive file operation runs here.
///
/// iCloud can stop answering (no network, iCloud busy or broken, a container not set up yet). A file call into
/// an iCloud folder then simply never returns. So iCloud work runs on its own queue that nothing else ever waits
/// for: the loop, the screens, the settings backup and the daily export carry on, and their files are always
/// saved on the phone first. While a job is still running, only the newest repeat of it is kept and runs
/// afterwards (no pile-up); one stuck for 10+ minutes is logged.
final class ICloudWorker {
    static let shared = ICloudWorker()

    private let queue = DispatchQueue(label: "ICloudWorker.queue", qos: .utility)
    private let lock = NSLock()
    private var running: [String: Date] = [:]
    /// Newest job asked for while the same key was still running; it runs once the current one finishes,
    /// so a quick run never makes the next save's copy go missing.
    private var again: [String: () -> Void] = [:]

    private init() {}

    /// Runs `job` on the iCloud queue unless a job with the same `key` has not finished yet.
    func run(_ key: String, _ job: @escaping () -> Void) {
        lock.lock()
        if let since = running[key] {
            again[key] = job
            lock.unlock()
            let minutes = Int(Date().timeIntervalSince(since) / 60)
            if minutes >= 10 {
                warning(
                    .service,
                    "iCloud: \(key) has been waiting on iCloud for \(minutes) min; files stay on the phone until it answers"
                )
            }
            return
        }
        running[key] = Date()
        lock.unlock()
        start(key, job)
    }

    private func start(_ key: String, _ job: @escaping () -> Void) {
        queue.async { [weak self] in
            job()
            guard let self else { return }
            self.lock.lock()
            let next = self.again.removeValue(forKey: key)
            if next != nil { self.running[key] = Date() } else { self.running[key] = nil }
            self.lock.unlock()
            if let next { self.start(key, next) }
        }
    }
}

/// Fork addition (weekly-report branch) — feature 2, part 1: daily export to iCloud Drive.
///
/// Writes one JSON file per finished day (local midnight to midnight) straight from the phone's own data,
/// so the weekly review no longer depends on Nightscout. Files go to iCloud Drive "Daily Exports" and are
/// also kept on the phone (Application Support, not visible in the Files app).
///
/// Design rules:
/// - Runs after a loop cycle (throttled). The first loop after midnight writes yesterday's file.
/// - Catch-up: every finished day in the last `keepDays` that has no file yet gets one, so a phone that was
///   off or an app that was closed at midnight loses nothing that is still in the database.
/// - Files older than `keepDays` are deleted on the phone and in iCloud (90 days = doctor reports).
/// - Pump history (each SMB, bolus, temp basal) is kept by iAPS for only ~24 h, so every save of the pump
///   history file is also copied into a per-day archive on the phone. Catch-up then still has per-dose detail.
/// - Settings: every file carries the full settings, the changes since the previous export, and an alert for
///   any value that changed back to its factory default (the 2026-10-02 reset would have shown up here).
/// - Nothing here changes dosing. Read-only on iAPS data; writes only its own files.
final class DailyExportService {
    static let shared = DailyExportService()

    static let keepDays = 90
    private let schemaVersion = 1
    private let minimumSecondsBetweenPasses: TimeInterval = 10 * 60
    private let queue = DispatchQueue(label: "DailyExportService.queue", qos: .utility)
    private let fileManager = FileManager.default
    private var lastPass: Date?

    private init() {}

    // MARK: - Locations

    private var documentsURL: URL? {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private var rootURL: URL? {
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let url = support.appendingPathComponent("DailyExport", isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var exportsURL: URL? { subfolder("exports") }
    private var pumpArchiveURL: URL? { subfolder("pump-archive") }

    private func subfolder(_ name: String) -> URL? {
        guard let root = rootURL else { return nil }
        let url = root.appendingPathComponent(name, isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var lastSettingsURL: URL? { rootURL?.appendingPathComponent("last-exported-settings.json") }
    private var stateURL: URL? { rootURL?.appendingPathComponent("state.json") }

    /// Resolved on the export queue (can block). A miss is not cached, so turning iCloud Drive on later works.
    private var cachedICloudFolder: URL?
    private var iCloudFolder: URL? {
        if let cachedICloudFolder { return cachedICloudFolder }
        let lookupStart = Date()
        guard let container = fileManager.url(forUbiquityContainerIdentifier: nil) else { return nil }
        let lookupSeconds = Date().timeIntervalSince(lookupStart)
        if lookupSeconds >= 5 {
            info(.service, "iCloud: folder found after \(Int(lookupSeconds)) s (slow iCloud answer)")
        }
        let folder = container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Daily Exports", isDirectory: true)
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        cachedICloudFolder = folder
        return folder
    }

    // MARK: - Dates

    private var calendar: Calendar { Calendar.current }

    private func dayString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private func dayStart(fromString string: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: string).map { calendar.startOfDay(for: $0) }
    }

    private let isoOut: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone.current
        return f
    }()

    private func iso(_ date: Date) -> String {
        isoOut.timeZone = TimeZone.current
        return isoOut.string(from: date)
    }

    private func parseTimestamp(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    private func exportFileName(_ day: String) -> String { "iAPS-daily-\(day).json" }

    private func dayFromFileName(_ name: String, prefix: String) -> String? {
        // Also matches iCloud placeholders: ".iAPS-daily-2026-12-01.json.icloud"
        var n = name
        if n.hasPrefix("."), n.hasSuffix(".icloud") { n = String(n.dropFirst().dropLast(".icloud".count)) }
        guard n.hasPrefix(prefix), n.hasSuffix(".json") else { return nil }
        let day = String(n.dropFirst(prefix.count).dropLast(".json".count))
        // Real days only (yyyy-MM-dd), so test files like "iAPS-daily-TEST-today.json" never count or sync.
        return day.count == 10 && dayStart(fromString: day) != nil ? day : nil
    }

    // MARK: - Hooks

    /// Called at the end of every loop cycle (success or failure).
    func loopCompleted() {
        queue.async { [weak self] in
            guard let self else { return }
            if let last = self.lastPass, Date().timeIntervalSince(last) < self.minimumSecondsBetweenPasses { return }
            self.lastPass = Date()
            self.runPass()
        }
    }

    /// Called after every FileStorage.save. The pump history and autotune files are archived; others ignored.
    func fileSaved(_ name: String) {
        if name == OpenAPS.Monitor.pumpHistory {
            queue.async { [weak self] in self?.archivePumpHistory() }
        } else if name == OpenAPS.Settings.autotune {
            queue.async { [weak self] in self?.archiveAutotune() }
        }
    }

    // MARK: - Autotune history

    /// iAPS keeps only the latest autotune result (settings/autotune.json, overwritten by each daily run).
    /// Keep every result with its time so reports can show how autotune's basal / ISF / CR moved over weeks.
    /// Read-only: the loop's own use of autotune is untouched.
    private var autotuneHistoryURL: URL? { rootURL?.appendingPathComponent("autotune-history.json") }

    private func archiveAutotune() {
        guard let url = documentsURL?.appendingPathComponent(OpenAPS.Settings.autotune),
              let result = readJSONObject(url) as? [String: Any], result.isNotEmpty,
              let historyURL = autotuneHistoryURL else { return }
        var history = (readJSONObject(historyURL) as? [[String: Any]]) ?? []
        if let last = history.last?["result"], SettingsBackupService.looselyEqual(last, result) { return }
        // The file's own time is when autotune ran (also right for a result that was there before this build).
        let ranAt = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? Date()
        history.append(["ranAt": iso(ranAt), "result": normalised(result)])
        // Keep about a year on the phone (a few KB per run); weekly reports keep it for good.
        let cutoff = iso(calendar.date(byAdding: .day, value: -400, to: Date()) ?? Date())
        history.removeAll { ($0["ranAt"] as? String ?? "") < cutoff }
        guard JSONSerialization.isValidJSONObject(history),
              let data = try? JSONSerialization.data(withJSONObject: history, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        try? data.write(to: historyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        info(.service, "DailyExport: archived autotune result from \(iso(ranAt))")
    }

    /// Autotune runs in [from, to) plus the result in use now.
    private func autotuneSection(from: Date, to: Date) -> [String: Any] {
        let history = (autotuneHistoryURL.flatMap { readJSONObject($0) } as? [[String: Any]]) ?? []
        let runs = history.filter { run in
            guard let at = parseTimestamp(run["ranAt"]) else { return false }
            return at >= from && at < to
        }
        let current = documentsURL.flatMap { readJSONObject($0.appendingPathComponent(OpenAPS.Settings.autotune)) }
        return [
            "runsInPeriod": runs,
            "current": current.map { normalised($0) } ?? NSNull(),
            "note": "History starts when this build was first installed; iAPS itself keeps only the latest result."
        ]
    }

    // MARK: - Pass

    private func runPass() {
        guard let exports = exportsURL else { return }
        let today = calendar.startOfDay(for: Date())
        guard let windowStart = calendar.date(byAdding: .day, value: -Self.keepDays, to: today) else { return }

        // Make sure the pump archive and autotune history have the newest data before building files.
        archivePumpHistory()
        archiveAutotune()

        let existing = Set(
            ((try? fileManager.contentsOfDirectory(atPath: exports.path)) ?? [])
                .compactMap { dayFromFileName($0, prefix: "iAPS-daily-") }
        )

        // Apple Health is only readable while the phone is unlocked. Wait for an unlocked phone (normally the first time
        // it is picked up in the morning) so the file includes heart rate and sleep; after 12 h, write it anyway.
        let unlocked = HealthReader.protectedDataAvailable()
        if !unlocked, Date().timeIntervalSince(today) < 12 * 3600 {
            info(.service, "DailyExport: phone locked — waiting to write so Apple Health can be included")
            ICloudWorker.shared.run("daily-sync") { [weak self] in self?.syncToICloud(windowStart: windowStart) }
            return
        }

        // First day with any loop data, so the first run does not write empty files for days before iAPS ran.
        let firstData = earliestDataDate()
        let firstDataDay = firstData.map { calendar.startOfDay(for: $0) } ?? today
        var day = max(windowStart, firstDataDay)
        var written: [String] = []
        while day < today {
            let name = dayString(day)
            if !existing.contains(name) {
                let reason = written.isEmpty && calendar.date(byAdding: .day, value: 1, to: day) == today
                    ? "scheduled" : "catch-up"
                if writeExport(for: day, reason: reason) { written.append(name) }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        if written.isNotEmpty {
            info(.service, "DailyExport: wrote \(written.count) day file(s): \(written.joined(separator: ", "))")
        }

        #if DEBUG
            writeTestPartialIfRequested(today: today)
        #endif

        prune(folder: exports, prefix: "iAPS-daily-", before: windowStart)
        if let archive = pumpArchiveURL { prune(folder: archive, prefix: "pump-", before: windowStart) }
        // iCloud copy on the iCloud queue: if iCloud hangs, the export (and the pump archive) keep working.
        ICloudWorker.shared.run("daily-sync") { [weak self] in self?.syncToICloud(windowStart: windowStart) }

        // Meal photos: 90 days on the phone and in iCloud, like the daily files.
        MealPhotoStore.shared.prune(before: windowStart)
        ICloudWorker.shared.run("photos-sync") { MealPhotoStore.shared.syncToICloud() }

        // Feature 2, part 2: automatic weekly report (Friday 9 AM to Friday 9 AM).
        runWeeklyPass(firstData: firstData)
    }

    private func earliestDataDate() -> Date? {
        let context = CoreDataStack.shared.persistentContainer.newBackgroundContext()
        var result: Date?
        context.performAndWait {
            for (entity, key) in [("Readings", "date"), ("Reasons", "date")] {
                let request = NSFetchRequest<NSManagedObject>(entityName: entity)
                request.sortDescriptors = [NSSortDescriptor(key: key, ascending: true)]
                request.predicate = NSPredicate(format: "%K != nil", key)
                request.fetchLimit = 1
                if let date = (try? context.fetch(request))?.first?.value(forKey: key) as? Date {
                    result = min(result ?? date, date)
                }
            }
        }
        return result
    }

    // MARK: - Build one day

    @discardableResult private func writeExport(for day: Date, reason: String, fileName: String? = nil) -> Bool {
        guard let exports = exportsURL,
              let end = calendar.date(byAdding: .day, value: 1, to: day) else { return false }
        let name = dayString(day)
        let document = buildDocument(
            dayStart: day,
            dayEnd: end,
            dayName: name,
            reason: reason,
            updateSettingsBaseline: fileName == nil
        )
        // Never let an unexpected value reach JSONSerialization: it would crash the app (and stop the loop).
        guard JSONSerialization.isValidJSONObject(document),
              let data = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
        else {
            warning(.service, "DailyExport: could not encode \(name)")
            return false
        }
        let url = exports.appendingPathComponent(fileName ?? exportFileName(name))
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            warning(.service, "DailyExport: write failed for \(name): \(error)")
            return false
        }
    }

    private func buildDocument(
        dayStart: Date,
        dayEnd: Date,
        dayName: String,
        reason: String,
        updateSettingsBaseline: Bool
    ) -> [String: Any] {
        let context = CoreDataStack.shared.persistentContainer.newBackgroundContext()

        var glucose: [[String: Any]] = []
        var loopCycles: [[String: Any]] = []
        var loopRuns: [[String: Any]] = []
        var meals: [[String: Any]] = []
        var tdd: [[String: Any]] = []
        var insulinDistribution: [[String: Any]] = []
        var overrides: [[String: Any]] = []
        var overrideHistory: [[String: Any]] = []
        var tempTargets: [[String: Any]] = []

        context.performAndWait {
            glucose = self.rows("Readings", dateKey: "date", from: dayStart, to: dayEnd, in: context, drop: ["id"])
            loopCycles = self.rows("Reasons", dateKey: "date", from: dayStart, to: dayEnd, in: context)
            loopRuns = self.rows("LoopStatRecord", dateKey: "start", from: dayStart, to: dayEnd, in: context)
            meals = self.rows("Meals", dateKey: "actualDate", from: dayStart, to: dayEnd, in: context)
            tdd = self.rows("TDD", dateKey: "timestamp", from: dayStart, to: dayEnd, in: context)
            insulinDistribution = self.rows("InsulinDistribution", dateKey: "date", from: dayStart, to: dayEnd, in: context)
            overrides = self.rows("Override", dateKey: "date", from: dayStart, to: dayEnd, in: context)
            overrideHistory = self.rows("OverrideHistory", dateKey: "date", from: dayStart, to: dayEnd, in: context)
            tempTargets = self.rows("TempTargets", dateKey: "date", from: dayStart, to: dayEnd, in: context)
        }

        let pump = pumpEvents(dayName: dayName, from: dayStart, to: dayEnd)
        let settings = settingsSection(updateBaseline: updateSettingsBaseline)
        let state = loadState()

        var document: [String: Any] = [
            "schema": schemaVersion,
            "day": dayName,
            "dayStart": iso(dayStart),
            "dayEnd": iso(dayEnd),
            "timeZone": TimeZone.current.identifier,
            "generatedAt": iso(Date()),
            "exportReason": reason,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "?",
            "glucose": glucose,
            "loopCycles": loopCycles,
            "loopRuns": loopRuns,
            "pumpEvents": pump.events,
            "pumpSummary": pumpSummary(pump.events),
            "meals": meals,
            "tdd": tdd,
            "insulinDistribution": insulinDistribution,
            "overrides": overrides,
            "overrideHistory": overrideHistory,
            "tempTargets": tempTargets,
            "siteLog": SiteLogStore.shared.exportRows(from: dayStart, to: dayEnd),
            "mealPhotos": MealPhotoStore.shared.exportRows(from: dayStart, to: dayEnd),
            "autotune": autotuneSection(from: dayStart, to: dayEnd),
            "health": HealthReader.shared.section(from: dayStart, to: dayEnd),
            "settings": settings
        ]
        document["completeness"] = completeness(
            dayStart: dayStart,
            dayEnd: dayEnd,
            glucose: glucose,
            loopCycles: loopCycles,
            loopRuns: loopRuns,
            pumpSource: pump.source,
            previousExport: state["lastExportAt"] as? String
        )
        if updateSettingsBaseline {
            var newState = state
            newState["lastExportAt"] = iso(Date())
            newState["lastExportDay"] = dayName
            saveState(newState)
        }
        return document
    }

    /// Every attribute of every object of `entity` whose `dateKey` falls in [from, to), oldest first.
    private func rows(
        _ entity: String,
        dateKey: String,
        from: Date,
        to: Date,
        in context: NSManagedObjectContext,
        drop: Set<String> = []
    ) -> [[String: Any]] {
        guard let description = NSEntityDescription.entity(forEntityName: entity, in: context),
              description.attributesByName[dateKey] != nil else { return [] }
        let request = NSFetchRequest<NSManagedObject>(entityName: entity)
        request.predicate = NSPredicate(format: "%K >= %@ AND %K < %@", dateKey, from as NSDate, dateKey, to as NSDate)
        request.sortDescriptors = [NSSortDescriptor(key: dateKey, ascending: true)]
        guard let objects = try? context.fetch(request) else { return [] }
        let attributes = description.attributesByName.filter {
            !drop.contains($0.key) && $0.value.attributeType != .transformableAttributeType
                && $0.value.attributeType != .binaryDataAttributeType
        }
        return objects.map { object in
            var row: [String: Any] = [:]
            for (key, _) in attributes {
                if let value = jsonValue(object.value(forKey: key)) { row[key] = value }
            }
            return row
        }
    }

    // MARK: - JSON values

    private let roundToThousandths = NSDecimalNumberHandler(
        roundingMode: .plain, scale: 3, raiseOnExactness: false, raiseOnOverflow: false,
        raiseOnUnderflow: false, raiseOnDivideByZero: false
    )

    private func jsonValue(_ optionalValue: Any?) -> Any? {
        guard let value = optionalValue else { return nil }
        switch value {
        case let date as Date: return iso(date)
        case let decimal as NSDecimalNumber:
            if decimal == NSDecimalNumber.notANumber { return nil }
            return decimal.rounding(accordingToBehavior: roundToThousandths)
        case let number as NSNumber:
            return normalised(number)
        case let string as String: return string
        default: return nil
        }
    }

    /// JSONSerialization writes doubles with up to 17 digits (2.2 -> 2.2000000000000002). Use the shortest form.
    private func normalised(_ value: Any) -> Any {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number }
            let d = number.doubleValue
            if d.isNaN || d.isInfinite { return NSNull() }
            if d == d.rounded(), abs(d) < 1E15 { return number }
            return NSDecimalNumber(string: "\(d)").rounding(accordingToBehavior: roundToThousandths)
        case let array as [Any]: return array.map { normalised($0) }
        case let dict as [String: Any]: return dict.mapValues { normalised($0) }
        default: return value
        }
    }

    private func readJSONObject(_ url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    // MARK: - Pump history archive

    /// iAPS keeps only ~24 h in monitor/pumphistory-24h-zoned.json. Copy it into one file per day.
    /// The pump history file is always a continuous stretch ending now, so inside that stretch the file is the
    /// truth (this also carries deletions, e.g. a removed bolus); older archived days are left alone.
    private func archivePumpHistory() {
        guard let archive = pumpArchiveURL,
              let url = documentsURL?.appendingPathComponent(OpenAPS.Monitor.pumpHistory),
              let raw = readJSONObject(url) as? [[String: Any]] else { return }
        let events: [(Date, [String: Any])] = raw.compactMap { event in
            parseTimestamp(event["timestamp"]).map { ($0, event) }
        }
        guard let windowStart = events.map(\.0).min() else { return }

        // Remember where the archive begins, so the first archived day is reported as partial.
        var state = loadState()
        if state["pumpArchiveStartedAt"] == nil {
            state["pumpArchiveStartedAt"] = iso(windowStart)
            saveState(state)
        }

        var byDay: [String: [[String: Any]]] = [:]
        for (date, event) in events { byDay[dayString(date), default: []].append(event) }

        var day = calendar.startOfDay(for: windowStart)
        let lastDay = calendar.startOfDay(for: max(Date(), events.map(\.0).max() ?? Date()))
        while day <= lastDay {
            let name = dayString(day)
            let fileURL = archive.appendingPathComponent("pump-\(name).json")
            let old = (readJSONObject(fileURL) as? [[String: Any]]) ?? []
            // Keep archived events from before the current file's stretch; replace the rest.
            var merged = old.filter { (parseTimestamp($0["timestamp"]) ?? .distantFuture) < windowStart }
            let keptIDs = Set(merged.compactMap { $0["id"] as? String })
            merged += (byDay[name] ?? []).filter { !keptIDs.contains(($0["id"] as? String) ?? "") }
            merged.sort {
                (parseTimestamp($0["timestamp"]) ?? .distantPast) < (parseTimestamp($1["timestamp"]) ?? .distantPast)
            }
            if merged.isEmpty {
                if old.isNotEmpty { try? fileManager.removeItem(at: fileURL) }
            } else if JSONSerialization.isValidJSONObject(merged),
                      let data = try? JSONSerialization.data(withJSONObject: merged, options: [.withoutEscapingSlashes])
            {
                try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
    }

    /// Pump events for one day. "archive" = full detail; "current-file" = from iAPS's 24 h file;
    /// "not-recorded" = the day is older than both (e.g. before this build was installed).
    private func pumpEvents(dayName: String, from: Date, to: Date) -> (events: [Any], source: String) {
        if let archive = pumpArchiveURL,
           let events = readJSONObject(archive.appendingPathComponent("pump-\(dayName).json")) as? [Any]
        {
            let started = (loadState()["pumpArchiveStartedAt"] as? String).flatMap { parseTimestamp($0) }
            let source = (started.map { $0 > from } ?? false) ? "archive-partial-day" : "archive"
            return (normalised(events) as? [Any] ?? events, source)
        }
        if let url = documentsURL?.appendingPathComponent(OpenAPS.Monitor.pumpHistory),
           let raw = readJSONObject(url) as? [[String: Any]]
        {
            let dated = raw.compactMap { e in parseTimestamp(e["timestamp"]).map { ($0, e) } }
            if let oldest = dated.map(\.0).min(), oldest <= from {
                let inDay = dated.filter { $0.0 >= from && $0.0 < to }.sorted { $0.0 < $1.0 }.map(\.1)
                return (normalised(inDay) as? [Any] ?? inDay, "current-file")
            }
        }
        return ([], "not-recorded")
    }

    private func pumpSummary(_ events: [Any]) -> [String: Any] {
        var smbCount = 0, manualCount = 0, externalCount = 0, tempBasalCount = 0, suspendCount = 0
        var smbUnits = 0.0, manualUnits = 0.0, externalUnits = 0.0
        for case let event as [String: Any] in events {
            let type = event["_type"] as? String ?? event["type"] as? String ?? ""
            let amount = (event["amount"] as? NSNumber)?.doubleValue ?? 0
            switch type {
            case EventType.bolus.rawValue,
                 EventType.smb.rawValue:
                if (event["isExternal"] as? Bool) == true {
                    externalCount += 1
                    externalUnits += amount
                } else if (event["isSMB"] as? Bool) == true || type == EventType.smb.rawValue {
                    smbCount += 1
                    smbUnits += amount
                } else {
                    manualCount += 1
                    manualUnits += amount
                }
            case EventType.isExternal.rawValue:
                externalCount += 1
                externalUnits += amount
            case EventType.tempBasal.rawValue:
                tempBasalCount += 1
            case EventType.pumpSuspend.rawValue:
                suspendCount += 1
            default: break
            }
        }
        func r(_ x: Double) -> NSDecimalNumber {
            NSDecimalNumber(string: String(format: "%.2f", x))
        }
        return [
            "smbCount": smbCount, "smbUnits": r(smbUnits),
            "manualBolusCount": manualCount, "manualBolusUnits": r(manualUnits),
            "externalInsulinCount": externalCount, "externalInsulinUnits": r(externalUnits),
            "tempBasalCount": tempBasalCount, "pumpSuspendCount": suspendCount
        ]
    }

    // MARK: - Settings

    /// Full current settings, changes since the previous export, and alerts for values reset to factory default.
    private func settingsSection(updateBaseline: Bool) -> [String: Any] {
        var current: [String: Any] = [:]
        for file in SettingsBackupService.watchedFiles.sorted() {
            if let url = documentsURL?.appendingPathComponent(file), let object = readJSONObject(url) {
                current[file] = normalised(object)
            }
        }

        let previousBox = lastSettingsURL.flatMap { readJSONObject($0) } as? [String: Any]
        let previous = previousBox?["settings"] as? [String: Any]
        var changes: [[String: Any]] = []
        var alerts: [String] = []

        if let previous {
            for file in Set(current.keys).union(previous.keys).sorted() {
                let before = previous[file]
                let after = current[file]
                if let beforeDict = before as? [String: Any], let afterDict = after as? [String: Any] {
                    for key in Set(beforeDict.keys).union(afterDict.keys).sorted() {
                        let b = beforeDict[key], a = afterDict[key]
                        if !same(b, a) {
                            let isDefault = a
                                .map { SettingsBackupService.shared.isFactoryDefault(file: file, key: key, value: $0) } ?? false
                            changes.append([
                                "file": file, "key": key,
                                "before": b ?? NSNull(), "after": a ?? NSNull(),
                                "nowFactoryDefault": isDefault
                            ])
                            // A key that did not exist before (added by an app update) is not a reset.
                            if isDefault, let b, !(b is NSNull) {
                                alerts.append("\(file) \(key) changed to its factory default (was \(text(b)), now \(text(a)))")
                            }
                        }
                    }
                } else if !same(before, after) {
                    let isDefault = after
                        .map { SettingsBackupService.shared.isFactoryDefault(file: file, key: nil, value: $0) } ?? false
                    changes.append([
                        "file": file, "key": "",
                        "before": before ?? NSNull(), "after": after ?? NSNull(),
                        "nowFactoryDefault": isDefault
                    ])
                    if after == nil { alerts.append("\(file) is missing") }
                    else if isDefault { alerts.append("\(file) changed back to its factory default") }
                }
            }
        }

        let baseline: [String: Any] = ["savedAt": iso(Date()), "settings": current]
        if updateBaseline, let url = lastSettingsURL, JSONSerialization.isValidJSONObject(baseline),
           let data = try? JSONSerialization.data(
               withJSONObject: baseline,
               options: [.sortedKeys, .withoutEscapingSlashes]
           )
        {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }

        return [
            "capturedAt": iso(Date()),
            "note": "Settings as they were when this file was written, not necessarily during this day.",
            "comparedWithExportAt": previousBox?["savedAt"] ?? NSNull(),
            "changesSincePreviousExport": changes,
            "alerts": alerts,
            "current": current
        ]
    }

    private func same(_ a: Any?, _ b: Any?) -> Bool {
        SettingsBackupService.looselyEqual(a, b)
    }

    private func text(_ value: Any?) -> String {
        guard let value else { return "missing" }
        if JSONSerialization.isValidJSONObject([value]),
           let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys]),
           var s = String(data: data, encoding: .utf8)
        {
            s = String(s.dropFirst().dropLast()) // strip the [ ] wrapper
            return s.count > 80 ? String(s.prefix(80)) + "…" : s
        }
        return "\(value)"
    }

    // MARK: - Completeness

    private func completeness(
        dayStart: Date,
        dayEnd: Date,
        glucose: [[String: Any]],
        loopCycles: [[String: Any]],
        loopRuns: [[String: Any]],
        pumpSource: String,
        previousExport: String?
    ) -> [String: Any] {
        let isoIn = ISO8601DateFormatter()
        isoIn.formatOptions = [.withInternetDateTime]
        func dates(_ rows: [[String: Any]], _ key: String) -> [Date] {
            rows.compactMap { ($0[key] as? String).flatMap { isoIn.date(from: $0) } }.sorted()
        }
        let hours = dayEnd.timeIntervalSince(dayStart) / 3600 // 23 or 25 on DST days
        let expected = Int((hours * 12).rounded())

        let succeeded = loopRuns.filter { ($0["loopStatus"] as? String)?.contains("Success") == true }.count
        var errors: [String: Int] = [:]
        for run in loopRuns {
            if let error = run["error"] as? String, !error.isEmpty { errors[error, default: 0] += 1 }
        }

        return [
            "hoursInDay": NSDecimalNumber(value: hours),
            "expectedFiveMinuteSlots": expected,
            "glucoseReadings": glucose.count,
            "loopCyclesWithDecision": loopCycles.count,
            "loopRunsTotal": loopRuns.count,
            "loopRunsSucceeded": succeeded,
            "loopRunsFailed": loopRuns.count - succeeded,
            "loopErrors": errors,
            "glucoseGapsOver15Min": gaps(dates(glucose, "date"), dayStart: dayStart, dayEnd: dayEnd),
            "loopGapsOver15Min": gaps(dates(loopCycles, "date"), dayStart: dayStart, dayEnd: dayEnd),
            "pumpHistorySource": pumpSource,
            "previousExportAt": previousExport ?? NSNull()
        ]
    }

    /// Stretches longer than 15 minutes with no entry, including at the start and end of the day.
    private func gaps(_ times: [Date], dayStart: Date, dayEnd: Date) -> [[String: Any]] {
        let points = [dayStart] + times + [dayEnd]
        var result: [[String: Any]] = []
        for (a, b) in zip(points, points.dropFirst()) {
            let minutes = b.timeIntervalSince(a) / 60
            if minutes > 15 {
                result.append(["from": iso(a), "to": iso(b), "minutes": Int(minutes.rounded())])
            }
        }
        return result
    }

    // MARK: - State

    private func loadState() -> [String: Any] {
        (stateURL.flatMap { readJSONObject($0) } as? [String: Any]) ?? [:]
    }

    private func saveState(_ state: [String: Any]) {
        guard let url = stateURL, JSONSerialization.isValidJSONObject(state),
              let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: - Cleanup and iCloud

    private func prune(folder: URL, prefix: String, before cutoff: Date) {
        let cutoffName = dayString(cutoff)
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let day = dayFromFileName(name, prefix: prefix), day < cutoffName else { continue }
            try? fileManager.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Copies every on-phone export that iCloud does not have yet, and removes iCloud files older than the window.
    private func syncToICloud(windowStart: Date) {
        guard let exports = exportsURL else { return }
        guard let folder = iCloudFolder else {
            info(.service, "DailyExport: iCloud not available — daily files kept on the phone only")
            return
        }
        let cloudNames = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        let cloudDays = Set(cloudNames.compactMap { dayFromFileName($0, prefix: "iAPS-daily-") })
        let cutoffName = dayString(windowStart)

        var copied: [String] = []
        for name in (try? fileManager.contentsOfDirectory(atPath: exports.path)) ?? [] {
            guard let day = dayFromFileName(name, prefix: "iAPS-daily-"), day >= cutoffName, !cloudDays.contains(day),
                  let data = try? Data(contentsOf: exports.appendingPathComponent(name)) else { continue }
            if coordinatedWrite(data, to: folder.appendingPathComponent(exportFileName(day))) { copied.append(day) }
        }
        if copied.isNotEmpty {
            info(
                .service,
                "DailyExport: copied \(copied.count) day file(s) to iCloud: \(copied.sorted().joined(separator: ", "))"
            )
        }

        for name in cloudNames {
            guard let day = dayFromFileName(name, prefix: "iAPS-daily-"), day < cutoffName else { continue }
            let url = folder.appendingPathComponent(name)
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { target in
                try? fileManager.removeItem(at: target)
            }
        }
    }

    /// Returns true when the file was written.
    @discardableResult private func coordinatedWrite(_ data: Data, to url: URL) -> Bool {
        var coordinationError: NSError?
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do { try data.write(to: target, options: [.atomic])
                ok = true } catch { warning(.service, "DailyExport: iCloud write failed for \(url.lastPathComponent): \(error)") }
        }
        if let coordinationError {
            warning(.service, "DailyExport: iCloud coordination failed: \(coordinationError)")
        }
        return ok
    }

    // MARK: - Simulator test helper (Debug builds only)

    #if DEBUG
        /// If Documents/daily-export-test-today exists, also write today-so-far as "iAPS-daily-TEST-today.json"
        /// on the phone only (never iCloud, never counted as a finished day). Used by ForkTools/simtest.sh.
        private func writeTestPartialIfRequested(today: Date) {
            guard let flag = documentsURL?.appendingPathComponent("daily-export-test-today"),
                  fileManager.fileExists(atPath: flag.path) else { return }
            writeExport(for: today, reason: "test-partial-today", fileName: "iAPS-daily-TEST-today.json")
        }
    #endif
}

// MARK: - Reports: weekly (automatic, Friday 9 AM) and on demand — feature 2, part 2

/// Fork addition (weekly-report branch).
///
/// - Automatic weekly report: covers Friday 9 AM to Friday 9 AM, written by the first loop after Friday 9 AM.
///   Missed Fridays (phone off, app closed) are caught up, up to 13 weeks back. Weekly files are never deleted
///   in iCloud ("Weekly Reports"): they are the long-term record for monthly/yearly reviews.
/// - On demand (Settings > Create Report): this week so far, last 7/14/30/90 days. Saved to iCloud "Reports"
///   and shared with the share sheet; deleted after 90 days.
/// - Every report is two files: the full raw data plus summary, and a small summary-only file that is easy to
///   attach in a chat.
extension DailyExportService {
    enum ReportRange: String, CaseIterable, Identifiable {
        case thisWeek
        case last7
        case last14
        case last30
        case last90

        var id: String { rawValue }

        var title: String {
            switch self {
            case .thisWeek: return "This week so far (since Friday 9 AM)"
            case .last7: return "Last 7 days"
            case .last14: return "Last 14 days"
            case .last30: return "Last 30 days"
            case .last90: return "Last 90 days"
            }
        }

        var fileLabel: String {
            switch self {
            case .thisWeek: return "this-week"
            case .last7: return "last-7-days"
            case .last14: return "last-14-days"
            case .last30: return "last-30-days"
            case .last90: return "last-90-days"
            }
        }

        var days: Int? {
            switch self {
            case .thisWeek: return nil
            case .last7: return 7
            case .last14: return 14
            case .last30: return 30
            case .last90: return 90
            }
        }
    }

    struct ReportFiles {
        let raw: URL
        let summary: URL
        /// PDF for doctor visits (on-demand reports only).
        var pdf: URL? = nil
    }

    struct ReportError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// On-demand report (the Create Report button). Runs off the main thread; completion runs on the main thread.
    func makeReport(_ range: ReportRange, completion: @escaping (Result<ReportFiles, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let result = self.buildOnDemandReport(range)
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: Locations

    private var weeklyURL: URL? { subfolder("weekly") }
    private var reportsURL: URL? { subfolder("reports") }

    private func iCloudSubfolder(_ name: String) -> URL? {
        guard let daily = iCloudFolder else { return nil } // .../Documents/Daily Exports
        let folder = daily.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: Week boundaries

    /// The most recent Friday 9:00 AM (local time) at or before `date`.
    private func fridayNineAM(onOrBefore date: Date) -> Date? {
        if calendar.component(.weekday, from: date) == 6,
           let nine = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: date), nine <= date
        {
            return nine
        }
        var components = DateComponents()
        components.weekday = 6 // Friday (Sunday = 1)
        components.hour = 9
        components.minute = 0
        components.second = 0
        return calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime, direction: .backward)
    }

    // MARK: Automatic weekly pass (called from runPass)

    private func runWeeklyPass(firstData: Date?) {
        guard let firstData, let weekly = weeklyURL, var end = fridayNineAM(onOrBefore: Date()) else { return }
        var done = Set((loadState()["weeklyDone"] as? [String]) ?? [])
        var written: [String] = []
        for _ in 0 ..< 13 {
            guard end > firstData, let start = calendar.date(byAdding: .day, value: -7, to: end) else { break }
            let name = dayString(end)
            if !done.contains(name) {
                let reason = written.isEmpty && end == fridayNineAM(onOrBefore: Date()) ? "scheduled" : "catch-up"
                if writeReport(
                    from: start,
                    to: end,
                    label: "weekly",
                    reason: reason,
                    baseName: "iAPS-weekly-\(name)",
                    folder: weekly
                ) != nil {
                    done.insert(name)
                    written.append(name)
                }
            }
            end = start
        }
        if written.isNotEmpty {
            var state = loadState()
            state["weeklyDone"] = done.sorted()
            saveState(state)
            info(.service, "DailyExport: wrote weekly report(s) ending \(written.joined(separator: ", "))")
        }
        // On the phone weekly files are kept 90 days (iCloud keeps them for good).
        pruneByDate(folder: weekly, before: calendar.date(byAdding: .day, value: -Self.keepDays, to: Date()) ?? Date())
        ICloudWorker.shared.run("weekly-sync") { [weak self] in
            self?.syncFolder(weekly, toICloud: "Weekly Reports", prefix: "iAPS-weekly-", deleteOlderThan: nil)
        }
    }

    // MARK: On demand

    private func buildOnDemandReport(_ range: ReportRange) -> Result<ReportFiles, Error> {
        guard let folder = reportsURL else { return .failure(ReportError(message: "Could not open the reports folder.")) }
        let now = Date()
        let from: Date
        if let days = range.days {
            from = calendar.date(byAdding: .day, value: -days, to: now) ?? now
        } else {
            from = fridayNineAM(onOrBefore: now) ?? calendar.date(byAdding: .day, value: -7, to: now) ?? now
        }
        archivePumpHistory()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmm"
        let baseName = "iAPS-report-\(range.fileLabel)-\(f.string(from: now))"
        guard let files = writeReport(
            from: from,
            to: now,
            label: range.fileLabel,
            reason: "on-demand",
            baseName: baseName,
            folder: folder,
            makePDF: true
        )
        else { return .failure(ReportError(message: "The report could not be written. See the log for details.")) }

        // Old on-demand reports: 90 days on the phone and in iCloud.
        let cutoff = calendar.date(byAdding: .day, value: -Self.keepDays, to: now) ?? now
        pruneByDate(folder: folder, before: cutoff)
        // The report is ready to share right away; the iCloud copy follows when iCloud answers.
        ICloudWorker.shared.run("reports-sync") { [weak self] in
            self?.syncFolder(folder, toICloud: "Reports", prefix: "iAPS-report-", deleteOlderThan: cutoff)
        }
        return .success(files)
    }

    // MARK: Writing

    private func writeReport(
        from: Date, to: Date, label: String, reason: String, baseName: String, folder: URL, makePDF: Bool = false
    ) -> ReportFiles? {
        let report = buildReport(from: from, to: to, label: label, reason: reason)
        let rawURL = folder.appendingPathComponent("\(baseName).json")
        let summaryURL = folder.appendingPathComponent("\(baseName)-summary.json")
        for (object, url) in [(report.raw, rawURL), (report.summary, summaryURL)] {
            // Never let an unexpected value reach JSONSerialization: it would crash the app (and stop the loop).
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            else {
                warning(.service, "DailyExport: could not encode report \(baseName)")
                return nil
            }
            do { try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            catch {
                warning(.service, "DailyExport: write failed for \(url.lastPathComponent): \(error)")
                return nil
            }
        }
        var files = ReportFiles(raw: rawURL, summary: summaryURL)
        if makePDF {
            let pdfURL = folder.appendingPathComponent("\(baseName)-doctor.pdf")
            if DoctorPDF.make(from: report.raw, to: pdfURL) { files.pdf = pdfURL }
        }
        return files
    }

    /// Copies local files that iCloud does not have yet. `deleteOlderThan` = remove iCloud files last changed
    /// before that date (nil = never delete, used for weekly reports).
    private func syncFolder(_ local: URL, toICloud name: String, prefix: String, deleteOlderThan cutoff: Date?) {
        guard let cloud = iCloudSubfolder(name) else { return }
        let cloudNames = Set(((try? fileManager.contentsOfDirectory(atPath: cloud.path)) ?? []).map { n -> String in
            n.hasPrefix(".") && n.hasSuffix(".icloud") ? String(n.dropFirst().dropLast(".icloud".count)) : n
        })
        var copied = 0
        for n in (try? fileManager.contentsOfDirectory(atPath: local.path)) ?? []
            where n.hasPrefix(prefix) && (n.hasSuffix(".json") || n.hasSuffix(".pdf")) && !cloudNames.contains(n)
        {
            if let data = try? Data(contentsOf: local.appendingPathComponent(n)),
               coordinatedWrite(data, to: cloud.appendingPathComponent(n)) { copied += 1 }
        }
        if copied > 0 { info(.service, "DailyExport: copied \(copied) file(s) to iCloud \(name)") }
        if let cutoff { pruneByDate(folder: cloud, before: cutoff, coordinated: true) }
    }

    private func pruneByDate(folder: URL, before cutoff: Date, coordinated: Bool = false) {
        for n in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appendingPathComponent(n)
            guard let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  modified < cutoff else { continue }
            if coordinated {
                var error: NSError?
                NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { target in
                    try? fileManager.removeItem(at: target)
                }
            } else {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    // MARK: Building

    private func fetchAll(from: Date, to: Date) -> [String: [[String: Any]]] {
        let context = CoreDataStack.shared.persistentContainer.newBackgroundContext()
        var result: [String: [[String: Any]]] = [:]
        context.performAndWait {
            result["glucose"] = self.rows("Readings", dateKey: "date", from: from, to: to, in: context, drop: ["id"])
            result["loopCycles"] = self.rows("Reasons", dateKey: "date", from: from, to: to, in: context)
            result["loopRuns"] = self.rows("LoopStatRecord", dateKey: "start", from: from, to: to, in: context)
            result["meals"] = self.rows("Meals", dateKey: "actualDate", from: from, to: to, in: context)
            result["tdd"] = self.rows("TDD", dateKey: "timestamp", from: from, to: to, in: context)
            result["insulinDistribution"] = self.rows("InsulinDistribution", dateKey: "date", from: from, to: to, in: context)
            result["overrides"] = self.rows("Override", dateKey: "date", from: from, to: to, in: context)
            result["overrideHistory"] = self.rows("OverrideHistory", dateKey: "date", from: from, to: to, in: context)
            result["tempTargets"] = self.rows("TempTargets", dateKey: "date", from: from, to: to, in: context)
        }
        return result
    }

    /// Pump events in [from, to) from the per-day archive (or iAPS's 24 h file), plus where each day came from.
    private func pumpEventsInWindow(from: Date, to: Date) -> (events: [Any], sources: [String: String]) {
        var all: [Any] = []
        var sources: [String: String] = [:]
        var day = calendar.startOfDay(for: from)
        while day < to {
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            let name = dayString(day)
            let result = pumpEvents(dayName: name, from: day, to: next)
            sources[name] = result.source
            for case let event as [String: Any] in result.events {
                if let t = parseTimestamp(event["timestamp"]), t >= from, t < to { all.append(event) }
            }
            day = next
        }
        return (all, sources)
    }

    /// The unit the user picked in iAPS ("mg/dL" or "mmol/L").
    private func displayGlucoseUnits() -> String {
        guard let url = documentsURL?.appendingPathComponent(OpenAPS.FreeAPS.settings),
              let fa = readJSONObject(url) as? [String: Any],
              let units = fa["units"] as? String else { return "mg/dL" }
        return units
    }

    private func currentSettings() -> [String: Any] {
        var current: [String: Any] = [:]
        for file in SettingsBackupService.watchedFiles.sorted() {
            if let url = documentsURL?.appendingPathComponent(file), let object = readJSONObject(url) {
                current[file] = normalised(object)
            }
        }
        return current
    }

    private func buildReport(
        from: Date,
        to: Date,
        label: String,
        reason: String
    ) -> (raw: [String: Any], summary: [String: Any]) {
        let data = fetchAll(from: from, to: to)
        let pump = pumpEventsInWindow(from: from, to: to)

        let history = SettingsBackupService.shared.settingsChanges(from: from, to: to)
        let changes: [[String: Any]] = history.changes.map { change in
            var c = change
            if let at = change["at"] as? Date { c["at"] = iso(at) }
            c["before"] = normalised(change["before"] ?? NSNull())
            c["after"] = normalised(change["after"] ?? NSNull())
            return c
        }
        let alerts: [String] = changes.compactMap { c in
            guard (c["nowFactoryDefault"] as? Bool) == true else { return nil }
            // A key that did not exist before (added by an app update) is not a reset.
            if c["before"] == nil || c["before"] is NSNull { return nil }
            let what = (c["key"] as? String).map { $0.isEmpty ? "(whole file)" : $0 } ?? ""
            return "\(c["at"] ?? "") \(c["file"] ?? "") \(what) changed to its factory default (was \(text(c["before"])), now \(text(c["after"])))"
        }
        let current = currentSettings()

        let distinctSources = Set(pump.sources.values)
        let pumpSource = distinctSources
            .count == 1 ? (distinctSources.first ?? "not-recorded") : "mixed (see pumpHistorySourceByDay)"
        var completenessSection = completeness(
            dayStart: from,
            dayEnd: to,
            glucose: data["glucose"] ?? [],
            loopCycles: data["loopCycles"] ?? [],
            loopRuns: data["loopRuns"] ?? [],
            pumpSource: pumpSource,
            previousExport: loadState()["lastExportAt"] as? String
        )
        completenessSection["pumpHistorySourceByDay"] = pump.sources

        let summary = computeSummary(from: from, to: to, data: data, pumpEvents: pump.events)
        let settingsSection: [String: Any] = [
            "current": current,
            "changesDuringPeriod": changes,
            "alerts": alerts,
            "historyReachesBackTo": history.oldestVersionAt.map { iso($0) as Any } ?? NSNull(),
            "note": "Changes come from the last 30 saved versions of each settings file; older changes may be missing."
        ]

        let header: [String: Any] = [
            "schema": schemaVersion,
            "kind": label == "weekly" ? "weekly" : "on-demand",
            "range": label,
            "periodStart": iso(from),
            "periodEnd": iso(to),
            "timeZone": TimeZone.current.identifier,
            "generatedAt": iso(Date()),
            "reason": reason,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "?",
            "glucoseUnits": [
                "display": displayGlucoseUnits(),
                "values": "mg/dL",
                "note": "Every glucose number in summary, lows, highs, bands and raw data is mg/dL, whatever unit the "
                    + "user picked (mmol/L = mg/dL x 0.0555). Settings files (ISF, targets) are stored in the unit named "
                    + "in each file's own units field."
            ] as [String: Any],
            "notYetAvailable": [String]()
        ]

        var summaryDoc = header
        summaryDoc["summary"] = summary
        summaryDoc["siteLog"] = SiteLogStore.shared.exportRows(from: from, to: to)
        summaryDoc["podAndSensorLifetimes"] = SiteLogStore.shared.lifetimes(from: from, to: to)
        summaryDoc["eventSummary"] = SiteLogStore.shared.eventSummary(from: from, to: to)
        summaryDoc["mealPhotos"] = MealPhotoStore.shared.exportRows(from: from, to: to)
        summaryDoc["autotune"] = autotuneSection(from: from, to: to)
        summaryDoc["health"] = HealthReader.shared.section(from: from, to: to)
        summaryDoc["completeness"] = completenessSection
        summaryDoc["settings"] = settingsSection

        var raw = summaryDoc
        for (key, rows) in data { raw[key] = rows }
        raw["pumpEvents"] = normalised(pump.events)
        return (raw, summaryDoc)
    }

    // MARK: Summary numbers (match the Friday review)

    private func computeSummary(from: Date, to: Date, data: [String: [[String: Any]]], pumpEvents: [Any]) -> [String: Any] {
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        func dec(_ x: Double, _ places: Int) -> NSDecimalNumber {
            x.isFinite ? NSDecimalNumber(string: String(format: "%.\(places)f", x)) : NSDecimalNumber.zero
        }

        let glucose: [(Date, Double)] = (data["glucose"] ?? []).compactMap { row in
            guard let t = parseTimestamp(row["date"]), let g = num(row["glucose"]), g > 0 else { return nil }
            return (t, g)
        }.sorted { $0.0 < $1.0 }

        let meals: [(Date, Double)] = (data["meals"] ?? []).compactMap { row in
            guard let t = parseTimestamp(row["actualDate"]) else { return nil }
            return (t, num(row["carbs"]) ?? 0)
        }.sorted { $0.0 < $1.0 }

        let tdd: [(Date, Double)] = (data["tdd"] ?? []).compactMap { row in
            guard let t = parseTimestamp(row["timestamp"]), let v = num(row["tdd"]) else { return nil }
            return (t, v)
        }.sorted { $0.0 < $1.0 }

        let cycles: [(Date, [String: Any])] = (data["loopCycles"] ?? []).compactMap { row in
            parseTimestamp(row["date"]).map { ($0, row) }
        }.sorted { $0.0 < $1.0 }

        // Pump events: kind = smb / manual / external / tempBasal / other
        let pump: [(Date, String, Double, [String: Any])] = pumpEvents.compactMap { item in
            guard let event = item as? [String: Any], let t = parseTimestamp(event["timestamp"]) else { return nil }
            let type = event["_type"] as? String ?? event["type"] as? String ?? ""
            let amount = num(event["amount"]) ?? 0
            let kind: String
            switch type {
            case EventType.bolus.rawValue,
                 EventType.smb.rawValue:
                if (event["isExternal"] as? Bool) == true { kind = "external" }
                else if (event["isSMB"] as? Bool) == true || type == EventType.smb.rawValue { kind = "smb" }
                else { kind = "manual" }
            case EventType.isExternal.rawValue: kind = "external"
            case EventType.tempBasal.rawValue: kind = "tempBasal"
            default: kind = type
            }
            return (t, kind, amount, event)
        }.sorted { $0.0 < $1.0 }

        func glucoseStats(_ values: [Double]) -> [String: Any] {
            guard !values.isEmpty else { return ["readings": 0] }
            let n = Double(values.count)
            let mean = values.reduce(0, +) / n
            let sd = (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / n).squareRoot()
            func pct(_ count: Int) -> NSDecimalNumber { dec(Double(count) / n * 100, 1) }
            let below54 = values.filter { $0 < 54 }.count
            let below70 = values.filter { $0 < 70 }.count
            let inRange = values.filter { $0 >= 70 && $0 <= 180 }.count
            let above180 = values.filter { $0 > 180 }.count
            let above250 = values.filter { $0 > 250 }.count
            return [
                "readings": values.count,
                "mean": dec(mean, 1), "sd": dec(sd, 1), "cvPercent": dec(sd / mean * 100, 1),
                "gmiPercent": dec(3.31 + 0.02392 * mean, 2),
                "min": Int(values.min() ?? 0), "max": Int(values.max() ?? 0),
                "percentBelow54": pct(below54), "percentBelow70": pct(below70),
                "percentInRange70to180": pct(inRange), "percent181to250": pct(above180 - above250),
                "percentAbove250": pct(above250), "percentAbove180": pct(above180),
                "hoursBelow70": dec(Double(below70) * 5 / 60, 1), "hoursAbove180": dec(Double(above180) * 5 / 60, 1)
            ]
        }

        func units(_ kind: String, _ a: Date, _ b: Date) -> Double {
            pump.filter { $0.1 == kind && $0.0 >= a && $0.0 < b }.reduce(0) { $0 + $1.2 }
        }

        // Insulin and carbs, whole period
        let smb = pump.filter { $0.1 == "smb" }
        let manual = pump.filter { $0.1 == "manual" }
        let external = pump.filter { $0.1 == "external" }
        let insulin: [String: Any] = [
            "smbCount": smb.count, "smbUnits": dec(smb.reduce(0) { $0 + $1.2 }, 2),
            "manualBolusCount": manual.count, "manualBolusUnits": dec(manual.reduce(0) { $0 + $1.2 }, 2),
            "externalInsulinCount": external.count, "externalInsulinUnits": dec(external.reduce(0) { $0 + $1.2 }, 2),
            "tempBasalCount": pump.filter { $0.1 == "tempBasal" }.count
        ]

        // Per day: 24 h blocks starting at the period start (a Friday-9-AM week gives 9 AM -> 9 AM days,
        // so each day includes the following night, like the Friday review).
        var perDay: [[String: Any]] = []
        var tddByDay: [Double] = []
        var blockStart = from
        while blockStart < to {
            let blockEnd = min(calendar.date(byAdding: .day, value: 1, to: blockStart) ?? to, to)
            let values = glucose.filter { $0.0 >= blockStart && $0.0 < blockEnd }.map(\.1)
            var row = glucoseStats(values)
            row["start"] = iso(blockStart)
            row["end"] = iso(blockEnd)
            row["fullDay"] = blockEnd.timeIntervalSince(blockStart) >= 23 * 3600
            row["carbs"] = dec(meals.filter { $0.0 >= blockStart && $0.0 < blockEnd }.reduce(0) { $0 + $1.1 }, 0)
            row["smbUnits"] = dec(units("smb", blockStart, blockEnd), 2)
            row["manualBolusUnits"] = dec(units("manual", blockStart, blockEnd), 2)
            row["manualBolusCount"] = manual.filter { $0.0 >= blockStart && $0.0 < blockEnd }.count
            if let last = tdd.last(where: { $0.0 >= blockStart && $0.0 < blockEnd }) {
                row["tddAtEnd"] = dec(last.1, 1)
                // Average only days the phone has data for from the start (not a day cut short by an install,
                // reinstall or a long outage), so a partial day cannot drag the average down.
                if row["fullDay"] as? Bool == true, let first = glucose.first?.0, first <= blockStart.addingTimeInterval(3600) {
                    tddByDay.append(last.1)
                }
            }
            perDay.append(row)
            blockStart = blockEnd
        }

        // By hour of day
        var hourly: [[String: Any]] = []
        for hour in 0 ..< 24 {
            let values = glucose.filter { calendar.component(.hour, from: $0.0) == hour }.map(\.1)
            let n = Double(max(values.count, 1))
            hourly.append([
                "hour": hour, "readings": values.count,
                "percentBelow70": dec(Double(values.filter { $0 < 70 }.count) / n * 100, 1),
                "percentAbove180": dec(Double(values.filter { $0 > 180 }.count) / n * 100, 1)
            ])
        }

        // Runs of readings meeting a condition (a gap over 15 min ends a run)
        func runs(_ condition: (Double) -> Bool) -> [[(Date, Double)]] {
            var result: [[(Date, Double)]] = []
            var current: [(Date, Double)] = []
            for reading in glucose {
                if condition(reading.1), current.isEmpty || reading.0.timeIntervalSince(current.last!.0) <= 15 * 60 {
                    current.append(reading)
                } else {
                    if current.isNotEmpty { result.append(current) }
                    current = condition(reading.1) ? [reading] : []
                }
            }
            if current.isNotEmpty { result.append(current) }
            return result
        }
        func minutes(_ run: [(Date, Double)]) -> Int {
            guard let a = run.first?.0, let b = run.last?.0 else { return 0 }
            return Int(b.timeIntervalSince(a) / 60) + 5
        }
        func cycle(atOrBefore t: Date) -> [String: Any]? {
            cycles.last(where: { $0.0 <= t && t.timeIntervalSince($0.0) <= 15 * 60 })?.1
        }

        // MARK: Auto ISF factors

        // Same method as the Friday review: the winner is the plain largest value (ties go to the first in
        // acce, bg, dura, pp order) and the BG bands match the 2026-09-04 baseline, so weeks stay comparable.
        // "At the cap" = the strongest factor (weakened by acce when acce < 1, as the loop does) reached Auto ISF Max.
        let autoISFMax: Double? = {
            guard let url = documentsURL?.appendingPathComponent(OpenAPS.FreeAPS.settings),
                  let fa = readJSONObject(url) as? [String: Any] else { return nil }
            return num(fa["autoisf_max"])
        }()
        let factorNames = ["acce", "bg", "dura", "pp"]
        let factorRegex = try? NSRegularExpression(
            pattern: "acce:\\s*([\\d.]+),\\s*bg:\\s*([\\d.]+),\\s*dura:\\s*([\\d.]+),\\s*pp:\\s*([\\d.]+)"
        )
        struct FactorCycle {
            let at: Date
            let glucose: Double
            let values: [Double]
            let winner: String
            let lift: Double
            let atCap: Bool
            let row: [String: Any]
        }
        let factorCycles: [FactorCycle] = cycles.compactMap { item in
            let (t, row) = item
            guard let text = row["reasons"] as? String, let regex = factorRegex,
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            let values: [Double] = (1 ... 4).compactMap { i in
                Range(m.range(at: i), in: text).flatMap { Double(text[$0]) }
            }
            guard values.count == 4 else { return nil }
            var w = 0
            for i in 1 ..< 4 where values[i] > values[w] { w = i }
            var lift = values[w]
            if values[0] < 1 { lift *= values[0] }
            let atCap = autoISFMax.map { lift >= $0 - 0.005 } ?? false
            return FactorCycle(
                at: t, glucose: num(row["glucose"]) ?? 0, values: values,
                winner: factorNames[w], lift: lift, atCap: atCap, row: row
            )
        }
        func winShare(_ list: [FactorCycle]) -> [String: Any] {
            var counts: [String: Int] = [:]
            for c in list { counts[c.winner, default: 0] += 1 }
            let n = Double(max(list.count, 1))
            var out: [String: Any] = ["cycles": list.count]
            for name in factorNames { out[name + "Percent"] = dec(Double(counts[name] ?? 0) / n * 100, 1) }
            return out
        }
        let factorBands: [(String, Double, Double)] = [
            ("under 90", 1, 90), ("90-119", 90, 120), ("120-149", 120, 150),
            ("150-179", 150, 180), ("180-209", 180, 210), ("210+", 210, 10000)
        ]
        let bandMmol: [String: String] = [
            "under 90": "under 5.0", "90-119": "5.0-6.6", "120-149": "6.7-8.2",
            "150-179": "8.3-9.9", "180-209": "10.0-11.6", "210+": "11.7+"
        ]
        let factorsByBand: [[String: Any]] = factorBands.map { band in
            let inBand = factorCycles.filter { $0.glucose >= band.1 && $0.glucose < band.2 }
            var row = winShare(inBand)
            row["band"] = band.0
            row["bandMmolL"] = bandMmol[band.0] ?? ""
            for (i, name) in factorNames.enumerated() {
                row[name + "Max"] = inBand.map { $0.values[i] }.max().map { dec($0, 2) as Any } ?? NSNull()
            }
            row["percentAtCap"] = dec(Double(inBand.filter(\.atCap).count) / Double(max(inBand.count, 1)) * 100, 1)
            return row
        }
        func factorCycle(atOrBefore t: Date) -> FactorCycle? {
            factorCycles.last(where: { $0.at <= t && t.timeIntervalSince($0.at) <= 10 * 60 })
        }
        let smbTotalUnits = smb.reduce(0) { $0 + $1.2 }
        let smbAtCapUnits = smb.filter { factorCycle(atOrBefore: $0.0)?.atCap == true }.reduce(0) { $0 + $1.2 }
        let capCycles = factorCycles.filter(\.atCap).count
        let autoISFCap: [String: Any] = [
            "autoISFMax": autoISFMax.map { dec($0, 2) as Any } ?? NSNull(),
            "cyclesAtCap": capCycles,
            "percentOfCyclesAtCap": dec(Double(capCycles) / Double(max(factorCycles.count, 1)) * 100, 1),
            "smbUnitsAtCap": dec(smbAtCapUnits, 2),
            "percentOfSmbUnitsAtCap": dec(smbTotalUnits > 0 ? smbAtCapUnits / smbTotalUnits * 100 : 0, 1)
        ]
        // Every loop cycle in a window, one row each, so a review can zoom in on any part of it (e.g. the last 30 min).
        func factorRows(from a: Date, to b: Date) -> [[String: Any]] {
            factorCycles.filter { $0.at >= a && $0.at < b }.map { c in
                [
                    "at": iso(c.at), "glucose": Int(c.glucose),
                    "acce": dec(c.values[0], 2), "bg": dec(c.values[1], 2),
                    "dura": dec(c.values[2], 2), "pp": dec(c.values[3], 3),
                    "winner": c.winner, "finalRatio": dec(c.lift, 2), "atCap": c.atCap,
                    "smbUnits": c.row["smb"] ?? NSNull(), "iob": c.row["iob"] ?? NSNull(),
                    "cob": c.row["cob"] ?? NSNull(), "insulinReq": c.row["insulinReq"] ?? NSNull()
                ] as [String: Any]
            }
        }
        func hourBeforeLow(_ start: Date) -> [String: Any] {
            let h = start.addingTimeInterval(-3600)
            let half = start.addingTimeInterval(-1800)
            return [
                "winners60min": winShare(factorCycles.filter { $0.at >= h && $0.at < start }),
                "winners30min": winShare(factorCycles.filter { $0.at >= half && $0.at < start }),
                "smbUnits60min": dec(units("smb", h, start), 2),
                "smbUnits30min": dec(units("smb", half, start), 2),
                "carbs60min": dec(meals.filter { $0.0 >= h && $0.0 < start }.reduce(0) { $0 + $1.1 }, 0),
                "cycles": factorRows(from: h, to: start)
            ]
        }

        // Notes for each low / high: everything logged from 3 h before it started until 1 h after it ended
        // (Site & Event Log entries and meals), oldest first.
        let siteEntries = SiteLogStore.shared.all()
        let namedMeals: [(Date, Double, String?)] = (data["meals"] ?? []).compactMap { row in
            guard let t = parseTimestamp(row["actualDate"]) else { return nil }
            let note = (row["note"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            return (t, num(row["carbs"]) ?? 0, note)
        }
        let noteTime: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "MMM d h:mm a"
            return f
        }()
        func notes(from a: Date, to b: Date) -> [String] {
            var items: [(Date, String)] = []
            for e in siteEntries where e.at >= a && e.at <= b {
                var line = e.event
                if let site = e.site { line += " (\(site))" }
                if let grams = e.grams { line += " \(Int(grams)) g" }
                if let n = e.notes, !n.isEmpty { line += ": \(n)" }
                items.append((e.at, line))
            }
            for m in namedMeals where m.0 >= a && m.0 <= b {
                items.append((m.0, "Meal \(Int(m.1)) g" + (m.2.map { ": \($0)" } ?? "")))
            }
            return items.sorted { $0.0 < $1.0 }.map { "\(noteTime.string(from: $0.0)) \($0.1)" }
        }

        let lows: [[String: Any]] = runs { $0 < 70 }.compactMap { run in
            guard let start = run.first?.0, let end = run.last?.0,
                  let nadir = run.min(by: { $0.1 < $1.1 }) else { return nil }
            guard minutes(run) >= 15 || nadir.1 < 60 else { return nil }
            let before = start.addingTimeInterval(-3 * 3600)
            let c = cycle(atOrBefore: start)
            return [
                "start": iso(start), "end": iso(end), "minutes": minutes(run),
                "nadir": Int(nadir.1), "nadirAt": iso(nadir.0),
                "smbUnits3hBefore": dec(units("smb", before, start), 2),
                "manualBolusUnits3hBefore": dec(units("manual", before, start), 2),
                "iobAtStart": c?["iob"] ?? NSNull(), "cobAtStart": c?["cob"] ?? NSNull(),
                "autoISFHourBefore": hourBeforeLow(start),
                "notes": notes(from: start.addingTimeInterval(-3 * 3600), to: end.addingTimeInterval(3600))
            ]
        }

        let highs: [[String: Any]] = runs { $0 > 180 }.compactMap { run in
            guard let start = run.first?.0, let end = run.last?.0,
                  let peak = run.max(by: { $0.1 < $1.1 }) else { return nil }
            guard minutes(run) > 120 || peak.1 > 250 else { return nil }
            return [
                "start": iso(start), "end": iso(end), "minutes": minutes(run),
                "max": Int(peak.1), "maxAt": iso(peak.0),
                "carbs4hBefore": dec(
                    meals.filter { $0.0 >= start.addingTimeInterval(-4 * 3600) && $0.0 < start }
                        .reduce(0) { $0 + $1.1 },
                    0
                ),
                "smbUnitsDuring": dec(units("smb", start, end.addingTimeInterval(1)), 2),
                "notes": notes(from: start.addingTimeInterval(-3 * 3600), to: end.addingTimeInterval(3600))
            ]
        }

        // Manual boluses with timing against the nearest meal (negative = bolus before the meal)
        let manualList: [[String: Any]] = manual.map { bolus in
            var row: [String: Any] = ["at": iso(bolus.0), "units": dec(bolus.2, 2)]
            if let meal = meals.min(by: { abs($0.0.timeIntervalSince(bolus.0)) < abs($1.0.timeIntervalSince(bolus.0)) }),
               abs(meal.0.timeIntervalSince(bolus.0)) <= 90 * 60
            {
                row["minutesFromMeal"] = Int(bolus.0.timeIntervalSince(meal.0) / 60)
                row["mealCarbs"] = dec(meal.1, 0)
            }
            return row
        }

        let equipmentTypes: Set<String> = [
            EventType.rewind.rawValue, EventType.prime.rawValue, EventType.nsSiteChange.rawValue,
            EventType.nsInsulinChange.rawValue, EventType.nsSensorChange.rawValue, EventType.pumpAlarm.rawValue,
            EventType.pumpSuspend.rawValue, EventType.pumpResume.rawValue
        ]
        let equipment: [[String: Any]] = pump.filter { equipmentTypes.contains($0.1) }.map { e in
            var row: [String: Any] = ["at": iso(e.0), "type": e.1]
            if let note = e.3["note"] as? String, !note.isEmpty { row["note"] = note }
            return row
        }

        return [
            "glucose": glucoseStats(glucose.map(\.1)),
            "insulin": insulin,
            "tddAveragePerFullDay": tddByDay
                .isEmpty ? NSNull() as Any : dec(tddByDay.reduce(0, +) / Double(tddByDay.count), 1) as Any,
            "carbs": [
                "total": dec(meals.reduce(0) { $0 + $1.1 }, 0),
                "entries": meals.count
            ] as [String: Any],
            "perDay": perDay,
            "byHour": hourly,
            "lows": lows,
            "highs": highs,
            "manualBoluses": manualList,
            "equipmentEvents": equipment,
            "autoISFFactors": [
                "method": "Winner = largest of acce/bg/dura/pp each loop cycle (ties: first in that order). "
                    + "At cap = strongest factor (times acce when acce < 1) reached Auto ISF Max (current setting). "
                    + "SMB at cap = SMBs given within 10 min after a cycle at the cap.",
                "cyclesWithFactors": factorCycles.count,
                "cyclesWithoutFactors": cycles.count - factorCycles.count,
                "overall": winShare(factorCycles),
                "byBGBand": factorsByBand,
                "cap": autoISFCap
            ] as [String: Any],
            "overrideCount": (data["overrides"] ?? []).count,
            "tempTargetCount": (data["tempTargets"] ?? []).count
        ]
    }
}
