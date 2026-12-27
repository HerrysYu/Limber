import CoreGraphics
import CoreImage
import CoreVideo
import Accelerate
import Darwin
import Foundation
import QuartzCore

protocol VideoFrameSink: AnyObject, Sendable {
    func send(_ frame: CVPixelBuffer, at time: Double)
}

/// 同步缩放输入，只留一张最新帧；发送队列不会累积旧画面。
final class ScreenVideo: @unchecked Sendable {
    private let queue = DispatchQueue(label: "limber.voice.screen-video")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let sink: VideoFrameSink
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let clock: @Sendable () -> Double
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var cleared = false
    private var latest: CVPixelBuffer?
    private var sent: CVPixelBuffer?
    private var lastSentAt: Double?

    init(sink: VideoFrameSink, clock: @escaping @Sendable () -> Double = { CACurrentMediaTime() }) {
        self.sink = sink
        self.clock = clock
        queue.setSpecific(key: queueKey, value: true)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.pumpOnQueue(at: self?.clock() ?? 0) }
        timer.resume()
        self.timer = timer
    }

    func show(_ frame: CVPixelBuffer?, at time: Double) {
        sync {
            guard !stopped else { return }
            let now = validTime(time)
            guard let frame else {
                guard !cleared else { return }
                let height = latest.map { CVPixelBufferGetHeight($0) } ?? 720
                latest = nil
                sent = nil
                lastSentAt = nil
                guard let black = makeBlack(height: height) else { return }
                cleared = true
                latest = black
                sendOnQueue(black, at: now)
                return
            }

            guard let scaled = scale(frame) else { return }
            cleared = false
            latest = scaled
            pumpOnQueue(at: now)
        }
    }

    /// 假时钟测试可直接推进定时发送。
    func pump(at time: Double) {
        sync { pumpOnQueue(at: validTime(time)) }
    }

    func stop() {
        sync {
            guard !stopped else { return }
            stopped = true
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            latest = nil
            sent = nil
        }
    }

    deinit { stop() }

    private func sync(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { body() }
        else { queue.sync(execute: body) }
    }

    private func pumpOnQueue(at time: Double) {
        guard !stopped, let latest else { return }
        guard let lastSentAt else {
            sendOnQueue(latest, at: time)
            return
        }
        let elapsed = time - lastSentAt
        guard elapsed >= 0.2 - 0.000_001 else { return }
        if !buffersEqual(latest, sent) || elapsed >= 1 - 0.000_001 {
            sendOnQueue(latest, at: time)
        }
    }

    private func sendOnQueue(_ frame: CVPixelBuffer, at time: Double) {
        guard !stopped else { return }
        sent = frame
        lastSentAt = time
        sink.send(frame, at: time)
    }

    private func validTime(_ time: Double) -> Double {
        time.isFinite ? time : clock()
    }

    private func scale(_ input: CVPixelBuffer) -> CVPixelBuffer? {
        let sourceWidth = CVPixelBufferGetWidth(input)
        let sourceHeight = CVPixelBufferGetHeight(input)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        let ratio = 1280 / Double(sourceWidth)
        let width = 1280
        let height = max(1, Int((Double(sourceHeight) * ratio).rounded()))
        guard let output = makeBuffer(width: width, height: height) else { return nil }

        let format = CVPixelBufferGetPixelFormatType(input)
        if format == kCVPixelFormatType_32BGRA {
            CVPixelBufferLockBaseAddress(input, .readOnly)
            CVPixelBufferLockBaseAddress(output, [])
            defer {
                CVPixelBufferUnlockBaseAddress(output, [])
                CVPixelBufferUnlockBaseAddress(input, .readOnly)
            }
            guard let source = CVPixelBufferGetBaseAddress(input), let destination = CVPixelBufferGetBaseAddress(output) else { return nil }
            var sourceBuffer = vImage_Buffer(
                data: source,
                height: vImagePixelCount(sourceHeight),
                width: vImagePixelCount(sourceWidth),
                rowBytes: CVPixelBufferGetBytesPerRow(input)
            )
            var destinationBuffer = vImage_Buffer(
                data: destination,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: CVPixelBufferGetBytesPerRow(output)
            )
            guard vImageScale_ARGB8888(&sourceBuffer, &destinationBuffer, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else {
                return nil
            }
        } else {
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let image = CIImage(cvPixelBuffer: input)
                .transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
                .cropped(to: bounds)
            context.render(image, to: output, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        return output
    }

    private func makeBlack(height: Int) -> CVPixelBuffer? {
        let width = 1280
        guard let output = makeBuffer(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let base = CVPixelBufferGetBaseAddress(output) else { return nil }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(output)
        for row in 0..<height {
            let start = row * stride
            for column in 0..<width {
                let offset = start + column * 4
                pixels[offset] = 0
                pixels[offset + 1] = 0
                pixels[offset + 2] = 0
                pixels[offset + 3] = 255
            }
        }
        return output
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &buffer
        ) == kCVReturnSuccess else { return nil }
        return buffer
    }

    private func buffersEqual(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer?) -> Bool {
        guard let rhs else { return false }
        if lhs === rhs { return true }
        guard
              CVPixelBufferGetWidth(lhs) == CVPixelBufferGetWidth(rhs),
              CVPixelBufferGetHeight(lhs) == CVPixelBufferGetHeight(rhs) else { return false }

        CVPixelBufferLockBaseAddress(lhs, .readOnly)
        CVPixelBufferLockBaseAddress(rhs, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(rhs, .readOnly)
            CVPixelBufferUnlockBaseAddress(lhs, .readOnly)
        }
        guard let leftBase = CVPixelBufferGetBaseAddress(lhs), let rightBase = CVPixelBufferGetBaseAddress(rhs) else { return false }
        let rowBytes = CVPixelBufferGetWidth(lhs) * 4
        let leftStride = CVPixelBufferGetBytesPerRow(lhs)
        let rightStride = CVPixelBufferGetBytesPerRow(rhs)
        let left = leftBase.assumingMemoryBound(to: UInt8.self)
        let right = rightBase.assumingMemoryBound(to: UInt8.self)
        for row in 0..<CVPixelBufferGetHeight(lhs) {
            if memcmp(left.advanced(by: row * leftStride), right.advanced(by: row * rightStride), rowBytes) != 0 { return false }
        }
        return true
    }
}
