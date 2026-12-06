import Foundation
import HealthKit
import UIKit

/// Fork addition (weekly-report branch): heart rate, resting heart rate, workouts and sleep from Apple Health,
/// for the daily files and reports. READ ONLY: nothing is written to Apple Health and nothing changes dosing.
///
/// Apple Health can only be read while the phone is unlocked, and Apple never tells an app whether reading was
/// allowed: "no data" can mean no permission, no watch worn, or nothing recorded. The export therefore waits for
/// an unlocked phone before writing a file (see DailyExportService), and says so when a section is empty.
final class HealthReader {
    static let shared = HealthReader()

    private let store = HKHealthStore()
    private let timeout: TimeInterval = 10

    private init() {}

    static var readTypes: Set<HKObjectType> {
        [
            HKQuantityType(.heartRate),
            HKQuantityType(.restingHeartRate),
            HKCategoryType(.sleepAnalysis),
            HKObjectType.workoutType()
        ]
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Shows Apple's permission sheet (read only). Completion on the main thread.
    func requestAccess(completion: @escaping (Bool, String?) -> Void) {
        guard isAvailable else {
            completion(false, "Apple Health is not available on this device.")
            return
        }
        store.requestAuthorization(toShare: [], read: Self.readTypes) { ok, error in
            DispatchQueue.main.async { completion(ok, error?.localizedDescription) }
        }
    }

    /// True when the phone is unlocked (Apple Health readable). Safe to call from any thread except while the main
    /// thread is waiting on the caller's queue (the export queue never is).
    static func protectedDataAvailable() -> Bool {
        if Thread.isMainThread { return UIApplication.shared.isProtectedDataAvailable }
        return DispatchQueue.main.sync { UIApplication.shared.isProtectedDataAvailable }
    }

    // MARK: - Section for a period (blocking, max ~10 s per query; call off the main thread)

    func section(from: Date, to: Date) -> [String: Any] {
        guard isAvailable else { return ["status": "Apple Health not available on this device"] }
        var errors: [String] = []

        let hourly = heartRateHourly(from: from, to: to, errors: &errors)
        let resting = restingHeartRateDaily(from: from, to: to, errors: &errors)
        let workouts = workoutList(from: from, to: to, errors: &errors)
        let sleep = sleepPeriods(from: from, to: to, values: Self.asleepValues, errors: &errors)
        // Without a watch, iPhone records only "In Bed" (from the Sleep Focus / bedtime schedule). Report it separately.
        let inBed = sleepPeriods(
            from: from, to: to, values: [HKCategoryValueSleepAnalysis.inBed.rawValue], errors: &errors
        )

        var result: [String: Any] = [
            "heartRateHourly": hourly,
            "restingHeartRateDaily": resting,
            "workouts": workouts,
            "sleep": sleep,
            "inBed": inBed,
            "note": "Read from Apple Health. Empty lists can mean no permission, no watch worn, or nothing recorded."
        ]
        if errors.isNotEmpty { result["errors"] = Array(Set(errors)).sorted() }
        return result
    }

    private func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }

    private func dec(_ x: Double, _ places: Int = 0) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.\(places)f", x))
    }

    /// Runs a HealthKit query and waits for it (max `timeout`).
    private func wait(_ start: (@escaping () -> Void) -> HKQuery) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let query = start { done.signal() }
        store.execute(query)
        if done.wait(timeout: .now() + timeout) == .timedOut {
            store.stop(query)
            return false
        }
        return true
    }

    private static let bpm = HKUnit.count().unitDivided(by: .minute())

    private func heartRateHourly(from: Date, to: Date, errors: inout [String]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var failure: String?
        let anchor = Calendar.current.dateInterval(of: .hour, for: from)?.start ?? from
        let ok = wait { finish in
            let query = HKStatisticsCollectionQuery(
                quantityType: HKQuantityType(.heartRate),
                quantitySamplePredicate: HKQuery.predicateForSamples(withStart: from, end: to),
                options: [.discreteAverage, .discreteMin, .discreteMax],
                anchorDate: anchor,
                intervalComponents: DateComponents(hour: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error { failure = error.localizedDescription }
                collection?.enumerateStatistics(from: from, to: to) { stats, _ in
                    guard let avg = stats.averageQuantity()?.doubleValue(for: Self.bpm) else { return }
                    rows.append([
                        "hour": self.iso(stats.startDate),
                        "avg": self.dec(avg),
                        "min": self.dec(stats.minimumQuantity()?.doubleValue(for: Self.bpm) ?? avg),
                        "max": self.dec(stats.maximumQuantity()?.doubleValue(for: Self.bpm) ?? avg)
                    ])
                }
                finish()
            }
            return query
        }
        if !ok { errors.append("heart rate: Apple Health did not answer in time") }
        if let failure { errors.append("heart rate: \(failure)") }
        return rows
    }

    private func restingHeartRateDaily(from: Date, to: Date, errors: inout [String]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var failure: String?
        let anchor = Calendar.current.startOfDay(for: from)
        let ok = wait { finish in
            let query = HKStatisticsCollectionQuery(
                quantityType: HKQuantityType(.restingHeartRate),
                quantitySamplePredicate: HKQuery.predicateForSamples(withStart: from, end: to),
                options: [.discreteAverage],
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error { failure = error.localizedDescription }
                collection?.enumerateStatistics(from: from, to: to) { stats, _ in
                    guard let avg = stats.averageQuantity()?.doubleValue(for: Self.bpm) else { return }
                    rows.append(["day": self.iso(stats.startDate), "restingHeartRate": self.dec(avg)])
                }
                finish()
            }
            return query
        }
        if !ok { errors.append("resting heart rate: Apple Health did not answer in time") }
        if let failure { errors.append("resting heart rate: \(failure)") }
        return rows
    }

    private func workoutList(from: Date, to: Date, errors: inout [String]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var failure: String?
        let ok = wait { finish in
            HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: HKQuery.predicateForSamples(withStart: from, end: to),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error { failure = error.localizedDescription }
                for case let workout as HKWorkout in samples ?? [] {
                    rows.append([
                        "start": self.iso(workout.startDate),
                        "end": self.iso(workout.endDate),
                        "minutes": Int(workout.duration / 60),
                        "type": Self.name(of: workout.workoutActivityType)
                    ])
                }
                finish()
            }
        }
        if !ok { errors.append("workouts: Apple Health did not answer in time") }
        if let failure { errors.append("workouts: \(failure)") }
        return rows
    }

    static let asleepValues: Set<Int> = [
        HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
        HKCategoryValueSleepAnalysis.asleepCore.rawValue,
        HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
        HKCategoryValueSleepAnalysis.asleepREM.rawValue
    ]

    /// Asleep / awake only (no sleep stages): pieces with one of `values` from all sources are merged; pieces less
    /// than 30 min apart form one period. A period counts for this window if it ENDS inside it.
    private func sleepPeriods(from: Date, to: Date, values: Set<Int>, errors: inout [String]) -> [[String: Any]] {
        var pieces: [(Date, Date)] = []
        var failure: String?
        let ok = wait { finish in
            HKSampleQuery(
                sampleType: HKCategoryType(.sleepAnalysis),
                predicate: HKQuery.predicateForSamples(withStart: from.addingTimeInterval(-16 * 3600), end: to),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error { failure = error.localizedDescription }
                for case let sample as HKCategorySample in samples ?? [] where values.contains(sample.value) {
                    pieces.append((sample.startDate, sample.endDate))
                }
                finish()
            }
        }
        if !ok { errors.append("sleep: Apple Health did not answer in time") }
        if let failure { errors.append("sleep: \(failure)") }

        // Union of overlapping pieces (phone + watch can both record the same night).
        var union: [(Date, Date)] = []
        for piece in pieces.sorted(by: { $0.0 < $1.0 }) {
            if let last = union.last, piece.0 <= last.1 {
                union[union.count - 1].1 = max(last.1, piece.1)
            } else {
                union.append(piece)
            }
        }
        // Group into sleep periods (gaps under 30 min = same period).
        var periods: [[(Date, Date)]] = []
        for piece in union {
            if let lastEnd = periods.last?.last?.1, piece.0.timeIntervalSince(lastEnd) < 30 * 60 {
                periods[periods.count - 1].append(piece)
            } else {
                periods.append([piece])
            }
        }
        return periods.compactMap { period -> [String: Any]? in
            guard let start = period.first?.0, let end = period.last?.1, end > from, end <= to else { return nil }
            let asleep = period.reduce(0) { $0 + $1.1.timeIntervalSince($1.0) }
            return [
                "asleep": iso(start),
                "awake": iso(end),
                "hoursAsleep": dec(asleep / 3600, 1),
                "hoursInPeriod": dec(end.timeIntervalSince(start) / 3600, 1),
                "awakeningsOver5Min": period.count - 1
            ]
        }
    }

    private static func name(of type: HKWorkoutActivityType) -> String {
        switch type {
        case .walking: return "Walking"
        case .running: return "Running"
        case .cycling: return "Cycling"
        case .swimming: return "Swimming"
        case .hiking: return "Hiking"
        case .yoga: return "Yoga"
        case .functionalStrengthTraining,
             .traditionalStrengthTraining: return "Strength Training"
        case .highIntensityIntervalTraining: return "HIIT"
        case .elliptical: return "Elliptical"
        case .rowing: return "Rowing"
        case .basketball: return "Basketball"
        case .soccer: return "Soccer"
        case .golf: return "Golf"
        case .cardioDance,
             .dance,
             .socialDance: return "Dance"
        case .coreTraining: return "Core Training"
        case .mixedCardio: return "Cardio"
        case .other: return "Other"
        default: return "Workout type \(type.rawValue)"
        }
    }
}
