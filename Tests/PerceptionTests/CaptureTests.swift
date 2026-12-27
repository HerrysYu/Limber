import CoreGraphics
import CoreVideo
import Foundation
import XCTest
import LimberCore
@testable import LimberPerception

final class CaptureTests: XCTestCase {
    func testFakeCaptureProducesProcessAndPointSizedResultImages() async throws {
        let regionImage = try image(width: 40, height: 30)
        let fullImage = try image(width: 16, height: 12)
        let source = MemoryCaptureSource(fullImage: fullImage, regionImage: regionImage)
        let recorder = ScreenRecorder(blocked: { false }, source: source, screen: Box(0, 0, 16, 12), retryDelays: [])
        try await recorder.start()

        let fallback = await recorder.look(nil)
        XCTAssertEqual(fallback?.width, 16)
        XCTAssertEqual(source.captureCount, 1)

        let firstFrame = try pixelBuffer(width: 16, height: 12, red: 90)
        let at = ScreenRecorder.now()
        source.emit(firstFrame, at: at, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let recorded = await waitUntil { await recorder.changedOnScreen(since: at) }
        XCTAssertTrue(recorded)

        var report = BodyReport()
        report.startedAt = at - 0.02
        report.presses = [PathPoint(time: at + 0.01, position: Vec(8, 6))]
        try await Task.sleep(nanoseconds: 20_000_000)
        report.endedAt = ScreenRecorder.now()
        let finalFrame = try pixelBuffer(width: 16, height: 12, red: 230)
        let finalAt = ScreenRecorder.now()
        source.emit(finalFrame, at: finalAt, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let finalRecorded = await waitUntil { await recorder.changedOnScreen(since: finalAt - 0.001) }
        XCTAssertTrue(finalRecorded)
        let shots = await recorder.pictures(for: report)
        let whole = await recorder.look(nil)
        let close = await recorder.look(Box(2, 2, 4, 4))
        XCTAssertEqual(shots.count, 2)
        XCTAssertEqual(shots.last?.width, 16)
        XCTAssertEqual(shots.last?.height, 12)
        XCTAssertEqual(whole?.width, 16)
        XCTAssertEqual(shots.last, whole)
        XCTAssertEqual(close?.width, 40)
        XCTAssertEqual(close?.height, 30)
        await recorder.stop()
    }

    func testBlockedTransitionDropsOldFrameAndStopStartClearsPrivacyState() async throws {
        let flag = TestFlag()
        let fullImage = try image(width: 16, height: 12)
        let source = MemoryCaptureSource(fullImage: fullImage, regionImage: fullImage)
        let recorder = ScreenRecorder(blocked: { flag.get() }, source: source, screen: Box(0, 0, 16, 12), retryDelays: [])
        let frames = FrameEvents()
        recorder.onFrame = { frame, _ in frames.add(frame != nil) }
        try await recorder.start()
        let frame = try pixelBuffer(width: 16, height: 12, red: 90)
        let firstAt = ScreenRecorder.now()
        source.emit(frame, at: firstAt, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let firstDelivered = await waitUntil { frames.contains(true) }
        XCTAssertTrue(firstDelivered)

        flag.set(true)
        recorder.frontChanged(blocked: true)
        let hidden = await recorder.look(nil)
        let cleared = await waitUntil { frames.contains(false) }
        XCTAssertNil(hidden)
        XCTAssertTrue(cleared)
        XCTAssertEqual(source.captureCount, 0)

        let staleAt = ScreenRecorder.now()
        flag.set(false)
        recorder.frontChanged(blocked: false)
        let switchClear = await waitUntil { frames.count(false) >= 2 }
        XCTAssertTrue(switchClear)
        let callbackCount = frames.count(nil)
        source.emit(frame, at: staleAt - 0.001, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        try await Task.sleep(nanoseconds: 20_000_000)
        let staleImage = await recorder.look(nil)
        XCTAssertNotNil(staleImage)
        XCTAssertEqual(frames.count(nil), callbackCount)
        XCTAssertEqual(source.captureCount, 1)
        var staleReport = BodyReport()
        staleReport.startedAt = staleAt - 0.1
        staleReport.endedAt = ScreenRecorder.now()
        let stalePictures = await recorder.pictures(for: staleReport)
        XCTAssertTrue(stalePictures.isEmpty)

        let resumedAt = ScreenRecorder.now()
        source.emit(frame, at: resumedAt, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let resumed = await waitUntil { await recorder.changedOnScreen(since: resumedAt) }
        XCTAssertTrue(resumed)
        await recorder.stop()
        await recorder.stop()
        try await recorder.start()
        let restartedAt = ScreenRecorder.now()
        source.emit(frame, at: restartedAt, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let afterRestart = await waitUntil { await recorder.changedOnScreen(since: restartedAt) }
        XCTAssertTrue(afterRestart)
        XCTAssertEqual(source.startCount, 2)
        await recorder.stop()
    }

    func testLookDropsCancelledAndPrivacyChangedScreenshotResults() async throws {
        let flag = TestFlag()
        let full = try image(width: 16, height: 12)
        let source = MemoryCaptureSource(fullImage: full, regionImage: full)
        source.setCaptureDelay(50_000_000)
        let recorder = ScreenRecorder(blocked: { flag.get() }, source: source, screen: Box(0, 0, 16, 12), retryDelays: [])
        try await recorder.start()

        let cancelledTask = Task { await recorder.look(Box(1, 1, 4, 4)) }
        try await Task.sleep(nanoseconds: 5_000_000)
        cancelledTask.cancel()
        let cancelled = await cancelledTask.value
        XCTAssertNil(cancelled)

        let staleTask = Task { await recorder.look(Box(1, 1, 4, 4)) }
        try await Task.sleep(nanoseconds: 5_000_000)
        flag.set(true)
        recorder.frontChanged(blocked: true)
        let stale = await staleTask.value
        XCTAssertNil(stale)
        await recorder.stop()
    }

    func testStillnessFinishesWithoutNewFramesAndDirtyAreaIsReported() async throws {
        let fullImage = try image(width: 16, height: 12)
        let source = MemoryCaptureSource(fullImage: fullImage, regionImage: fullImage)
        let recorder = ScreenRecorder(blocked: { false }, source: source, screen: Box(0, 0, 16, 12), retryDelays: [])
        try await recorder.start()
        let start = ScreenRecorder.now()
        let verdict = await recorder.settle(since: start)
        XCTAssertEqual(verdict, .still)

        let frame = try pixelBuffer(width: 16, height: 12, red: 150)
        let changedAt = ScreenRecorder.now()
        source.emit(frame, at: changedAt, dirty: [CGRect(x: 0, y: 0, width: 1, height: 1)])
        let changed = await waitUntil { await recorder.changedOnScreen(since: changedAt - 0.001) }
        XCTAssertTrue(changed)
        await recorder.stop()
    }

    func testAllowedFrontSwitchKeepsActionMosaicHistory() async throws {
        let fullImage = try image(width: 16, height: 12)
        let source = MemoryCaptureSource(fullImage: fullImage, regionImage: fullImage)
        let recorder = ScreenRecorder(blocked: { false }, source: source, screen: Box(0, 0, 16, 12), retryDelays: [])
        try await recorder.start()
        let recordedAt = ScreenRecorder.now()
        source.emit(try pixelBuffer(width: 16, height: 12, red: 70), at: recordedAt,
                    dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let recorded = await waitUntil { await recorder.changedOnScreen(since: recordedAt) }
        XCTAssertTrue(recorded)

        recorder.frontChanged(blocked: false)
        var report = BodyReport()
        report.startedAt = ScreenRecorder.now() - 0.1
        let pictures = await recorder.pictures(for: report)
        let latest = await recorder.look(nil)
        XCTAssertEqual(pictures.count, 2)
        XCTAssertEqual(latest?.width, 16)
        await recorder.stop()
    }

    func testReconnectKeepsFramesAndReportsASecondFailedReconnect() async throws {
        let fullImage = try image(width: 16, height: 12)
        let source = MemoryCaptureSource(fullImage: fullImage, regionImage: fullImage)
        let recorder = ScreenRecorder(blocked: { false }, source: source, screen: Box(0, 0, 16, 12), retryDelays: [0])
        let broken = expectation(description: "录制连续重试失败后通知")
        recorder.onBroken = { _ in broken.fulfill() }
        try await recorder.start()
        source.breakStream()
        let reconnected = await waitUntil { source.startCount == 2 }
        XCTAssertTrue(reconnected)

        let frame = try pixelBuffer(width: 16, height: 12, red: 180)
        let capturedAt = ScreenRecorder.now()
        source.emit(frame, at: capturedAt, dirty: [CGRect(x: 0, y: 0, width: 16, height: 12)])
        let capturedAgain = await waitUntil { await recorder.changedOnScreen(since: capturedAt) }
        XCTAssertTrue(capturedAgain)

        source.failNextStarts(1)
        source.breakStream()
        await fulfillment(of: [broken], timeout: 2)
        let afterFailure = await recorder.look(nil)
        XCTAssertNil(afterFailure)
        await recorder.stop()
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<100 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func image(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.3, green: 0.4, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func pixelBuffer(width: Int, height: Int, red: UInt8) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                           nil, &result), kCVReturnSuccess)
        let buffer = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = y * bytesPerRow + x * 4
                base[pixel] = 30
                base[pixel + 1] = 70
                base[pixel + 2] = red
                base[pixel + 3] = 255
            }
        }
        return buffer
    }
}

private final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func get() -> Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
}

private final class FrameEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func add(_ value: Bool) { lock.withLock { values.append(value) } }
    func contains(_ value: Bool) -> Bool { lock.withLock { values.contains(value) } }
    func count(_ value: Bool?) -> Int { lock.withLock { value.map { item in values.filter { $0 == item }.count } ?? values.count } }
}

private enum FakeCaptureError: Error { case requested }

private final class MemoryCaptureSource: CaptureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var frameHandler: (@Sendable (CapturedFrame) -> Void)?
    private var brokenHandler: (@Sendable () -> Void)?
    private var starts = 0
    private var stops = 0
    private var failures = 0
    private var captures = 0
    private var delay = UInt64(0)
    private let fullImage: CGImage
    private let regionImage: CGImage

    init(fullImage: CGImage, regionImage: CGImage) {
        self.fullImage = fullImage
        self.regionImage = regionImage
    }

    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }
    var captureCount: Int { lock.withLock { captures } }

    func start(configuration: CaptureConfiguration,
               onFrame: @escaping @Sendable (CapturedFrame) -> Void,
               onBroken: @escaping @Sendable () -> Void) async throws {
        let fail = lock.withLock { () -> Bool in
            starts += 1
            guard failures > 0 else {
                frameHandler = onFrame
                brokenHandler = onBroken
                return false
            }
            failures -= 1
            return true
        }
        if fail { throw FakeCaptureError.requested }
    }

    func stop() async {
        lock.withLock {
            stops += 1
            frameHandler = nil
            brokenHandler = nil
        }
    }

    func capture(region: Box?, configuration: CaptureConfiguration) async throws -> CGImage? {
        let pause = lock.withLock { () -> UInt64 in
            captures += 1
            return delay
        }
        if pause > 0 { try? await Task.sleep(nanoseconds: pause) }
        return region == nil ? fullImage : regionImage
    }

    func emit(_ buffer: CVPixelBuffer, at time: Double, dirty: [CGRect]) {
        let handler = lock.withLock { frameHandler }
        handler?(CapturedFrame(pixelBuffer: buffer, time: time, dirtyRects: dirty))
    }

    func breakStream() {
        let handler = lock.withLock { brokenHandler }
        handler?()
    }

    func failNextStarts(_ count: Int) { lock.withLock { failures = count } }
    func setCaptureDelay(_ nanoseconds: UInt64) { lock.withLock { delay = nanoseconds } }
}
