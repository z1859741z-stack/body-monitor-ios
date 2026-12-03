import Foundation
import HealthKit
import SwiftData

/// 身体检测: writes what the band recorded to Apple Health after every sync.
///
/// Heart rate and blood oxygen go in per minute; steps, distance and active energy in 10-minute
/// buckets; sleep as stages (core / deep / REM / awake) plus "in bed"; resting heart rate once a
/// day. Stress has no HealthKit type and stays in the app.
///
/// Every sample carries a sync identifier (band, type, start) and the export time as its sync
/// version, so exporting the same minutes again replaces them instead of adding duplicates.
@MainActor
final class HealthExport {
    static let shared = HealthExport()
    static let enabledKey = "healthExport.enabled"
    private static func throughKey(_ band: UUID) -> String { "healthExport.through.\(band.uuidString)" }

    private let store = HKHealthStore()
    private(set) var lastError: String?
    private(set) var lastExport: Date?
    private var running = false

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    private var shareTypes: Set<HKSampleType> {
        var set: Set<HKSampleType> = [
            HKQuantityType(.heartRate),
            HKQuantityType(.restingHeartRate),
            HKQuantityType(.oxygenSaturation),
            HKQuantityType(.stepCount),
            HKQuantityType(.distanceWalkingRunning),
            HKQuantityType(.activeEnergyBurned),
        ]
        set.insert(HKCategoryType(.sleepAnalysis))
        return set
    }

    /// Asks for write access. Returns an error text, or nil when the request went through.
    func requestAccess() async -> String? {
        guard Self.isAvailable else { return "这台设备不支持 Apple 健康。" }
        do {
            try await store.requestAuthorization(toShare: shareTypes, read: [])
            return nil
        } catch {
            // Usually: the signing profile lacks the HealthKit entitlement.
            return "无法访问 Apple 健康：\(error.localizedDescription)"
        }
    }

    /// Exports the last days of one band. From the day before the last export (late files), at
    /// most 14 days back the first time.
    func export(bandID: UUID, context: ModelContext) async {
        guard Self.isEnabled, Self.isAvailable, !running else { return }
        running = true
        defer { running = false }
        let defaults = UserDefaults.standard
        let now = Date()
        let through = defaults.object(forKey: Self.throughKey(bandID)) as? Date
        let from = max(now.addingTimeInterval(-14 * 86_400), (through ?? .distantPast).addingTimeInterval(-36 * 3600))
        let fromDay = DayKey.current(from).index - 1
        let version = Int(now.timeIntervalSince1970)
        var samples: [HKSample] = []

        let days = (try? context.fetch(FetchDescriptor<MinuteDay>(
            predicate: #Predicate { $0.bandID == bandID && $0.dayIndex >= fromDay }))) ?? []
        for day in days {
            samples += minuteSamples(day, bandID: bandID, from: from, version: version)
        }

        let nights = (try? context.fetch(FetchDescriptor<SleepRecord>(
            predicate: #Predicate { $0.bandID == bandID && $0.dayIndex >= fromDay && $0.isPrimary }))) ?? []
        for night in nights {
            samples += sleepSamples(night, bandID: bandID, version: version)
        }

        let summaries = (try? context.fetch(FetchDescriptor<DaySummary>(
            predicate: #Predicate { $0.bandID == bandID && $0.dayIndex >= fromDay }))) ?? []
        for s in summaries {
            guard let rhr = s.hrResting, rhr > 20, rhr < 200 else { continue }
            let t = DayKey(index: s.dayIndex).start(offsetMinutes: s.tzOffsetMinutes).addingTimeInterval(12 * 3600)
            guard t <= now else { continue }
            samples.append(quantity(.restingHeartRate, HKQuantity(unit: Self.bpm, doubleValue: Double(rhr)),
                                    t, t, id: "\(bandID.uuidString).rhr.\(s.dayIndex)", version: version))
        }

        guard !samples.isEmpty else {
            lastExport = now
            return
        }
        do {
            // In chunks: one save call per few thousand samples keeps memory flat.
            var index = 0
            while index < samples.count {
                let chunk = Array(samples[index..<min(index + 2000, samples.count)])
                try await store.save(chunk)
                index += chunk.count
            }
            defaults.set(now, forKey: Self.throughKey(bandID))
            lastExport = now
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: building samples

    private static let bpm = HKUnit.count().unitDivided(by: .minute())

    private func minuteSamples(_ day: MinuteDay, bandID: UUID, from: Date, version: Int) -> [HKSample] {
        let s = day.series
        let start = day.dayKey.start(offsetMinutes: day.tzOffsetMinutes)
        let now = Date()
        var out: [HKSample] = []
        let band = bandID.uuidString

        for minute in 0..<MinuteSeries.slots {
            let t = start.addingTimeInterval(TimeInterval(minute * 60))
            guard t >= from, t < now else { continue }
            let stamp = Int(t.timeIntervalSince1970)
            if let hr = s.heartRate[minute], hr > 25, hr < 230 {
                out.append(quantity(.heartRate, HKQuantity(unit: Self.bpm, doubleValue: Double(hr)), t, t,
                                    id: "\(band).hr.\(stamp)", version: version))
            }
            if let o2 = s.spo2[minute], o2 >= 70, o2 <= 100 {
                out.append(quantity(.oxygenSaturation, HKQuantity(unit: .percent(), doubleValue: Double(o2) / 100), t, t,
                                    id: "\(band).spo2.\(stamp)", version: version))
            }
        }

        // 10-minute buckets for the cumulative types.
        let bucket = 10
        for b in stride(from: 0, to: MinuteSeries.slots, by: bucket) {
            let t0 = start.addingTimeInterval(TimeInterval(b * 60))
            let t1 = t0.addingTimeInterval(TimeInterval(bucket * 60))
            guard t0 >= from, t1 <= now else { continue }
            let range = b..<min(b + bucket, MinuteSeries.slots)
            let steps = range.compactMap { s.steps[$0] }.reduce(0, +)
            let metres = range.compactMap { s.distance[$0] }.reduce(0, +)
            let kcal = range.compactMap { s.kcal[$0] }.reduce(0, +)
            let stamp = Int(t0.timeIntervalSince1970)
            if steps > 0 {
                out.append(quantity(.stepCount, HKQuantity(unit: .count(), doubleValue: Double(steps)), t0, t1,
                                    id: "\(band).steps.\(stamp)", version: version))
            }
            if metres > 0 {
                out.append(quantity(.distanceWalkingRunning, HKQuantity(unit: .meter(), doubleValue: Double(metres)), t0, t1,
                                    id: "\(band).dist.\(stamp)", version: version))
            }
            if kcal > 0 {
                out.append(quantity(.activeEnergyBurned, HKQuantity(unit: .kilocalorie(), doubleValue: Double(kcal)), t0, t1,
                                    id: "\(band).kcal.\(stamp)", version: version))
            }
        }
        return out
    }

    private func sleepSamples(_ night: SleepRecord, bandID: UUID, version: Int) -> [HKSample] {
        let type = HKCategoryType(.sleepAnalysis)
        let band = bandID.uuidString
        var out: [HKSample] = []
        if night.wakeTime > night.bedTime {
            out.append(HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                                        start: night.bedTime, end: night.wakeTime,
                                        metadata: meta("\(band).inbed.\(Int(night.bedTime.timeIntervalSince1970))", version)))
        }
        for seg in StageSegment.unpack(night.stageTimeline) where seg.minutes > 0 {
            let value: HKCategoryValueSleepAnalysis
            switch seg.stage {
            case .light: value = .asleepCore
            case .deep: value = .asleepDeep
            case .rem: value = .asleepREM
            case .awake: value = .awake
            case .notSleep, .unknown: continue
            }
            out.append(HKCategorySample(type: type, value: value.rawValue, start: seg.start, end: seg.end,
                                        metadata: meta("\(band).sleep.\(Int(seg.start.timeIntervalSince1970))", version)))
        }
        return out
    }

    private func quantity(_ id: HKQuantityTypeIdentifier, _ q: HKQuantity, _ start: Date, _ end: Date,
                          id syncID: String, version: Int) -> HKQuantitySample {
        HKQuantitySample(type: HKQuantityType(id), quantity: q, start: start, end: end, metadata: meta(syncID, version))
    }

    private func meta(_ syncID: String, _ version: Int) -> [String: Any] {
        [HKMetadataKeySyncIdentifier: "stjc.\(syncID)",
         HKMetadataKeySyncVersion: NSNumber(value: version),
         HKMetadataKeyWasUserEntered: false]
    }
}
