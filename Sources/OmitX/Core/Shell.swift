import Foundation
import Darwin

struct ShellResult {
    var status: Int32
    var stdout: String
    var stderr: String
    /// The command ran past its timeout and was killed (the output may be partial).
    var timedOut: Bool = false
    var ok: Bool { status == 0 }
    var combined: String { [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n") }
}

enum ShellError: LocalizedError {
    case notFound(String)
    case failed(String, ShellResult)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notFound(let cmd): L("Không tìm thấy lệnh '\(cmd)' trong PATH")
        case .failed(let cmd, let r):
            L("'\(cmd)' lỗi (exit \(r.status)): \(r.combined.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))")
        case .cancelled: L("Người dùng huỷ")
        }
    }
}

enum Shell {
    /// PATH taken from the user's login + interactive shell (so brew, flutter, cargo, nvm… are found).
    static let userPATH: String = resolveUserPATH()

    private static func resolveUserPATH() -> String {
        let fallback = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin",
            "\(NSHomeDirectory())/.cargo/bin", "\(NSHomeDirectory())/go/bin",
            "\(NSHomeDirectory())/.pub-cache/bin", "\(NSHomeDirectory())/development/flutter/bin",
            "\(NSHomeDirectory())/.bun/bin", "\(NSHomeDirectory())/.volta/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "__DEVCLEANER_PATH__"
        let r = try? runRaw(shell, ["-ilc", "printf '\(marker)%s\(marker)' \"$PATH\""],
                            env: ["HOME": NSHomeDirectory(), "TERM": "dumb"], timeout: 8)
        var parts: [String] = []
        if let out = r?.stdout, let a = out.range(of: marker),
           let b = out.range(of: marker, range: a.upperBound..<out.endIndex) {
            parts = out[a.upperBound..<b.lowerBound].split(separator: ":").map(String.init)
        }
        for p in fallback where !parts.contains(p) { parts.append(p) }
        return parts.joined(separator: ":")
    }

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = userPATH
        env["HOME"] = NSHomeDirectory()
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["NO_COLOR"] = "1"
        return env
    }

    /// Finds a command's absolute path in the user's PATH.
    static func which(_ name: String) -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in userPATH.split(separator: ":") {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func has(_ name: String) -> Bool { which(name) != nil }

    /// Runs a command (synchronous — call from a background thread).
    @discardableResult
    static func run(_ name: String, _ args: [String], timeout: TimeInterval = 600) throws -> ShellResult {
        guard let exe = which(name) else { throw ShellError.notFound(name) }
        return try runRaw(exe, args, env: environment, timeout: timeout)
    }

    static func runAsync(_ name: String, _ args: [String], timeout: TimeInterval = 600) async throws -> ShellResult {
        try await Task.detached(priority: .userInitiated) { try run(name, args, timeout: timeout) }.value
    }

    /// Runs `exe` directly (no shell). The child gets its own process group, so on timeout the whole tree is
    /// stopped: SIGTERM, then SIGKILL after a short grace period (interactive shells ignore SIGTERM). Output is
    /// read on this thread with poll(), and once the child has exited the call waits only briefly for the pipes
    /// to close — a background grandchild that keeps them open cannot block the caller.
    static func runRaw(_ exe: String, _ args: [String], env: [String: String], timeout: TimeInterval) throws -> ShellResult {
        var outFDs: [Int32] = [-1, -1], errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard pipe(&errFDs) == 0 else {
            let e = errno
            outFDs.forEach { close($0) }
            throw POSIXError(.init(rawValue: e) ?? .EIO)
        }
        // Not inherited by children spawned concurrently elsewhere (that would delay end-of-file here).
        for fd in outFDs + errFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outFDs[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errFDs[1], 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Own process group, default signal handlers, nothing blocked, only stdin/stdout/stderr inherited.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
                                              | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        var noSignals = sigset_t(), defaultSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&defaultSignals)
        sigdelset(&defaultSignals, SIGKILL)
        sigdelset(&defaultSignals, SIGSTOP)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)

        let argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, &actions, &attr, argv, envp)
        // The child has its copies; closing ours lets end-of-file arrive when it exits.
        close(outFDs[1])
        close(errFDs[1])
        guard rc == 0 else {
            close(outFDs[0])
            close(errFDs[0])
            throw POSIXError(.init(rawValue: rc) ?? .EIO)
        }
        defer {
            close(outFDs[0])
            close(errFDs[0])
        }
        for fd in [outFDs[0], errFDs[0]] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

        func signalTree(_ sig: Int32) {
            guard pid > 1 else { return }
            kill(-pid, sig) // the child's process group (pgid == pid)
            kill(pid, sig)
        }

        var outData = Data(), errData = Data()
        var open = [true, true]
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = Date().addingTimeInterval(timeout)
        let grace: TimeInterval = 2
        var status: Int32 = 0
        var exitedAt: Date?
        var termSentAt: Date?, killSentAt: Date?
        var timedOut = false

        while true {
            if exitedAt == nil {
                // Peek without reaping: while the child is an unreaped zombie its pid / group id cannot be reused,
                // so signalling the group is still safe.
                var info = siginfo_t()
                let r = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                if r == 0, info.si_pid == pid {
                    if timedOut { kill(-pid, SIGKILL) } // what is left of the tree may still hold the pipes
                    var raw: Int32 = 0
                    _ = waitpid(pid, &raw, 0)
                    let sig = raw & 0x7f
                    status = sig == 0 ? (raw >> 8) & 0xff : 128 + sig
                    exitedAt = Date()
                } else if r == -1, errno == ECHILD {
                    status = -1 // reaped elsewhere: the exit status is unknown
                    exitedAt = Date()
                }
            }
            let now = Date()
            if let exitedAt {
                // Done once both pipes are closed — or shortly after the exit if a grandchild still holds them.
                if !open.contains(true) || now.timeIntervalSince(exitedAt) > grace { break }
            } else if let killSentAt {
                // Not even SIGKILL ended it (stuck in the kernel): stop waiting.
                if now.timeIntervalSince(killSentAt) > grace * 2 { status = 128 + SIGKILL; break }
            } else if let termSentAt {
                if now.timeIntervalSince(termSentAt) > grace { signalTree(SIGKILL); killSentAt = now }
            } else if now > deadline {
                timedOut = true
                signalTree(SIGTERM)
                termSentAt = now
            }

            var fds = [pollfd(fd: open[0] ? outFDs[0] : -1, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: open[1] ? errFDs[0] : -1, events: Int16(POLLIN), revents: 0)]
            if !open.contains(true) {
                usleep(50_000)
                continue
            }
            guard poll(&fds, 2, 50) > 0 else { continue }
            for i in 0..<2 where open[i] && fds[i].revents != 0 {
                let n = read(fds[i].fd, &buffer, buffer.count)
                if n > 0 {
                    if i == 0 { outData.append(buffer, count: n) } else { errData.append(buffer, count: n) }
                } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                    open[i] = false
                }
            }
        }
        return ShellResult(status: status,
                           stdout: String(decoding: outData, as: UTF8.self),
                           stderr: String(decoding: errData, as: UTF8.self),
                           timedOut: timedOut)
    }

    /// Runs a shell command with admin rights (macOS shows a password dialog).
    ///
    /// Runs `osascript` in a background task: `do shell script` only returns when the root command has finished,
    /// and NSAppleScript must run on the main thread, which froze the UI for the whole deletion.
    static func runAdmin(_ script: String) async throws -> String {
        func literal(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        // The dialog would otherwise say "osascript wants to make changes".
        let source = "do shell script \(literal(script)) with prompt \(literal(L("OmitX cần quyền quản trị viên để dọn dẹp."))) with administrator privileges"
        let r = try await Task.detached(priority: .userInitiated) {
            try runRaw("/usr/bin/osascript", ["-e", source], env: ProcessInfo.processInfo.environment, timeout: 6 * 3600)
        }.value
        guard r.ok else {
            if r.stderr.contains("(-128)") { throw ShellError.cancelled }
            let msg = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ShellError.failed(script, ShellResult(status: r.status, stdout: "", stderr: msg.isEmpty ? L("Lỗi không rõ") : msg))
        }
        var out = r.stdout
        if out.hasSuffix("\n") { out.removeLast() }
        return out
    }

    static func quote(_ s: String) -> String {
        if s.range(of: "^[A-Za-z0-9_@%+=:,./-]+$", options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Running processes whose name contains `needle` (pgrep -f).
    static func isRunning(_ needle: String) -> Bool {
        (try? runRaw("/usr/bin/pgrep", ["-f", needle], env: environment, timeout: 5))?.ok ?? false
    }
}
