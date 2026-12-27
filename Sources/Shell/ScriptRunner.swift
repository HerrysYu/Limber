import Darwin
import Foundation
import LimberCore
import LimberOperator

/// 幕后：跑终端命令和 Python。拿到就跑，跑的时候随时停得下来。
///
/// 命令每次起一个新的 zsh；Python 留一个常驻的，变量能接着用，也省掉每次启动的几十毫秒。
/// 所有状态只在 `queue` 上碰，队列里从不干等。
public final class ScriptRunner: Backstage, @unchecked Sendable {

    public struct Setting: Sendable {
        /// 最多跑多久。冻住的时间不算。
        public var limit = 600.0
        /// 请它停之后等多久，还不停就硬杀。
        public var grace = 0.3
        public var home = NSHomeDirectory()
        /// 用哪个 Python，不填就自己找。
        public var python: String?
        public init() {}
    }

    /// 正在跑的，或者等着跑的这一段。
    private final class Job {
        let script: Script
        let revision: Int
        let number: Int
        var reply: CheckedContinuation<ScriptOutcome, Never>?
        var tank = OutputTank()
        var began = 0.0
        var isRunning = false
        /// 用掉了多少时间，不含冻住的。
        var used = 0.0
        var runningSince: Double?
        /// 终端命令自己的进程。Python 用常驻的那个。
        var shell: pid_t?

        init(_ script: Script, _ revision: Int, _ number: Int, _ reply: CheckedContinuation<ScriptOutcome, Never>) {
            self.script = script
            self.revision = revision
            self.number = number
            self.reply = reply
        }
    }

    /// 常驻的 Python。
    private final class House {
        let pid: pid_t
        let ask: Channel, tell: Channel, output: Channel
        var sources: [DispatchSourceProtocol] = []
        /// 正在跑第几段。空的就是闲着。
        var busy: Int?
        /// 报信只收到半行时先存着。
        var partial = Data()

        init(pid: pid_t, ask: Channel, tell: Channel, output: Channel) {
            self.pid = pid
            self.ask = ask
            self.tell = tell
            self.output = output
        }
    }

    private let queue = DispatchQueue(label: "limber.shell", qos: .userInitiated)
    private let setting: Setting
    private let environment: [String: String]
    private var oldest = 0
    private var isPaused = false
    private var counter = 0
    private var job: Job?
    private var clock: DispatchSourceTimer?
    private var house: House?
    /// Python 重开过，还没告诉过模型。
    private var forgot = false

    public init(setting: Setting = Setting()) {
        self.setting = setting
        environment = Self.environment(home: setting.home)
    }

    // MARK: 对外

    public func run(_ script: Script, revision: Int) async -> ScriptOutcome {
        await withCheckedContinuation { k in
            queue.async { [self] in
                guard revision >= oldest else { return k.resume(returning: .cancelled) }
                guard job == nil else { return k.resume(returning: .unavailable("上一段还没跑完。")) }
                counter += 1
                job = Job(script, revision, counter, k)
                begin()
            }
        }
    }

    /// 用户开口了，先冻在原地。
    public func pause() {
        queue.async { [self] in
            guard !isPaused else { return }
            isPaused = true
            guard let job, job.isRunning, let group = group(of: job) else { return }
            Spawn.signal(group, SIGSTOP)
            stopClock(job)
        }
    }

    public func resume() {
        queue.async { [self] in
            guard isPaused else { return }
            isPaused = false
            guard let job else { return }
            guard job.isRunning, let group = group(of: job) else { return begin() }
            Spawn.signal(group, SIGCONT)
            startClock(job)
        }
    }

    public func drop(before revision: Int) {
        queue.async { [self] in
            oldest = max(oldest, revision)
            guard let job, job.revision < oldest else { return }
            if job.isRunning { stop(job) }
            finish(job, .cancelled)
        }
    }

    /// 先把 Python 开好，第一次用就不用等它启动。
    public func warmUp() {
        queue.async { [self] in if house == nil { _ = try? openHouse() } }
    }

    /// 收工，什么都不留。
    public func shutDown() {
        queue.sync {
            if let job {
                if let pid = job.shell { Spawn.signal(pid, SIGKILL) }
                finish(job, .cancelled)
            }
            if let house { Spawn.signal(house.pid, SIGKILL) }
        }
    }

    // MARK: 开始和结束

    private func begin() {
        guard let job, !job.isRunning, !isPaused else { return }
        job.began = now()
        do {
            switch job.script.language {
            case .terminal:
                try startShell(job)
            case .python:
                // 上一段被打断了还没收住，等它；收住或者被杀了会再来叫。
                guard house?.busy == nil else { return }
                guard let house = try house ?? openHouse() else {
                    return finish(job, .unavailable("这台 Mac 上没有 Python 3，改用 terminal。"))
                }
                try send(job, to: house)
            }
        } catch {
            return finish(job, .unavailable("跑不起来：\(String(cString: strerror((error as? Spawn.Failed)?.code ?? 0)))。"))
        }
        job.isRunning = true
        startClock(job)
    }

    private func finish(_ job: Job, _ outcome: ScriptOutcome) {
        guard self.job === job else { return }
        self.job = nil
        stopClock(job)
        job.reply?.resume(returning: outcome)
        job.reply = nil
    }

    private func report(_ job: Job, status: Int32) -> ScriptReport {
        defer { if job.script.language == .python { forgot = false } }
        return ScriptReport(output: job.tank.text, status: status, milliseconds: Int(((now() - job.began) * 1000).rounded()),
                            forgot: job.script.language == .python && forgot)
    }

    private func group(of job: Job) -> pid_t? { job.script.language == .terminal ? job.shell : house?.pid }

    /// 请它停，过一会儿还不停就硬杀。冻着的进程收不到信号，所以要先放开。
    private func stop(_ job: Job) {
        guard let group = group(of: job) else { return }
        let isPython = job.script.language == .python
        Spawn.signal(group, isPython ? SIGINT : SIGTERM)
        Spawn.signal(group, SIGCONT)
        let number = job.number
        queue.asyncAfter(deadline: .now() + setting.grace) { [self] in
            if !isPython { return Spawn.signal(group, SIGKILL) }
            // Python 打断之后变量还在，能不杀就不杀。
            if let house, house.pid == group, house.busy == number { Spawn.signal(group, SIGKILL) }
        }
    }

    private func startClock(_ job: Job) {
        job.runningSince = now()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + max(0, setting.limit - job.used))
        t.setEventHandler { [weak self, weak job] in
            guard let self, let job, self.job === job else { return }
            // 停之前先把已经出来的读完。
            self.drain(job)
            self.stop(job)
            self.finish(job, .timedOut(self.report(job, status: 128 + SIGTERM)))
        }
        t.resume()
        clock = t
    }

    private func stopClock(_ job: Job) {
        if let s = job.runningSince { job.used += now() - s }
        job.runningSince = nil
        clock?.cancel()
        clock = nil
    }

    private func drain(_ job: Job) {
        if job.script.language == .python { _ = house?.output.drain { job.tank.add($0) } } else { shellOutput?.drainInto(job) }
    }

    // MARK: 终端命令

    private final class ShellOutput {
        let channel: Channel
        init(_ c: Channel) { channel = c }
        func drainInto(_ job: Job) { _ = channel.drain { job.tank.add($0) } }
    }

    private var shellOutput: ShellOutput?

    private func startShell(_ job: Job) throws {
        let output = try Channel()
        let nothing = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer { close(nothing) }
        let pid = try Spawn.start("/bin/zsh", ["-f", "-c", job.script.code], environment: environment, folder: setting.home,
                                  files: [0: nothing, 1: output.writing, 2: output.writing])
        output.closeWriting()
        output.readWithoutWaiting()
        job.shell = pid
        let box = ShellOutput(output)
        shellOutput = box

        let reader = DispatchSource.makeReadSource(fileDescriptor: output.reading, queue: queue)
        reader.setEventHandler { [weak self, weak reader] in
            let open = output.drain { bytes in if self?.job === job { job.tank.add(bytes) } }
            if !open { reader?.cancel() }
        }
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [self] in
            let status = Spawn.reap(pid)
            exit.cancel()
            // 命令自己退了就算完。它放到后台的程序接着跑，和在终端里一样，只是输出不再收。
            if self.job === job { box.drainInto(job) }
            reader.cancel()
            if shellOutput === box { shellOutput = nil }
            finish(job, .finished(report(job, status: status)))
        }
        // 都取消了才关管子，免得读到一个已经关掉、又被别人用上的编号。
        reader.setCancelHandler { output.closeReading() }
        reader.resume()
        exit.resume()
    }

    // MARK: 常驻的 Python

    private func openHouse() throws -> House? {
        guard let path = setting.python ?? Self.findPython() else { return nil }
        let ask = try Channel(), tell = try Channel(), output = try Channel()
        let nothing = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer { close(nothing) }
        let pid = try Spawn.start(path, ["-u", "-c", PythonDriver.source], environment: environment, folder: setting.home,
                                  files: [0: nothing, 1: output.writing, 2: output.writing, 3: ask.reading, 4: tell.writing])
        ask.closeReading()
        tell.closeWriting()
        output.closeWriting()
        output.readWithoutWaiting()
        tell.readWithoutWaiting()
        let h = House(pid: pid, ask: ask, tell: tell, output: output)
        house = h

        let printed = DispatchSource.makeReadSource(fileDescriptor: output.reading, queue: queue)
        printed.setEventHandler { [weak self, weak h, weak printed] in
            guard let self, let h else { return }
            if !self.collect(h) { printed?.cancel() }
        }
        let told = DispatchSource.makeReadSource(fileDescriptor: tell.reading, queue: queue)
        told.setEventHandler { [weak self, weak h, weak told] in
            guard let self, let h else { return }
            if !self.listen(h) { told?.cancel() }
        }
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [self] in
            exit.cancel()
            moveOut(h, status: Spawn.reap(pid))
        }
        printed.setCancelHandler { output.closeReading() }
        told.setCancelHandler { tell.closeReading() }
        h.sources = [printed, told]
        [printed, told].forEach { $0.resume() }
        exit.resume()
        return h
    }

    private func send(_ job: Job, to h: House) throws {
        let code = Data(job.script.code.utf8)
        var packet = Data("\(job.number) \(code.count)\n".utf8)
        packet.append(code)
        // 它闲着的时候就在等代码，写多长都收得走。
        try packet.withUnsafeBytes { bytes in
            var rest = bytes[...]
            while !rest.isEmpty {
                let n = write(h.ask.writing, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw Spawn.Failed(code: errno) }
                rest = rest.dropFirst(n)
            }
        }
        h.busy = job.number
    }

    /// 收它打印的东西。没有正在跑的就扔掉，多半是上一段留下的线程在说话。
    private func collect(_ h: House) -> Bool {
        h.output.drain { bytes in
            if let job, job.isRunning, job.number == h.busy { job.tank.add(bytes) }
        }
    }

    /// 听它报信：第几段跑完了，成没成。
    private func listen(_ h: House) -> Bool {
        let open = h.tell.drain { h.partial.append(contentsOf: $0) }
        while let end = h.partial.firstIndex(of: 10) {
            let words = String(decoding: h.partial[h.partial.startIndex..<end], as: UTF8.self).split(separator: " ")
            h.partial = Data(h.partial[(end + 1)...])
            guard words.count == 2, let number = Int(words[0]), let status = Int32(words[1]), number == h.busy else { continue }
            _ = collect(h)
            h.busy = nil
            if let job, job.number == number, job.isRunning {
                finish(job, .finished(report(job, status: status)))
            } else {
                // 刚收住的是被撤掉的那一段，后面等着的可以开始了。
                begin()
            }
        }
        return open
    }

    /// Python 没了：自己退的，或者打断不了被杀的。
    private func moveOut(_ h: House, status: Int32) {
        _ = collect(h)
        h.sources.forEach { $0.cancel() }
        let wasBusy = h.busy
        h.busy = nil
        if house === h { house = nil }
        forgot = true
        if let job, job.isRunning, job.script.language == .python, job.number == wasBusy {
            finish(job, .finished(report(job, status: status)))
        } else {
            begin()
        }
    }

    // MARK: 环境

    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    /// 只给用得着的几样，我们自己的环境不往下传。
    static func environment(home: String) -> [String: String] {
        let mine = ProcessInfo.processInfo.environment
        let own = ["\(home)/.local/bin", "\(home)/bin", "\(home)/.cargo/bin", "\(home)/.pyenv/shims"]
        let folders = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            + own.filter { FileManager.default.fileExists(atPath: $0) }
        var e = [
            "HOME": home, "USER": NSUserName(), "LOGNAME": NSUserName(), "SHELL": "/bin/zsh",
            "PATH": folders.joined(separator: ":"), "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory(),
            // 没有人在看，也没有人能回答：不要颜色，不要翻页，不要停下来问。
            "TERM": "dumb", "NO_COLOR": "1", "PAGER": "cat", "GIT_PAGER": "cat", "GIT_TERMINAL_PROMPT": "0", "NONINTERACTIVE": "1",
            "PYTHONUTF8": "1", "MPLBACKEND": "Agg"
        ]
        e["SSH_AUTH_SOCK"] = mine["SSH_AUTH_SOCK"]
        return e
    }

    /// `/usr/bin/python3` 只是个壳：没装开发工具时，一碰它就会弹窗让用户去装。所以只认真的在的。
    static func findPython() -> String? {
        ["/opt/homebrew/bin/python3", "/usr/local/bin/python3",
         "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
         "/Library/Developer/CommandLineTools/usr/bin/python3",
         "/Applications/Xcode.app/Contents/Developer/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
