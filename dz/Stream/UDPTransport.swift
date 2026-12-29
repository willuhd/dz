//
//  UDPTransport.swift
//  dz
//
//  Sends and receives VideoPackets over plain UDP.
//
//  Nothing is adapted here. Loss is expected and handled by reassembly and, in
//  time, parity; the transport itself does not retransmit and does not pace.
//  A retransmit would cost a round trip we do not have on a 300 ms link.
//

import Foundation

enum TransportError: Error, CustomStringConvertible {
    case socket(Int32)
    case bind(Int32)
    case address(String)

    var description: String {
        switch self {
        case .socket(let e): return "socket failed: \(String(cString: strerror(e)))"
        case .bind(let e): return "bind failed: \(String(cString: strerror(e)))"
        case .address(let a): return "bad address: \(a)"
        }
    }
}

/// One-way video sender. Fire and forget: a datagram that is lost is lost.
final class VideoSender {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var to = sockaddr_in()

    init(host: String, port: UInt16) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw TransportError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // A larger send buffer keeps a keyframe from being carved up by the
        // scheduler; the receiver reorders anyway, but fewer drops is cheaper.
        var buffer: Int32 = 4 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))

        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = port.bigEndian
        guard let resolved = NetworkAddress.ipv4(host) else {
            Darwin.close(fd); fd = -1
            throw TransportError.address(host)
        }
        guard inet_pton(AF_INET, resolved, &to.sin_addr) == 1 else {
            Darwin.close(fd); fd = -1
            throw TransportError.address(host)
        }
    }

    @discardableResult
    func send(_ packet: VideoPacket) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return false }
        let datagram = packet.encoded()
        var written = -1
        datagram.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var addr = to
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    written = sendto(fd, base, datagram.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return written == datagram.count
    }

    /// Sends a batch and reports what the kernel actually took, so the host's
    /// counters do not claim datagrams that failed in sendto.
    @discardableResult
    func send(_ packets: [VideoPacket]) -> (packets: Int, bytes: Int) {
        var sentPackets = 0
        var sentBytes = 0
        for packet in packets where send(packet) {
            sentPackets += 1
            sentBytes += VideoPacket.headerSize + packet.payload.count
        }
        return (sentPackets, sentBytes)
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    deinit { close() }
}

/// One-way video receiver.
final class VideoReceiver {
    /// Guarded by `lock`: receive() holds it across recv, so close() waits
    /// for the in-flight recv to return instead of closing the fd under it.
    private let lock = NSLock()
    private var fd: Int32 = -1

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw TransportError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var buffer: Int32 = 8 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        // Wildcard, so a datagram from the tailnet is accepted. The session is
        // expected to sit behind an encrypted overlay rather than a plain LAN.
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else {
            let e = errno; Darwin.close(fd); fd = -1
            throw TransportError.bind(e)
        }
    }

    /// Blocks until a datagram arrives or the timeout expires. Returns nil on
    /// timeout, and on any datagram that is not a well-formed dz packet.
    /// Reused across calls: a fresh 64 KB zeroed buffer per datagram is 64 MB a
    /// second of pointless work at a thousand packets a second.
    private var scratch = [UInt8](repeating: 0, count: 2_048)
    private var appliedTimeout: TimeInterval = -1

    func receive(timeout: TimeInterval) -> VideoPacket? {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return nil }
        if timeout != appliedTimeout {
            var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            appliedTimeout = timeout
        }

        let n = recv(fd, &scratch, scratch.count, 0)
        guard n > 0 else { return nil }
        // The slice is copied once, here, and handed straight to the parser.
        return scratch.withUnsafeBufferPointer { buffer in
            VideoPacket.decode(Data(bytes: buffer.baseAddress!, count: n))
        }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    deinit { close() }
}
