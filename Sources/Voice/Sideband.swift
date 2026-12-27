import Foundation
import LimberCore

/// 一条连接只跑一个发送循环；断开时保留队首，重连后再发。
final class SidebandWriter: @unchecked Sendable {
    private struct Pending {
        let id: UInt64
        let command: JSON
    }

    private struct Attempt {
        let item: Pending
        let socket: any LiveSocket
        let generation: UInt64
    }

    private let lock = NSLock()
    private var socket: (any LiveSocket)?
    private var generation: UInt64 = 0
    private var nextID: UInt64 = 0
    private var queue: [Pending] = []
    private var pumping = false
    private var stopped = false
    private let onFailure: @Sendable (any LiveSocket) -> Void

    init(onFailure: @escaping @Sendable (any LiveSocket) -> Void) {
        self.onFailure = onFailure
    }

    var isConnected: Bool { lock.withLock { socket != nil && !stopped } }

    /// 入队只拿锁和复制 JSON，不等网络。
    func enqueue(_ command: JSON) {
        let start = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            nextID &+= 1
            queue.append(Pending(id: nextID, command: command))
            return startPumpLocked()
        }
        if start { Task { await pump() } }
    }

    func attach(_ socket: any LiveSocket) {
        let result = lock.withLock { () -> (Bool, Bool) in
            guard !stopped else { return (false, false) }
            self.socket = socket
            generation &+= 1
            return (true, startPumpLocked())
        }
        guard result.0 else { socket.cancel(); return }
        if result.1 { Task { await pump() } }
    }

    /// 只有当前连接能断开自己；旧 receive task 不会拆掉新连接。
    func disconnect(_ socket: (any LiveSocket)? = nil) {
        lock.withLock {
            if let socket, let current = self.socket, current !== socket { return }
            guard self.socket != nil else { return }
            self.socket = nil
            generation &+= 1
        }
    }

    func stop() {
        let old = lock.withLock { () -> (any LiveSocket)? in
            guard !stopped else { return nil }
            stopped = true
            generation &+= 1
            queue.removeAll()
            defer { socket = nil }
            return socket
        }
        old?.cancel()
    }

    private func startPumpLocked() -> Bool {
        guard !stopped, !pumping, socket != nil, !queue.isEmpty else { return false }
        pumping = true
        return true
    }

    private func nextAttempt() -> Attempt? {
        lock.withLock {
            guard !stopped, let socket, let item = queue.first else {
                pumping = false
                return nil
            }
            return Attempt(item: item, socket: socket, generation: generation)
        }
    }

    private func pump() async {
        while let attempt = nextAttempt() {
            do {
                try await attempt.socket.send(attempt.item.command.text)
                lock.withLock {
                    guard !stopped, queue.first?.id == attempt.item.id else { return }
                    queue.removeFirst()
                }
            } catch {
                let failed = lock.withLock { () -> Bool in
                    guard !stopped else { return false }
                    guard generation == attempt.generation,
                          let current = socket, current === attempt.socket else {
                        return false
                    }
                    socket = nil
                    generation &+= 1
                    return true
                }
                attempt.socket.cancel()
                if failed { onFailure(attempt.socket) }
            }
        }
    }
}
