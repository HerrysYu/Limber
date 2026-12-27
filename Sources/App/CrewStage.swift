import Foundation
import LimberCore
import LimberOperator

/// 把管家状态按调用顺序送回界面主线程。
final class CrewStage: Stage, @unchecked Sendable {
    private enum Change: Sendable {
        case show(Status)
        case note(TaskNote)
        case ask(Question)
        case withdraw(Int)
    }

    private let accepts: @Sendable () -> Bool
    private let deliver: @MainActor @Sendable (Change) -> Void

    @MainActor
    init(model: AppModel, accepts: @escaping @Sendable () -> Bool) {
        self.accepts = accepts
        deliver = { [weak model] change in
            guard let model else { return }
            switch change {
            case .show(let status): model.status = status
            case .note(let note): model.note = note
            case .ask(let question): model.question = question
            case .withdraw(let id): model.withdraw(questionID: id)
            }
        }
    }

    func show(_ status: Status) { enqueue(.show(status)) }
    func update(note: TaskNote) { enqueue(.note(note)) }
    func ask(_ question: Question) { enqueue(.ask(question)) }
    func withdraw(questionID: Int) { enqueue(.withdraw(questionID)) }

    private func enqueue(_ change: Change) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard self.accepts() else { return }
                self.deliver(change)
            }
        }
    }
}
