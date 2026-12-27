import Foundation

/// 等面板关闭并确认原应用回到前台后，才交出菜单指令。
struct InstructionHandoff {
    struct Ticket: Equatable {
        var id: UInt64
        var text: String
        var originPID: Int32
    }

    private(set) var ticket: Ticket?
    private(set) var isPopoverClosed = false
    private(set) var isRestoreRequested = false
    private var nextID: UInt64 = 0

    mutating func begin(_ text: String, originPID: Int32) -> Ticket {
        nextID &+= 1
        let ticket = Ticket(id: nextID, text: text, originPID: originPID)
        self.ticket = ticket
        isPopoverClosed = false
        isRestoreRequested = false
        return ticket
    }

    mutating func popoverDidClose(_ id: UInt64) -> Bool {
        guard ticket?.id == id, !isPopoverClosed else { return false }
        isPopoverClosed = true
        return true
    }

    mutating func requestRestore(_ id: UInt64) -> Bool {
        guard ticket?.id == id, isPopoverClosed else { return false }
        isRestoreRequested = true
        return true
    }

    mutating func applicationDidActivate(_ pid: Int32) -> String? {
        guard let ticket, isPopoverClosed, isRestoreRequested, ticket.originPID == pid else { return nil }
        clear()
        return ticket.text
    }

    mutating func fail(_ id: UInt64) -> Bool {
        guard ticket?.id == id else { return false }
        clear()
        return true
    }

    mutating func cancel() { clear() }

    private mutating func clear() {
        ticket = nil
        isPopoverClosed = false
        isRestoreRequested = false
    }
}
