import AppKit

/// 自己要退出时都走这里，不直接调 `terminate`。
/// 退出要等收尾，收尾排在主队列上。人要是正站在主队列的任务里（收到信号、`Task` 里），
/// 直接退就成了自己等自己，永远退不掉。换到运行循环里再退，主队列才空得出来。
enum Leaving {
    static func now() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
