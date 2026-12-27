import AppKit
import LimberBody
import LimberCore
import LimberOperator

/// 请用户亲手抢鼠标。`Limber --grab` 才会跑。
///
/// 真鼠标自己来回走，只移动，不点、不打字。抢满二十次就停，把量到的数打在终端里。
@MainActor
final class GrabTrial {
    private let body: BodyDriver, float: FloatPanel, trace = BodyTrace()
    private let screen: () -> Box
    private let cursorPosition: () -> Vec
    private let buttonsHeld: () -> Bool
    private let framesPerSecond: () -> Int
    private let goal: Int
    private(set) var grabs = 0
    private let countdown: Int
    private var isOver = false
    /// 倒数的时候碰到鼠标不算抢。
    private var isWalking = false
    /// 没人抢的时候，停下的地方和目标差多少。
    private var misses: [Double] = []

    init(body: BodyDriver, float: FloatPanel, goal: Int = 20, countdown: Int = 3, screen: (() -> Box)? = nil,
         cursorPosition: (() -> Vec)? = nil, buttonsHeld: (() -> Bool)? = nil, framesPerSecond: (() -> Int)? = nil) {
        self.body = body
        self.float = float
        self.goal = goal
        self.countdown = countdown
        self.screen = screen ?? { MainScreen.box }
        self.cursorPosition = cursorPosition ?? { CGEvent(source: nil).map { Vec($0.location.x, $0.location.y) } ?? .zero }
        self.buttonsHeld = buttonsHeld ?? {
            [CGMouseButton.left, .right].contains { CGEventSource.buttonState(.combinedSessionState, button: $0) }
        }
        self.framesPerSecond = framesPerSecond ?? { NSScreen.screens.first?.maximumFramesPerSecond ?? 60 }
        body.trace = trace
    }

    func yielded(_ yes: Bool) {
        guard isWalking, !isOver else { return }
        if yes {
            grabs += 1
            // 抢够了当场就停，不等这一趟走完：用户一直抢的话，它永远走不完。
            if grabs >= goal { return stop() }
            float.show(Status(.yielded, "你先用，停手我再接着做"))
        } else {
            showWalking()
        }
    }

    /// 抢够了、连按两次 Esc，或者按了浮窗上的“停”。
    func stop() {
        isOver = true
        body.drop(.halted, before: .max)
    }

    func run() async {
        // 先数几下，别让鼠标突然自己动起来。
        for n in stride(from: countdown, to: 0, by: -1) where !isOver {
            float.show(Status(.thinking, "\(n) 秒后鼠标自己走，准备来抢"))
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        isWalking = true
        if !isOver { showWalking() }
        while !isOver {
            guard let to = somewhere() else { stop(); break }
            // 滚零个点：鼠标真的走过去，到了什么都不做。
            let out = await body.perform(.scroll(at: to, dx: 0, dy: 0), revision: 1)
            if case .done = out, body.sense.isFree(at: HostClock.now()) {
                misses.append(cursorPosition().distance(to: to))
            }
            try? await Task.sleep(nanoseconds: .random(in: 100_000_000...450_000_000))
        }
        body.rest()
        report()
        float.show(Status(.done, "你抢了 \(grabs) 次"))
        try? await Task.sleep(nanoseconds: 1_800_000_000)
    }

    private func showWalking() { float.show(Status(.acting, "鼠标在走，来抢。还差 \(goal - grabs) 次")) }

    /// 离四边远一点，别碰到触发角和程序坞。
    private func somewhere() -> Vec? {
        let bounds = screen()
        guard !bounds.isEmpty else { return nil }
        let margin = min(220, min(bounds.w, bounds.h) * 0.2)
        let b = bounds.inset(by: margin), from = cursorPosition()
        guard !b.isEmpty else { return bounds.center }
        for _ in 0..<32 {
            let point = Vec(.random(in: b.x...b.maxX), .random(in: b.y...b.maxY))
            if point.distance(to: from) >= 300 { return point }
        }
        return [Vec(b.x, b.y), Vec(b.maxX, b.y), Vec(b.x, b.maxY), Vec(b.maxX, b.maxY)]
            .max { $0.distance(to: from) < $1.distance(to: from) }
    }

    private func report() {
        let hz = framesPerSecond()
        let held = buttonsHeld()
        print("你抢了 \(grabs) 次。\(Feel(trace.take(), step: 1 / Double(hz)))")
        print("停下的地方最多差 \(misses.max().map { String(format: "%.2f", $0) } ?? "没量到") 个点（\(misses.count) 次）。\(held ? "还有鼠标键按着！" : "没有按着没松的鼠标键。")")
    }
}
