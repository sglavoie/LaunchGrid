import AppKit
import LaunchGridCore

// MARK: - Commands and scripts

/// A command or user script to run, worked out from an action and the argument typed after
/// its keyword.
struct CodeJob: Equatable, Sendable {
    enum Program: Equatable, Sendable {
        /// Run with `/bin/zsh -l -c`, `{query}` already replaced by a reference to
        /// `$LAUNCHGRID_QUERY` (see `ActionRunner.substitutingArgument(in:)`).
        case shell(String)
        /// A file in the Application Scripts folder, with its arguments.
        case script(fileName: String, arguments: [String])
    }

    static let defaultTimeout = 60
    static let maximumTimeout = 3600

    var program: Program
    /// The argument as typed, for `LAUNCHGRID_QUERY`.
    var argument: String?
    var workingDirectory: String?
    /// Seconds a background run may take before it is stopped.
    var timeout: Int
    var mode: RunMode

    /// The timeout an action asks for, within 1 s and an hour; 60 s when it sets none.
    static func timeout(_ seconds: Int?) -> Int {
        min(max(seconds ?? defaultTimeout, 1), maximumTimeout)
    }
}

/// How a command or script run ended, with the end of what it printed. Kept in `AppState`
/// only, not in the layout.
struct RunResult: Equatable, Sendable {
    enum Ending: Equatable, Sendable {
        case exited(Int32)
        /// Killed by a signal it didn't handle (its number).
        case signalled(Int32)
        /// Ran over its timeout and was stopped.
        case timedOut
        /// Stopped from the menu, or as LaunchGrid quit.
        case stopped
        /// Failed without an exit status to tell (a script the sandboxed build ran), or never
        /// started (the message says why).
        case failed(String?)
    }

    /// How much of each output is kept.
    static let tailLimit = 4096

    var ending: Ending
    var endedAt: Date
    var output: String
    var errorOutput: String

    var succeeded: Bool { ending == .exited(0) }
    var exitStatus: Int32? { if case .exited(let s) = ending { s } else { nil } }

    /// What went wrong, in a few words, with the first line of its error output.
    var summary: String {
        let reason = switch ending {
        case .exited(let s): String(localized: "exit status \(Int(s))")
        case .signalled(let n): String(localized: "ended by signal \(Int(n))")
        case .timedOut: String(localized: "timed out")
        case .stopped: String(localized: "stopped")
        case .failed(let message): message ?? String(localized: "failed")
        }
        guard let line = firstErrorLine else { return reason }
        return "\(reason): \(line)"
    }

    var firstErrorLine: String? {
        errorOutput.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }
}

/// A background run that failed, for `perform` (the editor's Test) to throw.
struct RunFailure: LocalizedError {
    var result: RunResult
    var errorDescription: String? { result.summary }
}

/// The last `RunResult.tailLimit` bytes written to a pipe.
struct OutputTail {
    private(set) var data = Data()

    mutating func append(_ more: Data) {
        data.append(more)
        if data.count > RunResult.tailLimit { data = Data(data.suffix(RunResult.tailLimit)) }
    }

    /// As text, starting at a whole character when the cut fell inside one.
    var text: String {
        let start = data.firstIndex { $0 & 0xC0 != 0x80 } ?? data.endIndex
        return String(decoding: data[start...], as: UTF8.self)
    }
}

/// One command or script running in the background. `stop` ends it (SIGTERM, then SIGKILL
/// 5 s later); it ends by itself at its timeout the same way. `onEnd` is called once, on the
/// main actor.
final class CodeRun: @unchecked Sendable {
    let id = UUID()
    let startedAt = Date()
    /// False in the sandboxed build, which can't signal the scripts it runs.
    let canStop: Bool

    let lock = NSLock()
    var out = OutputTail()
    var err = OutputTail()
    var openPipes = 2
    var exit: RunResult.Ending?
    var stopReason: RunResult.Ending?
    var finished = false
    var writersOpen = true
    var onEnd: (@MainActor @Sendable (RunResult) -> Void)?
    /// What to signal: the process and everything it started.
    var rootPID: pid_t = 0
    /// The process, kept until the run ends (its termination handler holds the run).
    var process: Process?
    let outPipe = Pipe()
    let errPipe = Pipe()

    init(canStop: Bool, onEnd: @escaping @MainActor @Sendable (RunResult) -> Void) {
        self.canStop = canStop
        self.onEnd = onEnd
    }

    var outputWriter: FileHandle { outPipe.fileHandleForWriting }
    var errorWriter: FileHandle { errPipe.fileHandleForWriting }

    /// Starts collecting output; call before the process starts.
    func readOutput() {
        for (pipe, isError) in [(outPipe, false), (errPipe, true)] {
            // Holds the run until its output ends; `finish` lets go.
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self.lock.withLock { self.openPipes -= 1 }
                    self.finishIfDone()
                } else {
                    // Once the run ended (a sandboxed script past its timeout), what's left is
                    // read and dropped, so the script never blocks on a full pipe.
                    self.lock.withLock {
                        guard !self.finished else { return }
                        if isError { self.err.append(data) } else { self.out.append(data) }
                    }
                }
            }
        }
    }

    func started(pid: pid_t, timeout: Int) {
        lock.withLock { rootPID = pid }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) { [weak self] in
            self?.end(as: .timedOut)
        }
    }

    /// For a run that can't be stopped (a script macOS runs for the sandboxed build): after
    /// `interval` it ends as `.timedOut` and LaunchGrid stops waiting, though the script may
    /// still be running in the system service. Output and an ending that come later are dropped.
    func waitAtMost(_ interval: DispatchTimeInterval) {
        DispatchQueue.global().asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self else { return }
            let timedOut = self.lock.withLock {
                guard !self.finished, self.exit == nil else { return false }
                self.exit = .timedOut
                return true
            }
            guard timedOut else { return }
            // The pipes keep being read until the script's own copies of the write ends close.
            self.closeWriters()
            self.finish(keepReading: true)
        }
    }

    /// Closes LaunchGrid's write ends of the pipes, once.
    func closeWriters() {
        let close = lock.withLock { () -> Bool in
            defer { writersOpen = false }
            return writersOpen
        }
        guard close else { return }
        for w in [outputWriter, errorWriter] { try? w.close() }
    }

    /// Adds `text` to what the run printed, unless it already ended.
    func append(_ text: String, isError: Bool) {
        let data = Data(text.utf8)
        lock.withLock {
            guard !finished else { return }
            if isError { err.append(data) } else { out.append(data) }
        }
    }

    /// The process ended: what's still in the pipes gets a moment to arrive (a child left
    /// running in the background can keep them open), then the run ends. An ending already
    /// set (the run timed out) is kept. Such a child's later output is read and dropped, so
    /// it never dies writing to a closed pipe or blocks on a full one.
    func exited(_ ending: RunResult.Ending) {
        lock.withLock { if exit == nil { exit = ending } }
        finishIfDone()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self.finish(keepReading: true) }
    }

    /// Ends the run from the menu. Nothing happens when it can't be stopped or already ended.
    func stop() { end(as: .stopped) }

    func end(as reason: RunResult.Ending) {
        #if !APP_STORE
        guard let tree = terminate(as: reason) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            ProcessTree.signal(ProcessTree.withLateDescendants(of: tree), SIGKILL)
        }
        #else
        _ = terminate(as: reason)
        #endif
    }

    /// Notes why the run ends and, in the downloadable build, sends SIGTERM to its processes.
    /// Returns them, to be killed if they're still running later; nil when it can't be stopped
    /// or already ended.
    #if !APP_STORE
    func terminate(as reason: RunResult.Ending) -> [ProcessTree.Member]? {
        guard let pid = markStopped(as: reason) else { return nil }
        // Everything it started too: a command's own processes stay in LaunchGrid's process
        // group, so the group can't be signalled instead.
        let tree = ProcessTree.members(of: pid)
        ProcessTree.signal(tree, SIGTERM)
        return tree
    }
    #else
    func terminate(as reason: RunResult.Ending) -> Bool? {
        markStopped(as: reason).map { _ in true }
    }
    #endif

    func markStopped(as reason: RunResult.Ending) -> pid_t? {
        lock.withLock {
            guard canStop, !finished, exit == nil, stopReason == nil, rootPID > 0 else { return nil }
            stopReason = reason
            return rootPID
        }
    }

    /// Stops every run as LaunchGrid quits. A SIGKILL set for later would never be sent once
    /// LaunchGrid has exited, so this waits up to `grace` for the runs' processes to end, then
    /// kills those still running: a command that ignores SIGTERM isn't left behind.
    static func stopAll(_ runs: [CodeRun], grace: TimeInterval = 1.5) {
        #if !APP_STORE
        let trees = runs.compactMap { $0.terminate(as: .stopped) }
        guard !trees.isEmpty else { return }
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline, trees.contains(where: { $0.contains(where: \.isRunning) }) {
            usleep(20_000)
        }
        for tree in trees { ProcessTree.signal(ProcessTree.withLateDescendants(of: tree), SIGKILL) }
        #else
        for run in runs { run.stop() }
        #endif
    }

    func finishIfDone() {
        let done = lock.withLock { exit != nil && openPipes == 0 }
        if done { finish() }
    }

    func finish(keepReading: Bool = false) {
        let ended: (RunResult, @MainActor @Sendable (RunResult) -> Void)? = lock.withLock {
            guard !finished, let exit, let onEnd else { return nil }
            finished = true
            self.onEnd = nil
            let result = RunResult(ending: stopReason ?? exit, endedAt: Date(), output: out.text, errorOutput: err.text)
            return (result, onEnd)
        }
        guard let (result, onEnd) = ended else { return }
        if !keepReading {
            for pipe in [outPipe, errPipe] { pipe.fileHandleForReading.readabilityHandler = nil }
        }
        lock.withLock {
            process?.terminationHandler = nil
            process = nil
        }
        Task { @MainActor in onEnd(result) }
    }

    /// For a run that never started: it ends at once with `message`.
    func failedToStart(_ message: String) {
        for pipe in [outPipe, errPipe] { pipe.fileHandleForReading.readabilityHandler = nil }
        lock.withLock { openPipes = 0 }
        exited(.failed(message))
    }
}

#if !APP_STORE

/// A process and those it started, from the kernel's list of child processes.
enum ProcessTree {
    /// A process as it was when found: its ID with its start time, so a signal sent later never
    /// reaches another process that was given the same ID after it ended.
    struct Member: Hashable {
        let pid: pid_t
        let started: UInt64

        init?(_ pid: pid_t) {
            guard let info = ProcessTree.info(pid) else { return nil }
            self.pid = pid
            started = ProcessTree.startTime(info)
        }

        /// Whether it's still this process, and hasn't ended (a zombie waiting to be reaped has).
        var isRunning: Bool {
            guard let info = ProcessTree.info(pid) else { return false }
            return ProcessTree.startTime(info) == started && info.pbi_status != UInt32(SZOMB)
        }
    }

    static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    static func startTime(_ info: proc_bsdinfo) -> UInt64 {
        UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
    }

    /// `pid` and its descendants that are still there.
    static func members(of pid: pid_t) -> [Member] {
        withDescendants(of: pid).compactMap(Member.init)
    }

    /// `tree` with what those still running started since: processes started after a SIGTERM.
    static func withLateDescendants(of tree: [Member]) -> [Member] {
        var all = Set(tree)
        for member in tree where member.isRunning { all.formUnion(members(of: member.pid)) }
        return Array(all)
    }

    /// Sends `signal` to each member that is still the process it was.
    static func signal(_ members: [Member], _ signal: Int32) {
        for member in members where member.isRunning { kill(member.pid, signal) }
    }

    static func withDescendants(of pid: pid_t) -> [pid_t] {
        var all = [pid]
        var queue = [pid]
        while let next = queue.popLast(), all.count < 4096 {
            var children = [pid_t](repeating: 0, count: 256)
            let n = proc_listchildpids(next, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            guard n > 0 else { continue }
            let found = children.prefix(Int(n)).filter { $0 > 0 }
            all += found
            queue += found
        }
        return all
    }
}

#endif
