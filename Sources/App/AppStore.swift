import Foundation
import LimberCore

final class AppStore: @unchecked Sendable {
    private static let preferencesKey = "limber.preferences.v1"
    private static let preferencesFile = "preferences.json"
    private static let meterFile = "meter.json"

    private let support: URL
    private let clock: @Sendable () -> Date
    private let migrationDefaults: UserDefaults?
    private let flagsLock = NSLock()
    private var screenshotsEnabled = false
    private let disk: AppStoreDisk
    let log: EventLog
    let logs: URL

    convenience init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(support: home.appendingPathComponent("Library/Application Support/Limber", isDirectory: true),
                  logs: home.appendingPathComponent("Library/Logs/Limber", isDirectory: true),
                  clock: { Date() }, migrationDefaults: .standard)
    }

    convenience init(support: URL, logs: URL, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.init(support: support, logs: logs, clock: clock, migrationDefaults: nil)
    }

    private init(support: URL, logs: URL, clock: @escaping @Sendable () -> Date, migrationDefaults: UserDefaults?) {
        self.support = support
        self.logs = logs
        self.clock = clock
        self.migrationDefaults = migrationDefaults
        let disk = AppStoreDisk(support: support, logs: logs, clock: clock)
        self.disk = disk
        log = EventLog(url: nil, clock: clock,
                       filter: { kind, fields in Self.safeFields(kind, fields) },
                       sink: { entry in disk.append(entry) })
    }

    func loadPreferences() -> Preferences {
        let saved = disk.read(Self.preferencesFile).flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) }
        let migrated = migrationDefaults?.data(forKey: Self.preferencesKey)
            .flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) }
        let preferences = saved ?? migrated ?? Preferences()
        setScreenshotSaving(preferences.keepsScreenshots)
        if saved == nil, migrated != nil { save(preferences) }
        return preferences
    }

    func loadMeter() -> Meter {
        var meter = disk.read(Self.meterFile).flatMap { try? JSONDecoder().decode(Meter.self, from: $0) } ?? Meter()
        let day = Meter.today(clock())
        let wasToday = meter.day == day
        meter.roll(to: day)
        if !wasToday { save(meter) }
        return meter
    }

    func save(_ preferences: Preferences) {
        setScreenshotSaving(preferences.keepsScreenshots)
        guard let data = try? Self.encoder().encode(preferences) else { return }
        disk.write(data, as: Self.preferencesFile)
    }

    func save(_ meter: Meter) {
        var today = meter
        today.roll(to: Meter.today(clock()))
        guard let data = try? Self.encoder().encode(today) else { return }
        disk.write(data, as: Self.meterFile)
    }

    /// 只收已经提交给会话的用户消息图片，不碰实时视频。
    func recordPictures(in command: JSON) {
        flagsLock.lock()
        let enabled = screenshotsEnabled
        flagsLock.unlock()
        guard enabled,
              command["type"]?.string == "response.item.create",
              command["item"]?["type"]?.string == "message",
              command["item"]?["role"]?.string == "user",
              let content = command["item"]?["content"]?.array else { return }

        let day = Meter.today(clock())
        for item in content.prefix(8) where item["type"]?.string == "input_image" {
            guard let imageURL = item["image_url"]?.string,
                  let picture = Self.picturePayload(from: imageURL) else { continue }
            disk.writePicture(picture.base64, mime: picture.mime, day: day)
        }
    }

    func flush() async {
        log.flush()
        await disk.flush()
    }

    private func setScreenshotSaving(_ enabled: Bool) {
        flagsLock.lock()
        screenshotsEnabled = enabled
        flagsLock.unlock()
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static let numbers: Set<String> = ["revision", "input", "cached", "output", "pictures", "question", "took"]
    private static let tools: Set<String> = [
        "read_ui", "press", "set_text", "click", "drag", "scroll", "type_text", "keys", "open_app", "look",
        "terminal", "python", "update_plan"
    ]

    private static func safeFields(_ kind: EventLog.Kind, _ fields: [JSON.Field]) -> [JSON.Field] {
        let states = fields.filter { $0.key == "state" }
        let state = states.count == 1 ? states[0].value.string : nil
        let reasons = fields.filter { $0.key == "reason" }
        let reasonIsAllowed = reasons.count == 1
            && reasons[0].value.string.map { reason in
                switch kind {
                case .actionEnd:
                    switch state {
                    case "failed": return EventLog.FailureReason(rawValue: reason) != nil
                    case "cancelled": return EventLog.CancellationReason(rawValue: reason) != nil
                    default: return false
                    }
                case .callCancelled:
                    return EventLog.CancellationReason(rawValue: reason) != nil
                default:
                    return false
                }
            } == true

        return fields.compactMap { field in
            if numbers.contains(field.key), case .number(let value) = field.value,
               value.isFinite, abs(value) <= 1_000_000_000_000 {
                return field
            }
            if field.key == "reason", reasonIsAllowed { return field }
            if field.key == "call", let value = field.value.string, tools.contains(value) { return field }
            if field.key == "what", let value = field.value.string,
               tools.contains(value) || ["terminal", "python"].contains(value) { return field }
            if field.key == "state", let value = field.value.string,
               ["done", "failed", "cancelled", "denied"].contains(value) { return field }
            return nil
        }
    }

    private static func picturePayload(from url: String) -> (base64: String, mime: String)? {
        guard url.utf8.count <= 8_000_032,
              let comma = url.firstIndex(of: ","),
              url[..<comma].hasPrefix("data:"), url[..<comma].hasSuffix(";base64") else { return nil }
        let header = String(url[..<comma])
        let mime = String(header.dropFirst("data:".count).dropLast(";base64".count))
        guard ["image/png", "image/jpeg", "image/webp"].contains(mime) else { return nil }
        return (String(url[url.index(after: comma)...]), mime)
    }
}

private final class AppStoreDisk: @unchecked Sendable {
    private let support: URL
    private let logs: URL
    private let clock: @Sendable () -> Date
    private let queue = DispatchQueue(label: "limber.app-store.disk", qos: .utility)
    private let pictureLock = NSLock()
    private var pendingPictures = 0
    private var handle: FileHandle?
    private var handleDay: String?
    private var lastPrunedDay: String?

    init(support: URL, logs: URL, clock: @escaping @Sendable () -> Date) {
        self.support = support
        self.logs = logs
        self.clock = clock
        queue.async { [self] in prune() }
    }

    func read(_ name: String) -> Data? {
        queue.sync { try? Data(contentsOf: support.appendingPathComponent(name)) }
    }

    func write(_ data: Data, as name: String) {
        queue.async { [self] in
            let url = support.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { }
        }
    }

    func append(_ entry: EventLog.Entry) {
        queue.async { [self] in
            prune()
            openLog(for: Meter.today(entry.time))
            guard let handle else { return }
            let ms = (entry.time.timeIntervalSince1970 * 1000).rounded()
            let line = JSON.object([.init("ms", .number(ms)), .init("kind", .string(entry.kind.rawValue))] + entry.fields).text
            try? handle.write(contentsOf: Data((line + "\n").utf8))
        }
    }

    func writePicture(_ base64: String, mime: String, day: String) {
        pictureLock.lock()
        guard pendingPictures < 8 else { pictureLock.unlock(); return }
        pendingPictures += 1
        pictureLock.unlock()
        queue.async { [self] in
            defer {
                pictureLock.lock()
                pendingPictures -= 1
                pictureLock.unlock()
            }
            prune()
            guard let data = Data(base64Encoded: base64), !data.isEmpty, data.count <= 6_000_000,
                  Self.matchesImageHeader(data, mime: mime) else { return }
            let ext = mime == "image/png" ? "png" : mime == "image/jpeg" ? "jpg" : "webp"
            let url = logs.appendingPathComponent("\(day)-\(UUID().uuidString).\(ext)")
            do {
                try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { }
        }
    }

    func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                try? handle?.synchronize()
                continuation.resume()
            }
        }
    }

    private func openLog(for day: String) {
        guard handleDay != day || handle == nil else { return }
        try? handle?.close()
        handle = nil
        handleDay = day
        do {
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let url = logs.appendingPathComponent("\(day).jsonl")
            if !FileManager.default.fileExists(atPath: url.path) {
                _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            handle = try FileHandle(forWritingTo: url)
            try handle?.seekToEnd()
        } catch { handle = nil }
    }

    private func prune() {
        let today = Meter.today(clock())
        guard today != lastPrunedDay else { return }
        do { try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true) }
        catch { return }
        lastPrunedDay = today
        guard let cutoffDate = Calendar.current.date(byAdding: .day, value: -13, to: clock()) else { return }
        let cutoff = Meter.today(cutoffDate)
        guard let files = try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil) else { return }
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.isDirectoryKey]), values.isDirectory != true,
                  let day = ownedDay(file.lastPathComponent), day < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func ownedDay(_ name: String) -> String? {
        if name.hasSuffix(".jsonl") {
            let day = String(name.dropLast(".jsonl".count))
            return Self.validDay(day) ? day : nil
        }
        guard name.count > 11 else { return nil }
        let day = String(name.prefix(10))
        guard Self.validDay(day), name.dropFirst(10).first == "-" else { return nil }
        let parts = name.dropFirst(11).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
              ["png", "jpg", "webp"].contains(String(parts[1])) else { return nil }
        return day
    }

    private static func validDay(_ day: String) -> Bool {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return false }
        return Meter.today(date, calendar: calendar) == String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func matchesImageHeader(_ data: Data, mime: String) -> Bool {
        switch mime {
        case "image/png": return data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        case "image/jpeg": return data.starts(with: [0xff, 0xd8, 0xff]) && data.suffix(2).elementsEqual([0xff, 0xd9])
        case "image/webp": return data.count >= 12 && data.prefix(4).elementsEqual("RIFF".utf8) && data[8..<12].elementsEqual("WEBP".utf8)
        default: return false
        }
    }
}
