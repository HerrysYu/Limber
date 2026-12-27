import Foundation
import LimberCore
import LimberOperator
import LimberVoice

enum CrewEvent: Sendable {
    case message(LiveMessage)
    case state(LiveLine.State)
    case speech(Bool)
    case loudness(Double)
    case notice(String)
    case yielded(Bool)
    case halt(String)
    case carryOn
    case typed(String)
    case answer(Int, Bool)
    case preferences(Preferences, updateBackend: Bool)
    case broken(String)
}

@MainActor
final class CrewSession {
    let id: UInt64
    let devices: CrewDevices
    let gate: CrewCallbackGate
    let events: CrewEventQueue
    let wire: CrewWire
    let conductor: Conductor
    var lastState: LiveLine.State = .off

    init(id: UInt64, devices: CrewDevices, gate: CrewCallbackGate, events: CrewEventQueue,
         wire: CrewWire, conductor: Conductor) {
        self.id = id
        self.devices = devices
        self.gate = gate
        self.events = events
        self.wire = wire
        self.conductor = conductor
    }
}

final class CrewCallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    var isOpen: Bool { lock.withLock { open } }
    func close() { lock.withLock { open = false } }
}

/// 开始前缓存回调，激活后单消费者按序交给管家。
final class CrewEventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [CrewEvent] = []
    private var handler: (@MainActor @Sendable (CrewEvent) async -> Void)?
    private var isDraining = false

    func append(_ event: CrewEvent) {
        let start = lock.withLock { () -> Bool in
            pending.append(event)
            guard handler != nil, !isDraining else { return false }
            isDraining = true
            return true
        }
        if start { scheduleDrain() }
    }

    /// 会话尚未交付的指令一并作废，停手事件排在后面。
    func halt(_ reason: String) {
        let start = lock.withLock { () -> Bool in
            pending.removeAll { event in
                if case .typed = event { return true }
                return false
            }
            pending.append(.halt(reason))
            guard handler != nil, !isDraining else { return false }
            isDraining = true
            return true
        }
        if start { scheduleDrain() }
    }

    func activate(_ handler: @escaping @MainActor @Sendable (CrewEvent) async -> Void) {
        let start = lock.withLock { () -> Bool in
            self.handler = handler
            guard !pending.isEmpty, !isDraining else { return false }
            isDraining = true
            return true
        }
        if start { scheduleDrain() }
    }

    private func scheduleDrain() {
        Task { @MainActor [weak self] in await self?.drain() }
    }

    @MainActor
    private func drain() async {
        while true {
            let next = lock.withLock { () -> (CrewEvent, (@MainActor @Sendable (CrewEvent) async -> Void))? in
                guard let handler, !pending.isEmpty else {
                    isDraining = false
                    return nil
                }
                return (pending.removeFirst(), handler)
            }
            guard let (event, handler) = next else { return }
            await handler(event)
        }
    }
}

final class CrewWire: Wire, @unchecked Sendable {
    private let line: any CrewLine
    private let store: AppStore

    init(line: any CrewLine, store: AppStore) {
        self.line = line
        self.store = store
    }

    func send(_ command: JSON) {
        store.recordPictures(in: command)
        line.send(command)
    }
}
