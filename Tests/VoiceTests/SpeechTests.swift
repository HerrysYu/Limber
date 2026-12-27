import Foundation
import XCTest
@testable import LimberVoice

final class SpeechTests: XCTestCase {
    func testSensitivityMapsToImmediateOrTwoHundredMillisecondOnset() {
        var quick = SpeechGate()
        _ = quick.adjust(sensitivity: 1, muted: false, at: 0)
        XCTAssertEqual(quick.levels(local: 0.2, remote: 0, at: 0), true)

        var patient = SpeechGate()
        _ = patient.adjust(sensitivity: 0, muted: false, at: 0)
        XCTAssertNil(patient.levels(local: 0.2, remote: 0, at: 0))
        XCTAssertNil(patient.tick(at: 0.199))
        XCTAssertEqual(patient.tick(at: 0.2), true)

        var normal = SpeechGate()
        _ = normal.adjust(sensitivity: 0.6, muted: false, at: 0)
        XCTAssertNil(normal.levels(local: 0.2, remote: 0, at: 0))
        XCTAssertEqual(normal.tick(at: 0.08), true)
    }

    func testPersistentAmbientNoiseRaisesLevelThreshold() {
        var gate = SpeechGate()
        _ = gate.adjust(sensitivity: 0.6, muted: false, at: 0)
        for step in 0...4 {
            XCTAssertNil(gate.levels(local: 0.03, remote: 0, at: Double(step) * 0.05))
        }
        XCTAssertFalse(gate.speaking)
        XCTAssertNil(gate.levels(local: 0.2, remote: 0, at: 0.25))
        XCTAssertEqual(gate.tick(at: 0.33), true)
    }

    func testRemoteVoiceRaisesThresholdAndQuietMustLastThreeHundredMilliseconds() {
        var gate = SpeechGate()
        _ = gate.adjust(sensitivity: 1, muted: false, at: 0)
        XCTAssertNil(gate.levels(local: 0.02, remote: 0.2, at: 0))
        XCTAssertEqual(gate.levels(local: 0.2, remote: 0, at: 0.01), true)

        _ = gate.adjust(sensitivity: 0.2, muted: false, at: 0.1)
        XCTAssertNil(gate.tick(at: 0.4))
        XCTAssertNil(gate.levels(local: 0, remote: 0, at: 1))
        XCTAssertNil(gate.tick(at: 1.299))
        XCTAssertEqual(gate.tick(at: 1.3), false)
    }

    func testMuteClosesCurrentSpeechAndBlocksLevelsUntilUnmuted() {
        var gate = SpeechGate()
        _ = gate.adjust(sensitivity: 1, muted: false, at: 0)
        XCTAssertEqual(gate.levels(local: 0.2, remote: 0, at: 0), true)
        XCTAssertEqual(gate.adjust(sensitivity: 1, muted: true, at: 0.1), false)
        XCTAssertNil(gate.levels(local: 1, remote: 0, at: 0.2))
        _ = gate.adjust(sensitivity: 1, muted: false, at: 0.3)
        XCTAssertEqual(gate.levels(local: 0.2, remote: 0, at: 0.3), true)
    }

    func testSystemVADSwitchResetsPendingSpeech() {
        var gate = SpeechGate()
        _ = gate.adjust(sensitivity: 0, muted: false, at: 0)
        _ = gate.setSystemVAD(true, at: 0)
        XCTAssertNil(gate.systemEdge(true, at: 0))
        _ = gate.setSystemVAD(false, at: 0.1)
        XCTAssertNil(gate.tick(at: 0.3))
        XCTAssertEqual(gate.levels(local: 0.2, remote: 0, at: 0.4), nil)
        XCTAssertEqual(gate.tick(at: 0.6), true)
    }

    func testMonitorUsesDeviceEdgesRefreshesAfterUnmuteAndStopsStaleWork() {
        let device = FakeVoiceActivityDevice()
        let clock = FakeSpeechClock()
        let monitor = MacSpeechMonitor(device: device, clock: { clock.now })
        let log = SpeechEventLog()
        let opened = expectation(description: "系统 VAD 检出开口")
        let closed = expectation(description: "静音收口")
        closed.assertForOverFulfill = false
        let reopened = expectation(description: "解除静音后重新读取 VAD")

        monitor.start(sensitivity: 1, muted: false, speech: { value in
            let openCount = log.add(value)
            if value {
                if openCount == 1 { opened.fulfill() }
                if openCount == 2 { reopened.fulfill() }
            } else {
                closed.fulfill()
            }
        }, loudness: { _ in })
        device.emit(.speech(true))
        wait(for: [opened], timeout: 1)

        monitor.adjust(sensitivity: 1, muted: true)
        wait(for: [closed], timeout: 1)
        monitor.adjust(sensitivity: 1, muted: false)
        wait(for: [reopened], timeout: 1)

        monitor.stop()
        let count = log.values.count
        device.emit(.speech(false))
        monitor.levels(1, 0)
        XCTAssertEqual(log.values.count, count)
        XCTAssertEqual(device.stopCount, 1)
    }

    func testLevelFallbackEmitsClampedLoudnessAtRegularCadence() {
        let device = FakeVoiceActivityDevice(available: false)
        let clock = FakeSpeechClock()
        let monitor = MacSpeechMonitor(device: device, clock: { clock.now })
        let heard = expectation(description: "音量回退检出开口")
        let loud = expectation(description: "持续上报响度")
        monitor.start(sensitivity: 1, muted: false, speech: { if $0 { heard.fulfill() } }, loudness: { value in
            if value == 1 { loud.fulfill() }
        })
        monitor.levels(4, 0)
        wait(for: [heard, loud], timeout: 1)
        monitor.stop()
    }
}

private final class FakeSpeechClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    var now: Double { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ value: Double) { lock.lock(); self.value = value; lock.unlock() }
}

private final class FakeVoiceActivityDevice: VoiceActivityDevice, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (VoiceActivityEvent) -> Void)?
    private var speaking = false
    private let initialAvailability: Bool
    private var stops = 0

    init(available: Bool = true) { initialAvailability = available }

    func start(events: @escaping @Sendable (VoiceActivityEvent) -> Void) {
        lock.lock()
        handler = events
        lock.unlock()
        events(.systemAvailable(initialAvailability))
        events(.speech(false))
    }

    func refresh() {
        lock.lock()
        let active = speaking
        let handler = self.handler
        lock.unlock()
        handler?(.speech(active))
    }

    func stop() {
        lock.lock()
        stops += 1
        lock.unlock()
    }

    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return stops }

    func emit(_ event: VoiceActivityEvent) {
        lock.lock()
        if case .speech(let active) = event { speaking = active }
        let handler = self.handler
        lock.unlock()
        handler?(event)
    }
}

private final class SpeechEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Bool] = []
    var values: [Bool] { lock.lock(); defer { lock.unlock() }; return entries }
    func add(_ value: Bool) -> Int {
        lock.lock()
        entries.append(value)
        let opens = entries.filter { $0 }.count
        lock.unlock()
        return opens
    }
}
