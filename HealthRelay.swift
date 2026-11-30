import SwiftUI
import HealthKit

struct DailyGate {
    private(set) var running = false
    mutating func begin(last: Date?, now: Date, calendar: Calendar = .current) -> Bool {
        guard !running, last.map({ !calendar.isDate($0, inSameDayAs: now) }) ?? true else { return false }
        running = true
        return true
    }
    mutating func end() { running = false }
}

struct Record: Encodable {
    let id: UUID
    let start, end: Date
    let source: String
    var value: Double?
    var unit: String?
    var category: Int?
    var workoutType: UInt?
    var durationSeconds: Double?
}

struct Batch: Encodable {
    let type: String
    let records: [Record]
    let deleted: [UUID]
}

struct Metric {
    let type: HKSampleType
    var unit: HKUnit?
    static let supported: [Metric] = {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let quantities: [(HKQuantityTypeIdentifier, HKUnit)] = [
            (.heartRate,bpm), (.restingHeartRate,bpm), (.walkingHeartRateAverage,bpm),
            (.heartRateVariabilitySDNN,.secondUnit(with: .milli)), (.stepCount,.count()),
            (.distanceWalkingRunning,.meter()), (.flightsClimbed,.count()),
            (.activeEnergyBurned,.kilocalorie()), (.basalEnergyBurned,.kilocalorie()),
            (.appleExerciseTime,.minute()), (.respiratoryRate,bpm), (.oxygenSaturation,.percent()),
            (.appleSleepingWristTemperature,.degreeCelsius()), (.bodyMass,.gramUnit(with: .kilo)),
            (.bodyFatPercentage,.percent())]
        return quantities.map { Metric(type: HKQuantityType($0.0), unit: $0.1) }
            + [Metric(type: HKCategoryType(.sleepAnalysis)), Metric(type: HKCategoryType(.appleStandHour)),
               Metric(type: HKWorkoutType.workoutType())]
    }()
}

@MainActor final class Relay: ObservableObject {
    @Published var status = "请配置接收地址"
    @Published var draft = ""
    @Published var busy = false
    private let health = HKHealthStore()
    private let defaults = UserDefaults.standard
    private var gate = DailyGate()

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeBatch(_ metric: Metric, _ samples: [HKSample], _ deleted: [UUID]) -> Batch {
        let records = samples.map { sample in
            var record = Record(id: sample.uuid, start: sample.startDate, end: sample.endDate,
                                source: sample.sourceRevision.source.bundleIdentifier)
            if let quantity = sample as? HKQuantitySample, let unit = metric.unit {
                record.value = quantity.quantity.doubleValue(for: unit)
                record.unit = unit.unitString
            } else if let category = sample as? HKCategorySample {
                record.category = category.value
            } else if let workout = sample as? HKWorkout {
                record.workoutType = workout.workoutActivityType.rawValue
                record.durationSeconds = workout.duration
            }
            return record
        }
        return Batch(type: metric.type.identifier, records: records, deleted: deleted)
    }

    @Published var preview = ""
    @Published var sampleStatus = ""
    @Published var exporting = false

    static func window(at now: Date) -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let today = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now)!
        let end = now >= today ? today : calendar.date(byAdding: .day, value: -1, to: today)!
        return DateInterval(start: calendar.date(byAdding: .day, value: -1, to: end)!, end: end)
    }

    static func label(_ window: DateInterval) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: window.start) + " 至 " + f.string(from: window.end) + "（上海时间）"
    }

    struct DailyExport: Encodable {
        let windowStart: Date
        let windowEndExclusive: Date
        let batches: [Batch]
    }

    func copyDay(_ window: DateInterval) async {
        guard !exporting else { return }
        preview = ""
        sampleStatus = ""
        exporting = true
        defer { exporting = false }
        do {
            try await health.requestAuthorization(toShare: [], read: Set(Metric.supported.map { $0.type }))
            var batches: [Batch] = []
            for metric in Metric.supported {
                let samples: [HKSample] = try await withCheckedThrowingContinuation { continuation in
                    let order = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
                    let dates = HKQuery.predicateForSamples(withStart: window.start, end: window.end, options: .strictStartDate)
                    health.execute(HKSampleQuery(sampleType: metric.type, predicate: dates, limit: HKObjectQueryNoLimit,
                                                sortDescriptors: [order]) { _, samples, error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume(returning: (samples ?? []).filter { $0.startDate >= window.start && $0.startDate < window.end }) }
                    })
                }
                if !samples.isEmpty { batches.append(makeBatch(metric, samples, [])) }
            }
            guard !batches.isEmpty else {
                preview = ""
                sampleStatus = "没有可读取的样本，请检查健康读取权限。"
                return
            }
            let formatter = encoder
            formatter.outputFormatting = [.prettyPrinted, .sortedKeys]
            preview = String(decoding: try formatter.encode(DailyExport(windowStart: window.start, windowEndExclusive: window.end, batches: batches)), as: UTF8.self)
            UIPasteboard.general.string = preview
            sampleStatus = "已复制 " + String(batches.reduce(0) { $0 + $1.records.count }) + " 条记录 · " + Self.label(window)
        } catch { sampleStatus = error.localizedDescription }
    }

    func sync(_ address: String) async {
        guard let url = URL(string: address), url.scheme == "https", url.host != nil else { return }
        let prefix = "relay." + url.absoluteString + "|"
        guard gate.begin(last: defaults.object(forKey: prefix + "success") as? Date, now: Date()) else {
            if !busy { status = "今天已完成同步" }
            return
        }
        busy = true
        defer { gate.end(); busy = false }
        do {
            try await health.requestAuthorization(toShare: [], read: Set(Metric.supported.map { $0.type }))
            var count = 0
            for metric in Metric.supported {
                let key = prefix + metric.type.identifier
                var anchor = try defaults.data(forKey: key).flatMap {
                    try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
                }
                while true {
                    let (samples, deleted, next) = try await page(metric.type, anchor)
                    if samples.isEmpty && deleted.isEmpty { break }
                    let batch = makeBatch(metric, samples, deleted)
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let body = try encoder.encode(batch)
                    let (_, response) = try await URLSession.shared.upload(for: request, from: body)
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                          http.url == url else { throw URLError(.badServerResponse) }
                    defaults.set(try NSKeyedArchiver.archivedData(withRootObject: next, requiringSecureCoding: true), forKey: key)
                    anchor = next
                    count += samples.count + deleted.count
                    status = "已发送 \(count) 条变更"
                }
            }
            defaults.set(Date(), forKey: prefix + "success")
            status = "今日同步完成，本次 \(count) 条变更"
        } catch { status = "同步未完成，可重试：\(error.localizedDescription)" }
    }

    private func page(_ type: HKSampleType, _ anchor: HKQueryAnchor?) async throws -> ([HKSample], [UUID], HKQueryAnchor) {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(type: type, predicate: nil, anchor: anchor, limit: 500) { _, samples, deleted, next, error in
                if let error { continuation.resume(throwing: error) }
                else if let next { continuation.resume(returning: (samples ?? [], (deleted ?? []).map { $0.uuid }, next)) }
                else { continuation.resume(throwing: URLError(.cannotParseResponse)) }
            }
            health.execute(query)
        }
    }
}

@main struct HealthRelayApp: App {
    @Environment(\.scenePhase) var phase
    @StateObject var relay = Relay()
    @AppStorage("destination") var destination = ""
    var body: some Scene {
        WindowGroup {
            Form {
                Section("最近一个完整结算日") {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let window = Relay.window(at: context.date)
                        VStack(alignment: .leading) {
                            Text(Relay.label(window)).font(.caption)
                    Button(relay.exporting ? "正在读取…" : "复制过去一天 JSON") {
                        Task { await relay.copyDay(window) }
                    }.disabled(relay.exporting)
                        }
                    }
                    if !relay.sampleStatus.isEmpty { Text(relay.sampleStatus) }
                    if !relay.preview.isEmpty {
                        ShareLink(item: relay.preview) { Label("分享 JSON 文本", systemImage: "square.and.arrow.up") }
                        DisclosureGroup("预览前 1,200 个字符") {
                            Text(String(relay.preview.prefix(1200))).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                Section("接收地址") {
                    TextField("https://", text: $relay.draft).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().keyboardType(.URL)
                    Button("保存地址并同步已授权的健康数据") {
                        destination = relay.draft
                        Task { await relay.sync(destination) }
                    }.disabled(relay.busy || URL(string: relay.draft)?.scheme != "https" || URL(string: relay.draft)?.host == nil)
                }
                Section("每日同步") {
                    Text(relay.status)
                    Button("检查并同步") { Task { await relay.sync(destination) } }
                        .disabled(relay.busy || destination.isEmpty)
                }
            }.onAppear { relay.draft = destination }
            .task { if phase == .active { await relay.sync(destination) } }
            .onChange(of: phase) { _, next in
                if next == .active { Task { await relay.sync(destination) } }
            }
        }
    }
}
