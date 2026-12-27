import CoreGraphics
import CoreVideo
import Foundation
import LimberCore
import LimberOperator

public final class EyesOnMac: Eyes, @unchecked Sendable {
    private let lock = NSLock()
    private let lifecycle = EyesLifecycleGate()
    private let desktop: Desktop
    private let reader: AXReader
    private let recorder: ScreenRecorder
    private let isBlocked: @Sendable (String) -> Bool
    private var acceptsCallbacks = false
    private var frameCallback: (@Sendable (CVPixelBuffer?, Double) -> Void)?
    private var frontCallback: (@Sendable (String, String) -> Void)?
    private var brokenCallback: (@Sendable (String) -> Void)?

    public static var canRecord: Bool { CGPreflightScreenCaptureAccess() }
    public static func askToRecord() { _ = CGRequestScreenCaptureAccess() }

    public init(isBlocked: @escaping @Sendable (String) -> Bool) {
        let desktop = Desktop()
        let axBlocked: @Sendable (String) -> Bool = { [weak desktop] bundleID in
            guard let front = desktop?.front(), front.pid > 0, front.pid != getpid() else { return true }
            return isBlocked(front.bundleID) || isBlocked(bundleID)
        }
        let reader = AXReader(front: { [weak desktop] in
            desktop?.front() ?? FrontApp(name: "", bundleID: "", pid: 0)
        }, isBlocked: axBlocked, screen: { ScreenSpace.main })
        let recorder = ScreenRecorder(blocked: { [weak desktop] in
            guard let app = desktop?.front() else { return true }
            return Self.recordingIsBlocked(app, isBlocked: isBlocked)
        })
        self.desktop = desktop
        self.reader = reader
        self.recorder = recorder
        self.isBlocked = isBlocked
        wireCallbacks()
    }

    init(isBlocked: @escaping @Sendable (String) -> Bool, desktop: Desktop, reader: AXReader, recorder: ScreenRecorder) {
        self.desktop = desktop
        self.reader = reader
        self.recorder = recorder
        self.isBlocked = isBlocked
        wireCallbacks()
    }

    public var onFrame: (@Sendable (CVPixelBuffer?, Double) -> Void)? {
        get { lock.withLock { frameCallback } }
        set { lock.withLock { frameCallback = newValue } }
    }

    public var onFrontApp: (@Sendable (_ name: String, _ bundleID: String) -> Void)? {
        get { lock.withLock { frontCallback } }
        set { lock.withLock { frontCallback = newValue } }
    }

    public var onBroken: (@Sendable (String) -> Void)? {
        get { lock.withLock { brokenCallback } }
        set { lock.withLock { brokenCallback = newValue } }
    }

    public var screen: Box { ScreenSpace.main }

    public func start() async throws {
        guard !Task.isCancelled else { throw CancellationError() }
        await lifecycle.enter()
        guard !Task.isCancelled else {
            await lifecycle.leave()
            throw CancellationError()
        }
        let newlyOpened = lock.withLock { () -> Bool in
            let needed = !acceptsCallbacks
            acceptsCallbacks = true
            return needed
        }
        do {
            if newlyOpened {
                desktop.watch { [weak self] app in
                    guard let self else { return }
                    self.frontChanged(app)
                }
            }
            try await recorder.start()
            guard !Task.isCancelled else { throw CancellationError() }
            await lifecycle.leave()
        } catch {
            if newlyOpened {
                lock.withLock { acceptsCallbacks = false }
                desktop.unwatch()
                await recorder.stop()
            }
            await lifecycle.leave()
            throw error
        }
    }

    public func stop() async {
        await lifecycle.enter()
        let shouldStop = lock.withLock { () -> Bool in
            let wasWatching = acceptsCallbacks
            acceptsCallbacks = false
            return wasWatching
        }
        if shouldStop {
            desktop.unwatch()
            await recorder.stop()
        }
        await lifecycle.leave()
    }

    public func frontApp() async -> (name: String, bundleID: String) {
        let app = desktop.front()
        return (app.name, app.bundleID)
    }

    public func readUI(expand: Int?) async -> UIReading {
        let app = desktop.front()
        guard Self.isReadable(app, isBlocked: isBlocked) else {
            return UIReading(appName: app.name, bundleID: app.bundleID, windowTitle: "", elements: [])
        }
        let reading = await reader.readUI(expand: expand)
        let current = desktop.front()
        guard Self.isReadable(current, isBlocked: isBlocked) else {
            return UIReading(appName: current.name, bundleID: current.bundleID, windowTitle: "", elements: [])
        }
        return reading
    }

    public func check(_ seen: UIElement) async -> ElementCheck {
        return await reader.check(seen)
    }

    public func element(at point: Vec) async -> UIElement? {
        guard Self.isReadable(desktop.front(), isBlocked: isBlocked),
              let app = await desktop.hit(point),
              Self.isReadable(desktop.front(), isBlocked: isBlocked),
              Self.isReadable(app, isBlocked: isBlocked) else { return nil }
        let element = await reader.element(at: point, in: app)
        guard Self.isReadable(desktop.front(), isBlocked: isBlocked), Self.isReadable(app, isBlocked: isBlocked) else { return nil }
        return element
    }

    public func press(_ id: Int) async -> Bool {
        return await reader.press(id)
    }

    public func setText(_ id: Int, _ text: String) async -> Bool {
        return await reader.setText(id, text)
    }

    public func focus(_ id: Int) async -> Bool {
        return await reader.focus(id)
    }

    public func focusToken() async -> String? {
        return await reader.focusToken()
    }

    public func openApp(_ name: String) async -> Result<String, ToolRequest.Problem> {
        await desktop.openApp(name)
    }

    public func settle(since start: Double) async -> StillnessTracker.Verdict { await recorder.settle(since: start) }
    public func changedOnScreen(since start: Double) async -> Bool { await recorder.changedOnScreen(since: start) }
    public func pictures(for report: BodyReport) async -> [Shot] { await recorder.pictures(for: report) }
    public func look(_ region: Box?) async -> Shot? { await recorder.look(region) }
    public func isOurs(_ point: Vec) async -> Bool { await desktop.hit(point)?.pid == getpid() }
    public func now() -> Double { ScreenRecorder.now() }

    private func frontChanged(_ app: FrontApp) {
        guard lock.withLock({ acceptsCallbacks }) else { return }
        recorder.frontChanged(blocked: Self.recordingIsBlocked(app, isBlocked: isBlocked))
        let callback = lock.withLock { acceptsCallbacks ? frontCallback : nil }
        callback?(app.name, app.bundleID)
    }

    private func wireCallbacks() {
        recorder.onFrame = { [weak self] buffer, time in
            guard let self else { return }
            let callback = self.lock.withLock { self.acceptsCallbacks ? self.frameCallback : nil }
            callback?(buffer, time)
        }
        recorder.onBroken = { [weak self] text in
            guard let self else { return }
            let callback = self.lock.withLock { self.acceptsCallbacks ? self.brokenCallback : nil }
            callback?(text)
        }
    }

    private static func recordingIsBlocked(_ app: FrontApp, isBlocked: @Sendable (String) -> Bool) -> Bool {
        app.pid <= 0 || isBlocked(app.bundleID)
    }

    private static func isReadable(_ app: FrontApp, isBlocked: @Sendable (String) -> Bool) -> Bool {
        app.pid > 0 && app.pid != getpid() && !app.bundleID.isEmpty && !isBlocked(app.bundleID)
    }
}

private actor EyesLifecycleGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func leave() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().resume() }
    }
}
