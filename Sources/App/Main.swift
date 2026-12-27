import AppKit
import Foundation

/// 只负责 NSApplication 与两种运行时之间的转接。
@main
@MainActor
final class AppMain: NSObject, NSApplicationDelegate {
    private var runtime: AppRuntime?
    private var grabSession: GrabSession?
    private var signals: [DispatchSourceSignal] = []
    private var terminationReply: TerminationReply?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppMain()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSApp.mainMenu == nil { NSApp.mainMenu = ApplicationMenuBuilder.make() }
        installSignalHandlers()
        if CommandLine.arguments.contains("--grab") {
            let session = GrabSession()
            grabSession = session
            session.launch()
        } else {
            let appRuntime = AppRuntime()
            runtime = appRuntime
            appRuntime.launch()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let runtime {
            return beginTermination { await runtime.close() }
        }
        guard let grabSession else { return .terminateNow }
        grabSession.stop()
        return beginTermination { await grabSession.close() }
    }

    private func beginTermination(close: @escaping @MainActor () async -> Void) -> NSApplication.TerminateReply {
        if terminationReply != nil { return .terminateLater }

        let reply = TerminationReply()
        terminationReply = reply
        let deadline = DispatchWorkItem { [weak self, weak reply] in
            MainActor.assumeIsolated {
                guard let self, let reply, !reply.didReply else { return }
                self.runtime?.willTerminate()
                self.grabSession?.stop()
                reply.send(true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: deadline)
        Task { @MainActor [weak reply] in
            await close()
            guard let reply, !reply.didReply else { return }
            deadline.cancel()
            reply.send(true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        runtime?.willTerminate()
        grabSession?.stop()
        for source in signals { source.cancel() }
        signals.removeAll()
    }

    private func installSignalHandlers() {
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                Leaving.now()
            }
            source.resume()
            signals.append(source)
        }
    }
}

@MainActor
private final class TerminationReply {
    private(set) var didReply = false

    func send(_ shouldTerminate: Bool) {
        guard !didReply else { return }
        didReply = true
        NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
    }
}
