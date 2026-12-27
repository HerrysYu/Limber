import AppKit
import LimberCore
import QuartzCore

/// 屏幕的心跳。测试里换成固定节拍的。
public protocol Pulse: AnyObject, Sendable {
    func start(_ onBeat: @escaping @Sendable (Beat) -> Void)
    /// 身体闲着就停掉，省电。
    func setRunning(_ yes: Bool)
    func stop()
}

public extension Pulse {
    /// 假节拍器无需清理资源。
    func stop() {}
}

/// 主屏的刷新节拍。
public final class ScreenPulse: NSObject, Pulse, @unchecked Sendable {
    // 都只在主线程上碰。
    private var link: CADisplayLink?
    private var onBeat: @Sendable (Beat) -> Void = { _ in }
    private var isRunning = false
    private var isStopped = false
    private var isObserving = false
    private let requestLock = NSLock()
    private var requestGeneration: UInt64 = 0

    public func start(_ onBeat: @escaping @Sendable (Beat) -> Void) {
        let generation = advanceGeneration()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.onBeat = onBeat
            self.isStopped = false
            self.attach()
            if !self.isObserving {
                NotificationCenter.default.addObserver(self, selector: #selector(self.attach),
                                                       name: NSApplication.didChangeScreenParametersNotification, object: nil)
                self.isObserving = true
            }
        }
    }

    public func setRunning(_ yes: Bool) {
        let generation = currentGeneration()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation), !self.isStopped else { return }
            self.isRunning = yes
            self.link?.isPaused = !yes
        }
    }

    public func stop() {
        let generation = advanceGeneration()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.isStopped = true
            self.isRunning = false
            self.link?.invalidate()
            self.link = nil
            if self.isObserving {
                NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
                self.isObserving = false
            }
            self.onBeat = { _ in }
        }
    }

    private func advanceGeneration() -> UInt64 {
        requestLock.withLock {
            requestGeneration &+= 1
            return requestGeneration
        }
    }

    private func currentGeneration() -> UInt64 { requestLock.withLock { requestGeneration } }
    private func isCurrent(_ generation: UInt64) -> Bool { currentGeneration() == generation }

    /// 屏幕换了或者刷新率变了，重新挂。
    @objc private func attach() {
        link?.invalidate()
        link = nil
        guard !isStopped else { return }
        guard let screen = NSScreen.screens.first else { return link = nil }
        let hz = Float(max(60, screen.maximumFramesPerSecond))
        // 链接一开始是暂停的，先告诉身体这块屏多久刷新一次。
        onBeat(Beat(stamp: CACurrentMediaTime(), period: 1 / Double(hz)))
        let l = screen.displayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
        l.add(to: .main, forMode: .common)
        l.isPaused = !isRunning
        link = l
    }

    @objc private func tick(_ l: CADisplayLink) {
        onBeat(Beat(stamp: l.timestamp, period: l.targetTimestamp - l.timestamp))
    }
}

/// 主屏多大。坐标原点在左上角，单位是点。
public enum MainScreen {
    public static var box: Box {
        let r = CGDisplayBounds(CGMainDisplayID())
        return Box(r.origin.x, r.origin.y, r.width, r.height)
    }
}
