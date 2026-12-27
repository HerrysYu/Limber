import Foundation

/// 确认卡片上可回答的两种选择。
enum ConfirmationChoice: Equatable {
    case allow, deny
}

/// 一次按下的凭据。问题重开后代数会变，旧鼠标抬起不能回答新问题。
struct ConfirmationPress: Equatable {
    let questionID: Int
    let generation: UInt64
    let choice: ConfirmationChoice
}

/// 只接收同一个问题、同一个按钮上的真实鼠标按下和抬起。
/// 输入由浮窗从 NSEvent/CGEvent 取出，测试可以直接用假输入。
final class ConfirmationSession {
    struct MouseInput {
        let hasCGEvent: Bool
        let isHardwareMouse: Bool
        let userData: Int64

        func isTrusted(ownMark: Int64) -> Bool {
            hasCGEvent && isHardwareMouse && userData != ownMark
        }
    }

    private(set) var questionID: Int?
    private var generation: UInt64 = 0
    private var press: ConfirmationPress?
    private var answer: ((Bool) -> Void)?

    func ask(_ id: Int, answer: @escaping (Bool) -> Void) {
        advanceGeneration()
        questionID = id
        press = nil
        self.answer = answer
    }

    @discardableResult
    func withdraw(questionID id: Int) -> Bool {
        guard questionID == id else { return false }
        invalidate()
        return true
    }

    func cancel() { invalidate() }

    /// 取消未抬起的手势，但保留当前问题，供下一次按下重新开始。
    func cancelPress() { press = nil }

    func begin(questionID id: Int, choice: ConfirmationChoice, input: MouseInput, ownMark: Int64) -> ConfirmationPress? {
        guard questionID == id, input.isTrusted(ownMark: ownMark), press == nil else { return nil }
        advanceGeneration()
        let token = ConfirmationPress(questionID: id, generation: generation, choice: choice)
        press = token
        return token
    }

    /// 只有有效抬起才会调用回调。先清状态，再调用，允许回调里立刻开启下一题。
    @discardableResult
    func end(_ token: ConfirmationPress, over choice: ConfirmationChoice, insideButton: Bool,
             input: MouseInput, ownMark: Int64) -> Bool {
        guard press == token else { return false }
        press = nil
        guard questionID == token.questionID, generation == token.generation,
              choice == token.choice, insideButton, input.isTrusted(ownMark: ownMark),
              let answer else { return false }

        invalidate()
        answer(token.choice == .allow)
        return true
    }

    private func invalidate() {
        advanceGeneration()
        questionID = nil
        press = nil
        answer = nil
    }

    private func advanceGeneration() { generation &+= 1 }
}
