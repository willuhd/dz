//
//  Terminal.swift
//  dz
//
//  A real shell on this Mac, driven over MCP.
//
//  This is a pty, not a command runner: the agent gets a shell that keeps its
//  state between calls, so it can cd, run something interactive, and read what
//  came back. One-shot commands are what ssh already does well, so the point
//  here is the session.
//
//  Output is kept in a ring so a chatty program cannot grow memory without
//  bound, and a cursor lets the agent read only what is new.
//

import Foundation

final class TerminalSession {
    let id: String
    private var master: Int32 = -1
    private var pid: pid_t = 0
    /// False when a pty could not be allocated and a pipe-backed shell was
    /// used instead. Everything works the same; interactive full-screen
    /// programs and line editing do not.
    private(set) var hasTTY = false
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var output = Data()
    /// Bytes ever written, so a cursor stays meaningful after the ring trims
    /// the oldest output instead of collapsing to the current size.
    private var totalWritten = 0
    private let lock = NSLock()
    /// Serializes writes against close so a closed pty/pipe fd cannot be reused
    /// underneath a write in progress.
    private let ioLock = NSLock()
    private static let maxScrollback = 512 * 1024
    /// A child that stops reading must not wedge the write forever.
    private static let writeTimeout: TimeInterval = 2.0
    private var reader: DispatchSourceRead?

    init?(cwd: String? = nil, columns: Int = 100, rows: Int = 30) {
        id = String(UUID().uuidString.prefix(8).lowercased())
        var window = winsize(ws_row: UInt16(max(2, rows)), ws_col: UInt16(max(20, columns)),
                             ws_xpixel: 0, ws_ypixel: 0)
        var fd: Int32 = 0
        // Prepare everything the child needs before fork; only async-signal-safe
        // calls are allowed between forkpty and exec in a multithreaded process.
        let shellPath = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let shellC = strdup(shellPath)
        let loginC = strdup("-l")
        let cwdC = cwd.flatMap { $0.isEmpty ? nil : strdup($0) }
        defer { free(shellC); free(loginC); free(cwdC) }
        // Build the argv before fork: allocating a Swift Array in the child
        // after forkpty is not async-signal-safe in a multithreaded process.
        var args: [UnsafeMutablePointer<CChar>?] = [shellC, loginC, nil]
        let child = forkpty(&fd, nil, nil, &window)
        if child < 0 {
            // A pty can be refused by the environment the app is launched in.
            // A pipe-backed shell still keeps state between calls, so fall back
            // rather than not offering a terminal at all.
            NSLog("dz.terminal: no pty (errno=%d, %@); using a pipe-backed shell",
                  errno, String(cString: strerror(errno)))
            if startPipeShell(cwd: cwd) { return }
            return nil
        }
        hasTTY = true
        if child == 0 {
            // Child: only async-signal-safe calls from here.
            if let cwdC { _ = chdir(cwdC) }
            execv(shellC, &args)
            _exit(127)
        }
        master = fd
        pid = child
        startReading()
    }

    @discardableResult
    private func startPipeShell(cwd: String?) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-l"]
        if let cwd, !cwd.isEmpty {
            process.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
        }
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            NSLog("dz.terminal: could not start a shell: %@", String(describing: error))
            return false
        }
        self.process = process
        self.stdinPipe = input
        self.stdoutPipe = output
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        self.pid = process.processIdentifier

        let handle = output.fileHandleForReading
        handle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            self?.append(data)
        }
        return true
    }

    private func append(_ data: Data) {
        lock.lock()
        output.append(data)
        totalWritten += data.count
        if output.count > Self.maxScrollback {
            output.removeFirst(output.count - Self.maxScrollback)
        }
        lock.unlock()
    }

    /// The master descriptor under the same lock that guards closing it, so a
    /// reader and close cannot see two different answers and close it twice.
    private func currentMaster() -> Int32 {
        lock.lock(); defer { lock.unlock() }
        return master
    }

    private func closeMaster() {
        lock.lock()
        let fd = master
        master = -1
        lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: DispatchQueue(label: "dz.term"))
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { [weak self] in self?.closeMaster() }
        source.resume()
        reader = source
    }

    private func drain() {
        ioLock.lock(); defer { ioLock.unlock() }
        let fd = currentMaster()
        guard fd >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let n = Darwin.read(fd, &chunk, chunk.count)
        guard n > 0 else {
            if n == 0 || (errno != EINTR && errno != EAGAIN) { reader?.cancel() }
            return
        }
        append(Data(chunk[0..<n]))
    }

    @discardableResult
    func write(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8) else { return false }
        ioLock.lock(); defer { ioLock.unlock() }
        if let stdinPipe {
            return writeAll(data, to: stdinPipe.fileHandleForWriting.fileDescriptor)
        }
        let fd = currentMaster()
        guard fd >= 0 else { return false }
        return writeAll(data, to: fd)
    }

    /// Writes in nonblocking mode with a bounded wait, so a child that stops
    /// reading turns the call into an error instead of parking the caller.
    private func writeAll(_ data: Data, to fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        // A dead child must turn the write into EPIPE, not SIGPIPE.
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        let bytes = [UInt8](data)
        var sent = 0
        let deadline = Date().addingTimeInterval(Self.writeTimeout)
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress!.advanced(by: sent), bytes.count - sent)
            }
            if n > 0 { sent += n; continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return false }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let timeoutMs = Int32(max(1, min(remaining * 1000, 100)))
                let ready = poll(&pfd, 1, timeoutMs)
                if ready < 0 && errno == EINTR { continue }
                if ready < 0 { return false }
                continue
            }
            return false
        }
        return true
    }

    func resize(columns: Int, rows: Int) {
        ioLock.lock(); defer { ioLock.unlock() }
        let fd = currentMaster()
        guard fd >= 0 else { return }  // a pipe has no window size
        var window = winsize(ws_row: UInt16(max(2, rows)), ws_col: UInt16(max(20, columns)),
                             ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &window)
    }

    /// Output since a cursor, plus the cursor to pass next time. Cursors are
    /// absolute byte counts, so trimming the oldest scrollback only means the
    /// earliest available byte moves forward; it does not make the cursor walk
    /// backwards or swallow the next read.
    func readSince(_ cursor: Int) -> (text: String, cursor: Int) {
        lock.lock(); defer { lock.unlock() }
        let earliest = totalWritten - output.count
        let wanted = max(0, min(cursor, totalWritten))
        let from = max(wanted, earliest)
        let slice = output.subdata(in: (from - earliest)..<output.count)
        return (String(decoding: slice, as: UTF8.self), totalWritten)
    }

    var isRunning: Bool {
        if let process { return process.isRunning }
        return pid > 0 && currentMaster() >= 0
    }

    func close() {
        ioLock.lock(); defer { ioLock.unlock() }
        reader?.cancel()
        reader = nil
        if let process {
            stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            process.terminate()
            self.process = nil
        }
        stdinPipe = nil
        stdoutPipe = nil
        if pid > 0 {
            let child = pid
            pid = 0
            kill(child, SIGHUP)
            // Reaped here, because a child created by forkpty is nobody else's
            // to collect: without this every closed session left a zombie.
            var status: Int32 = 0
            for _ in 0..<20 {
                let reaped = waitpid(child, &status, WNOHANG)
                if reaped != 0 { break }
                usleep(10_000)
            }
        }
        closeMaster()
    }
}

/// Owns the open terminals. One is enough for most work, but nothing here
/// assumes that.
final class TerminalStore {
    static let shared = TerminalStore()
    private var sessions: [String: TerminalSession] = [:]
    private let lock = NSLock()
    /// Session ids in the order they were opened.
    private var order: [String] = []

    func open(cwd: String?, columns: Int, rows: Int) -> TerminalSession? {
        lock.lock()
        // Each session is a shell, a pty and a thread, so they are bounded and
        // the oldest is closed rather than refusing to open another.
        if sessions.count >= TerminalStore.maxSessions, let oldest = order.first {
            let victim = sessions.removeValue(forKey: oldest)
            order.removeFirst()
            lock.unlock()
            victim?.close()
            lock.lock()
        }
        guard let session = TerminalSession(cwd: cwd, columns: columns, rows: rows) else {
            lock.unlock()
            return nil
        }
        sessions[session.id] = session
        order.append(session.id)
        lock.unlock()
        return session
    }

    func session(_ id: String) -> TerminalSession? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]
    }

    /// The most recently opened session, so a caller can omit the id.
    func anySession() -> TerminalSession? {
        lock.lock(); defer { lock.unlock() }
        return order.last.flatMap { sessions[$0] }
    }

    func close(_ id: String) {
        lock.lock()
        let session = sessions.removeValue(forKey: id)
        order.removeAll { $0 == id }
        lock.unlock()
        session?.close()
    }

    /// Sessions kept at once. Each one is a shell, a pty and a thread, so they
    /// are bounded rather than opened for as long as a caller keeps asking.
    static let maxSessions = 8

    func closeAll() {
        lock.lock()
        let all = sessions.values
        sessions.removeAll()
        order.removeAll()
        lock.unlock()
        for session in all { session.close() }
    }
}
