import CoreAudio
import Foundation
import QuartzCore

enum VoiceActivityEvent: Sendable {
    case systemAvailable(Bool)
    case speech(Bool)
}

protocol VoiceActivityDevice: AnyObject, Sendable {
    func start(events: @escaping @Sendable (VoiceActivityEvent) -> Void)
    func refresh()
    func stop()
}

final class MacSpeechMonitor: SpeechMonitor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "limber.voice.speech-monitor")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let lifecycle = NSRecursiveLock()
    private let device: VoiceActivityDevice
    private let clock: @Sendable () -> Double
    private var gate = SpeechGate()
    private var gateTimer: DispatchSourceTimer?
    private var loudnessTimer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var active = false
    private var localLevel = 0.0
    private var speechHandler: (@Sendable (Bool) -> Void)?
    private var loudnessHandler: (@Sendable (Double) -> Void)?

    init(device: VoiceActivityDevice = CoreAudioVoiceActivityDevice(), clock: @escaping @Sendable () -> Double = { CACurrentMediaTime() }) {
        self.device = device
        self.clock = clock
        queue.setSpecific(key: queueKey, value: true)
    }

    func start(
        sensitivity: Double,
        muted: Bool,
        speech: @escaping @Sendable (Bool) -> Void,
        loudness: @escaping @Sendable (Double) -> Void
    ) {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        stop()

        let token = sync { () -> UInt64 in
            generation &+= 1
            active = true
            gate.reset()
            _ = gate.adjust(sensitivity: sensitivity, muted: muted, at: clock())
            localLevel = 0
            speechHandler = speech
            loudnessHandler = loudness
            startTimerLocked(generation: generation)
            return generation
        }
        device.start { [weak self] event in self?.receive(event, generation: token) }
    }

    func levels(_ local: Double, _ remote: Double) {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            let local = self.normalized(local)
            self.localLevel = self.gate.muted ? 0 : local
            self.emit(self.gate.levels(local: local, remote: remote, at: self.clock()))
        }
    }

    func adjust(sensitivity: Double, muted: Bool) {
        let refresh = sync { () -> Bool in
            guard active else { return false }
            let wasMuted = gate.muted
            emit(gate.adjust(sensitivity: sensitivity, muted: muted, at: clock()))
            if muted { localLevel = 0 }
            return wasMuted && !muted && gate.usesSystemVAD
        }
        if refresh { device.refresh() }
    }

    func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let shouldStopDevice = sync { () -> Bool in
            guard active else { return false }
            if gate.speaking { speechHandler?(false) }
            active = false
            generation &+= 1
            gateTimer?.setEventHandler {}
            gateTimer?.cancel()
            gateTimer = nil
            loudnessTimer?.setEventHandler {}
            loudnessTimer?.cancel()
            loudnessTimer = nil
            gate.reset()
            localLevel = 0
            speechHandler = nil
            loudnessHandler = nil
            return true
        }
        if shouldStopDevice { device.stop() }
    }

    private func receive(_ event: VoiceActivityEvent, generation token: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.active, self.generation == token else { return }
            switch event {
            case .systemAvailable(let available):
                self.emit(self.gate.setSystemVAD(available, at: self.clock()))
            case .speech(let isSpeaking):
                self.emit(self.gate.systemEdge(isSpeaking, at: self.clock()))
            }
        }
    }

    private func startTimerLocked(generation token: UInt64) {
        let gateTimer = DispatchSource.makeTimerSource(queue: queue)
        gateTimer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
        gateTimer.setEventHandler { [weak self] in
            guard let self, self.active, self.generation == token else { return }
            self.emit(self.gate.tick(at: self.clock()))
        }
        gateTimer.resume()
        self.gateTimer = gateTimer

        let loudnessTimer = DispatchSource.makeTimerSource(queue: queue)
        loudnessTimer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        loudnessTimer.setEventHandler { [weak self] in
            guard let self, self.active, self.generation == token else { return }
            self.loudnessHandler?(self.gate.muted ? 0 : self.localLevel)
        }
        loudnessTimer.resume()
        self.loudnessTimer = loudnessTimer
    }

    private func emit(_ state: Bool?) {
        guard let state else { return }
        speechHandler?(state)
    }

    private func normalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    private func sync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return body() }
        return queue.sync(execute: body)
    }
}

/// 管理默认输入设备的 VAD 开关和监听；停下或换设备时恢复自己改过的值。
final class CoreAudioVoiceActivityDevice: VoiceActivityDevice, @unchecked Sendable {
    private let queue = DispatchQueue(label: "limber.voice.core-audio-vad")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var running = false
    private var events: (@Sendable (VoiceActivityEvent) -> Void)?
    private var defaultListener: AudioObjectPropertyListenerBlock?
    private var stateListener: AudioObjectPropertyListenerBlock?
    private var deviceID: AudioObjectID?
    private var originalEnable: UInt32?
    private var enableScope: AudioObjectPropertyScope?
    private var stateScope: AudioObjectPropertyScope?
    private var changedEnable = false
    private var available = false

    init() { queue.setSpecific(key: queueKey, value: true) }

    func start(events: @escaping @Sendable (VoiceActivityEvent) -> Void) {
        sync {
            guard !running else { return }
            running = true
            self.events = events
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.sync { _ = self?.bindDefaultInput() }
            }
            defaultListener = listener
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr else {
                running = false
                self.events = nil
                defaultListener = nil
                events(.systemAvailable(false))
                return
            }
            _ = bindDefaultInput()
        }
    }

    func stop() {
        sync {
            guard running else { return }
            running = false
            if let listener = defaultListener {
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultInputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            }
            defaultListener = nil
            unbindDevice()
            events = nil
            available = false
        }
    }

    func refresh() {
        sync {
            guard running, available, let deviceID else { return }
            var address = inputAddress(kAudioDevicePropertyVoiceActivityDetectionState, scope: stateScope ?? kAudioObjectPropertyScopeInput)
            guard let state = readUInt32(deviceID, address: &address) else {
                unbindDevice()
                setAvailable(false)
                return
            }
            events?(.speech(state != 0))
        }
    }

    @discardableResult
    private func bindDefaultInput() -> Bool {
        guard running else { return false }
        guard let next = defaultInputID() else {
            unbindDevice()
            setAvailable(false)
            return false
        }
        if deviceID == next { return available }
        if available { setAvailable(false) }
        unbindDevice()

        guard let enableScope = propertyScope(next, selector: kAudioDevicePropertyVoiceActivityDetectionEnable),
              let stateScope = propertyScope(next, selector: kAudioDevicePropertyVoiceActivityDetectionState) else {
            setAvailable(false)
            return false
        }
        var enableAddress = inputAddress(kAudioDevicePropertyVoiceActivityDetectionEnable, scope: enableScope)
        var stateAddress = inputAddress(kAudioDevicePropertyVoiceActivityDetectionState, scope: stateScope)
        guard let oldValue = readUInt32(next, address: &enableAddress) else {
            setAvailable(false)
            return false
        }

        var changed = false
        if oldValue == 0 {
            var settable = DarwinBoolean(false)
            guard AudioObjectIsPropertySettable(next, &enableAddress, &settable) == noErr, settable.boolValue else {
                setAvailable(false)
                return false
            }
            var enabled: UInt32 = 1
            guard writeUInt32(next, address: &enableAddress, value: &enabled) else {
                setAvailable(false)
                return false
            }
            changed = true
        }

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.sync {
                var address = self.inputAddress(kAudioDevicePropertyVoiceActivityDetectionState, scope: stateScope)
                guard self.running, self.deviceID == next else { return }
                guard let state = self.readUInt32(next, address: &address) else {
                    self.unbindDevice()
                    self.setAvailable(false)
                    return
                }
                self.events?(.speech(state != 0))
            }
        }
        guard AudioObjectAddPropertyListenerBlock(next, &stateAddress, queue, listener) == noErr else {
            if changed { restoreEnable(next, value: oldValue, address: &enableAddress) }
            setAvailable(false)
            return false
        }

        guard let initialState = readUInt32(next, address: &stateAddress) else {
            _ = AudioObjectRemovePropertyListenerBlock(next, &stateAddress, queue, listener)
            if changed { restoreEnable(next, value: oldValue, address: &enableAddress) }
            setAvailable(false)
            return false
        }
        deviceID = next
        originalEnable = oldValue
        self.enableScope = enableScope
        self.stateScope = stateScope
        changedEnable = changed
        stateListener = listener
        setAvailable(true)
        events?(.speech(initialState != 0))
        return true
    }

    private func unbindDevice() {
        guard let deviceID else { return }
        if let listener = stateListener {
            var address = inputAddress(kAudioDevicePropertyVoiceActivityDetectionState, scope: stateScope ?? kAudioObjectPropertyScopeInput)
            _ = AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, listener)
        }
        if changedEnable, let originalEnable {
            var address = inputAddress(kAudioDevicePropertyVoiceActivityDetectionEnable, scope: enableScope ?? kAudioObjectPropertyScopeInput)
            if readUInt32(deviceID, address: &address) == 1 { restoreEnable(deviceID, value: originalEnable, address: &address) }
        }
        self.deviceID = nil
        originalEnable = nil
        enableScope = nil
        stateScope = nil
        changedEnable = false
        stateListener = nil
    }

    private func setAvailable(_ value: Bool) {
        guard available != value else { return }
        available = value
        events?(.systemAvailable(value))
    }

    private func defaultInputID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &value) == noErr,
              value != kAudioObjectUnknown else { return nil }
        return value
    }

    private func readUInt32(_ object: AudioObjectID, address: inout AudioObjectPropertyAddress) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func writeUInt32(_ object: AudioObjectID, address: inout AudioObjectPropertyAddress, value: inout UInt32) -> Bool {
        AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    private func restoreEnable(_ object: AudioObjectID, value: UInt32, address: inout AudioObjectPropertyAddress) {
        var value = value
        _ = writeUInt32(object, address: &address, value: &value)
    }

    private func propertyScope(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> AudioObjectPropertyScope? {
        for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeGlobal] {
            var address = inputAddress(selector, scope: scope)
            if AudioObjectHasProperty(object, &address) { return scope }
        }
        return nil
    }

    private func inputAddress(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeInput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func sync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return body() }
        return queue.sync(execute: body)
    }
}
