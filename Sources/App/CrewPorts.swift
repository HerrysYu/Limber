import CoreVideo
import Foundation
import LimberBody
import LimberCore
import LimberOperator
import LimberPerception
import LimberShell
import LimberVoice

/// 桌面实现的窄接口，测试可换成假设备。
protocol CrewHands: AnyObject, Hands {
    var onYield: @Sendable (Bool) -> Void { get set }
    var onHalt: @Sendable () -> Void { get set }
    @discardableResult func start() -> Bool
    func stop()
    func set(tuning: MotionTuning, patience: Double)
}

protocol CrewEyes: AnyObject, Eyes {
    var onFrame: (@Sendable (CVPixelBuffer?, Double) -> Void)? { get set }
    var onBroken: (@Sendable (String) -> Void)? { get set }
    func start() async throws
    func stop() async
}

protocol CrewBackstage: AnyObject, Backstage {
    func shutDown()
}

protocol CrewLine: AnyObject, Wire {
    var onMessage: (@Sendable (LiveMessage) -> Void)? { get set }
    var onState: (@Sendable (LiveLine.State) -> Void)? { get set }
    var onSpeech: (@Sendable (Bool) -> Void)? { get set }
    var onLoudness: (@Sendable (Double) -> Void)? { get set }
    var onSeconds: (@Sendable (Double, Bool) -> Void)? { get set }
    var onNotice: (@Sendable (String) -> Void)? { get set }
    var sensitivity: Double { get set }
    var isMuted: Bool { get set }
    func show(_ frame: CVPixelBuffer?, at time: Double)
    func open(_ config: JSON) async throws
    func close() async
}

struct CrewDevices: Sendable {
    let hands: any CrewHands
    let eyes: any CrewEyes
    let backstage: any CrewBackstage
    let line: any CrewLine

    init(hands: any CrewHands, eyes: any CrewEyes, backstage: any CrewBackstage, line: any CrewLine) {
        self.hands = hands
        self.eyes = eyes
        self.backstage = backstage
        self.line = line
    }
}

extension BodyDriver: CrewHands {}
extension EyesOnMac: CrewEyes {}
extension ScriptRunner: CrewBackstage {}
extension LiveLine: CrewLine {}
