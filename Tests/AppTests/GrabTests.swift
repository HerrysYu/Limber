import AppKit
import LimberBody
import LimberCore
import LimberOperator
import XCTest
@testable import Limber

private final class NoteSink: EventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [BodyEvent] = [], _cursor = Vec(500, 500)
    var cursor: Vec { lock.withLock { _cursor } }
    var sent: [BodyEvent] { lock.withLock { _sent } }
    func post(_ e: BodyEvent) {
        lock.withLock {
            _sent.append(e)
            if case .move(let to, _, _) = e { _cursor = to }
        }
    }
}

private final class QuietEar: Ear {
    let isListening = true
    func start(feeding sense: HandSense) -> Bool { true }
    func stop() {}
    func checkUp() {}
}

private final class SteadyPulse: Pulse {
    func start(_ onBeat: @escaping @Sendable (Beat) -> Void) { onBeat(Beat(stamp: HostClock.now(), period: 1 / 120)) }
    func setRunning(_ yes: Bool) {}
}

private final class NoClipboard: ClipboardLender {
    func save() async {}
    func lend(_ text: String) async {}
    func waitUntilRead(within seconds: Double) async -> Bool { true }
    func giveBack(after seconds: Double) {}
}

/// 请用户抢鼠标的那个开关。键鼠是假的，先确认它只移动、数得对、停得下来。
@MainActor
final class GrabTests: XCTestCase {
    private let testScreen = Box(0, 0, 1440, 900)

    private func setUpTrial(goal: Int, countdown: Int = 0) -> (NoteSink, BodyDriver, FloatPanel, GrabTrial) {
        let sink = NoteSink(), float = FloatPanel()
        let body = BodyDriver(screen: testScreen, sink: sink, ear: QuietEar(), pulse: SteadyPulse(), keyboard: Keyboard(), clipboard: NoClipboard())
        let trial = GrabTrial(body: body, float: float, goal: goal, countdown: countdown, screen: { self.testScreen },
                              cursorPosition: { sink.cursor },
                              buttonsHeld: {
                                  sink.sent.contains { event in
                                      if case .button(_, down: true, _, _) = event { return true }
                                      return false
                                  }
                              },
                              framesPerSecond: { 60 })
        body.onYield = { yes in DispatchQueue.main.async { trial.yielded(yes) } }
        body.sense.patience = 0.05
        body.start()
        return (sink, body, float, trial)
    }

    func testCountsDownBeforeMoving() async {
        let (sink, body, float, trial) = setUpTrial(goal: 1, countdown: 1)
        let run = Task { @MainActor in await trial.run() }
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(sink.sent.isEmpty, "数完之前鼠标不能动")
        XCTAssertEqual(float.view.status.line, "1 秒后鼠标自己走，准备来抢")
        // 倒数的时候碰到鼠标，不算抢。
        trial.yielded(true)
        trial.yielded(false)
        XCTAssertEqual(trial.grabs, 0)
        try? await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertFalse(sink.sent.isEmpty, "数完就该走了")
        trial.stop()
        await run.value
        body.stop()
    }

    func testOnlyMovesAndStopsWhenGrabbedEnough() async {
        let (sink, body, float, trial) = setUpTrial(goal: 3)
        var sawYellow = false
        let user = Task { @MainActor in
            while !Task.isCancelled {
                if body.isBusy, !body.isYielded {
                    // 等它走起来再抢。
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    body.sense.take(.moved(distance: 20), at: HostClock.now())
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    sawYellow = sawYellow || float.view.status.mood == .yielded
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        await trial.run()
        user.cancel()
        body.stop()
        XCTAssertGreaterThanOrEqual(trial.grabs, 3)
        XCTAssertTrue(sawYellow)
        XCTAssertGreaterThan(sink.sent.count, 30)
        for e in sink.sent {
            switch e {
            case .move(let to, _, nil): XCTAssertTrue(testScreen.contains(to))
            case .wheel(0, 0, _): break
            default: XCTFail("多做了 \(e)")
            }
        }
    }

    func testStopsWhenAsked() async {
        let (_, body, _, trial) = setUpTrial(goal: 1000)
        let t = HostClock.now()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { trial.stop() }
        await trial.run()
        XCTAssertLessThan(HostClock.now() - t, 3.2)
        XCTAssertFalse(body.isBusy)
        body.stop()
    }
}
