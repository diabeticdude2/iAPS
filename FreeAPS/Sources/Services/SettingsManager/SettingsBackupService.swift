import CryptoKit
import Foundation

/// Fork addition (weekly-report branch).
///
/// Keeps signed shadow copies of the settings files that change dosing or safety behaviour, and repairs
/// those files at launch if they were lost, unreadable, or silently reset to factory defaults
/// (the 2026-10-02 8.0.1 -> 8.3.6 update reset the whole Auto ISF block, Max Basal/Bolus and UI/UX toggles).
///
/// Design rules:
/// - Backups live in Application Support (NOT Documents, which is visible in the Files app).
/// - Every backup is HMAC-SHA256 signed with a random key kept in the Keychain; unsigned or tampered
///   backups are never restored.
/// - The last `maxGenerations` distinct versions of each file are kept.
/// - A repair never touches a file that exists but cannot be read (device locked / data protection).
/// - A field is restored only when the current value equals a factory default AND the backup value
///   does not. Values the user deliberately changed are therefore never overwritten.
/// - Every repair is recorded as a `RestoreEvent` so the UI can show it and offer Undo.
final class SettingsBackupService {
    static let shared = SettingsBackupService()

    /// Files whose loss would change dosing or safety behaviour.
    static let watchedFiles: Set<String> = [
        OpenAPS.FreeAPS.settings, // Auto ISF block, UI/UX, Nightscout upload switch, etc.
        OpenAPS.Settings.settings, // pump settings: Max Basal, Max Bolus, DIA
        OpenAPS.Settings.preferences, // OpenAPS preferences
        OpenAPS.Settings.basalProfile,
        OpenAPS.Settings.insulinSensitivities,
        OpenAPS.Settings.carbRatios,
        OpenAPS.Settings.bgTargets
    ]

    struct Envelope: Codable {
        let schema: Int
        let file: String
        let savedAtMillis: Int64
        let appVersion: String
        let payload: Data
        let signature: Data

        var savedAt: Date { Date(timeIntervalSince1970: TimeInterval(savedAtMillis) / 1000) }
    }

    struct RestoredField: Codable, Equatable {
        /// Top-level key that was restored; empty string means the whole file.
        let key: String
        /// JSON text of the value before the repair; nil if the key/file did not exist.
        let before: String?
        /// JSON text of the value written by the repair.
        let after: String
    }

    struct RestoreEvent: Codable, Identifiable {
        let id: UUID
        let date: Date
        let file: String
        /// "missing", "unreadable" or "reset-to-default"
        let reason: String
        let backupSavedAt: Date
        let fields: [RestoredField]
        /// Set once the user has tapped Keep or Undo on the confirmation screen.
        var resolution: String?
        /// "iCloud" when the backup came from iCloud Drive (no valid copy was left on the phone); nil = on-phone.
        var source: String? = nil
    }

    private let queue = DispatchQueue(label: "SettingsBackupService.queue", qos: .utility)
    private let keychain: Keychain = BaseKeychain()
    private let keychainKey = "SettingsBackup.hmacKey.v1"
    private let schemaVersion = 1
    private let maxGenerations = 30
    private let fileManager = FileManager.default

    private init() {}

    // MARK: - Locations

    private var documentsURL: URL? {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private var backupRootURL: URL? {
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let url = support.appendingPathComponent("SettingsBackup", isDirectory: true)
        if !fileManager.fileExists(atPath: url.path) {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    private func liveFileURL(_ file: String) -> URL? {
        documentsURL?.appendingPathComponent(file)
    }

    private func generationsDirectory(_ file: String, create: Bool = false) -> URL? {
        guard let root = backupRootURL else { return nil }
        let folder = root.appendingPathComponent(file.replacingOccurrences(of: "/", with: "__"), isDirectory: true)
        if create, !fileManager.fileExists(atPath: folder.path) {
            try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return folder
    }

    private var eventsURL: URL? {
        backupRootURL?.appendingPathComponent("restore-events.json")
    }

    // MARK: - Signing

    private func signingKey() -> SymmetricKey? {
        if case let .success(data?) = keychain.getData(forKey: keychainKey), data.count == 32 {
            return SymmetricKey(data: data)
        }
        // Only create a key if the keychain is readable and genuinely has none.
        guard case .success(.none) = keychain.getData(forKey: keychainKey) else { return nil }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        guard case .success = keychain.setData(data, forKey: keychainKey) else { return nil }
        return key
    }

    /// Read-only lookup that never creates a key. Used by the launch repair, so a new phone whose iCloud
    /// Keychain has not synced yet does not create a fresh key that would later clash with the synced one.
    /// (BaseKeychain items are iCloud-Keychain synchronizable by default.)
    private func existingSigningKey() -> SymmetricKey? {
        if case let .success(data?) = keychain.getData(forKey: keychainKey), data.count == 32 {
            return SymmetricKey(data: data)
        }
        return nil
    }

    private func signedMessage(file: String, savedAtMillis: Int64, payload: Data) -> Data {
        var message = Data("\(schemaVersion)|\(file)|\(savedAtMillis)|".utf8)
        message.append(payload)
        return message
    }

    private func signature(file: String, savedAtMillis: Int64, payload: Data, key: SymmetricKey) -> Data {
        let message = signedMessage(file: file, savedAtMillis: savedAtMillis, payload: payload)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    /// Constant-time signature check (CryptoKit).
    private func isValid(_ envelope: Envelope, key: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(
            envelope.signature,
            authenticating: signedMessage(
                file: envelope.file,
                savedAtMillis: envelope.savedAtMillis,
                payload: envelope.payload
            ),
            using: key
        )
    }

    // MARK: - Backup (called after every FileStorage.save)

    func backupAfterSave(_ file: String) {
        guard Self.watchedFiles.contains(file) else { return }
        queue.async { [weak self] in
            self?.writeGeneration(file: file)
        }
    }

    private func writeGeneration(file: String) {
        guard let liveURL = liveFileURL(file),
              let payload = try? Data(contentsOf: liveURL),
              !payload.isEmpty,
              let key = signingKey(),
              let folder = generationsDirectory(file, create: true)
        else { return }

        // Skip identical content so the generation history is not churned away.
        if let latest = latestValidEnvelope(file: file, key: key), latest.payload == payload {
            return
        }

        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let envelope = Envelope(
            schema: schemaVersion,
            file: file,
            savedAtMillis: millis,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            payload: payload,
            signature: signature(file: file, savedAtMillis: millis, payload: payload, key: key)
        )
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        let target = folder.appendingPathComponent(String(format: "%013lld.json", millis))
        try? data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        pruneGenerations(in: folder)
        // On the iCloud queue, never the backup queue: screens wait on the backup queue (queue.sync), and a
        // stuck iCloud must not freeze them (found 2026-12-05 with a new, not-yet-ready iCloud container).
        ICloudWorker.shared.run("settings-mirror") { [weak self] in self?.mirrorToICloud(key: key) }
    }

    // MARK: - iCloud copy (off-phone backup)

    /// One file holding the newest signed copy of every watched settings file. This is what gets written
    /// to iCloud Drive and what "Import settings from file" reads.
    struct BackupBundle: Codable {
        let schema: Int
        let createdAt: Date
        let appVersion: String
        let bundleIdentifier: String
        let files: [Envelope]
    }

    /// Resolved on the backup queue: Apple says this call can block and must stay off the main thread.
    /// nil when iCloud is signed out, iCloud Drive is off, or the iCloud capability is missing.
    /// A found folder is cached; a miss is NOT cached, so the next save retries (e.g. after the user
    /// turns iCloud Drive on while the app is running).
    private var cachedICloudFolder: URL?
    private var iCloudBackupFolder: URL? {
        if let cachedICloudFolder { return cachedICloudFolder }
        guard let container = fileManager.url(forUbiquityContainerIdentifier: nil) else {
            info(.service, "SettingsBackup: iCloud not available — keeping on-phone backups only")
            return nil
        }
        let folder = container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Settings Backups", isDirectory: true)
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        cachedICloudFolder = folder
        return folder
    }

    private let iCloudDailyCopiesKept = 30

    private func mirrorToICloud(key: SymmetricKey) {
        guard let folder = iCloudBackupFolder else { return }
        let envelopes = Self.watchedFiles.sorted().compactMap { latestValidEnvelope(file: $0, key: key) }
        guard envelopes.isNotEmpty else { return }

        let bundle = BackupBundle(
            schema: schemaVersion,
            createdAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "?",
            files: envelopes
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(bundle) else { return }

        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let daily = folder.appendingPathComponent("iAPS-settings-\(dayFormatter.string(from: Date())).json")
        let latest = folder.appendingPathComponent("iAPS-settings-latest.json")
        let latestOK = coordinatedWrite(data, to: latest)
        let dailyOK = coordinatedWrite(data, to: daily)
        if latestOK, dailyOK {
            info(.service, "SettingsBackup: iCloud copy saved (\(envelopes.count) settings files)")
        }
        pruneICloudDailyCopies(in: folder)
    }

    /// iCloud files must be written through NSFileCoordinator so the sync daemon sees a consistent file.
    /// Returns true when the file was written.
    @discardableResult private func coordinatedWrite(_ data: Data, to url: URL) -> Bool {
        var coordinationError: NSError?
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do { try data.write(to: target, options: [.atomic])
                ok = true } catch {
                warning(.service, "SettingsBackup: iCloud write failed for \(url.lastPathComponent): \(error)") }
        }
        if let coordinationError {
            warning(.service, "SettingsBackup: iCloud coordination failed: \(coordinationError)")
        }
        return ok
    }

    private func pruneICloudDailyCopies(in folder: URL) {
        let dailies = ((try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("iAPS-settings-20") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for url in dailies.dropFirst(iCloudDailyCopiesKept) {
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { target in
                try? fileManager.removeItem(at: target)
            }
        }
    }

    // MARK: - iCloud restore (used only when the phone has no valid backup)

    /// Longest time the launch repair waits for iCloud. A slow or offline iCloud must not hold up the loop.
    private let iCloudLookupTimeout: TimeInterval = 5
    private var iCloudBundleLoaded = false
    private var iCloudBundle: BackupBundle?

    /// Newest copy of `file` from the iCloud "latest" bundle, only if its signature checks out with this
    /// phone's key (synced through iCloud Keychain). Loaded at most once per launch.
    private func iCloudEnvelope(file: String, key: SymmetricKey) -> Envelope? {
        if !iCloudBundleLoaded {
            iCloudBundle = loadICloudBundle()
            iCloudBundleLoaded = true
        }
        guard let bundle = iCloudBundle, bundle.schema == schemaVersion else { return nil }
        guard let envelope = bundle.files.first(where: { $0.file == file }) else { return nil }
        guard envelope.schema == schemaVersion, isValid(envelope, key: key) else {
            warning(.service, "SettingsBackup: iCloud copy of \(file) failed the signature check — not restored")
            return nil
        }
        return envelope
    }

    /// Looks up the iCloud folder without caching (this runs on a helper thread, not the backup queue).
    private func resolveICloudFolder() -> URL? {
        guard let container = FileManager().url(forUbiquityContainerIdentifier: nil) else { return nil }
        return container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Settings Backups", isDirectory: true)
    }

    /// Reads iAPS-settings-latest.json from iCloud Drive. On a new phone or after a reinstall the file may not
    /// be downloaded yet: ask iCloud for it and wait up to `iCloudLookupTimeout`. Returns nil on any failure.
    private func loadICloudBundle() -> BackupBundle? {
        final class Box {
            let lock = NSLock()
            var bundle: BackupBundle?
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let timeout = iCloudLookupTimeout

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { done.signal() }
            guard let folder = resolveICloudFolder() else {
                info(.service, "SettingsBackup: iCloud not available — no iCloud restore possible")
                return
            }
            let latest = folder.appendingPathComponent("iAPS-settings-latest.json")
            let fm = FileManager()
            if !fm.fileExists(atPath: latest.path) {
                try? fm.startDownloadingUbiquitousItem(at: latest)
                let deadline = Date().addingTimeInterval(timeout)
                while !fm.fileExists(atPath: latest.path), Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.25)
                }
            }
            guard fm.fileExists(atPath: latest.path) else {
                warning(.service, "SettingsBackup: iCloud backup not downloaded in time — not restored this launch")
                return
            }
            var data: Data?
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: latest, options: [], error: &coordinationError) { url in
                data = try? Data(contentsOf: url)
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let data, let bundle = try? decoder.decode(BackupBundle.self, from: data) else {
                warning(.service, "SettingsBackup: iCloud backup unreadable \(coordinationError.map { "\($0)" } ?? "")")
                return
            }
            box.lock.lock()
            box.bundle = bundle
            box.lock.unlock()
        }

        if done.wait(timeout: .now() + timeout + 2) == .timedOut {
            warning(.service, "SettingsBackup: iCloud lookup timed out — not restored this launch")
            return nil
        }
        box.lock.lock()
        defer { box.lock.unlock() }
        return box.bundle
    }

    private func generationURLs(in folder: URL) -> [URL] {
        let urls = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func pruneGenerations(in folder: URL) {
        let urls = generationURLs(in: folder)
        guard urls.count > maxGenerations else { return }
        for url in urls.dropFirst(maxGenerations) {
            try? fileManager.removeItem(at: url)
        }
    }

    private func latestValidEnvelope(file: String, key: SymmetricKey) -> Envelope? {
        guard let folder = generationsDirectory(file) else { return nil }
        for url in generationURLs(in: folder) {
            guard let data = try? Data(contentsOf: url),
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
                  envelope.file == file,
                  envelope.schema == schemaVersion,
                  isValid(envelope, key: key)
            else { continue }
            return envelope
        }
        return nil
    }

    // MARK: - Repair at launch

    /// Call once, before SettingsManager reads or saves anything.
    func repairAllAtLaunch() {
        queue.sync {
            iCloudBundleLoaded = false
            iCloudBundle = nil
            var events: [RestoreEvent] = []
            if let event = repair(
                file: OpenAPS.FreeAPS.settings,
                as: FreeAPSSettings.self,
                defaults: [FreeAPSSettings(), FreeAPSSettings(from: OpenAPS.defaults(for: OpenAPS.FreeAPS.settings))]
            ) { events.append(event) }
            if let event = repair(
                file: OpenAPS.Settings.settings,
                as: PumpSettings.self,
                defaults: [PumpSettings(from: OpenAPS.defaults(for: OpenAPS.Settings.settings))]
            ) { events.append(event) }
            if let event = repair(
                file: OpenAPS.Settings.preferences,
                as: Preferences.self,
                defaults: [Preferences(), Preferences(from: OpenAPS.defaults(for: OpenAPS.Settings.preferences))]
            ) { events.append(event) }
            if let event = repair(
                file: OpenAPS.Settings.basalProfile,
                as: [BasalProfileEntry].self,
                defaults: [[BasalProfileEntry](from: OpenAPS.defaults(for: OpenAPS.Settings.basalProfile))]
            ) { events.append(event) }
            if let event = repair(
                file: OpenAPS.Settings.insulinSensitivities,
                as: InsulinSensitivities.self,
                defaults: [InsulinSensitivities(from: OpenAPS.defaults(for: OpenAPS.Settings.insulinSensitivities))]
            ) { events.append(event) }
            if let event = repair(
                file: OpenAPS.Settings.carbRatios,
                as: CarbRatios.self,
                defaults: [CarbRatios(from: OpenAPS.defaults(for: OpenAPS.Settings.carbRatios))]
            ) { events.append(event) }
            if let event = repair(
                file: OpenAPS.Settings.bgTargets,
                as: BGTargets.self,
                defaults: [BGTargets(from: OpenAPS.defaults(for: OpenAPS.Settings.bgTargets))]
            ) { events.append(event) }

            if events.isNotEmpty {
                appendEvents(events)
                // A file restored from iCloud gets a fresh on-phone backup, so later launches use the phone copy.
                for event in events where event.source == "iCloud" {
                    writeGeneration(file: event.file)
                }
                for event in events {
                    warning(
                        .service,
                        "SettingsBackup: restored \(event.file) (\(event.reason)), fields: \(event.fields.map(\.key))"
                    )
                }
            }

            // Every watched file gets a backup, not only files saved since this build was installed.
            // Otherwise a setting that was never edited would be in no backup at all (found 2026-12-03:
            // pump settings, preferences and profiles were missing from the iCloud copy).
            // Only when a signing key already exists, so a new phone never creates a key before
            // iCloud Keychain has synced; the first real save creates it.
            if let key = existingSigningKey() {
                for file in Self.watchedFiles.sorted() where latestValidEnvelope(file: file, key: key) == nil {
                    writeGeneration(file: file)
                }
            }
        }
    }

    private func repair<T: JSON>(file: String, as _: T.Type, defaults: [T?]) -> RestoreEvent? {
        guard let key = existingSigningKey(), let liveURL = liveFileURL(file) else { return nil }
        // On-phone backup first. iCloud only when the phone has no valid copy (app reinstalled, new phone).
        let localBackup = latestValidEnvelope(file: file, key: key)
        guard let backup = localBackup ?? iCloudEnvelope(file: file, key: key),
              let backupValue = try? JSONCoding.decoder.decode(T.self, from: backup.payload)
        else { return nil }
        let source: String? = localBackup == nil ? "iCloud" : nil

        // Case 1: file is gone -> restore the whole file.
        if !fileManager.fileExists(atPath: liveURL.path) {
            guard write(backup.payload, to: liveURL) else { return nil }
            return RestoreEvent(
                id: UUID(), date: Date(), file: file, reason: "missing", backupSavedAt: backup.savedAt,
                fields: [RestoredField(key: "", before: nil, after: String(decoding: backup.payload, as: UTF8.self))],
                resolution: nil, source: source
            )
        }

        // Exists but cannot be read: most likely the device is locked (data protection). Never touch it.
        guard let currentData = try? Data(contentsOf: liveURL) else { return nil }

        // Case 2: readable but not decodable -> restore the whole file.
        guard let currentValue = try? JSONCoding.decoder.decode(T.self, from: currentData) else {
            guard write(backup.payload, to: liveURL) else { return nil }
            return RestoreEvent(
                id: UUID(), date: Date(), file: file, reason: "unreadable", backupSavedAt: backup.savedAt,
                fields: [RestoredField(
                    key: "",
                    before: String(decoding: currentData, as: UTF8.self),
                    after: String(decoding: backup.payload, as: UTF8.self)
                )],
                resolution: nil, source: source
            )
        }

        // Case 3: decodable -> look for values silently reset to a factory default.
        // Compare normalised (decoded then re-encoded) forms so key order / formatting do not matter.
        guard let current = jsonObject(currentValue),
              let saved = jsonObject(backupValue)
        else { return nil }
        let defaultObjects = defaults.compactMap { $0 }.compactMap { jsonObject($0) }
        guard defaultObjects.isNotEmpty else { return nil }

        if let currentDict = current as? [String: Any], let savedDict = saved as? [String: Any] {
            let defaultDicts = defaultObjects.compactMap { $0 as? [String: Any] }
            var merged = currentDict
            var fields: [RestoredField] = []
            for (field, savedValue) in savedDict {
                let currentFieldValue = currentDict[field]
                if let currentFieldValue, isEqual(currentFieldValue, savedValue) { continue }

                let defaultValues: [Any] = defaultDicts.compactMap { defaultDict in defaultDict[field] }
                let currentIsDefault: Bool
                if let currentFieldValue {
                    currentIsDefault = defaultValues.contains { defaultValue in isEqual(defaultValue, currentFieldValue) }
                } else {
                    currentIsDefault = true // key missing entirely = the decoder fell back to a default
                }
                let savedIsDefault = defaultValues.contains { defaultValue in isEqual(defaultValue, savedValue) }
                guard currentIsDefault, !savedIsDefault else { continue }
                merged[field] = savedValue
                fields.append(RestoredField(
                    key: field,
                    before: currentFieldValue.flatMap { jsonText($0) },
                    after: jsonText(savedValue) ?? ""
                ))
            }
            guard fields.isNotEmpty,
                  let mergedData = try? JSONSerialization.data(
                      withJSONObject: normalisedNumbers(merged),
                      options: [.prettyPrinted]
                  ),
                  // The merged file must still decode as the real settings type before it is written.
                  let validated = try? JSONCoding.decoder.decode(T.self, from: mergedData),
                  let finalData = try? JSONCoding.encoder.encode(validated),
                  write(finalData, to: liveURL)
            else { return nil }
            return RestoreEvent(
                id: UUID(), date: Date(), file: file, reason: "reset-to-default", backupSavedAt: backup.savedAt,
                fields: fields.sorted { $0.key < $1.key }, resolution: nil, source: source
            )
        }

        // Non-dictionary files (e.g. basal profile array): restore only if the whole file is a factory default.
        let currentIsDefault = defaultObjects.contains { isEqual($0, current) }
        let savedIsDefault = defaultObjects.contains { isEqual($0, saved) }
        guard currentIsDefault, !savedIsDefault, !isEqual(current, saved),
              write(backup.payload, to: liveURL)
        else { return nil }
        return RestoreEvent(
            id: UUID(), date: Date(), file: file, reason: "reset-to-default", backupSavedAt: backup.savedAt,
            fields: [RestoredField(
                key: "",
                before: String(decoding: currentData, as: UTF8.self),
                after: String(decoding: backup.payload, as: UTF8.self)
            )],
            resolution: nil, source: source
        )
    }

    // MARK: - Undo / Keep (used by the confirmation screen)

    func pendingEvents() -> [RestoreEvent] {
        queue.sync { loadEvents().filter { $0.resolution == nil } }
    }

    /// Records the user's final decision for an event ("kept", "undone" or "partly undone").
    func resolve(_ eventID: UUID, as resolution: String) {
        queue.sync { setResolution(eventID, resolution) }
    }

    /// Puts back the values that were present before the repair, for the given keys only
    /// (nil = every field in the event; "" = whole-file restore). Returns false if it could not.
    /// The undone state is backed up immediately, so the next launch does not repair it again.
    /// Callers must reload any in-memory copy (e.g. SettingsManager.settings) afterwards.
    @discardableResult func undo(_ eventID: UUID, keys: Set<String>? = nil) -> Bool {
        queue.sync {
            guard let event = loadEvents().first(where: { $0.id == eventID }),
                  let liveURL = liveFileURL(event.file)
            else { return false }
            let selected = event.fields.filter { keys?.contains($0.key) ?? true }
            guard selected.isNotEmpty else { return false }

            if let whole = selected.first(where: { $0.key.isEmpty }) {
                if let before = whole.before {
                    guard write(Data(before.utf8), to: liveURL) else { return false }
                } else {
                    try? fileManager.removeItem(at: liveURL)
                }
            } else {
                guard let data = try? Data(contentsOf: liveURL),
                      var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                else { return false }
                for field in selected {
                    if let before = field.before,
                       let value = try? JSONSerialization.jsonObject(with: Data(before.utf8), options: [.fragmentsAllowed])
                    {
                        dict[field.key] = value
                    } else {
                        dict.removeValue(forKey: field.key)
                    }
                }
                guard let out = try? JSONSerialization.data(withJSONObject: normalisedNumbers(dict), options: [.prettyPrinted]),
                      write(out, to: liveURL)
                else { return false }
            }
            writeGeneration(file: event.file)
            return true
        }
    }

    // MARK: - Event log

    private func loadEvents() -> [RestoreEvent] {
        guard let url = eventsURL, let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RestoreEvent].self, from: data)) ?? []
    }

    private func saveEvents(_ events: [RestoreEvent]) {
        guard let url = eventsURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(events) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    private func appendEvents(_ newEvents: [RestoreEvent]) {
        saveEvents(loadEvents() + newEvents)
    }

    private func setResolution(_ id: UUID, _ resolution: String) {
        var events = loadEvents()
        guard let index = events.firstIndex(where: { $0.id == id }) else { return }
        events[index].resolution = resolution
        saveEvents(events)
    }

    // MARK: - Helpers

    private func write(_ data: Data, to url: URL) -> Bool {
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            warning(.service, "SettingsBackup: failed to write \(url.lastPathComponent): \(error)")
            return false
        }
    }

    private func jsonObject<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONCoding.encoder.encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// JSONSerialization parses decimals as Double and writes them back with 17 significant digits
    /// (2.2 -> 2.2000000000000002). Convert every non-integer number to the shortest decimal form first.
    private func normalisedNumbers(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues { normalisedNumbers($0) }
        case let array as [Any]:
            return array.map { normalisedNumbers($0) }
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number }
            let double = number.doubleValue
            if double.rounded() == double, abs(double) < 1E15 { return number }
            return NSDecimalNumber(string: "\(double)")
        default:
            return value
        }
    }

    private func jsonText(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: normalisedNumbers(value),
            options: [.fragmentsAllowed, .sortedKeys]
        ) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func isEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        (lhs as AnyObject).isEqual(rhs as AnyObject)
    }
}

// MARK: - Manual import from a backup file (fork, weekly-report branch)

/// "Import settings from file": reads an `iAPS-settings-*.json` bundle (the same format written to iCloud
/// Drive), shows every difference against the current settings, and writes only the values the user picks.
///
/// Rules (James, 2026-12-03):
/// - Range limits come only from iAPS itself (code or help text) or from what the setting means.
///   Settings without a known limit are shown old → new with no range warning.
/// - A value outside its limit is never written. It is listed at the end with the allowed range and a
///   suggested value (the nearest limit), so it can be entered by hand if wanted.
/// - A file whose signature does not check out with this phone's key (another phone, the test app) is
///   marked "not verified" and none of its values are pre-selected.
extension SettingsBackupService {
    struct Limit {
        let min: Decimal?
        let max: Decimal?
        /// Where the limit comes from, shown to the user.
        let source: String

        func contains(_ value: Decimal) -> Bool {
            if let min, value < min { return false }
            if let max, value > max { return false }
            return true
        }

        func nearest(_ value: Decimal) -> Decimal {
            if let min, value < min { return min }
            if let max, value > max { return max }
            return value
        }

        var text: String {
            switch (min, max) {
            case let (min?, max?): return "\(min)–\(max)"
            case let (min?, nil): return "at least \(min)"
            case let (nil, max?): return "at most \(max)"
            default: return "any"
            }
        }
    }

    struct ImportChange: Identifiable {
        /// "file|key"
        let id: String
        let file: String
        /// Top-level key; "" = the whole file (files that are not a dictionary, e.g. the basal profile).
        let key: String
        /// JSON text of the value now on the phone (nil if the file was missing / the key absent).
        let current: String?
        /// JSON text of the value in the backup file.
        let imported: String
        let limit: Limit?
        let outOfRange: Bool
        /// Nearest allowed value, only for out-of-range values.
        let suggested: String?
    }

    struct ImportFile: Identifiable {
        var id: String { file }
        let file: String
        /// True when the backup's signature checks out with this phone's signing key.
        let verified: Bool
        let savedAt: Date
        let changes: [ImportChange]
        /// The backup's copy of the file, re-encoded in the app's own format.
        let importedData: Data
    }

    struct ImportPreview {
        let createdAt: Date
        let appVersion: String
        let files: [ImportFile]
        /// Files in the backup that could not be read as iAPS settings.
        let problems: [String]

        var outOfRange: [ImportChange] { files.flatMap(\.changes).filter(\.outOfRange) }
    }

    enum ImportError: LocalizedError {
        case unreadable
        case wrongFormat

        var errorDescription: String? {
            switch self {
            case .unreadable: return "The file could not be opened."
            case .wrongFormat: return "This is not an iAPS settings backup (iAPS-settings-….json)."
            }
        }
    }

    /// Limits that come from iAPS itself or from what the setting means. Nothing else is range-checked.
    static func limit(file: String, key: String, in values: [String: Any]) -> Limit? {
        switch file {
        case OpenAPS.Settings.settings:
            if key == "maxBolus" { return Limit(min: 0, max: 30, source: "Omnipod maximum bolus") }
        case OpenAPS.FreeAPS.settings:
            switch key {
            case "smbDeliveryRatioMax",
                 "smbDeliveryRatioMin":
                return Limit(min: 0, max: 1, source: "share of the insulin needed; above 1 would over-deliver")
            case "autoisf_max": return Limit(min: 1, max: nil, source: "upper ISF limit cannot be below 1")
            case "autoisf_min": return Limit(min: 0, max: 1, source: "lower ISF limit cannot be above 1")
            case "ketoProtectBasalPercent": return Limit(min: 5, max: 50, source: "Auto ISF help text")
            case "ketoProtectBasalAbsolut": return Limit(min: 0, max: 2, source: "Auto ISF help text")
            default: break
            }
        case OpenAPS.Settings.preferences:
            // The dosing engine clamps a custom peak time to these bounds; it ignores the value otherwise.
            if key == "insulinPeakTime", (values["useCustomPeakTime"] as? Bool) == true {
                switch values["curve"] as? String {
                case "rapid-acting": return Limit(min: 50, max: 120, source: "dosing engine limit (rapid-acting)")
                case "ultra-rapid": return Limit(min: 35, max: 100, source: "dosing engine limit (ultra-rapid)")
                default: break
                }
            }
        default: break
        }
        return nil
    }

    /// Reads a backup file picked in Files and compares it with the settings now on the phone.
    func previewImport(from url: URL) throws -> ImportPreview {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var data: Data?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            data = try? Data(contentsOf: readURL)
        }
        guard let data else { throw ImportError.unreadable }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let bundle = try? decoder.decode(BackupBundle.self, from: data), bundle.schema == schemaVersion
        else { throw ImportError.wrongFormat }

        return queue.sync {
            let key = existingSigningKey()
            var files: [ImportFile] = []
            var problems: [String] = []

            for envelope in bundle.files.sorted(by: { $0.file < $1.file }) {
                guard Self.watchedFiles.contains(envelope.file), envelope.schema == schemaVersion else { continue }
                guard let importedData = reencode(file: envelope.file, data: envelope.payload),
                      let importedObject = try? JSONSerialization.jsonObject(with: importedData)
                else {
                    problems.append(envelope.file)
                    continue
                }
                let verified = key.map { isValid(envelope, key: $0) } ?? false

                // What is on the phone now; a missing or unreadable file counts as factory defaults.
                let liveData = liveFileURL(envelope.file).flatMap { try? Data(contentsOf: $0) }
                let currentData = liveData.flatMap { reencode(file: envelope.file, data: $0) }
                    ?? defaultsData(file: envelope.file)
                let currentObject = currentData.flatMap { try? JSONSerialization.jsonObject(with: $0) }

                var changes: [ImportChange] = []
                if let importedDict = importedObject as? [String: Any] {
                    let currentDict = currentObject as? [String: Any] ?? [:]
                    for field in importedDict.keys.sorted() {
                        guard let importedValue = importedDict[field] else { continue }
                        let currentValue = currentDict[field]
                        if let currentValue, isEqual(currentValue, importedValue) { continue }

                        let limit = Self.limit(file: envelope.file, key: field, in: importedDict)
                        var outOfRange = false
                        var suggested: String?
                        if let limit, let number = importedValue as? NSNumber, !limit.contains(number.decimalValue) {
                            outOfRange = true
                            suggested = "\(limit.nearest(number.decimalValue))"
                        }
                        changes.append(ImportChange(
                            id: "\(envelope.file)|\(field)",
                            file: envelope.file,
                            key: field,
                            current: currentValue.flatMap { jsonText($0) },
                            imported: jsonText(importedValue) ?? "",
                            limit: limit,
                            outOfRange: outOfRange,
                            suggested: suggested
                        ))
                    }
                } else if currentObject.map({ !isEqual($0, importedObject) }) ?? true {
                    changes.append(ImportChange(
                        id: "\(envelope.file)|",
                        file: envelope.file,
                        key: "",
                        current: currentObject.flatMap { jsonText($0) },
                        imported: jsonText(importedObject) ?? "",
                        limit: nil,
                        outOfRange: false,
                        suggested: nil
                    ))
                }

                files.append(ImportFile(
                    file: envelope.file,
                    verified: verified,
                    savedAt: envelope.savedAt,
                    changes: changes,
                    importedData: importedData
                ))
            }
            return ImportPreview(
                createdAt: bundle.createdAt,
                appVersion: bundle.appVersion,
                files: files,
                problems: problems
            )
        }
    }

    /// Writes the chosen changes. Out-of-range values are never written, whatever is selected.
    /// Returns the restore events (also saved to the log) so the review screen can offer Undo.
    func applyImport(_ preview: ImportPreview, selected: Set<String>) -> [RestoreEvent] {
        queue.sync {
            var events: [RestoreEvent] = []
            for importFile in preview.files {
                let chosen = importFile.changes.filter { selected.contains($0.id) && !$0.outOfRange }
                guard chosen.isNotEmpty, let liveURL = liveFileURL(importFile.file) else { continue }

                let finalData: Data?
                if chosen.contains(where: { $0.key.isEmpty }) {
                    finalData = importFile.importedData
                } else {
                    let liveData = (try? Data(contentsOf: liveURL)).flatMap { reencode(file: importFile.file, data: $0) }
                    guard let baseData = liveData ?? defaultsData(file: importFile.file),
                          var dict = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any],
                          let importedDict = (try? JSONSerialization.jsonObject(with: importFile.importedData))
                          as? [String: Any]
                    else { continue }
                    for change in chosen {
                        dict[change.key] = importedDict[change.key]
                    }
                    // The merged file must still decode as the real settings type before it is written.
                    finalData = (try? JSONSerialization.data(withJSONObject: normalisedNumbers(dict)))
                        .flatMap { reencode(file: importFile.file, data: $0) }
                }
                guard let finalData, write(finalData, to: liveURL) else {
                    warning(.service, "SettingsBackup: import of \(importFile.file) failed")
                    continue
                }
                writeGeneration(file: importFile.file)
                events.append(RestoreEvent(
                    id: UUID(), date: Date(), file: importFile.file, reason: "manual-import",
                    backupSavedAt: importFile.savedAt,
                    fields: chosen.map { RestoredField(key: $0.key, before: $0.current, after: $0.imported) },
                    resolution: nil,
                    source: importFile.verified ? "file" : "file-unverified"
                ))
            }
            if events.isNotEmpty {
                appendEvents(events)
                for event in events {
                    warning(.service, "SettingsBackup: imported \(event.file) fields: \(event.fields.map(\.key))")
                }
            }
            return events
        }
    }

    /// Decodes as the real settings type and re-encodes in the app's own format; nil if it is not valid.
    private func reencode(file: String, data: Data) -> Data? {
        func run<T: JSON>(_: T.Type) -> Data? {
            guard let value = try? JSONCoding.decoder.decode(T.self, from: data) else { return nil }
            return try? JSONCoding.encoder.encode(value)
        }
        switch file {
        case OpenAPS.FreeAPS.settings: return run(FreeAPSSettings.self)
        case OpenAPS.Settings.settings: return run(PumpSettings.self)
        case OpenAPS.Settings.preferences: return run(Preferences.self)
        case OpenAPS.Settings.basalProfile: return run([BasalProfileEntry].self)
        case OpenAPS.Settings.insulinSensitivities: return run(InsulinSensitivities.self)
        case OpenAPS.Settings.carbRatios: return run(CarbRatios.self)
        case OpenAPS.Settings.bgTargets: return run(BGTargets.self)
        default: return nil
        }
    }

    private func defaultsData(file: String) -> Data? {
        switch file {
        case OpenAPS.FreeAPS.settings: return try? JSONCoding.encoder.encode(FreeAPSSettings())
        case OpenAPS.Settings.preferences: return try? JSONCoding.encoder.encode(Preferences())
        default: return reencode(file: file, data: Data(OpenAPS.defaults(for: file).utf8))
        }
    }
}

// MARK: - Factory-default check for the daily export (fork, weekly-report branch)

extension SettingsBackupService {
    /// True when `value` equals the factory default of `key` in `file` (or of the whole file when `key` is nil).
    /// Used by DailyExportService to flag settings that changed back to a factory default.
    func isFactoryDefault(file: String, key: String?, value: Any) -> Bool {
        var candidates: [Data] = []
        if let data = defaultsData(file: file) { candidates.append(data) }
        if let data = reencode(file: file, data: Data(OpenAPS.defaults(for: file).utf8)) { candidates.append(data) }
        for data in candidates {
            guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { continue }
            if let key {
                if let dict = object as? [String: Any], let defaultValue = dict[key],
                   Self.looselyEqual(defaultValue, value) { return true }
            } else if Self.looselyEqual(object, value) {
                return true
            }
        }
        return false
    }

    /// JSON equality that treats 2.2 and 2.2000000000000002 as the same number and keeps true/false apart from 1/0.
    static func looselyEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (_, nil),
             (nil, _): return false
        case let (a as NSNumber, b as NSNumber):
            let aBool = CFGetTypeID(a) == CFBooleanGetTypeID()
            let bBool = CFGetTypeID(b) == CFBooleanGetTypeID()
            if aBool || bBool { return aBool == bBool && a.boolValue == b.boolValue }
            return abs(a.doubleValue - b.doubleValue) < 1E-6
        case let (a as String, b as String): return a == b
        case (is NSNull, is NSNull): return true
        case let (a as [Any], b as [Any]):
            return a.count == b.count && zip(a, b).allSatisfy { looselyEqual($0, $1) }
        case let (a as [String: Any], b as [String: Any]):
            return Set(a.keys) == Set(b.keys) && a.allSatisfy { looselyEqual($0.value, b[$0.key]) }
        default: return false
        }
    }
}

// MARK: - Settings change history for reports (fork, weekly-report branch)

extension SettingsBackupService {
    /// Every settings change saved between `from` and `to`, oldest first, worked out from the signed backup
    /// versions (the last `maxGenerations` saves of each file). Each entry: at, file, key ("" = whole file),
    /// before, after, nowFactoryDefault. `oldestVersionAt` = earliest saved version still kept, so a report can
    /// say how far back the history reaches.
    func settingsChanges(from: Date, to: Date) -> (changes: [[String: Any]], oldestVersionAt: Date?) {
        queue.sync { () -> (changes: [[String: Any]], oldestVersionAt: Date?) in
            guard let key = existingSigningKey() else { return ([], nil) }
            var changes: [[String: Any]] = []
            var oldest: Date?
            for file in Self.watchedFiles.sorted() {
                guard let folder = generationsDirectory(file) else { continue }
                let versions: [(Date, Any)] = generationURLs(in: folder).reversed().compactMap { url in
                    guard let data = try? Data(contentsOf: url),
                          let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
                          envelope.file == file, envelope.schema == schemaVersion, isValid(envelope, key: key),
                          let object = try? JSONSerialization.jsonObject(with: envelope.payload, options: [.fragmentsAllowed])
                    else { return nil }
                    return (envelope.savedAt, object)
                }
                if let first = versions.first?.0 { oldest = min(oldest ?? first, first) }
                for (previous, current) in zip(versions, versions.dropFirst()) where current.0 >= from && current.0 < to {
                    if let before = previous.1 as? [String: Any], let after = current.1 as? [String: Any] {
                        for field in Set(before.keys).union(after.keys).sorted()
                            where !Self.looselyEqual(before[field], after[field])
                        {
                            changes.append([
                                "at": current.0, "file": file, "key": field,
                                "before": before[field] ?? NSNull(), "after": after[field] ?? NSNull(),
                                "nowFactoryDefault": after[field]
                                    .map { isFactoryDefault(file: file, key: field, value: $0) } ?? false
                            ])
                        }
                    } else if !Self.looselyEqual(previous.1, current.1) {
                        changes.append([
                            "at": current.0, "file": file, "key": "",
                            "before": previous.1, "after": current.1,
                            "nowFactoryDefault": isFactoryDefault(file: file, key: nil, value: current.1)
                        ])
                    }
                }
            }
            changes.sort { (($0["at"] as? Date) ?? .distantPast) < (($1["at"] as? Date) ?? .distantPast) }
            return (changes, oldest)
        }
    }
}
