//
//  ControlChannel.swift
//  dz
//
//  Input rides a separate reliable stream from video, on purpose.
//
//  Video can lose datagrams: the reassembler drops a torn frame and the next
//  one repairs it. Input cannot. A dropped key release leaves a key stuck down
//  on the host, so input gets its own ordered, length-prefixed channel.
//
//  The listening socket and the connected socket are held separately. Closing
//  the listener when a client connects, as this used to, means a host can
//  accept exactly one client per launch and then has to be restarted.
//

import Foundation

enum ControlError: Error, CustomStringConvertible {
    case socket(Int32)
    case bind(Int32)
    case connect(Int32)
    case address(String)

    var description: String {
        switch self {
        case .socket(let e): return "control socket failed: " + String(cString: strerror(e))
        case .bind(let e): return "control bind failed: " + String(cString: strerror(e))
        case .connect(let e): return "control connect failed: " + String(cString: strerror(e))
        case .address(let a): return "bad control address: " + a
        }
    }
}

final class ControlChannel {
    var onMessage: ((ControlMessage) -> Void)?
    /// Host side: called with the address a freshly connected client should
    /// receive video at.
    var onConnected: ((String) -> Void)?
    /// Client side: called when the connection ends or a write fails, so the
    /// session can rebuild instead of staying alive on a dead channel.
    var onDisconnect: (() -> Void)?
    /// The numeric IPv4 this outgoing channel was opened to; nil on listeners.
    private(set) var remoteIPv4: String?

    private var listenFd: Int32 = -1
    private var connFd: Int32 = -1
    /// Incremented whenever connFd changes hands. A blocked writer compares it
    /// before tearing down so a failed write on an old peer cannot close the
    /// connection a reconnect just installed.
    private var connectionGeneration: UInt64 = 0
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "dz.control.write", qos: .userInteractive)
    private var buffer = Data()
    /// Whether the connection should be probed when the peer goes quiet.
    ///
    /// Set by the clipboard's connection, which carries a paste every few
    /// minutes at most: without a probe, a peer that disappeared without closing
    /// looks exactly like one with nothing to say, for ever. TCP's keepalive is
    /// the heartbeat for a reliable stream - the kernel sends the probe and
    /// closes the connection when nothing answers - where the audio path's UDP
    /// socket needed one built on the client's counters, because nothing in the
    /// kernel notices a datagram that never arrives.
    var keepalive = false
    private var writeTimeout: TimeInterval = 30

    /// Applies keepalive to an already-connected outgoing socket. The
    /// ClipboardStream sets keepalive after init already ran setNoDelay, so
    /// the host-initiated connection used to miss the probes entirely.
    func enableKeepalive() {
        lock.lock(); defer { lock.unlock() }
        if connFd >= 0 { setKeepalive(connFd) }
    }

    /// Changes the send timeout for this channel and any future connection it
    /// accepts. A bulk clipboard payload needs a longer deadline than a small
    /// control message; timing out mid-paste used to tear down the connection.
    func setWriteTimeout(_ seconds: TimeInterval) {
        let timeout = max(0.1, seconds)
        lock.lock(); defer { lock.unlock() }
        writeTimeout = timeout
        if connFd >= 0 { applySendTimeout(connFd, timeout) }
    }

    init(host: String, port: UInt16, timeout: TimeInterval = 4) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard let resolved = NetworkAddress.ipv4(host) else {
            Darwin.close(fd)
            throw ControlError.address(host)
        }
        guard inet_pton(AF_INET, resolved, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            throw ControlError.address(host)
        }
        remoteIPv4 = resolved
        // Connect with a deadline. A blocking connect to a name that resolves
        // but never answers sat on the caller for as long as the kernel kept
        // retrying, which froze the interface when that caller was the main
        // thread.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if ok != 0 {
            guard errno == EINPROGRESS else {
                let e = errno; Darwin.close(fd)
                throw ControlError.connect(e)
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let milliseconds = Int32(max(1, timeout * 1000))
            guard poll(&descriptor, 1, milliseconds) > 0 else {
                Darwin.close(fd)
                throw ControlError.connect(ETIMEDOUT)
            }
            var failure: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length)
            guard failure == 0 else {
                Darwin.close(fd)
                throw ControlError.connect(failure)
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        connFd = fd
        connectionGeneration &+= 1
        setNoDelay(fd)
    }

    private init() {}

    /// Host side: binds and listens. The listener stays open for the life of
    /// the session so a client can drop and reconnect.
    static func listen(port: UInt16) throws -> ControlChannel {
        let channel = ControlChannel()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { Darwin.close(fd); throw ControlError.bind(errno) }
        guard Darwin.listen(fd, 4) == 0 else { Darwin.close(fd); throw ControlError.bind(errno) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        channel.listenFd = fd
        return channel
    }

    private func setNoDelay(_ fd: Int32) {
        var nodelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
        applySendTimeout(fd, writeTimeout)
        var rtv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        if keepalive { setKeepalive(fd) }
    }

    private func applySendTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        // Wake periodically so the write loop can enforce one total deadline
        // for the whole frame instead of giving every partial send a fresh one.
        let slice = min(1.0, max(0.1, seconds))
        let whole = Int(slice)
        var tv = timeval(tv_sec: whole,
                         tv_usec: Int32(max(0, (slice - Double(whole)) * 1_000_000)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Ten seconds of quiet, then a probe every three seconds, three unanswered
    /// and the connection is closed. The defaults are two hours, which on a
    /// clipboard connection is the same as never; the old two-second idle and
    /// one-second probes killed a live session on ordinary link jitter.
    private func setKeepalive(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        var idle: Int32 = 10
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, socklen_t(MemoryLayout<Int32>.size))
        var interval: Int32 = 3
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, socklen_t(MemoryLayout<Int32>.size))
        var probes: Int32 = 3
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Accepts the next client and reads from it until it goes away. Blocks, so
    /// call it from a worker queue; returns so the caller can accept again.
    func acceptAndRead() throws {
        var caddr = sockaddr_in()
        var client: Int32 = -1
        while true {
            lock.lock()
            guard listenFd >= 0 else { lock.unlock(); throw ControlError.socket(EBADF) }
            let probe = dup(listenFd)
            lock.unlock()
            guard probe >= 0 else { throw ControlError.socket(errno) }
            var pfd = pollfd(fd: probe, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 200)
            let pollError = errno
            Darwin.close(probe)
            if ready < 0 {
                if pollError == EINTR { continue }
                throw ControlError.socket(pollError)
            }
            if ready == 0 { continue }
            lock.lock()
            guard listenFd >= 0 else { lock.unlock(); throw ControlError.socket(EBADF) }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            client = withUnsafeMutablePointer(to: &caddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listenFd, $0, &len) }
            }
            let acceptError = errno
            lock.unlock()
            if client >= 0 { break }
            if acceptError == EINTR || acceptError == EAGAIN || acceptError == EWOULDBLOCK { continue }
            throw ControlError.socket(acceptError)
        }

        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // accept() on a non-blocking listener inherits O_NONBLOCK on macOS.
        // readLoop expects a blocking socket with SO_RCVTIMEO; leaving it
        // non-blocking makes recv return EAGAIN immediately and spins a core.
        let clientFlags = fcntl(client, F_GETFL, 0)
        if clientFlags >= 0 { _ = fcntl(client, F_SETFL, clientFlags & ~O_NONBLOCK) }
        setNoDelay(client)

        lock.lock()
        guard listenFd >= 0 else {
            lock.unlock()
            Darwin.close(client)
            throw ControlError.socket(EBADF)
        }
        // A new client retires the old connection completely. Overwriting the
        // fd without closing it left the previous reader alive, appending its
        // bytes into this connection's shared framing buffer. Install the new
        // fd before onConnected runs: the host's callback immediately sends
        // hostState, and that write must reach this client rather than being
        // dropped (first connection) or sent to the previous one (reconnect).
        let previous = connFd
        connFd = client
        connectionGeneration &+= 1
        let generation = connectionGeneration
        buffer.removeAll()
        if previous >= 0, previous != client {
            shutdown(previous, SHUT_RDWR)
            Darwin.close(previous)
        }
        lock.unlock()

        var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        if inet_ntop(AF_INET, &caddr.sin_addr, &host, socklen_t(INET_ADDRSTRLEN)) != nil {
            onConnected?(String(cString: host))
        }

        lock.lock()
        let stillCurrent = connFd == client && connectionGeneration == generation
        lock.unlock()
        if stillCurrent { readLoop(client, generation: generation) }

        // Exactly one owner closes each accepted descriptor. A failed writer or
        // close() may already have closed it through closeLocked; closing the
        // raw number unconditionally then could close an unrelated reused fd.
        lock.lock()
        let ownsClose = connFd == client && connectionGeneration == generation
        if ownsClose {
            connFd = -1
            connectionGeneration &+= 1
        }
        lock.unlock()
        if ownsClose { Darwin.close(client) }
    }

    /// Client side: reads in the background.
    func startReading() {
        DispatchQueue(label: "dz.control.read", qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fd = self.connFd
            let generation = self.connectionGeneration
            self.lock.unlock()
            guard fd >= 0 else { return }
            self.readLoop(fd, generation: generation)
            // EOF, error or corruption ends the reader. Retire the connection
            // so isConnected reflects it and the descriptor is not leaked.
            // Only close if this reader still owns the installed fd; a
            // reconnect may have replaced it while readLoop was returning.
            self.lock.lock()
            let owned = self.connFd == fd && self.connectionGeneration == generation
            if owned { self.closeLocked() }
            self.lock.unlock()
            if owned { self.onDisconnect?() }
        }
    }

    /// Closes only the connected peer, leaving a host listener open. Used by
    /// the host's client-liveness watchdog.
    func closeConnection() {
        lock.lock()
        closeLocked()
        lock.unlock()
    }

    /// Whether a peer is on the other end right now.
    ///
    /// The clipboard's connection needs this rather than a flag of its own: a
    /// paste that arrives before the peer has connected, or after it has gone,
    /// has to fall back to the stream that every version still carries.
    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return connFd >= 0
    }

    @discardableResult
    func send(_ event: InputEvent) -> Bool { enqueue(.input(event)) }

    /// Sends one event in the packed form, which is where the bytes went.
    @discardableResult
    func sendPacked(_ event: InputEvent) -> Bool {
        guard isConnected else { return false }
        let framed = ControlFraming.encode(input: event)
        writeQueue.async { [weak self] in self?.write(framed) }
        return true
    }
    /// Sends one audio frame in the packed form, which is where the base64 and
    /// the per-frame JSON went.
    @discardableResult
    func sendPacked(audio packet: Data) -> Bool {
        guard isConnected else { return false }
        let framed = ControlFraming.encode(audio: packet)
        writeQueue.async { [weak self] in self?.write(framed) }
        return true
    }
    @discardableResult
    func send(capabilities: ClientCapabilities) -> Bool { enqueue(.capabilities(capabilities)) }
    @discardableResult
    func send(stats: SessionStats) -> Bool { enqueue(.stats(stats)) }
    /// Sends one clipboard payload, packed once the peer has said it reads that
    /// form. The default is the JSON form, which is what every version decodes.
    @discardableResult
    func send(clipboard: ClipboardPayload, packed: Bool = false) -> Bool {
        guard isConnected, let framed = ControlFraming.encode(clipboard: clipboard, packed: packed) else { return false }
        writeQueue.async { [weak self] in self?.write(framed) }
        return true
    }

    /// Sends a clipboard payload and says whether the connection took it.
    ///
    /// The write is asynchronous - it has to be, or a paste would block the
    /// thread that asked for it - so the answer arrives on the write queue.
    /// A false answer is a connection that has just been closed under a frame it
    /// could not finish, which is a paste that did not happen; the caller is the
    /// only one that can send it somewhere else.
    @discardableResult
    func send(clipboard: ClipboardPayload, packed: Bool = false,
              then: @escaping (Bool) -> Void) -> Bool {
        guard isConnected, let framed = ControlFraming.encode(clipboard: clipboard, packed: packed) else {
            then(false)
            return false
        }
        writeQueue.async { [weak self] in self?.write(framed, then: then) }
        return true
    }
    @discardableResult
    func send(configure: StreamSettings) -> Bool { enqueue(.configure(configure)) }
    @discardableResult
    func send(hostState: HostSessionState) -> Bool { enqueue(.hostState(hostState)) }
    @discardableResult
    func sendRequestKeyframe() -> Bool { enqueue(.requestKeyframe) }
    @discardableResult
    func send(audio: Data) -> Bool { enqueue(.audio(audio)) }
    @discardableResult
    func send(link: LinkReport) -> Bool { enqueue(.link(link)) }
    @discardableResult
    func send(display id: UInt32) -> Bool { enqueue(.display(id)) }
    /// Asks the other end how long a round trip takes, on this channel.
    @discardableResult
    func send(ping probe: RttProbe) -> Bool { enqueue(.ping(probe)) }
    @discardableResult
    func send(pong probe: RttProbe) -> Bool { enqueue(.pong(probe)) }
    @discardableResult
    func send(pointerCapture locked: Bool) -> Bool { enqueue(.pointerCapture(locked)) }
    func send(hostAction action: HostAction) -> Bool { enqueue(.hostAction(action)) }

    private func enqueue(_ message: ControlMessage) -> Bool {
        guard isConnected, let framed = ControlFraming.encode(message) else { return false }
        writeQueue.async { [weak self] in self?.write(framed) }
        return true
    }

    private func write(_ framed: Data, then: ((Bool) -> Void)? = nil) {
        let bytes = [UInt8](framed)
        lock.lock()
        let original = connFd
        let generation = connectionGeneration
        let timeout = writeTimeout
        guard original >= 0 else { lock.unlock(); then?(false); return }
        // dup while the lock excludes closeLocked/install: snapshotting then
        // unlocking before dup left a window where the descriptor number could
        // be closed and reused for something else.
        let fd = dup(original)
        lock.unlock()
        guard fd >= 0 else { then?(false); return }
        defer { Darwin.close(fd) }
        var sent = 0
        let deadline = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(max(0, timeout) * 1_000_000_000)
        while sent < bytes.count {
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
            let n = bytes.withUnsafeBufferPointer { ptr in
                Darwin.send(fd, ptr.baseAddress! + sent, bytes.count - sent, 0)
            }
            if n > 0 { sent += n; continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK),
               DispatchTime.now().uptimeNanoseconds < deadline {
                continue
            }
            // A total timeout or fatal socket error means the peer is not
            // reading. Stopping mid frame would make the peer read the next
            // message as the tail of this one and drop the session as corrupt,
            // so the connection ends here instead.
            break
        }
        if sent < bytes.count {
            NSLog("dz: control write stopped after %d of %d bytes", sent, bytes.count)
            lock.lock()
            let closed = connFd == original && connectionGeneration == generation
            if closed { closeLocked() }
            lock.unlock()
            if closed { onDisconnect?() }
            then?(false)
            return
        }
        then?(true)
    }

    /// Closes the connection. The caller holds the lock.
    private func closeLocked() {
        if connFd >= 0 {
            shutdown(connFd, SHUT_RDWR)
            Darwin.close(connFd)
            connFd = -1
            connectionGeneration &+= 1
        }
    }

    private func readLoop(_ fd: Int32, generation: UInt64) {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            lock.lock()
            guard connFd == fd, connectionGeneration == generation else { lock.unlock(); return }
            let probe = dup(fd)
            lock.unlock()
            guard probe >= 0 else { return }
            let n = recv(probe, &chunk, chunk.count, 0)
            let recvError = errno
            Darwin.close(probe)
            if n < 0, recvError == EINTR { continue }
            if n < 0, recvError == EAGAIN || recvError == EWOULDBLOCK {
                // A new client may be waiting in the backlog while this one is
                // half-open. Return so acceptAndRead can retire this connection
                // and accept the replacement instead of waiting for a FIN that
                // may never arrive.
                lock.lock()
                let listener = listenFd
                lock.unlock()
                if listener >= 0 {
                    var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd, 1, 0) > 0 { return }
                }
                continue
            }
            if n > 0 {
                lock.lock()
                // A superseded reader may wake with bytes already in flight.
                // Only the connection currently installed owns the buffer and
                // may deliver messages.
                guard connFd == fd, connectionGeneration == generation else { lock.unlock(); return }
                buffer.append(contentsOf: chunk[0..<n])
                var corrupted = false
                let frames = ControlFraming.takeFrames(&buffer, corrupted: &corrupted)
                lock.unlock()
                for body in frames {
                    // A reconnect can install a new connection and clear the
                    // buffer while these messages are being delivered. Verify
                    // this reader still owns the connection before handing
                    // each message to the session.
                    lock.lock()
                    let current = connFd == fd && connectionGeneration == generation
                    lock.unlock()
                    guard current else { return }
                    if let message = ControlFraming.decode(body) {
                        onMessage?(message)
                    }
                }
                if corrupted {
                    NSLog("dz: control stream is corrupt; dropping the client")
                    return
                }
                continue
            }
            return
        }
    }

    func close() {
        lock.lock()
        closeLocked()
        if listenFd >= 0 { shutdown(listenFd, SHUT_RDWR); Darwin.close(listenFd); listenFd = -1 }
        lock.unlock()
    }

    deinit { close() }
}

/// The clipboard's own connection: one TCP stream that carries clipboard
/// payloads and nothing else.
///
/// It exists because input and clipboard shared a stream. An 8 MB screenshot is
/// 11 MB of JSON on the wire, which is a second on a link of the kind this is
/// meant to work over, and everything behind it waited: the pointer, and the
/// requestKeyframe that is the video path's only refresh between intra
/// pictures. That pause was measured at 1.35 s of pointer input and 1.33 s on
/// the keyframe request, against 5 ms once the paste had a connection of its
/// own.
///
/// A paste is bulk and ordered, so it wants its own connection rather than a
/// bigger share of the control one: TCP already orders and delivers it, and
/// nothing latency-critical is queued behind it there. The framing is the
/// control stream's, unchanged - a four byte length and the same body, packed or
/// JSON - so the payload shape, the size cap and the echo guard are identical on
/// both paths and a paste that moves here is the same bytes it was. What it does not
/// carry is every other kind: one it does not know is dropped, which is what
/// every other addition here does rather than failing the connection.
///
/// Both ends use it both ways. The client listens and advertises the port; the
/// host connects, and says in its state that it did; the client then sends its
/// own copies there too. Either end that predates this offers or reports
/// nothing, and the clipboard stays on the control stream for the whole session.
final class ClipboardStream {
    /// Called with each payload the other end sent, on the reading thread.
    var onPayload: ((ClipboardPayload) -> Void)?
    private let channel: ControlChannel

    private init(_ channel: ControlChannel) {
        self.channel = channel
        // A clipboard connection is quiet between pastes, so it is the one
        // connection on this app that needs a probe: nothing else would ever
        // notice a peer that went away without closing.
        channel.keepalive = true
        // Bulk clipboard payloads can legitimately take longer than a small
        // control frame to drain on a slow link.
        channel.setWriteTimeout(60)
        channel.enableKeepalive()
        channel.onMessage = { [weak self] message in
            guard case .clipboard(let payload) = message else { return }
            self?.onPayload?(payload)
        }
    }

    /// Client side: binds the port its capabilities advertise.
    static func listen(port: UInt16) throws -> ClipboardStream {
        ClipboardStream(try ControlChannel.listen(port: port))
    }

    /// Host side: opens the port the client advertised.
    static func connect(host: String, port: UInt16,
                        timeout: TimeInterval = 4) throws -> ClipboardStream {
        ClipboardStream(try ControlChannel(host: host, port: port, timeout: timeout))
    }

    /// Host side: blocks until the client goes away.
    func acceptAndRead() throws { try channel.acceptAndRead() }

    /// Client side: reads in the background.
    func startReading() { channel.startReading() }

    /// A peer is connected, so a paste has somewhere to go.
    var isConnected: Bool { channel.isConnected }

    /// Sends one payload, packed once the peer has said it reads that form. The
    /// default is the JSON form, which is what every version decodes.
    @discardableResult
    func send(_ payload: ClipboardPayload, packed: Bool = false) -> Bool {
        channel.send(clipboard: payload, packed: packed)
    }

    /// Sends one payload and reports, on the write queue, whether the connection
    /// took it. A false answer has to be retried on the control stream: the
    /// alternative is a paste that vanished.
    @discardableResult
    func send(_ payload: ClipboardPayload, packed: Bool = false,
              then: @escaping (Bool) -> Void) -> Bool {
        channel.send(clipboard: payload, packed: packed, then: then)
    }

    func close() { channel.close() }

    deinit { close() }
}
