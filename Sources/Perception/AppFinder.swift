import AppKit
import CoreGraphics
import Foundation
import LimberCore
import LimberOperator

struct AppRecord: Equatable, Sendable {
    let name: String
    let bundleID: String
    let aliases: [String]
    let url: URL?
    let pid: pid_t?
}

protocol AppFinderHost: Sendable {
    func runningApps() async -> [AppRecord]
    func installedApps() async throws -> [AppRecord]
    func installedApp(bundleID: String) async throws -> AppRecord?
    func launch(_ app: AppRecord) async throws -> AppRecord
    func activate(_ app: AppRecord) async
    func hasWindow(_ app: AppRecord) async -> Bool
    func isFrontmost(_ app: AppRecord) async -> Bool
}

final class AppFinder: @unchecked Sendable {
    private let host: AppFinderHost
    private let windowTimeout: TimeInterval

    init() {
        host = MacAppFinderHost()
        windowTimeout = 3
    }

    init(host: AppFinderHost, windowTimeout: TimeInterval = 3) {
        self.host = host
        self.windowTimeout = max(0, min(windowTimeout, 3))
    }

    func openApp(_ requested: String) async -> Result<String, ToolRequest.Problem> {
        let query = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .failure(problem("请给出应用名称。")) }
        guard !Task.isCancelled else { return .failure(problem("打开应用已取消。")) }

        let running = await host.runningApps()
        guard !Task.isCancelled else { return .failure(problem("打开应用已取消。")) }
        if let app = Self.exactMatch(query, in: running) {
            return await openAndWait(app, alreadyRunning: true)
        }

        let installed: [AppRecord]
        do {
            installed = try await host.installedApps()
        } catch is CancellationError {
            return .failure(problem("打开应用已取消。"))
        } catch {
            return .failure(problem("查找应用失败：\(error.localizedDescription)"))
        }
        guard !Task.isCancelled else { return .failure(problem("打开应用已取消。")) }
        var app = Self.exactMatch(query, in: installed)
        if app == nil, query.contains("."), !query.contains(where: \.isWhitespace) {
            do { app = try await host.installedApp(bundleID: query) }
            catch is CancellationError { return .failure(problem("打开应用已取消。")) }
            catch { return .failure(problem("查找应用失败：\(error.localizedDescription)")) }
        }
        guard let app else {
            let similar = Self.similarNames(query, in: running + installed)
            let suffix = similar.isEmpty ? "" : "。相近的应用：" + similar.joined(separator: "、")
            return .failure(problem("找不到“\(query)”\(suffix)"))
        }
        guard app.url != nil else { return .failure(problem("找到了“\(app.name)”，但没有可打开的位置。")) }
        return await openAndWait(app, alreadyRunning: false)
    }

    private func openAndWait(_ app: AppRecord, alreadyRunning: Bool) async -> Result<String, ToolRequest.Problem> {
        let limit = deadline()
        let result = await race(until: limit) { [self] in
            await performOpenAndWait(app, alreadyRunning: alreadyRunning, deadline: limit)
        }
        switch result {
        case .value(.success(let name)): return .success(name)
        case .value(.failure(let message)): return .failure(problem(message))
        case .value(.cancelled), .cancelled: return .failure(problem("打开应用已取消。"))
        case .timedOut: return .failure(problem("打开“\(app.name)”超时，3 秒内没有窗口。"))
        }
    }

    private enum OpenAttempt: Sendable {
        case success(String)
        case failure(String)
        case cancelled
    }

    private func performOpenAndWait(_ initial: AppRecord, alreadyRunning: Bool,
                                    deadline: ContinuousClock.Instant) async -> OpenAttempt {
        let clock = ContinuousClock()
        var app = initial
        var needsLaunch = !alreadyRunning
        if alreadyRunning {
            let hasExistingWindow = await host.hasWindow(app)
            guard !Task.isCancelled else { return .cancelled }
            guard clock.now < deadline else { return .failure("打开“\(app.name)”超时，3 秒内没有窗口。") }
            needsLaunch = !hasExistingWindow
        }
        if needsLaunch {
            do { app = try await host.launch(app) }
            catch is CancellationError { return .cancelled }
            catch { return .failure("打开“\(app.name)”失败：\(error.localizedDescription)") }
            guard !Task.isCancelled else { return .cancelled }
            guard clock.now < deadline else { return .failure("打开“\(app.name)”超时，3 秒内没有窗口。") }
        }
        await host.activate(app)
        guard !Task.isCancelled else { return .cancelled }

        while clock.now < deadline {
            guard !Task.isCancelled else { return .cancelled }
            let hasWindow = await host.hasWindow(app)
            guard !Task.isCancelled else { return .cancelled }
            if hasWindow {
                let isFrontmost = await host.isFrontmost(app)
                guard !Task.isCancelled else { return .cancelled }
                if isFrontmost { return .success(app.name) }
            }
            do { try await clock.sleep(for: .milliseconds(100)) }
            catch { return .cancelled }
        }
        return .failure("打开“\(app.name)”超时，3 秒内没有窗口。")
    }

    private func deadline() -> ContinuousClock.Instant {
        ContinuousClock().now.advanced(by: .milliseconds(Int64((windowTimeout * 1_000).rounded())))
    }

    private func race<Value: Sendable>(until deadline: ContinuousClock.Instant,
                                       _ operation: @escaping @Sendable () async -> Value) async -> DeadlineResult<Value> {
        let holder = DeadlineRaceHolder<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let race = DeadlineRace<Value>(continuation)
                holder.install(race)
                let work = Task {
                    guard race.isPending else { return }
                    let value = await operation()
                    race.finish(ContinuousClock().now < deadline ? .value(value) : .timedOut)
                }
                let timer = Task {
                    do { try await ContinuousClock().sleep(until: deadline) }
                    catch { return }
                    race.finish(.timedOut)
                }
                race.install(work: work, timer: timer)
            }
        } onCancel: {
            holder.cancel()
        }
    }

    static func exactMatch(_ requested: String, in apps: [AppRecord]) -> AppRecord? {
        let query = normalize(requested)
        guard !query.isEmpty else { return nil }
        if let bundle = apps.first(where: { normalize($0.bundleID) == query }) { return bundle }
        return apps.first { app in app.aliases.contains { normalize($0) == query } }
    }

    static func similarNames(_ requested: String, in apps: [AppRecord]) -> [String] {
        let query = normalize(requested)
        guard !query.isEmpty, query.count <= 128 else { return [] }
        var scored: [(name: String, score: Int)] = []
        for app in apps {
            guard !app.name.isEmpty, !scored.contains(where: { $0.name == app.name }) else { continue }
            let aliases = ([app.name] + app.aliases + (app.bundleID.isEmpty ? [] : [app.bundleID]))
                .map(normalize).filter { !$0.isEmpty && $0.count <= 128 }
            guard !aliases.isEmpty else { continue }
            let score = aliases.map { value -> Int in
                if value.contains(query) || query.contains(value) { return abs(value.count - query.count) }
                return distance(value, query)
            }.min() ?? Int.max
            if score <= max(2, query.count / 3) { scored.append((app.name, score)) }
        }
        return scored.sorted { $0.score == $1.score ? $0.name < $1.name : $0.score < $1.score }
            .prefix(5).map(\.name)
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func distance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var previous = Array(0...b.count)
        for (i, character) in a.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, other) in b.enumerated() {
                current[j + 1] = min(min(previous[j + 1] + 1, current[j] + 1), previous[j] + (character == other ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }

    private func problem(_ text: String) -> ToolRequest.Problem {
        ToolRequest.Problem(text: text)
    }
}

private enum DeadlineResult<Value: Sendable>: Sendable {
    case value(Value)
    case timedOut
    case cancelled
}

/// 竞争结果先锁定，再在锁外取消任务和恢复调用者。
private final class DeadlineRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<DeadlineResult<Value>, Never>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var resolved = false

    init(_ continuation: CheckedContinuation<DeadlineResult<Value>, Never>) { self.continuation = continuation }
    var isPending: Bool { lock.withLock { !resolved } }

    func install(work: Task<Void, Never>, timer: Task<Void, Never>) {
        let cancel = lock.withLock { () -> Bool in
            guard !resolved else { return true }
            self.work = work
            self.timer = timer
            return false
        }
        if cancel { work.cancel(); timer.cancel() }
    }

    func finish(_ result: DeadlineResult<Value>) {
        let state = lock.withLock { () -> (CheckedContinuation<DeadlineResult<Value>, Never>?, Task<Void, Never>?, Task<Void, Never>?)? in
            guard !resolved else { return nil }
            resolved = true
            defer { continuation = nil; work = nil; timer = nil }
            return (continuation, work, timer)
        }
        guard let state else { return }
        state.1?.cancel()
        state.2?.cancel()
        state.0?.resume(returning: result)
    }
}

private final class DeadlineRaceHolder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var race: DeadlineRace<Value>?
    private var wasCancelled = false

    func install(_ race: DeadlineRace<Value>) {
        let cancel = lock.withLock { () -> Bool in
            guard !wasCancelled else { return true }
            self.race = race
            return false
        }
        if cancel { race.finish(.cancelled) }
    }

    func cancel() {
        let race = lock.withLock { () -> DeadlineRace<Value>? in
            wasCancelled = true
            return self.race
        }
        race?.finish(.cancelled)
    }
}

private struct MacAppFinderHost: AppFinderHost {
    func runningApps() async -> [AppRecord] {
        let snapshots = await MainActor.run {
            NSWorkspace.shared.runningApplications.map { app in
                (app.bundleURL, app.localizedName ?? "", app.bundleIdentifier ?? "", app.processIdentifier)
            }
        }
        return snapshots.map { Self.record(url: $0.0, name: $0.1.isEmpty ? ($0.0?.deletingPathExtension().lastPathComponent ?? "") : $0.1,
                                           bundleID: $0.2, pid: $0.3) }
    }

    func installedApps() async throws -> [AppRecord] {
        let search = Task.detached(priority: .userInitiated) { try Self.scanInstalledApps() }
        return try await withTaskCancellationHandler {
            try await search.value
        } onCancel: {
            search.cancel()
        }
    }

    func installedApp(bundleID: String) async throws -> AppRecord? {
        let search = Task.detached(priority: .userInitiated) { () -> AppRecord? in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
            return Self.record(url: url, name: url.deletingPathExtension().lastPathComponent, bundleID: bundleID, pid: nil)
        }
        return await withTaskCancellationHandler {
            await search.value
        } onCancel: {
            search.cancel()
        }
    }

    func launch(_ app: AppRecord) async throws -> AppRecord {
        guard let url = app.url else { throw AppFinderError.noLocation }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        let running = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        return Self.record(url: running.bundleURL, name: running.localizedName ?? app.name,
                           bundleID: running.bundleIdentifier ?? app.bundleID, pid: running.processIdentifier)
    }

    func activate(_ app: AppRecord) async {
        guard let pid = app.pid else { return }
        _ = await MainActor.run {
            guard !Task.isCancelled else { return }
            _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
        }
    }

    func hasWindow(_ app: AppRecord) async -> Bool {
        guard let pid = app.pid else { return false }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return false }
            return bounds.width > 1 && bounds.height > 1
        }
    }

    func isFrontmost(_ app: AppRecord) async -> Bool {
        guard let pid = app.pid else { return false }
        return await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
    }

    private static func scanInstalledApps() throws -> [AppRecord] {
        let manager = FileManager.default
        let roots = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                     URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                     manager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
        var records: [AppRecord] = []
        var seen = Set<String>()
        for root in roots where manager.fileExists(atPath: root.path) {
            guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                guard url.pathExtension.caseInsensitiveCompare("app") == .orderedSame else { continue }
                enumerator.skipDescendants()
                let record = record(url: url, name: url.deletingPathExtension().lastPathComponent, bundleID: "", pid: nil)
                let key = record.bundleID.isEmpty ? url.standardizedFileURL.path : record.bundleID
                guard seen.insert(key).inserted else { continue }
                records.append(record)
            }
        }
        return records
    }

    private static func record(url: URL?, name: String, bundleID: String, pid: pid_t?) -> AppRecord {
        var aliases = [name]
        var resolvedBundleID = bundleID
        if let url, let bundle = Bundle(url: url) {
            let info = bundle.infoDictionary ?? [:]
            let localized = bundle.localizedInfoDictionary ?? [:]
            aliases += [localized["CFBundleDisplayName"] as? String, localized["CFBundleName"] as? String,
                        info["CFBundleDisplayName"] as? String, info["CFBundleName"] as? String,
                        url.deletingPathExtension().lastPathComponent].compactMap { $0 }
            if resolvedBundleID.isEmpty { resolvedBundleID = bundle.bundleIdentifier ?? "" }
            for locale in ["zh-Hans", "zh-Hant"] {
                guard let stringsURL = bundle.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: "\(locale).lproj"),
                      let data = try? Data(contentsOf: stringsURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                      let strings = plist as? [String: Any] else { continue }
                aliases += [strings["CFBundleDisplayName"] as? String, strings["CFBundleName"] as? String].compactMap { $0 }
            }
        }
        aliases = Array(Set(aliases.filter { !$0.isEmpty }))
        return AppRecord(name: name, bundleID: resolvedBundleID, aliases: aliases, url: url, pid: pid)
    }
}

private enum AppFinderError: LocalizedError {
    case noLocation
    var errorDescription: String? { "没有应用位置" }
}
