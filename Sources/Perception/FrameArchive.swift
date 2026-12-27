import CoreGraphics
import LimberCore

/// 只保留短时半尺寸画面，以及一张完整尺寸的最新画面。
struct FrameArchive {
    struct Entry {
        var time: Double
        var image: CGImage
        var changed: Double
        var bytes: Int
    }

    struct TimedImage {
        var time: Double
        var image: CGImage
    }

    static let duration = 4.0
    static let byteLimit = 160 * 1024 * 1024
    private let keptDuration: Double
    private let capacity: Int

    init(duration: Double = Self.duration, byteLimit: Int = Self.byteLimit) {
        keptDuration = max(0, duration)
        capacity = max(1, byteLimit)
    }

    private var storage: [Entry?] = []
    private var head = 0
    private(set) var byteCount = 0
    private(set) var latestFull: CGImage?
    private(set) var latestTime = -Double.infinity

    var entries: [Entry] { storage.dropFirst(head).compactMap { $0 } }

    mutating func append(full: CGImage, half: CGImage, at time: Double, changed: Double) {
        guard time.isFinite, time > latestTime else { return }
        let bytes = half.bytesPerRow * half.height
        latestFull = full
        latestTime = time
        guard bytes <= capacity else { return }

        let entry = Entry(time: time, image: half, changed: min(1, max(0, changed)), bytes: bytes)
        storage.append(entry)
        byteCount += bytes
        prune(through: latestTime)
    }

    mutating func clear() {
        storage.removeAll(keepingCapacity: false)
        head = 0
        byteCount = 0
        latestFull = nil
        latestTime = -Double.infinity
    }

    mutating func clearLatestFull() { latestFull = nil }

    /// 静止时也推进有效窗口，只留一张边界前的补位图。
    mutating func age(to time: Double) {
        guard time.isFinite else { return }
        prune(through: max(time, latestTime.isFinite ? latestTime : time))
    }

    func changed(onOrAfter time: Double, threshold: Double) -> Bool {
        entries.contains { $0.time >= time && $0.changed >= threshold }
    }

    func changes(after time: Double, through end: Double) -> [Entry] {
        entries.filter { $0.time > time && $0.time <= end }
    }

    /// 取动作前后样本并挑出拼图格；没有新帧时继续引用最近的实拍图。
    func mosaic(for report: BodyReport, through now: Double, screen: Box) -> (plan: MosaicPlan, frames: [CGImage], times: [Double])? {
        guard now.isFinite, !screen.isEmpty, latestTime.isFinite else { return nil }
        let end = max(max(now, report.endedAt.isFinite ? report.endedAt : now), latestTime)
        let start = report.startedAt.isFinite ? report.startedAt : end
        let justBeforeStart = start.nextDown.isFinite ? start.nextDown : start
        let samples = timeline(start: justBeforeStart, end: end)
        guard !samples.isEmpty else { return nil }

        let times = samples.map(\.time)
        let press = report.presses.first.flatMap { $0.time.isFinite ? $0.time : nil }
        let chosen = MosaicPlan.pick(times: times, press: press, limit: 9)
        let origin = start >= (times.first ?? start) && start <= end ? start : (times.first ?? end)
        let plan = MosaicPlan.layout(frames: chosen, times: times, origin: origin,
                                     screen: (screen.w, screen.h), scale: 0.5)
        return (plan, samples.map(\.image), times)
    }

    /// 每秒十五格；没有新帧时沿用最近一张完整画面。
    func timeline(start: Double, end: Double) -> [TimedImage] {
        let frames = entries
        guard !frames.isEmpty, start.isFinite, end.isFinite else { return [] }
        let finish = max(end, frames[frames.count - 1].time)
        let horizon = finish - keptDuration
        let requested = min(max(start, horizon), finish)
        let interval = 1.0 / 15.0
        let firstTime: Double
        if let previous = frames.last(where: { $0.time <= requested }) {
            firstTime = max(previous.time, max(horizon, requested - interval))
        } else {
            firstTime = frames.first(where: { $0.time >= requested })?.time ?? frames[frames.count - 1].time
        }
        var times = [firstTime]
        var next = firstTime + interval
        while next < finish, times.count < 60 {
            times.append(next)
            next += interval
        }
        let distance = finish - (times.last ?? -Double.infinity)
        if distance >= 0, distance <= 0.001, !times.isEmpty {
            times[times.count - 1] = finish
        } else if distance > 0.001, times.count < 61 {
            times.append(finish)
        }
        return times.compactMap { time in
            guard let frame = frames.last(where: { $0.time <= time }) else { return nil }
            return TimedImage(time: time, image: frame.image)
        }
    }

    private mutating func prune(through time: Double) {
        let earliest = time - keptDuration
        var cutoff = head
        while cutoff < storage.count, let item = storage[cutoff], item.time < earliest { cutoff += 1 }
        if cutoff > head, let anchor = storage[cutoff - 1] {
            while head < cutoff - 1 {
                if let old = storage[head] { byteCount -= old.bytes }
                storage[head] = nil
                head += 1
            }
            storage[head] = Entry(time: earliest, image: anchor.image, changed: 0, bytes: anchor.bytes)
        }
        while head < storage.count, let first = storage[head], byteCount > capacity {
            byteCount -= first.bytes
            storage[head] = nil
            head += 1
        }
        if head >= 32, head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }
}

enum FrameImage {
    /// 在锁外缩图，避免采集回调和状态锁被绘图占住。
    static func half(_ image: CGImage) -> CGImage? {
        let width = max(1, (image.width + 1) / 2), height = max(1, (image.height + 1) / 2)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
