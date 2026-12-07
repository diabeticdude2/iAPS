import Foundation
import UIKit

/// Fork addition (weekly-report branch): meal photos linked to their carb entry.
///
/// A photo taken or picked in the AI food search is held for the meal being entered (max 4). When that meal is
/// saved, the photos are stored on the phone (Application Support/MealPhotos) under the meal's own id
/// (Meals.id = CarbsEntry.id), with its time, carbs, fat, protein and name. Safety against wrong links:
/// - held photos are dropped whenever a new Add Carbs session starts (FoodSearchStateModel is created per session),
/// - and are only linked if taken within the last 60 minutes.
/// Photos are shrunk (longest side 1280 px, JPEG 0.6, ~200 KB), copied to iCloud "Meal Photos" on the iCloud queue,
/// and deleted after 90 days in both places. Nothing here changes dosing.
final class MealPhotoStore {
    static let shared = MealPhotoStore()

    private let queue = DispatchQueue(label: "MealPhotoStore.queue", qos: .utility)
    private let fileManager = FileManager.default
    private var pending: [(Date, UIImage)] = []
    private let maxPending = 4
    private let maxAge: TimeInterval = 60 * 60

    private init() {}

    // MARK: Locations

    private var folderURL: URL? {
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let folder = support.appendingPathComponent("MealPhotos", isDirectory: true)
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private var indexURL: URL? { folderURL?.appendingPathComponent("meal-photos-index.json") }

    // MARK: Hooks

    /// A new Add Carbs session started: forget photos from any earlier, unsaved session.
    func beginSession() {
        queue.async { self.pending.removeAll() }
    }

    /// A photo was taken or picked in the AI food search.
    func addPending(_ image: UIImage) {
        queue.async {
            self.pending.append((Date(), image))
            if self.pending.count > self.maxPending { self.pending.removeFirst(self.pending.count - self.maxPending) }
        }
    }

    /// A meal was saved: store the held photos linked to it.
    func attachPending(to entries: [CarbsEntry]) {
        queue.async {
            let now = Date()
            let fresh = self.pending.filter { now.timeIntervalSince($0.0) <= self.maxAge }.map(\.1)
            self.pending.removeAll()
            guard fresh.isNotEmpty,
                  let entry = entries.first(where: { $0.isFPU != true }) ?? entries.first,
                  let mealID = entry.id, !mealID.isEmpty,
                  let folder = self.folderURL
            else { return }

            let mealDate = entry.actualDate ?? entry.createdAt
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd_HHmm"
            var files: [String] = []
            for (number, image) in fresh.enumerated() {
                guard let data = self.shrink(image).jpegData(compressionQuality: 0.6) else { continue }
                let name = "meal-\(f.string(from: mealDate))-\(mealID.prefix(8))-\(number + 1).jpg"
                do {
                    try data.write(
                        to: folder.appendingPathComponent(name),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                    )
                    files.append(name)
                } catch {
                    warning(.service, "MealPhotos: could not save photo for meal \(mealID): \(error)")
                }
            }
            guard files.isNotEmpty else { return }

            var record: [String: Any] = [
                "mealID": mealID,
                "at": self.iso(mealDate),
                "savedAt": self.iso(now),
                "carbs": NSDecimalNumber(decimal: entry.carbs),
                "files": files
            ]
            if let fat = entry.fat { record["fat"] = NSDecimalNumber(decimal: fat) }
            if let protein = entry.protein { record["protein"] = NSDecimalNumber(decimal: protein) }
            if let note = entry.note, !note.isEmpty { record["name"] = note }
            var index = self.loadIndex()
            index.append(record)
            self.saveIndex(index)
            info(.service, "MealPhotos: linked \(files.count) photo(s) to meal \(mealID)")
        }
    }

    // MARK: Index

    private func loadIndex() -> [[String: Any]] {
        guard let url = indexURL, let data = try? Data(contentsOf: url),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list
    }

    private func saveIndex(_ index: [[String: Any]]) {
        guard let url = indexURL, JSONSerialization.isValidJSONObject(index),
              let data = try? JSONSerialization.data(withJSONObject: index, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }

    private func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Meal-photo records for meals in [from, to), for the daily export and reports.
    func exportRows(from: Date, to: Date) -> [[String: Any]] {
        queue.sync {
            loadIndex().filter { record in
                guard let at = date(record["at"]) else { return false }
                return at >= from && at < to
            }
        }
    }

    // MARK: Cleanup and iCloud (called from the daily export pass)

    /// Deletes photos (and their records) for meals before `cutoff`.
    func prune(before cutoff: Date) {
        queue.sync {
            guard let folder = folderURL else { return }
            var index = loadIndex()
            let old = index.filter { (date($0["at"]) ?? .distantFuture) < cutoff }
            guard old.isNotEmpty else { return }
            for record in old {
                for name in (record["files"] as? [String]) ?? [] {
                    try? fileManager.removeItem(at: folder.appendingPathComponent(name))
                }
            }
            index.removeAll { (date($0["at"]) ?? .distantFuture) < cutoff }
            saveIndex(index)
        }
    }

    /// Copies new photos and the index to iCloud "Meal Photos" and removes photos no longer on the phone.
    /// Runs on the iCloud queue (ICloudWorker), never on a queue anything waits for.
    func syncToICloud() {
        let local: (files: Set<String>, index: Data?) = queue.sync {
            guard let folder = folderURL else { return ([], nil) }
            let names = Set(((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".jpg") })
            return (names, indexURL.flatMap { try? Data(contentsOf: $0) })
        }
        guard let folder = folderURL,
              let container = FileManager().url(forUbiquityContainerIdentifier: nil) else { return }
        let cloud = container.appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Meal Photos", isDirectory: true)
        let fm = FileManager()
        try? fm.createDirectory(at: cloud, withIntermediateDirectories: true)
        let cloudNames = Set(((try? fm.contentsOfDirectory(atPath: cloud.path)) ?? []).map { n -> String in
            n.hasPrefix(".") && n.hasSuffix(".icloud") ? String(n.dropFirst().dropLast(".icloud".count)) : n
        })
        var photosCopied = 0
        func write(_ data: Data, _ name: String) {
            var error: NSError?
            NSFileCoordinator()
                .coordinate(writingItemAt: cloud.appendingPathComponent(name), options: .forReplacing, error: &error) { target in
                    if (try? data.write(to: target, options: [.atomic])) != nil, name.hasSuffix(".jpg") { photosCopied += 1 }
                }
        }
        for name in local.files where !cloudNames.contains(name) {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(name)) { write(data, name) }
        }
        if photosCopied > 0 { info(.service, "MealPhotos: copied \(photosCopied) photo(s) to iCloud") }
        if let index = local.index { write(index, "meal-photos-index.json") }
        for name in cloudNames where name.hasSuffix(".jpg") && !local.files.contains(name) {
            var error: NSError?
            NSFileCoordinator()
                .coordinate(writingItemAt: cloud.appendingPathComponent(name), options: .forDeleting, error: &error) { target in
                    try? fm.removeItem(at: target)
                }
        }
    }

    // MARK: Image

    private func shrink(_ image: UIImage) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > 1280 else { return image }
        let scale = 1280 / longest
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
