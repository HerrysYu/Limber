import AppKit
import LimberCore
import os

/// 借用剪贴板：放进我们的文字，等对方读走，再把用户的东西还回去。
public protocol ClipboardLender: Sendable {
    /// 先把用户的东西存好。可能要读很大的图，所以提前做，别等到要按 ⌘V 的时候。
    func save() async
    func lend(_ text: String) async
    /// 对方读走了就返回 true，等不到返回 false。
    func waitUntilRead(within seconds: Double) async -> Bool
    /// 过一会儿还回去。中途又要贴，这次就不算数。
    func giveBack(after seconds: Double)
}

/// 真的剪贴板。
///
/// 文字是懒给的：对方来读的那一刻系统才来要，所以知道它什么时候读走了，不用死等。
public final class Clipboard: NSObject, ClipboardLender, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let board: NSPasteboard
    private let queue = DispatchQueue(label: "limber.clipboard", qos: .userInitiated)

    // 只在 `queue` 上碰。
    private var saved: [[(NSPasteboard.PasteboardType, Data)]] = []
    private var savedAt = -1
    /// 我们写进去之后的计数。对不上就说明别人改过，不能再还原。
    private var ourCount: Int?
    private var turn = 0

    private struct Shared {
        var text = ""
        var wasRead = false
        var waiter: CheckedContinuation<Bool, Never>?
        var serial = 0
    }
    private let shared = OSAllocatedUnfairLock(uncheckedState: Shared())

    public init(_ board: NSPasteboard = .general) { self.board = board }

    /// 剪贴板工具看到它就不会记下来。
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    public func save() async {
        await withCheckedContinuation { k in queue.async { self.saveNow(); k.resume() } }
    }

    public func lend(_ text: String) async {
        await withCheckedContinuation { k in queue.async { self.lendNow(text); k.resume() } }
    }

    private func saveNow() {
        let count = board.changeCount
        // 上一次借的还没还，用户的东西还在我们手上，别把自己的文字当成他的存下来。
        guard count != ourCount, count != savedAt else { return }
        saved = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
        savedAt = count
        ourCount = nil
    }

    private func lendNow(_ text: String) {
        saveNow()
        turn += 1
        shared.withLockUnchecked { s in
            s.text = text
            s.wasRead = false
        }
        // 只放在这台机器上，不同步到用户的手机。
        board.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.string])
        item.setData(Data(), forType: Self.transient)
        board.writeObjects([item])
        ourCount = board.changeCount
    }

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let (text, waiter) = shared.withLockUnchecked { s -> (String, CheckedContinuation<Bool, Never>?) in
            defer { s.waiter = nil }
            s.wasRead = true
            return (s.text, s.waiter)
        }
        item.setString(text, forType: type)
        waiter?.resume(returning: true)
    }

    public func waitUntilRead(within seconds: Double) async -> Bool {
        await withCheckedContinuation { k in
            let serial = shared.withLockUnchecked { s -> Int? in
                if s.wasRead { return nil }
                s.serial += 1
                s.waiter = k
                return s.serial
            }
            guard let serial else { return k.resume(returning: true) }
            queue.asyncAfter(deadline: .now() + seconds) {
                let late = self.shared.withLockUnchecked { s -> CheckedContinuation<Bool, Never>? in
                    guard s.serial == serial else { return nil }
                    defer { s.waiter = nil }
                    return s.waiter
                }
                late?.resume(returning: false)
            }
        }
    }

    public func giveBack(after seconds: Double) {
        queue.async {
            let mine = self.turn
            let back = {
                guard mine == self.turn, let ours = self.ourCount else { return }
                self.ourCount = nil
                // 中途别人写过新东西，就留着新的。
                guard self.board.changeCount == ours else { return }
                self.board.clearContents()
                let items = self.saved.map { types -> NSPasteboardItem in
                    let item = NSPasteboardItem()
                    for (t, d) in types { item.setData(d, forType: t) }
                    return item
                }
                if !items.isEmpty { self.board.writeObjects(items) }
                self.saved = []
                self.savedAt = -1
            }
            if seconds > 0 { self.queue.asyncAfter(deadline: .now() + seconds, execute: back) } else { back() }
        }
    }
}
