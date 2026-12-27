import AppKit
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ScreenCaptureKit
import LimberCore

struct CaptureConfiguration: Sendable {
    var screen: Box
    var displayID: CGDirectDisplayID
    var ownBundleID: String?
}

/// ScreenCaptureKit 缓冲只在回调里借用，时间是 HostClock 同源的秒。
struct CapturedFrame: @unchecked Sendable {
    var pixelBuffer: CVPixelBuffer
    var time: Double
    var dirtyRects: [CGRect]
}

protocol CaptureSource: AnyObject, Sendable {
    func start(configuration: CaptureConfiguration,
               onFrame: @escaping @Sendable (CapturedFrame) -> Void,
               onBroken: @escaping @Sendable () -> Void) async throws
    func stop() async
    func capture(region: Box?, configuration: CaptureConfiguration) async throws -> CGImage?
}

private enum CaptureFailure: LocalizedError {
    case displayMissing
    case ownApplicationMissing

    var errorDescription: String? {
        switch self {
        case .displayMissing: "找不到主屏，屏幕录制没有启动。"
        case .ownApplicationMissing: "无法排除顺手自己的窗口，已停止屏幕录制。"
        }
    }
}

/// ScreenCaptureKit 的薄封装。上层立刻复制它的短命缓冲。
final class MacCaptureSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "limber.perception.capture", qos: .userInitiated)
    private var stream: SCStream?
    private var frameHandler: (@Sendable (CapturedFrame) -> Void)?
    private var brokenHandler: (@Sendable () -> Void)?

    func start(configuration: CaptureConfiguration,
               onFrame: @escaping @Sendable (CapturedFrame) -> Void,
               onBroken: @escaping @Sendable () -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == configuration.displayID }) else {
            throw CaptureFailure.displayMissing
        }
        let filter = try Self.filter(content: content, display: display, ownBundleID: configuration.ownBundleID)
        let settings = SCStreamConfiguration()
        settings.width = max(1, Int(configuration.screen.w.rounded()))
        settings.height = max(1, Int(configuration.screen.h.rounded()))
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        settings.queueDepth = 3
        settings.showsCursor = true
        settings.capturesAudio = false
        settings.pixelFormat = kCVPixelFormatType_32BGRA

        let next = SCStream(filter: filter, configuration: settings, delegate: self)
        try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        lock.withLock {
            stream = next
            frameHandler = onFrame
            brokenHandler = onBroken
        }
        do {
            try await next.startCapture()
        } catch {
            lock.withLock {
                if stream === next {
                    stream = nil
                    frameHandler = nil
                    brokenHandler = nil
                }
            }
            try? await next.stopCapture()
            throw error
        }
    }

    func stop() async {
        let old = lock.withLock { () -> SCStream? in
            defer {
                stream = nil
                frameHandler = nil
                brokenHandler = nil
            }
            return stream
        }
        if let old { try? await old.stopCapture() }
    }

    func capture(region: Box?, configuration: CaptureConfiguration) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == configuration.displayID }) else {
            throw CaptureFailure.displayMissing
        }
        let filter = try Self.filter(content: content, display: display, ownBundleID: configuration.ownBundleID)
        let settings = SCStreamConfiguration()
        settings.showsCursor = true
        settings.capturesAudio = false

        if let region {
            guard let clipped = region.intersection(configuration.screen) else { return nil }
            let scale = Double(filter.pointPixelScale)
            settings.sourceRect = CGRect(x: clipped.x - configuration.screen.x,
                                         y: clipped.y - configuration.screen.y,
                                         width: clipped.w, height: clipped.h)
            settings.width = max(1, Int(ceil(clipped.w * scale)))
            settings.height = max(1, Int(ceil(clipped.h * scale)))
        } else {
            settings.sourceRect = CGRect(x: 0, y: 0, width: configuration.screen.w, height: configuration.screen.h)
            settings.width = max(1, Int(configuration.screen.w.rounded()))
            settings.height = max(1, Int(configuration.screen.h.rounded()))
        }
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: settings)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard outputType == .screen, CMSampleBufferDataIsReady(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        guard let info = attachments?.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return }
        let time = (info[.displayTime] as? UInt64).map(ScreenRecorder.seconds(ofDisplayTime:)) ?? ScreenRecorder.now()
        let dirty = (info[.dirtyRects] as? [NSValue])?.map(\.rectValue) ?? []
        let handler = lock.withLock { self.stream === stream ? frameHandler : nil }
        handler?(CapturedFrame(pixelBuffer: pixelBuffer, time: time, dirtyRects: dirty))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler = lock.withLock { self.stream === stream ? brokenHandler : nil }
        handler?()
    }

    private static func filter(content: SCShareableContent, display: SCDisplay,
                               ownBundleID: String?) throws -> SCContentFilter {
        let own = content.applications.filter { application in
            application.processID == pid_t(getpid())
                || ownBundleID.map { application.bundleIdentifier == $0 } == true
        }
        guard !own.isEmpty else { throw CaptureFailure.ownApplicationMissing }
        return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
    }
}

/// 串行执行 start、restart 和 stop，避免停录与启动交错。
actor CaptureSourceGate {
    private let source: CaptureSource
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var active = false

    init(_ source: CaptureSource) { self.source = source }

    func start(configuration: CaptureConfiguration,
               isCurrent: @escaping @Sendable () -> Bool,
               onFrame: @escaping @Sendable (CapturedFrame) -> Void,
               onBroken: @escaping @Sendable () -> Void) async throws {
        await acquire()
        guard isCurrent(), !active else { release(); return }
        do {
            try await source.start(configuration: configuration, onFrame: onFrame, onBroken: onBroken)
            if isCurrent() {
                active = true
            } else {
                await source.stop()
                active = false
            }
            release()
        } catch {
            release()
            throw error
        }
    }

    func restart(configuration: CaptureConfiguration,
                 isCurrent: @escaping @Sendable () -> Bool,
                 onFrame: @escaping @Sendable (CapturedFrame) -> Void,
                 onBroken: @escaping @Sendable () -> Void) async throws {
        await acquire()
        guard isCurrent() else { release(); return }
        await source.stop()
        active = false
        do {
            guard isCurrent() else { release(); return }
            try await source.start(configuration: configuration, onFrame: onFrame, onBroken: onBroken)
            if isCurrent() {
                active = true
            } else {
                await source.stop()
                active = false
            }
            release()
        } catch {
            release()
            throw error
        }
    }

    func stop(isCurrent: @escaping @Sendable () -> Bool = { true }) async {
        await acquire()
        guard isCurrent() else { release(); return }
        if active {
            active = false
            await source.stop()
        }
        release()
    }

    func capture(region: Box?, configuration: CaptureConfiguration) async throws -> CGImage? {
        try await source.capture(region: region, configuration: configuration)
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
