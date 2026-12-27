import Foundation
import LimberCore
import LimberOperator
import XCTest
@testable import LimberBody

/// 假的出口：只记账，不碰系统。记下的时间是真的，所以节奏是量出来的。
final class FakeSink: EventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(time: Double, event: BodyEvent)] = []
    private var _cursor: Vec

    init(at p: Vec) {
        _cursor = p
        _sent.reserveCapacity(100_000)
    }

    var cursor: Vec {
        get { lock.withLock { _cursor } }
        set { lock.withLock { _cursor = newValue } }
    }

    func post(_ event: BodyEvent) {
        let t = HostClock.now()
        lock.withLock {
            _sent.append((t, event))
            if case .move(let to, _, _) = event { _cursor = to }
        }
    }

    var sent: [(time: Double, event: BodyEvent)] { lock.withLock { _sent } }
    func clear() { lock.withLock { _sent.removeAll(keepingCapacity: true) } }

    /// 从头到尾重放一遍，看最后还有没有按着没松的。
    var stillDown: Set<String> {
        var down: Set<String> = []
        for (_, e) in sent {
            switch e {
            case .button(let b, let d, _, _): if d { down.insert(b.rawValue) } else { down.remove(b.rawValue) }
            case .key(let k, let d): if d { down.insert(k.display) } else { down.remove(k.display) }
            case .glyph(let c, let d): if d { down.insert("字\(c)") } else { down.remove("字\(c)") }
            default: break
            }
        }
        return down
    }
}

final class FakeEar: Ear, @unchecked Sendable {
    private let lock = NSLock()
    private var _on = true
    var isListening: Bool {
        get { lock.withLock { _on } }
        set { lock.withLock { _on = newValue } }
    }
    func start(feeding sense: HandSense) -> Bool { isListening }
    func stop() {}
    func checkUp() {}
}

/// 固定节拍。`jitter` 模仿真屏幕：心跳回调忽早忽晚，时间戳是准的。
final class FakePulse: Pulse, @unchecked Sendable {
    let period: Double
    init(hz: Double) { period = 1 / hz }
    func start(_ onBeat: @escaping @Sendable (Beat) -> Void) { onBeat(Beat(stamp: HostClock.now(), period: period)) }
    func setRunning(_ yes: Bool) {}
}

final class FakeClipboard: ClipboardLender, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    private var _text: String?
    private var _lendStarts = 0
    private var _lendCompletes = 0
    /// 换剪贴板要花多久。
    var lendTakes = 0.0
    var log: [String] { lock.withLock { _log } }
    var lendStarts: Int { lock.withLock { _lendStarts } }
    var lendCompletes: Int { lock.withLock { _lendCompletes } }
    /// 现在剪贴板里是我们的字；nil 就是用户自己的东西。
    var ours: String? { lock.withLock { _text } }

    func save() async { lock.withLock { _log.append("save") } }
    func lend(_ text: String) async {
        lock.withLock { _lendStarts += 1 }
        if lendTakes > 0 { try? await Task.sleep(nanoseconds: UInt64(lendTakes * 1e9)) }
        lock.withLock {
            _text = text
            _lendCompletes += 1
            _log.append("lend")
        }
    }
    func waitUntilRead(within seconds: Double) async -> Bool { true }
    func giveBack(after seconds: Double) {
        lock.withLock {
            _text = nil
            _log.append("back")
        }
    }
}

final class FakeInspector: Inspector, @unchecked Sendable {
    private let lock = NSLock()
    private var _there = true, _asked = 0
    var there: Bool { get { lock.withLock { _there } } set { lock.withLock { _there = newValue } } }
    var asked: Int { lock.withLock { _asked } }
    func targetIsStillThere() async -> Bool { lock.withLock { _asked += 1; return _there } }
}

/// 一套能跑的身体，出口和入口都是假的，控制线程和计时是真的。
final class Bench {
    let sink = FakeSink(at: Vec(400, 400))
    let ear = FakeEar()
    let clipboard = FakeClipboard()
    let inspector = FakeInspector()
    let trace = BodyTrace()
    let driver: BodyDriver
    let hz: Double

    init(hz: Double = 144, patience: Double = 0.8, isComposing: Bool = false) {
        self.hz = hz
        var map = KeyLayout()
        if let us = Layouts.named("com.apple.keylayout.US") { map = us }
        driver = BodyDriver(screen: Box(0, 0, 2560, 1440), sink: sink, ear: ear, pulse: FakePulse(hz: hz),
                            keyboard: Keyboard(map: map, isComposing: isComposing), clipboard: clipboard)
        driver.trace = trace
        driver.setInspector(inspector)
        driver.sense.patience = patience
        driver.start()
    }

    deinit { driver.stop() }

    /// 用户的鼠标动了一下。
    func userMoves(_ distance: Double = 12) { driver.sense.take(.moved(distance: distance), at: HostClock.now()) }

    func wait(_ what: String, _ limit: Double = 3, file: StaticString = #filePath, line: UInt = #line, _ ok: () -> Bool) async {
        let end = HostClock.now() + limit
        while !ok() {
            guard HostClock.now() < end else { return XCTFail("等不到：\(what)", file: file, line: line) }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

/// 装在系统里的键盘布局，不用切过去也能读。
enum Layouts {
    static func named(_ id: String) -> KeyLayout? { LayoutReader.map(id) }
}
