import CoreVideo
import Darwin
import Foundation
import XCTest
@testable import LimberVoice

final class MediaTests: XCTestCase {
    func testVideoTimestampsClampWithoutOverflow() {
        XCTAssertEqual(videoTimestampNanoseconds(.nan), 0)
        XCTAssertEqual(videoTimestampNanoseconds(-1), 0)
        XCTAssertLessThanOrEqual(videoTimestampNanoseconds(Double.greatestFiniteMagnitude), Int64.max)
        XCTAssertEqual(videoTimestampNanoseconds(1), 1_000_000_000)
    }

    func testRateLimitKeepsLatestFrameAndScalesToFixedWidth() throws {
        let sink = FakeVideoSink()
        let clock = MediaFakeClock()
        let video = ScreenVideo(sink: sink, clock: { clock.now })
        defer { video.stop() }

        let first = try pixelBuffer(width: 2560, height: 1440, color: (255, 0, 0))
        let latest = try pixelBuffer(width: 320, height: 180, color: (0, 255, 0))
        video.show(first, at: 0)
        XCTAssertEqual(sink.count, 1)
        let firstOutput = try XCTUnwrap(sink.frame(at: 0), "首帧应已输出")
        XCTAssertEqual(CVPixelBufferGetWidth(firstOutput), 1280)
        XCTAssertEqual(CVPixelBufferGetHeight(firstOutput), 720)

        video.show(latest, at: 0.1)
        XCTAssertEqual(sink.count, 1)
        video.pump(at: 0.199)
        XCTAssertEqual(sink.count, 1)
        video.pump(at: 0.2)
        XCTAssertEqual(sink.count, 2)
        let latestOutput = try XCTUnwrap(sink.frame(at: 1), "最新帧应已输出")
        XCTAssertEqual(CVPixelBufferGetWidth(latestOutput), 1280)
        XCTAssertEqual(CVPixelBufferGetHeight(latestOutput), 720)
        XCTAssertEqual(try rgb(latestOutput), [0, 255, 0])
    }

    func testNilImmediatelyClearsAndRepeatedNilDoesNotSendOrAllocate() throws {
        let sink = FakeVideoSink()
        let clock = MediaFakeClock()
        let video = ScreenVideo(sink: sink, clock: { clock.now })
        defer { video.stop() }

        video.show(try pixelBuffer(width: 640, height: 360, color: (255, 0, 0)), at: 0)
        video.show(nil, at: 0.05)
        XCTAssertEqual(sink.count, 2)
        XCTAssertEqual(try rgb(XCTUnwrap(sink.frame(at: 1), "纯色帧应已输出")), [0, 0, 0])

        let black = try XCTUnwrap(sink.frame(at: 1), "纯色帧应保留")
        video.show(nil, at: 0.1)
        video.show(nil, at: 0.15)
        XCTAssertEqual(sink.count, 2)
        XCTAssertEqual(CVPixelBufferGetWidth(black), 1280)

        video.pump(at: 1.05)
        XCTAssertEqual(sink.count, 3)
        XCTAssertEqual(try rgb(XCTUnwrap(sink.frame(at: 2), "补发纯色帧应已输出")), [0, 0, 0])
    }

    func testStaticFrameIsRepeatedOncePerSecondWithoutAnotherShow() throws {
        let sink = FakeVideoSink()
        let clock = MediaFakeClock()
        let video = ScreenVideo(sink: sink, clock: { clock.now })
        defer { video.stop() }

        video.show(try pixelBuffer(width: 1280, height: 720, color: (20, 40, 60)), at: 3)
        video.pump(at: 3.99)
        XCTAssertEqual(sink.count, 1)
        video.pump(at: 4)
        XCTAssertEqual(sink.count, 2)
        XCTAssertEqual(sink.time(at: 1), 4, accuracy: 0.0001)
    }

    func testStopPreventsFurtherOutputAndIsIdempotent() throws {
        let sink = FakeVideoSink()
        let clock = MediaFakeClock()
        let video = ScreenVideo(sink: sink, clock: { clock.now })
        video.show(try pixelBuffer(width: 1280, height: 720, color: (1, 2, 3)), at: 0)
        XCTAssertEqual(sink.count, 1)

        video.stop()
        video.stop()
        video.show(nil, at: 1)
        video.pump(at: 5)
        XCTAssertEqual(sink.count, 1)
    }

    private func pixelBuffer(width: Int, height: Int, color: (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        let result = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &output
        )
        guard result == kCVReturnSuccess, let output else { throw MediaTestError.buffer }
        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let base = CVPixelBufferGetBaseAddress(output) else { throw MediaTestError.buffer }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(output)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * stride + x * 4
                bytes[offset] = color.2
                bytes[offset + 1] = color.1
                bytes[offset + 2] = color.0
                bytes[offset + 3] = 255
            }
        }
        return output
    }

    private func rgb(_ buffer: CVPixelBuffer) throws -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw MediaTestError.buffer }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let x = CVPixelBufferGetWidth(buffer) / 2
        let y = CVPixelBufferGetHeight(buffer) / 2
        let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
        return [bytes[offset + 2], bytes[offset + 1], bytes[offset]]
    }
}

private enum MediaTestError: Error { case buffer }

private final class MediaFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    var now: Double { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ time: Double) { lock.lock(); value = time; lock.unlock() }
}

private final class FakeVideoSink: VideoFrameSink, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [CVPixelBuffer] = []
    private var times: [Double] = []

    var count: Int { lock.lock(); defer { lock.unlock() }; return frames.count }

    func frame(at index: Int) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard frames.indices.contains(index) else { return nil }
        return frames[index]
    }

    func time(at index: Int) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return times[index]
    }

    func send(_ frame: CVPixelBuffer, at time: Double) {
        lock.lock()
        frames.append(frame)
        times.append(time)
        lock.unlock()
    }
}
