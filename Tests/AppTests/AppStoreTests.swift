import Foundation
import LimberCore
import XCTest
@testable import Limber

final class AppStoreTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date

        init(_ value: Date) { self.value = value }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ value: Date) {
            lock.lock()
            self.value = value
            lock.unlock()
        }
    }

    private func date(_ day: Int, month: Int = 5) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
    }

    private func paths() -> (root: URL, support: URL, logs: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("limber-store-\(UUID().uuidString)", isDirectory: true)
        return (root, root.appendingPathComponent("support", isDirectory: true), root.appendingPathComponent("logs", isDirectory: true))
    }

    func testPreferencesAndMeterSurviveReopen() async throws {
        let paths = paths(), clock = Clock(date(20))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })
        var preferences = Preferences()
        preferences.voice = .cedar
        preferences.keepsScreenshots = true
        var meter = Meter()
        meter.roll(to: Meter.today(clock.now()))
        meter.add(seconds: 90, withVideo: true)
        meter.add(TokenUsage(input: 100, cached: 25, output: 20), model: .luna, priority: false)
        store.save(preferences)
        store.save(meter)
        await store.flush()

        let reopened = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })
        XCTAssertEqual(reopened.loadPreferences(), preferences)
        XCTAssertEqual(reopened.loadMeter(), meter)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.support.appendingPathComponent("meter.json").path))
        await reopened.flush()
    }

    func testMeterRollsWhenLocalDayChanges() async throws {
        let paths = paths(), clock = Clock(date(20))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let first = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })
        var meter = Meter()
        meter.roll(to: Meter.today(clock.now()))
        meter.add(seconds: 120, withVideo: true)
        first.save(meter)
        await first.flush()

        clock.set(date(21))
        let nextDay = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })
        let rolled = nextDay.loadMeter()
        XCTAssertEqual(rolled.day, Meter.today(clock.now()))
        XCTAssertEqual(rolled.seconds, 0)
        XCTAssertEqual(rolled.dollars, 0)
        await nextDay.flush()
    }

    func testDailyLogsRotateAndPruneOnlyOwnedExpiredFiles() async throws {
        let paths = paths(), today = date(20)
        let expired = Meter.today(Calendar.current.date(byAdding: .day, value: -15, to: today)!)
        let retained = Meter.today(Calendar.current.date(byAdding: .day, value: -13, to: today)!)
        try FileManager.default.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        let expiredLog = paths.logs.appendingPathComponent("\(expired).jsonl")
        let expiredShot = paths.logs.appendingPathComponent("\(expired)-\(UUID().uuidString).png")
        let retainedLog = paths.logs.appendingPathComponent("\(retained).jsonl")
        let unrelated = paths.logs.appendingPathComponent("\(expired)-notes.txt")
        for file in [expiredLog, expiredShot, retainedLog, unrelated] { XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data())) }
        defer { try? FileManager.default.removeItem(at: paths.root) }

        let clock = Clock(today)
        let store = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })
        store.log.write(.usage, [.init("input", .number(12))])
        await store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredLog.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredShot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedLog.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.logs.appendingPathComponent("\(Meter.today(today)).jsonl").path))

        clock.set(Calendar.current.date(byAdding: .day, value: 1, to: today)!)
        store.log.write(.resume)
        await store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.logs.appendingPathComponent("\(Meter.today(clock.now())).jsonl").path))
    }

    func testLogsWhitelistFieldsAndScreenshotsFollowSavedPreference() async throws {
        let paths = paths(), clock = Clock(date(20))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })
        store.log.write(.heard, "sk-live-secret password=1234 typed words")
        store.log.write(.actionStart, [
            .init("what", .string("python")), .init("code", .string("print('secret')")),
            .init("call", .string("click"))
        ])
        store.log.write(.actionEnd, [
            .init("what", .string("delete private file")), .init("state", .string("done")), .init("took", .number(15))
        ])
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x01])
        let command = LiveCommand.userMessage("private caption", pictures: [Shot(data: png, mime: "image/png", width: 1, height: 1)])
        store.recordPictures(in: command)

        var preferences = Preferences()
        preferences.keepsScreenshots = true
        store.save(preferences)
        store.recordPictures(in: command)
        preferences.keepsScreenshots = false
        store.save(preferences)
        store.recordPictures(in: command)
        store.recordPictures(in: ["type": "session.update", "image_url": .string("data:image/png;base64,AA==")])
        await store.flush()

        let recent = store.log.snapshot()
        let recentText = recent.flatMap(\.fields).map(\.value).map(\.text).joined(separator: " ")
        XCTAssertFalse(recentText.contains("secret"))
        XCTAssertFalse(recentText.contains("password"))
        XCTAssertFalse(recentText.contains("private"))
        XCTAssertTrue(recentText.contains("click"))
        XCTAssertTrue(recentText.contains("python"))
        XCTAssertTrue(recentText.contains("15"))

        let files = try FileManager.default.contentsOfDirectory(at: paths.logs, includingPropertiesForKeys: nil)
        let pictures = files.filter { ["png", "jpg", "webp"].contains($0.pathExtension) }
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(pictures.first)), png)
        let logText = try String(contentsOf: paths.logs.appendingPathComponent("\(Meter.today(clock.now())).jsonl"), encoding: .utf8)
        XCTAssertFalse(logText.contains("secret"))
        XCTAssertFalse(logText.contains("password"))
        XCTAssertFalse(logText.contains("private"))
        XCTAssertTrue(logText.contains("click"))
    }

    func testFailureAndCancellationReasonsAreStrictlyFilteredAndPersisted() async throws {
        let paths = paths(), clock = Clock(date(20))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = AppStore(support: paths.support, logs: paths.logs, clock: { clock.now() })

        store.log.write(.actionEnd, [
            .init("call", .string("press")), .init("what", .string("private title")),
            .init("state", .string("failed")), .init("reason", .string(EventLog.FailureReason.elementChanged.rawValue)),
            .init("took", .number(12)), .init("remark", .string("private remark")),
            .init("why", .string("private explanation")), .init("input", .string("typed secret")),
            .init("arguments", .string("private arguments")), .init("script", .string("private script")),
            .init("output", .string("private output")), .init("error", .string("service error with key"))
        ])
        store.log.write(.actionEnd, [
            .init("call", .string("type_text")), .init("state", .string("cancelled")),
            .init("reason", .string(EventLog.CancellationReason.halted.rawValue))
        ])
        store.log.write(.callCancelled, [
            .init("call", .string("click")),
            .init("reason", .string(EventLog.CancellationReason.connectionLost.rawValue)),
            .init("why", .string("private explanation"))
        ])

        // 只在对应事件和状态里接受对应的闭集枚举；拒绝任意错误文字和重复状态。
        store.log.write(.actionEnd, [
            .init("state", .string("failed")),
            .init("reason", .string(EventLog.CancellationReason.revised.rawValue))
        ])
        store.log.write(.actionEnd, [
            .init("state", .string("cancelled")),
            .init("reason", .string(EventLog.FailureReason.elementChanged.rawValue))
        ])
        store.log.write(.actionEnd, [
            .init("state", .string("done")),
            .init("reason", .string(EventLog.FailureReason.elementChanged.rawValue))
        ])
        store.log.write(.actionEnd, [
            .init("state", .string("failed")), .init("state", .string("cancelled")),
            .init("reason", .string(EventLog.FailureReason.elementChanged.rawValue))
        ])
        store.log.write(.callCancelled, [
            .init("call", .string("python")), .init("reason", .string("service error with key"))
        ])
        store.log.write(.heard, [
            .init("reason", .string(EventLog.CancellationReason.revised.rawValue))
        ])
        await store.flush()

        let entries = store.log.snapshot()
        let loggedReasons = entries.compactMap { entry -> String? in
            guard let reason = entry.fields.first(where: { $0.key == "reason" })?.value.string else { return nil }
            return "\(entry.kind.rawValue):\(reason)"
        }
        XCTAssertEqual(loggedReasons, [
            "actionEnd:\(EventLog.FailureReason.elementChanged.rawValue)",
            "actionEnd:\(EventLog.CancellationReason.halted.rawValue)",
            "callCancelled:\(EventLog.CancellationReason.connectionLost.rawValue)"
        ])
        let recentText = entries.flatMap(\.fields).map(\.value).map(\.text).joined(separator: " ")
        for privateText in ["private title", "private remark", "private explanation", "typed secret",
                            "private arguments", "private script", "private output", "service error"] {
            XCTAssertFalse(recentText.contains(privateText), "日志包含未允许的自由文字：\(privateText)")
        }
        XCTAssertTrue(recentText.contains("press"))
        XCTAssertTrue(recentText.contains("click"))

        let logURL = paths.logs.appendingPathComponent("\(Meter.today(clock.now())).jsonl")
        let logText = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logText.contains("\"reason\":\"\(EventLog.FailureReason.elementChanged.rawValue)\""))
        XCTAssertTrue(logText.contains("\"reason\":\"\(EventLog.CancellationReason.connectionLost.rawValue)\""))
        for privateText in ["private title", "private remark", "private explanation", "typed secret",
                            "private arguments", "private script", "private output", "service error"] {
            XCTAssertFalse(logText.contains(privateText), "落盘日志包含未允许的自由文字：\(privateText)")
        }
    }
}
