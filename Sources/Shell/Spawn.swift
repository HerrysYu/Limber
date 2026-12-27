import Darwin
import Foundation

/// 起一个子进程。
///
/// 不用 `Process`：它不保证子进程自成一组，停的时候可能只停掉最外面那层，里面的还在跑。
enum Spawn {
    struct Failed: Error { var code: Int32 }

    /// `files` 是“子进程里的编号: 我们这边的编号”。没列出来的一律不传过去。
    static func start(_ path: String, _ arguments: [String], environment: [String: String], folder: String,
                      files: [Int32: Int32]) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir_np(&actions, folder)
        for (theirs, ours) in files { posix_spawn_file_actions_adddup2(&actions, ours, theirs) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // 自成一组，停的时候连它带起来的一起停。也没有终端：要人输密码的程序会马上失败，不会干等。
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard code == 0 else { throw Failed(code: code) }
        return pid
    }

    /// 给整组发信号。
    static func signal(_ group: pid_t, _ number: Int32) { _ = kill(-group, number) }

    /// 进程没了以后，它的退出码。被信号打断的按惯例加 128。
    static func reap(_ pid: pid_t) -> Int32 {
        var raw: Int32 = 0
        while waitpid(pid, &raw, 0) < 0 { if errno != EINTR { return -1 } }
        let low = raw & 0x7f
        return low == 0 ? (raw >> 8) & 0xff : 128 + low
    }
}

/// 一根管子。两头都挪到 10 以后，免得和子进程要用的 0 到 4 撞上。
final class Channel {
    private(set) var reading: Int32 = -1
    private(set) var writing: Int32 = -1

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw Spawn.Failed(code: errno) }
        reading = fcntl(ends[0], F_DUPFD_CLOEXEC, 10)
        writing = fcntl(ends[1], F_DUPFD_CLOEXEC, 10)
        ends.forEach { close($0) }
        guard reading >= 0, writing >= 0 else { throw Spawn.Failed(code: EMFILE) }
        // 对面先没了的话，写进去只该报错，不该把我们自己带走。
        _ = fcntl(writing, F_SETNOSIGPIPE, 1)
    }

    deinit {
        closeReading()
        closeWriting()
    }

    func closeReading() {
        if reading >= 0 { close(reading) }
        reading = -1
    }

    func closeWriting() {
        if writing >= 0 { close(writing) }
        writing = -1
    }

    /// 有多少读多少，读空了就回来，不等。返回 false 表示对面关了。
    ///
    /// 一次最多读 1 MB：碰上不停刷屏的命令，也得让出队列来，不然连停都停不了它。
    func drain(_ take: (UnsafeRawBufferPointer) -> Void) -> Bool {
        guard reading >= 0 else { return false }
        return withUnsafeTemporaryAllocation(byteCount: 65_536, alignment: 16) { buffer in
            var total = 0
            while total < 1_048_576 {
                let n = read(reading, buffer.baseAddress, buffer.count)
                if n > 0 {
                    total += n
                    take(UnsafeRawBufferPointer(rebasing: buffer[..<n]))
                } else if n == 0 {
                    return false
                } else if errno != EINTR {
                    return true
                }
            }
            return true
        }
    }

    func readWithoutWaiting() { _ = fcntl(reading, F_SETFL, fcntl(reading, F_GETFL) | O_NONBLOCK) }
}

/// 存输出。太长就留头留尾，不停刷屏的命令也撑不爆内存。
struct OutputTank {
    static let keep = 256 * 1024
    private var head = Data()
    private var tail = Data()
    private var dropped = 0

    mutating func add(_ bytes: UnsafeRawBufferPointer) {
        guard let start = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
        let first = min(bytes.count, max(0, Self.keep - head.count))
        if first > 0 { head.append(start, count: first) }
        guard bytes.count > first else { return }
        tail.append(start + first, count: bytes.count - first)
        guard tail.count > Self.keep * 2 else { return }
        dropped += tail.count - Self.keep
        tail = Data(tail.suffix(Self.keep))
    }

    var text: String {
        guard dropped > 0 else { return String(decoding: head + tail, as: UTF8.self) }
        return String(decoding: head, as: UTF8.self) + "\n……中间省掉 \(dropped) 字节……\n" + String(decoding: tail, as: UTF8.self)
    }
}
