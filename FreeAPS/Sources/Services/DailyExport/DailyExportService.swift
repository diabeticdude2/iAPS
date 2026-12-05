import CoreData
import Foundation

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
        guard let container = fileManager.url(forUbiquityContainerIdentifier: nil) else { return nil }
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

    /// Called after every FileStorage.save. Only the pump history file matters here.
    func fileSaved(_ name: String) {
        guard name == OpenAPS.Monitor.pumpHistory else { return }
        queue.async { [weak self] in self?.archivePumpHistory() }
    }

    // MARK: - Pass

    private func runPass() {
        guard let exports = exportsURL else { return }
        let today = calendar.startOfDay(for: Date())
        guard let windowStart = calendar.date(byAdding: .day, value: -Self.keepDays, to: today) else { return }

        // Make sure the pump archive has the newest data before building files.
        archivePumpHistory()

        let existing = Set(
            ((try? fileManager.contentsOfDirectory(atPath: exports.path)) ?? [])
                .compactMap { dayFromFileName($0, prefix: "iAPS-daily-") }
        )

        // First day with any loop data, so the first run does not write empty files for days before iAPS ran.
        let firstDataDay = earliestDataDate().map { calendar.startOfDay(for: $0) } ?? today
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
        syncToICloud(windowStart: windowStart)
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
                            if isDefault {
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

        for name in (try? fileManager.contentsOfDirectory(atPath: exports.path)) ?? [] {
            guard let day = dayFromFileName(name, prefix: "iAPS-daily-"), day >= cutoffName, !cloudDays.contains(day),
                  let data = try? Data(contentsOf: exports.appendingPathComponent(name)) else { continue }
            coordinatedWrite(data, to: folder.appendingPathComponent(exportFileName(day)))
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

    private func coordinatedWrite(_ data: Data, to url: URL) {
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do { try data.write(to: target, options: [.atomic]) }
            catch { warning(.service, "DailyExport: iCloud write failed for \(url.lastPathComponent): \(error)") }
        }
        if let coordinationError {
            warning(.service, "DailyExport: iCloud coordination failed: \(coordinationError)")
        }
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
