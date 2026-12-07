import Foundation

/// The errand boy. 🏃
///
/// Two of the three sources are other people's binaries (`op` and
/// `keepassxc-cli`), so this is the one place that spawns a process, and the
/// one place a master password is written to a pipe.
///
/// **Nothing sensitive is ever an argument.** Arguments are world readable
/// through `ps` for as long as the process lives, so a password goes on stdin
/// and only on stdin. The caller hands over bytes, this writes them, closes the
/// pipe, and the caller's buffer is the caller's to wipe.
///
/// The trap: writing a large stdin and then reading stdout deadlocks when the
/// child fills its output pipe before it has finished reading its input.
/// Sesam's inputs are one line and its outputs are megabytes, so the order here
/// (write everything, close, then read to the end) is safe for what it is used
/// for and would not be safe in general. Said out loud so nobody reaches for it
/// as a general purpose runner.
enum Shell {

    struct Result {
        let status: Int32
        /// Mutable so a caller holding something sensitive can overwrite it in
        /// place the moment it has been parsed.
        var out: Data
        let err: String

        var ok: Bool { status == 0 }
        var text: String { String(decoding: out, as: UTF8.self) }
    }

    /// Run `path` and wait. `stdin` is written and closed before anything is
    /// read back. `timeout` kills a child that has stopped making sense, which
    /// on this path means a CLI that decided to prompt on a terminal that is
    /// not there.
    static func run(_ path: String, _ args: [String],
                    stdin: [UInt8]? = nil,
                    timeout: TimeInterval = 20) throws -> Result {

        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw VaultError("\(path) is not installed.")
        }

        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        let pid = try spawn(path, args, stdin: inPipe, stdout: outPipe, stderr: errPipe)

        // The child holds its own copies now. Closing the parent's copy of the
        // child's ends is what lets the reads below see end of file.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        try? inPipe.fileHandleForReading.close()

        if let stdin {
            // `write(_:)` raises an Objective-C exception on a broken pipe,
            // which Swift cannot catch. The throwing form turns it into an
            // error, and the child's own stderr is the better explanation.
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin))
        }
        try? inPipe.fileHandleForWriting.close()

        // The deadline has to be able to reach a child that has stopped saying
        // anything. `readDataToEndOfFile` below blocks until the child closes
        // stdout, so a poll loop after it would never get its turn: a child
        // that hangs without writing would wedge this thread for good. Killing
        // the child is what makes the read return.
        //
        // A pid is only ours until it is reaped; after that the kernel may hand
        // it to somebody else. So the watchdog and the reaper share a lock, and
        // the reaper waits for the exit without reaping (`WNOWAIT`) outside it,
        // so a child that closed its pipes and then hung cannot hold the lock.
        let lock = NSLock()
        var reaped = false, killed = false
        let watchdog = DispatchWorkItem {
            lock.lock(); defer { lock.unlock() }
            if !reaped { killed = true; kill(pid, SIGTERM) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout,
                                                      execute: watchdog)

        // Read both pipes concurrently, so a chatty stderr cannot block stdout.
        var errData = Data()
        let errDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            errDone.signal()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errDone.wait()

        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
        var status: Int32 = 0
        lock.lock()
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        reaped = true
        let timedOut = killed
        lock.unlock()
        watchdog.cancel()

        if timedOut {
            throw VaultError("\(URL(fileURLWithPath: path).lastPathComponent) "
                             + "did not answer in \(Int(timeout))s.")
        }

        // The wait status, unpacked by hand: Swift does not import the
        // WIFEXITED family of macros. A child ended by a signal reports the
        // signal number, the same as `Process.terminationStatus` did.
        let signal = status & 0x7f
        let code = signal == 0 ? (status >> 8) & 0xff : signal
        return Result(status: code, out: outData,
                      err: String(decoding: errData, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Start `path` as its own responsible process.
    ///
    /// **Why not `Process`.** macOS decides whether a process may read another
    /// app's data (its group container) by asking about the *responsible*
    /// process, which for a child is normally the app that started it. `op`
    /// finds the 1Password desktop app by reading a settings file in
    /// 1Password's group container. Started by Sesam, that read is judged as
    /// Sesam's and refused with "operation not permitted", and `op` concludes
    /// the desktop app is not there: "No accounts configured for use with
    /// 1Password CLI". From a terminal the terminal is responsible and has the
    /// permission, which is why `sesam index` worked and the menu bar app did
    /// not. Disclaiming makes `op` responsible for itself, and `op` is signed
    /// by the same team as the container it reads.
    ///
    /// `responsibility_spawnattrs_setdisclaim` is how terminals and launchers
    /// do this. It is not in a public header, so it is looked up at run time;
    /// without it the spawn still happens, the old way.
    ///
    /// `POSIX_SPAWN_CLOEXEC_DEFAULT` keeps every descriptor Sesam has open out
    /// of the child except the three pipes, the same promise `Process` made.
    private static func spawn(_ path: String, _ args: [String],
                              stdin: Pipe, stdout: Pipe, stderr: Pipe) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        _ = disclaim?(&attr, 1)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin.fileHandleForReading.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, 2)

        // The user's environment, unchanged: op needs its session variables.
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attr, argv, environ)
        guard rc == 0 else {
            throw VaultError("\(URL(fileURLWithPath: path).lastPathComponent) "
                             + "could not be started: \(String(cString: strerror(rc))).")
        }
        return pid
    }

    private typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

    private static let disclaim: Disclaim? = {
        // RTLD_DEFAULT, which Swift does not import.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                                 "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(symbol, to: Disclaim.self)
    }()

    /// The first of `candidates` that exists and can be run, or nil. Used to
    /// find `op` and `keepassxc-cli` without asking the user where they are:
    /// a GUI app inherits no PATH worth the name, so the search is a list of
    /// the three places these two actually land.
    static func locate(_ candidates: [String]) -> String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
