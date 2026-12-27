import CoreVideo
import Foundation
import LimberCore
import LimberOperator
import LimberVoice
@testable import Limber

enum CrewFakeFailure: LocalizedError {
    case eyes
    case line

    var errorDescription: String? {
        switch self {
        case .eyes: return "假眼睛启动失败"
        case .line: return "假语音连接失败"
        }
    }
}

actor CrewTestGate {
    private var entered = false
    private var released = false
    private var blocked: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { blocked = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        blocked?.resume()
        blocked = nil
    }
}

final class CrewFakeHands: CrewHands, @unchecked Sendable {
    var onYield: @Sendable (Bool) -> Void = { _ in }
    var onHalt: @Sendable () -> Void = {}

    private let lock = NSLock()
    private var _events: [String] = []
    private var _performed = 0
    private var _isStopped = false
    private var _isReleased = true
    private var _motion: MotionTuning?
    private var _patience: Double?
    private let startResult: Bool

    init(startResult: Bool = true) { self.startResult = startResult }
    var events: [String] { lock.withLock { _events } }
    var performed: Int { lock.withLock { _performed } }
    var isStopped: Bool { lock.withLock { _isStopped } }
    var isReleased: Bool { lock.withLock { _isReleased } }
    var motion: MotionTuning? { lock.withLock { _motion } }
    var patience: Double? { lock.withLock { _patience } }

    @discardableResult
    func start() -> Bool {
        lock.withLock { _events.append("start") }
        return startResult
    }

    func stop() {
        lock.withLock {
            _events.append("stop")
            _isStopped = true
            _isReleased = true
        }
    }

    func set(tuning: MotionTuning, patience: Double) {
        lock.withLock {
            _motion = tuning
            _patience = patience
            _events.append("set")
        }
    }

    func perform(_ action: BodyAction, revision: Int) async -> BodyOutcome {
        lock.withLock {
            _performed += 1
            _isReleased = false
            _events.append("perform")
        }
        return .done(BodyReport())
    }

    func paste(_ text: String, revision: Int) async -> BodyOutcome {
        lock.withLock { _events.append("paste") }
        return .done(BodyReport())
    }

    func canType(_ text: String) async -> Bool { true }
    func lean(toward point: Vec, width: Double) { lock.withLock { _events.append("lean") } }
    func tap() { lock.withLock { _events.append("tap") } }
    func pause() { lock.withLock { _events.append("pause") } }
    func resume() { lock.withLock { _events.append("resume") } }
    func drop(_ reason: CancelReason, before revision: Int) {
        lock.withLock {
            _events.append("drop")
            _isReleased = true
        }
    }
    func rest() { lock.withLock { _events.append("rest") } }
    func waitWhileUserWorks() async {}
    func setInspector(_ inspector: Inspector) {}

    func yield(_ value: Bool) { onYield(value) }
    func halt() { onHalt() }
}

final class CrewFakeEyes: CrewEyes, @unchecked Sendable {
    var onFrame: (@Sendable (CVPixelBuffer?, Double) -> Void)?
    var onBroken: (@Sendable (String) -> Void)?
    var reading = UIReading.empty
    var screenshot = Shot(data: Data(), mime: "image/png", width: 1, height: 1)
    var startFailure: Error?
    var startGate: CrewTestGate?

    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0
    var startCount: Int { lock.withLock { _startCount } }
    var stopCount: Int { lock.withLock { _stopCount } }
    let screen = Box(0, 0, 1280, 800)

    func start() async throws {
        lock.withLock { _startCount += 1 }
        if let startGate { await startGate.wait() }
        if let startFailure { throw startFailure }
    }

    func stop() async {
        lock.withLock { _stopCount += 1 }
        if let startGate { await startGate.release() }
    }

    func frontApp() async -> (name: String, bundleID: String) { ("Finder", "com.apple.finder") }
    func readUI(expand: Int?) async -> UIReading { reading }
    func check(_ seen: UIElement) async -> ElementCheck { .compare(seen, reading.element(seen.id)) }
    func element(at point: Vec) async -> UIElement? { reading.elements.first { $0.frame.contains(point) } }
    func press(_ id: Int) async -> Bool { true }
    func setText(_ id: Int, _ text: String) async -> Bool { true }
    func focus(_ id: Int) async -> Bool { true }
    func focusToken() async -> String? { "focus" }
    func openApp(_ name: String) async -> Result<String, ToolRequest.Problem> { .success(name) }
    func settle(since start: Double) async -> StillnessTracker.Verdict { .still }
    func changedOnScreen(since start: Double) async -> Bool { true }
    func pictures(for report: BodyReport) async -> [Shot] { [screenshot] }
    func look(_ region: Box?) async -> Shot? { screenshot }
    func isOurs(_ point: Vec) async -> Bool { false }
    func now() -> Double { 10 }
    func breakCapture(_ reason: String) { onBroken?(reason) }
}

final class CrewFakeBackstage: CrewBackstage, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }

    func run(_ script: Script, revision: Int) async -> ScriptOutcome { .finished(ScriptReport()) }
    func pause() { lock.withLock { _events.append("pause") } }
    func resume() { lock.withLock { _events.append("resume") } }
    func drop(before revision: Int) { lock.withLock { _events.append("drop") } }
    func shutDown() { lock.withLock { _events.append("shutDown") } }
}

final class CrewFakeLine: CrewLine, @unchecked Sendable {
    var onMessage: (@Sendable (LiveMessage) -> Void)?
    var onState: (@Sendable (LiveLine.State) -> Void)?
    var onSpeech: (@Sendable (Bool) -> Void)?
    var onLoudness: (@Sendable (Double) -> Void)?
    var onSeconds: (@Sendable (Double, Bool) -> Void)?
    var onNotice: (@Sendable (String) -> Void)?
    var sensitivity = 0.9
    var isMuted = false

    private let lock = NSLock()
    private var _sent: [JSON] = []
    private var _openCount = 0
    private var _closeCount = 0
    private var _shownFrames: [(CVPixelBuffer?, Double)] = []
    var openGate: CrewTestGate?
    var openFailure: Error?
    var closeSeconds: [(Double, Bool)] = []
    var sent: [JSON] { lock.withLock { _sent } }
    var openCount: Int { lock.withLock { _openCount } }
    var closeCount: Int { lock.withLock { _closeCount } }
    var shownFrames: [(CVPixelBuffer?, Double)] { lock.withLock { _shownFrames } }
    var config: JSON?

    func open(_ config: JSON) async throws {
        lock.withLock { _openCount += 1 }
        self.config = config
        onState?(.connecting)
        if let openGate { await openGate.wait() }
        if let openFailure {
            onState?(.failed(openFailure.localizedDescription))
            throw openFailure
        }
        onState?(.live)
    }

    func close() async {
        if let openGate { await openGate.release() }
        lock.withLock { _closeCount += 1 }
        for (seconds, video) in closeSeconds { onSeconds?(seconds, video) }
    }

    func send(_ command: JSON) { lock.withLock { _sent.append(command) } }
    func show(_ frame: CVPixelBuffer?, at time: Double) {
        lock.withLock { _shownFrames.append((frame, time)) }
    }
    func message(_ event: LiveEvent, id: String? = UUID().uuidString, usageSeconds: Double? = nil, videoSeconds: Double? = nil) {
        onMessage?(LiveMessage(eventID: id, event: event, usageSeconds: usageSeconds, videoSeconds: videoSeconds))
    }
    func state(_ state: LiveLine.State) { onState?(state) }
    func speech(_ talking: Bool) { onSpeech?(talking) }
    func level(_ value: Double) { onLoudness?(value) }
    func notice(_ text: String) { onNotice?(text) }
    func seconds(_ value: Double, video: Bool) { onSeconds?(value, video) }
}

final class CrewFakePack {
    let hands: CrewFakeHands
    let eyes: CrewFakeEyes
    let backstage: CrewFakeBackstage
    let line: CrewFakeLine
    var devices: CrewDevices { CrewDevices(hands: hands, eyes: eyes, backstage: backstage, line: line) }

    init(hands: CrewFakeHands = CrewFakeHands(), eyes: CrewFakeEyes = CrewFakeEyes(),
         backstage: CrewFakeBackstage = CrewFakeBackstage(), line: CrewFakeLine = CrewFakeLine()) {
        self.hands = hands
        self.eyes = eyes
        self.backstage = backstage
        self.line = line
    }
}

@MainActor
private final class CrewPackSequence {
    private let packs: [CrewFakePack]
    private var index = 0
    init(_ packs: [CrewFakePack]) { self.packs = packs }
    func next() -> CrewDevices? {
        guard packs.indices.contains(index) else { return nil }
        defer { index += 1 }
        return packs[index].devices
    }
}

final class CrewSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Double] = []
    var values: [Double] { lock.withLock { _values } }
    func add(_ value: Double) { lock.withLock { _values.append(value) } }
}

@MainActor
final class CrewRig {
    let root: URL
    let model: AppModel
    let store: AppStore
    let crew: Crew
    let packs: [CrewFakePack]
    let displaySamples: CrewSamples
    let loudnessSamples: CrewSamples

    init(preferences: Preferences = Preferences(), packs: [CrewFakePack] = [CrewFakePack()],
         hasKey: Bool = true, permissions: Set<AppPermission> = Set(AppPermission.allCases)) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("limber-crew-\(UUID().uuidString)", isDirectory: true)
        model = AppModel(preferences: preferences)
        model.preferences.hasFinishedOnboarding = true
        store = AppStore(support: root.appendingPathComponent("support", isDirectory: true),
                         logs: root.appendingPathComponent("logs", isDirectory: true))
        self.packs = packs
        let sequence = CrewPackSequence(packs)
        let displaySamples = CrewSamples()
        let loudnessSamples = CrewSamples()
        self.displaySamples = displaySamples
        self.loudnessSamples = loudnessSamples
        crew = Crew(model: model, store: store, devices: { sequence.next() }, hasKey: { hasKey },
                    permissions: { permissions }, display: { hands in displaySamples.add(hands != nil ? 1 : 0) },
                    loudness: { loudnessSamples.add($0) })
    }

    func close() async {
        await crew.close()
        try? FileManager.default.removeItem(at: root)
    }
}
