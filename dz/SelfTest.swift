//
//  SelfTest.swift
//  dz
//
//  Exercises everything that can be exercised without a second machine:
//  encode, wire format, UDP, FEC recovery, decode, colour fidelity through the
//  display converter, and the control channel.
//
//      dz.app/Contents/MacOS/dz --selftest
//
//  Two things are deliberately outside this: screen capture and drawing to a
//  window. Both need a user grant or a visible screen, and both are reported by
//  --capture-check instead.
//

import Foundation
import AppKit
import QuartzCore
import CoreVideo
import VideoToolbox
import Metal
import MetalKit

enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        say("dz self test")

        if !pipelineTest() { failures += 1 }
        if !fragmentationTest() { failures += 1 }
        if !pacingTest() { failures += 1 }
        if !colourTest() { failures += 1 }
        if !controlTest() { failures += 1 }
        if !roundTripTest() { failures += 1 }
        if !configurationTest() { failures += 1 }
        if !presetClampTest() { failures += 1 }
        if !rateControlTest() { failures += 1 }
        if !bitrateCeilingTest() { failures += 1 }
        if !largeFrameTest() { failures += 1 }
        if !clipboardTest() { failures += 1 }
        if !clipboardPathTest() { failures += 1 }
        if !clipboardPackedTest() { failures += 1 }
        if !orderingTest() { failures += 1 }
        if !audioTest() { failures += 1 }
        if !audioPathTest() { failures += 1 }
        if !inputCodecTest() { failures += 1 }
        if !hostileWireTest() { failures += 1 }
        if !keyframeTest() { failures += 1 }
        if !requestedKeyframeQualityTest() { failures += 1 }
        if !intraPeriodTest() { failures += 1 }
        if !renderTest() { failures += 1 }
        if !rendererColorTest() { failures += 1 }
        if !resolutionSwitchTest() { failures += 1 }
        if !qualityTest() { failures += 1 }
        if !displaySwitchTest() { failures += 1 }
        if !displayOwnershipTest() { failures += 1 }
        if !filesContainmentTest() { failures += 1 }
        if !windowModeTest() { failures += 1 }
        // No environment-variable launch of a windowed test from the gate. A
        // self test that shows frames on the user's desktop is not a diagnostic
        // they asked for; the frame-clock instrument stays code, not a mode.
        say(failures == 0 ? "PASS" : "FAIL: " + String(failures) + " check(s) failed")
        return failures == 0 ? 0 : 1
    }

    // MARK: - ports

    /// A port this suite may bind, asked of the kernel instead of written down.
    ///
    /// Every socket in this file used to be pointed at a number from a fixed
    /// table, 47_150 to 47_199. A number written down is a claim about the whole
    /// machine, and the claim is false the moment anything else holds it: the
    /// suite then fails with `Address already in use`, which is a verdict about
    /// somebody else's socket and not about dz. That happened three times in one
    /// afternoon - once it cost the orchestrator a run chasing a phantom - and it
    /// is also why two suites could not run at once: both were asking for the
    /// same numbers. dz's own ports are 47_900-47_902, close enough that the
    /// next port the app took would have landed inside the table.
    ///
    /// So no number is named anywhere in the test path. `free()` binds an
    /// ephemeral socket, reads the number back off it, and checks the same number
    /// is free for the other transport as well - this file speaks both, control
    /// and clipboard over TCP, video and audio over UDP, and one half would
    /// otherwise take the port out from under the other. Where the socket itself
    /// belongs to this file (`PacingSink`, `ThrottledLink`) the port is not even
    /// asked for: it is bound as 0 and read back with `getsockname`, so there is
    /// no window at all between choosing a port and listening on it.
    private enum Ports {
        /// A number the kernel has just handed this process, seen free for both
        /// transports.
        static func free() throws -> UInt16 {
            // The retry is for the microseconds between handing a number back and
            // the real listener taking it, not for a fixed port's whole-run
            // collision: another process can win that window, and the answer to
            // that is a different number.
            for _ in 0..<32 {
                // Bind the wildcard, which is what the receivers do: a number the
                // wildcard can take is one no specific binding is holding either.
                let probe = socket(AF_INET, SOCK_DGRAM, 0)
                guard probe >= 0 else { throw TransportError.socket(errno) }
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr.s_addr = INADDR_ANY
                let bound = withUnsafePointer(to: &addr) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bound == 0 else {
                    let error = errno
                    Darwin.close(probe)
                    throw TransportError.bind(error)
                }
                var assigned = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let read = withUnsafeMutablePointer(to: &assigned) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(probe, $0, &length)
                    }
                }
                let readError = errno
                Darwin.close(probe)
                guard read == 0 else { throw TransportError.bind(readError) }
                let port = UInt16(bigEndian: assigned.sin_port)
                if accepts(SOCK_STREAM, port) { return port }
            }
            // Thirty-two numbers in a row all taken on one transport is not a
            // machine this test can run on, and saying so is better than binding
            // a number that is not free.
            throw TransportError.bind(EADDRINUSE)
        }

        /// Whether a socket of this transport can still take the number.
        private static func accepts(_ transport: Int32, _ port: UInt16) -> Bool {
            let fd = socket(AF_INET, transport, 0)
            guard fd >= 0 else { return false }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let ok = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            Darwin.close(fd)
            return ok == 0
        }
    }

    // MARK: - transport and codec

    private static func pipelineTest() -> Bool {
        var settings = StreamSettings()
        settings.width = 640
        settings.height = 360
        settings.frameRate = 60
        settings.bitrate = 2_000_000
        settings.preset = 10
        let frames = 30
        say("profile: " + settings.summary)

        do {
            let port = try Ports.free()
            settings = try settings.validated()
            let encoder = try AV1Encoder(settings: settings)
            let decoder = try AV1Decoder()
            let sender = try VideoSender(host: "127.0.0.1", port: port)
            let receiver = try VideoReceiver(port: port)
            let assembler = FrameAssembler(maxAgeSeconds: 2)

            let w = settings.width
            let h = settings.height
            let lumaBytes = w * h
            let chromaBytes = (w / 2) * (h / 2)
            var frame = [UInt8](repeating: 0, count: lumaBytes + chromaBytes * 2)
            var packets = 0
            var index: UInt32 = 0

            for f in 0..<frames {
                for y in 0..<h {
                    for x in 0..<w { frame[y * w + x] = UInt8((x + y + f * 4) & 0xFF) }
                }
                for i in 0..<(chromaBytes * 2) { frame[lumaBytes + i] = 128 }
                for (offset, packet) in try encodeFrame(encoder, frame, index: index,
                                                        keyframe: index % 60 == 0,
                                                        parity: settings.fecOverhead,
                                                        sender: sender) {
                    packets += 1
                    index = index &+ 1
                    _ = offset
                    _ = packet
                }
            }
            for packet in try encoder.finish() {
                for part in VideoFragmenter.fragments(for: packet, frameIndex: index,
                                                      timestampMicros: UInt64(index) * 16666,
                                                      keyframe: false, mtu: VideoPacket.defaultMTU,
                                                      parityOverhead: settings.fecOverhead) {
                    sender.send(part)
                }
                packets += 1
                index = index &+ 1
            }

            var framesOut = 0
            var discarded = 0
            var deadline = Date().addingTimeInterval(5)
            while framesOut < packets {
                guard let packet = receiver.receive(timeout: 0.2) else {
                    assembler.expireStale()
                    if Date() > deadline { break }
                    continue
                }
                if !packet.isParity, packet.fragmentIndex == 0, packet.frameIndex % 3 == 0 {
                    discarded += 1
                    continue
                }
                guard let whole = assembler.ingest(packet) else { continue }
                if try decoder.decode(whole) != nil {
                    framesOut += 1
                    deadline = Date().addingTimeInterval(5)
                }
            }

            say("  transport: " + String(packets) + " frames, dropped " + String(discarded)
                + " fragments, recovered " + String(assembler.recovered)
                + ", decoded " + String(framesOut))
            if assembler.recovered == 0 { say("  FAIL: parity never used"); return false }
            if framesOut != packets { say("  FAIL: frames lost"); return false }
            return true
        } catch {
            say("  FAIL: " + String(describing: error))
            return false
        }
    }

    private static func encodeFrame(_ encoder: AV1Encoder, _ frame: [UInt8], index: UInt32,
                                    keyframe: Bool, parity: Double,
                                    sender: VideoSender) throws -> [(Int, Data)] {
        var scratch = frame
        let encoded = try scratch.withUnsafeMutableBytes { raw -> [Data] in
            try encoder.encode(i420: raw.baseAddress!)
        }
        var out: [(Int, Data)] = []
        for (offset, packet) in encoded.enumerated() {
            let parts = VideoFragmenter.fragments(for: packet, frameIndex: index,
                                                  timestampMicros: UInt64(index) * 16666,
                                                  keyframe: keyframe,
                                                  mtu: VideoPacket.defaultMTU,
                                                  parityOverhead: parity)
            sender.send(parts)
            out.append((offset, packet))
        }
        return out
    }

    // MARK: - wire format

    /// What a frame costs on the wire, and that what arrives is exactly what
    /// was sent.
    ///
    /// This is the measurement the protocol work is judged on. A frame is
    /// fragmented and the bytes handed to the socket are counted, not
    /// predicted, so padding, headers and parity show up as numbers instead of
    /// as an opinion. The tail case is the one that used to transmit its own
    /// zeros.
    private static func fragmentationTest() -> Bool {
        let mtu = VideoPacket.defaultMTU
        let room = mtu - VideoPacket.headerSize
        var ok = true

        // The ratio, as the user sets it, against what it actually buys.
        let ratios: [(blocks: Int, overhead: Double, want: Int)] = [
            (1, 0.10, 1),    // one datagram: parity is what keeps its loss from breaking the chain
            (2, 0.10, 1),    // a flat floor of two doubled the cheapest frame
            (4, 0.10, 1),    // 0.4 blocks rounds up to one
            (12, 0.10, 2),   // 1.2 blocks rounds up to two, and that is the setting
            (100, 0.20, 20),
        ]
        for c in ratios {
            let got = FEC.parityCount(for: c.blocks, overhead: c.overhead)
            if got != c.want {
                say("  FAIL: parity for \(c.blocks) blocks at \(c.overhead) was \(got), not \(c.want)")
                ok = false
            }
        }

        func payload(_ size: Int) -> Data {
            var out = Data(capacity: size)
            for i in 0..<size { out.append(UInt8(truncatingIfNeeded: i &* 31 &+ 7)) }
            return out
        }

        func measure(_ size: Int) -> Int {
            let source = payload(size)
            let parts = VideoFragmenter.fragments(for: source, frameIndex: 0, timestampMicros: 0,
                                                  keyframe: true, mtu: mtu, parityOverhead: 0.10)
            let data = parts.filter { !$0.isParity }
            let parity = parts.count - data.count
            let wire = parts.reduce(0) { $0 + VideoPacket.headerSize + $1.payload.count }
            let expectedFragments = max(1, (size + room - 1) / room)
            if data.count != expectedFragments {
                say("  FAIL: \(size) bytes made \(data.count) fragments, not \(expectedFragments)")
                ok = false
            }
            // Every data fragment but the last is a full block; the last is
            // exactly what was left over, with its padding left unsent.
            if let last = data.last, last.payload.count != size - (data.count - 1) * room {
                say("  FAIL: \(size) bytes: last fragment carried \(last.payload.count) bytes")
                ok = false
            }
            let expectedWire = data.reduce(0) { $0 + VideoPacket.headerSize + $1.payload.count }
                + parity * (VideoPacket.headerSize + room)
            if wire != expectedWire {
                say("  FAIL: \(size) bytes: wire was \(wire), not \(expectedWire)")
                ok = false
            }
            // And it has to come back out byte for byte.
            let assembler = FrameAssembler(maxAgeSeconds: 2)
            var assembled: Data?
            for part in parts { if let whole = assembler.ingest(part) { assembled = whole } }
            if assembled != source {
                say("  FAIL: \(size) bytes did not reassemble")
                ok = false
            }
            return wire
        }

        for size in [1, 1_175, 1_176, 1_177, 5_000, 13_333, 40_000] { _ = measure(size) }

        // The overhead a session actually pays, per frame size.
        var table: [String] = []
        for size in [1_200, 3_000, 13_333, 40_000, 120_000] {
            let wire = measure(size)
            table.append("\(size) B -> \(wire) B (+\(String(format: "%.1f", (Double(wire) / Double(size) - 1) * 100))%)")
        }
        say("  wire: " + table.joined(separator: ", "))
        return ok
    }
    // MARK: - large frames

    /// The small-frame path fits a picture in one fragment, so it never
    /// exercises reassembly or parity the way a real session does. This drives
    /// 1080p through fragmentation, loss and recovery and requires every frame
    /// to decode.
    private static func largeFrameTest() -> Bool {
        var settings = StreamSettings()
        settings.width = 1920
        settings.height = 1080
        settings.frameRate = 60
        settings.bitrate = 8_000_000
        settings.preset = 10
        settings.fecOverhead = 0.2
        do {
            settings = try settings.validated()
            let encoder = try AV1Encoder(settings: settings)
            let decoder = try AV1Decoder()
            let w = settings.width, h = settings.height
            let luma = w * h, chroma = (w / 2) * (h / 2)
            var frame = [UInt8](repeating: 96, count: luma + chroma * 2)
            let assembler = FrameAssembler(maxAgeSeconds: 3)
            var index: UInt32 = 0
            var decoded = 0, fragments = 0, dropped = 0

            func deliver(_ packet: Data, dropSecondFragment: Bool) throws {
                let parts = VideoFragmenter.fragments(for: packet, frameIndex: index,
                                                      timestampMicros: UInt64(index) * 16666,
                                                      keyframe: index == 0,
                                                      mtu: VideoPacket.defaultMTU,
                                                      parityOverhead: settings.fecOverhead)
                let current = index
                index += 1
                fragments += parts.count
                var whole: Data?
                // Only lose a fragment when parity can still cover it. An
                // unrecoverable frame breaks the reference chain and every
                // later frame fails, which is a different failure than the one
                // this test is about.
                let parityCount = parts.filter { $0.isParity }.count
                let canLose = parityCount >= 2
                let lastParity = canLose ? parts.lastIndex { $0.isParity } : nil
                for (offset, part) in parts.enumerated() {
                    if canLose, dropSecondFragment, offset == 1, !part.isParity {
                        dropped += 1
                        continue
                    }
                    // Lose a parity fragment too. Recovery has to cope with
                    // arriving parity being sparse, which is what a real link
                    // does; filling the gap with an empty block solved the
                    // wrong system and produced frames that decoded to noise.
                    if let lastParity, dropSecondFragment, offset == lastParity {
                        dropped += 1
                        continue
                    }
                    if let produced = assembler.ingest(part) { whole = produced }
                }
                if let whole, try decoder.decode(whole) != nil { decoded += 1 }
                _ = current
            }

            for f in 0..<10 {
                for y in stride(from: 0, to: h, by: 4) {
                    for x in 0..<w { frame[y * w + x] = UInt8((x &* 3 &+ y &+ f &* 7) & 0xFF) }
                }
                let packets = try frame.withUnsafeMutableBytes { try encoder.encode(i420: $0.baseAddress!) }
                for packet in packets { try deliver(packet, dropSecondFragment: index > 0 && index % 4 == 0) }
            }
            for packet in try encoder.finish() { try deliver(packet, dropSecondFragment: false) }

            say("  1080p: " + String(fragments) + " fragments, " + String(dropped)
                + " dropped, " + String(assembler.recovered) + " recovered, "
                + String(decoded) + " decoded of " + String(index))
            guard decoded > 0, decoded == Int(index) else {
                say("  FAIL: 1080p frames did not all decode")
                return false
            }
            return true
        } catch {
            say("  FAIL: 1080p: " + String(describing: error))
            return false
        }
    }

    // MARK: - colour

    /// A known colour has to survive encode, decode and the converter that
    /// feeds the renderer. This is the check that catches a valid bitstream
    /// carrying the wrong picture.
    private static func colourTest() -> Bool {
        do {
            var settings = StreamSettings()
            settings.width = 320
            settings.height = 240
            settings.frameRate = 30
            settings.bitrate = 1_000_000
            settings.preset = 10
            settings = try settings.validated()

            let encoder = try AV1Encoder(settings: settings)
            let decoder = try AV1Decoder()
            let display = try DisplayConverter()

            let w = settings.width
            let h = settings.height
            let lumaBytes = w * h
            let chromaBytes = (w / 2) * (h / 2)
            // Video-range red, the values measured out of the capture converter.
            var frame = [UInt8](repeating: 63, count: lumaBytes)
            frame += [UInt8](repeating: 102, count: chromaBytes)
            frame += [UInt8](repeating: 240, count: chromaBytes)

            var packets: [Data] = []
            for _ in 0..<6 {
                packets += try frame.withUnsafeMutableBytes { raw -> [Data] in
                    try encoder.encode(i420: raw.baseAddress!)
                }
            }
            packets += try encoder.finish()
            guard !packets.isEmpty else { say("  FAIL: nothing encoded"); return false }

            var last: CVPixelBuffer?
            for packet in packets {
                if let decoded = try decoder.decode(packet) { last = decoded }
            }
            guard let decoded = last else { say("  FAIL: nothing decoded"); return false }

            let bgra = try display.convert(decoded)
            CVPixelBufferLockBaseAddress(bgra, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(bgra, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(bgra) else {
                say("  FAIL: no pixels"); return false
            }
            let stride = CVPixelBufferGetBytesPerRow(bgra)
            let mid = (h / 2) * stride + (w / 2) * 4
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            let b = Int(pixels[mid]), g = Int(pixels[mid + 1]), r = Int(pixels[mid + 2])
            say("  colour: centre pixel RGB(" + String(r) + ", " + String(g) + ", " + String(b) + ")")
            guard r > 180, g < 90, b < 90 else {
                say("  FAIL: red did not survive the round trip")
                return false
            }
            return true
        } catch {
            say("  FAIL: " + String(describing: error))
            return false
        }
    }

    // MARK: - control channel

    /// Two clients in turn on one listener, and a message back from the host.
    /// The host used to close its listening socket when a client connected, so
    /// a second connection was impossible without restarting the session.
    private static func controlTest() -> Bool {
        do {
            let port = try Ports.free()
            let host = try ControlChannel.listen(port: port)
            var seen: [Int] = []
            var accepts = 0
            host.onMessage = { message in
                if case .input(let event) = message { seen.append(Int(event.code)) }
            }
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                while accepts < 2 {
                    guard (try? host.acceptAndRead()) != nil else { break }
                    accepts += 1
                }
                finished.signal()
            }
            Thread.sleep(forTimeInterval: 0.2)

            let first = try ControlChannel(host: "127.0.0.1", port: port)
            var one = InputEvent(kind: .keyDown)
            one.code = 42
            _ = first.send(one)
            Thread.sleep(forTimeInterval: 0.3)
            first.close()
            Thread.sleep(forTimeInterval: 0.3)

            let second = try ControlChannel(host: "127.0.0.1", port: port)
            var two = InputEvent(kind: .keyDown)
            two.code = 43
            _ = second.send(two)
            Thread.sleep(forTimeInterval: 0.3)

            var gotStats = false
            let statsArrived = DispatchSemaphore(value: 0)
            second.onMessage = { message in
                if case .stats = message { gotStats = true; statsArrived.signal() }
            }
            second.startReading()
            var stats = SessionStats(role: "host", fps: 60, framesSent: 1, packetsSent: 2,
                                     bytesSent: 3, framesSkipped: 0, targetFps: 75, timestampMicros: 0)
            stats.targetFps = 75
            _ = host.send(stats: stats)
            _ = statsArrived.wait(timeout: .now() + 2)

            second.close()
            host.close()
            _ = finished.wait(timeout: .now() + 1)

            let events = String(describing: seen)
            let reconnects = String(accepts)
            let statsState = gotStats ? "ok" : "MISSING"
            say("  control: events " + events + ", reconnects " + reconnects + ", stats " + statsState)
            guard seen == [42, 43], accepts == 2, gotStats else {
                say("  FAIL: control channel did not survive a reconnect")
                return false
            }
            return true
        } catch {
            say("  FAIL: control channel: " + String(describing: error))
            return false
        }
    }

    // MARK: - contention

    /// What the machine was doing while a wall-clock assertion was measured.
    ///
    /// A number about time is a verdict about dz only when the machine was quiet
    /// enough to answer the question. p6 recorded `rtt: 29 samples spread over
    /// 3.67 ms` and `3.01 ms` against a 2 ms limit on runs that were
    /// otherwise green, with another unit's compiler running, where the same binary
    /// on an idle machine reports 0.09 ms; one spin thread per core on this machine
    /// moves the paced keyframe from `2 back to back, 0.4% of gaps under 0.5
    /// ms` to `25 back to back, 42%`. Nothing in the code moved in
    /// either case.
    ///
    /// So the assertions that time the machine rather than the code ask this
    /// first, and it is measured rather than guessed: a thread spins alongside the
    /// measurement and records every gap between two reads of its own monotonic
    /// clock. A gap is the machine taking this process off a core, which is the
    /// only thing that inflates one loopback round trip by 3.6 ms, or hands a
    /// paced reader twenty datagrams at once.
    ///
    /// Two readings, because the two effects are not the same shape. The worst
    /// single gap is what one measurement can be inflated by. The total time lost
    /// to gaps over a millisecond is what a reader or a pacer misses in a window,
    /// and therefore what it can batch up or drop - and the share of the window is
    /// what matters, so `lost` divides by the window the sampler covered.
    ///
    /// The thresholds are measured too, on this machine: an idle one (load average
    /// 1.9-4.2 of 18 cores, with other units' builds running, which is not the
    /// same thing as interference) gives a worst gap of 0.01-0.15 ms over 300 ms
    /// and no lost time at all; one spinning thread per core gives 2-5 ms, and
    /// thirty-six give 16-38 ms. Half a millisecond is the quiet band rounded up by
    /// an order of magnitude and four times below the smallest loaded reading; five
    /// percent of a window is more lost time than any quiet reading here shows.
    struct Stalls {
        /// The longest single gap the sampling thread saw, in milliseconds: what
        /// one measurement can be inflated by.
        var pauseMs = 0.0
        /// Every gap over a millisecond, added up: the time this process spent off
        /// a core, which is what a reader or a pacer has to make up for later.
        var lostMs = 0.0
        /// How long the sampler ran, so `lostMs` can be read as a share.
        var windowMs = 0.0
        /// Gaps over a millisecond, and clock reads in the window.
        var over1ms = 0
        var spins = 0
        /// The kernel's one-minute load average and the cores it is measured on.
        /// Not a threshold on its own: it is the slow, machine-wide reading that
        /// says whether something sustained was going on, and it is printed with
        /// every verdict so a reader can tell a busy box from a quiet one.
        var loadAverage = 0.0
        var cores = 1

        /// The share of the window this process was off a core for.
        var lost: Double { windowMs > 0 ? min(1, lostMs / windowMs) : 0 }

        /// A single gap long enough to move a millisecond-scale number, or enough
        /// lost time to make the window unrepresentative, or a load average over
        /// half the cores. Any one of them is enough to stop judging.
        var contended: Bool {
            pauseMs >= Stalls.pauseThresholdMs || lost >= Stalls.lostThreshold
                || loadAverage >= Double(cores) / 2
        }
        static let pauseThresholdMs = 0.5
        static let lostThreshold = 0.05

        /// One line, so a reader can see what the numbers below were measured on.
        var why: String {
            String(format: "%@: load average %.2f on %d cores, worst pause %.2f ms, %.1f%% of the window off a core in %d gaps over 1 ms (%d clock reads)",
                   contended ? "CONTENDED" : "quiet", loadAverage, cores, pauseMs,
                   lost * 100, over1ms, spins)
        }
    }

    /// One spinning thread for the length of a measurement.
    ///
    /// The smallest thing that can answer the question: no sleep, no socket, no
    /// allocation in the loop, so a gap between two reads of its own clock is the
    /// machine's doing and not its own. Default quality of service on purpose - it
    /// is meant to be treated like ordinary work, which is what the code under
    /// measurement is - and it gives up by itself after `seconds`, so a
    /// test that throws its way out cannot leave a thread spinning behind it.
    private final class PauseSampler {
        private let lock = NSLock()
        private var running = true
        private var stopped = false
        private var reading = Stalls()
        private let seconds: Double
        private let done = DispatchSemaphore(value: 0)

        init(seconds: Double) { self.seconds = seconds }

        func start() {
            let thread = Thread { [self] in
                var result = Stalls()
                let begin = DispatchTime.now().uptimeNanoseconds
                let deadline = begin &+ UInt64(seconds * 1e9)
                var last = begin
                spinning: while true {
                    // The flag costs a lock, so it is read once every few thousand
                    // spins: an iteration of the loop below is twenty nanoseconds.
                    lock.lock(); let go = running; lock.unlock()
                    guard go else { break }
                    for _ in 0..<4_096 {
                        let now = DispatchTime.now().uptimeNanoseconds
                        if now >= deadline { break spinning }
                        let gap = Double(now &- last) / 1_000_000
                        if gap > result.pauseMs { result.pauseMs = gap }
                        if gap > 1 { result.over1ms += 1; result.lostMs += gap }
                        last = now
                        result.spins += 1
                    }
                }
                result.windowMs = Double(DispatchTime.now().uptimeNanoseconds &- begin) / 1_000_000
                lock.lock(); reading = result; lock.unlock()
                done.signal()
            }
            thread.qualityOfService = .default
            thread.start()
        }

        /// Stops the thread and answers what it saw, read against the machine's own
        /// load average. A second call is safe and answers the same numbers.
        func stop() -> Stalls {
            lock.lock()
            running = false
            let wait = !stopped
            stopped = true
            lock.unlock()
            if wait { done.wait() }
            lock.lock()
            var stalls = reading
            lock.unlock()
            var loads = [Double](repeating: 0, count: 3)
            stalls.loadAverage = getloadavg(&loads, 3) == 3 ? loads[0] : -1
            stalls.cores = ProcessInfo.processInfo.activeProcessorCount
            return stalls
        }
    }

    /// Judges one wall-clock number, and says which of three things it is.
    ///
    /// The limit is dz's and it does not move: widening a number that a real
    /// regression would also pass is not a fix, and every limit here is the one the
    /// assertion already carried. What the machine adds is an allowance, in the
    /// assertion's own unit, taken from what this process was measured to be doing
    /// during that very measurement - and only inside that allowance is the
    /// assertion UNMEASURED instead of red. Anything the machine cannot explain
    /// still fails, which is what keeps this from being a way to stop looking: a
    /// pacer that hands its frame to the socket in one loop arrives as 282 back to
    /// back where a stalled reader hands back a couple of dozen, and no amount of
    /// load turns a constant into a measurement.
    ///
    /// Returns true when the assertion is red.
    @discardableResult
    private static func wallClock(_ observation: String, observed: Double, limit: Double,
                                  allowance: Double, stalls: Stalls, unit: String = "",
                                  digits: Int = 2, so why: String) -> Bool {
        guard observed > limit else { return false }
        func n(_ value: Double) -> String { String(format: "%.\(digits)f", value) + unit }
        let room = limit + allowance
        if stalls.contended, observed <= room {
            say("  UNMEASURED: " + observation + ": over the " + n(limit)
                + " limit, but inside the " + n(room) + " this machine's own "
                + String(format: "%.2f", stalls.pauseMs) + " ms pause allows. "
                + stalls.why + "; not a verdict about dz.")
            return false
        }
        say("  FAIL: " + observation + ": over the " + n(limit) + " limit"
            + (stalls.contended
               ? ", past the " + n(room) + " this machine allows (" + stalls.why + ")"
               : "")
            + ", so " + why)
        return true
    }

    // MARK: - round trip

    /// The round trip, measured the way the app measures it, and the number it
    /// replaced.
    ///
    /// Three things, all on real sockets. Thirty round trips over loopback
    /// through the real ping / echo / pong path, reported as min / median / max
    /// and smoothed. Then the cross-clock arithmetic the video path used,
    /// reproduced because it is deleted, run over real datagrams: what it reads
    /// when both ends share a clock, and what it reads when they do not - which
    /// is every real session, because two Macs boot at unrelated times. Then
    /// what the stall timer was told by that, against what the measurement tells
    /// it now.
    private static func roundTripTest() -> Bool {
        func f(_ value: Double) -> String { String(format: "%.2f", value) }
        func median(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            return values.sorted()[values.count / 2]
        }

        var ok = true

        // 1. 30 round trips, through the message kind and the echo the sessions
        //    actually use.
        //
        // The machine is sampled while this runs rather than before it: the number
        // the spread assertion needs is the worst pause in the window the samples
        // came from, not one from a window near it.
        let sampler = PauseSampler(seconds: 10)
        defer { _ = sampler.stop() }
        sampler.start()
        var measured: [Double] = []
        do {
            let port = try Ports.free()
            let host = try ControlChannel.listen(port: port)
            // The host's side, the same three lines HostSession runs.
            host.onMessage = { message in
                if case .ping(let probe) = message { _ = host.send(pong: probe) }
            }
            DispatchQueue.global().async { _ = try? host.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)

            let client = try ControlChannel(host: "127.0.0.1", port: port)
            let echo = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var samples: [Double] = []
            client.onMessage = { message in
                guard case .pong(let probe) = message else { return }
                let now = DispatchTime.now().uptimeNanoseconds / 1000
                guard now > probe.clientMicros else { return }
                lock.lock(); samples.append(Double(now - probe.clientMicros) / 1000); lock.unlock()
                echo.signal()
            }
            client.startReading()
            Thread.sleep(forTimeInterval: 0.2)
            for seq in 0..<30 {
                let probe = RttProbe(seq: UInt32(seq),
                                     clientMicros: DispatchTime.now().uptimeNanoseconds / 1000)
                _ = client.send(ping: probe)
                guard echo.wait(timeout: .now() + 2) == .success else { break }
            }
            client.close()
            host.close()
            lock.lock(); measured = samples; lock.unlock()
        } catch {
            say("  FAIL: rtt: " + String(describing: error))
            return false
        }
        let stalls = sampler.stop()

        // The real estimator, fed the samples the real path produced - all of
        // them, warm-up included, because that is what the app does. The first
        // round trip on a new connection is a warm-up in the measurement (the
        // read thread has just started and the host has just accepted), and
        // Moonlight's own client does not count its first request for the same
        // reason: it is reported here and left out of the spread.
        var estimator = RttEstimator()
        for sample in measured { estimator.record(sample) }
        let warmup = measured.first ?? 0
        let steady = Array(measured.dropFirst())
        let floor = steady.min() ?? 0
        let ceiling = steady.max() ?? 0
        say("  rtt: " + String(measured.count) + " samples over loopback; first (warm-up) "
            + f(warmup) + " ms, then min " + f(floor) + " ms, median " + f(median(steady))
            + " ms, max " + f(ceiling) + " ms, spread " + f(ceiling - floor)
            + " ms, smoothed " + f(estimator.currentMs) + " ms")
        say("  machine during those samples: " + stalls.why)
        if measured.count != 30 {
            say("  FAIL: rtt: " + String(measured.count) + " of 30 round trips came back")
            ok = false
        }
        if steady.count < 29 || median(steady) >= 5 {
            say("  FAIL: rtt: loopback took " + f(median(steady)) + " ms median")
            ok = false
        }
        // The one assertion here that times the machine rather than the code: 29
        // loopback round trips spread over 2 ms says nothing about the estimator
        // if the machine took this process off a core in the middle of one of them.
        // The limit stays 2 ms; the allowance is what one sample can be inflated
        // by, which is exactly the worst gap the sampler saw.
        if wallClock("rtt: 29 samples spread over " + f(ceiling - floor) + " ms",
                     observed: ceiling - floor, limit: 2, allowance: stalls.pauseMs,
                     stalls: stalls, unit: " ms",
                     so: "the estimate is not stable") {
            ok = false
        }
        if estimator.currentMs < floor || estimator.currentMs > ceiling + warmup {
            say("  FAIL: rtt: the smoothed value sits outside the samples it came from")
            ok = false
        }

        // The estimator's own law, with no clock anywhere in it. This is what makes
        // the UNMEASURED above safe rather than a way to stop looking: the number
        // the stall timer is fed is judged on series this test invents, so an
        // estimator that reports a constant instead of its input fails here, and so
        // does one whose smoothing has been removed - where every sample lands at
        // once and a single spike is the whole estimate. Neither can be blamed on
        // the machine, which is the point of measuring them this way.
        do {
            var series = RttEstimator()
            for _ in 0..<40 { series.record(1) }
            let settled = series.currentMs
            series.record(10)
            let stepped = series.currentMs
            say("  the estimator on invented samples: 40 of 1.00 ms -> " + f(settled)
                + " ms, then one of 10.00 ms -> " + f(stepped) + " ms")
            if abs(settled - 1) > 0.5 {
                say("  FAIL: rtt: an estimator fed 1.00 ms forty times reports " + f(settled)
                    + " ms, so it is not reporting the samples it is given")
                ok = false
            }
            if !(stepped > settled && stepped < 10) {
                say("  FAIL: rtt: one sample of 10.00 ms moved the estimate from " + f(settled)
                    + " ms to " + f(stepped) + " ms, which is either no smoothing at all or "
                    + "no measurement")
                ok = false
            }
        }

        // 2. The deleted arithmetic, over real datagrams on a real socket. The
        //    wire field is the host's uptime; the reader's clock is its own. On
        //    one machine those are the same clock, which is exactly why this has
        //    to be run with an offset as well as without one.
        var ages: [Double] = []
        var truth: [Double] = []
        do {
            let port = try Ports.free()
            let sender = try VideoSender(host: "127.0.0.1", port: port)
            let receiver = try VideoReceiver(port: port)
            // One datagram at a time, so the delay measured on one clock is the
            // socket's rather than this reader's backlog.
            let count = 200
            var received = 0
            while received < count {
                let stamp = DispatchTime.now().uptimeNanoseconds / 1000
                let packets = VideoFragmenter.fragments(for: Data(repeating: UInt8(truncatingIfNeeded: received),
                                                                  count: 900),
                                                        frameIndex: UInt32(received),
                                                        timestampMicros: stamp,
                                                        keyframe: false,
                                                        mtu: VideoPacket.defaultMTU,
                                                        parityOverhead: 0)
                sender.send(packets)
                guard let packet = receiver.receive(timeout: 0.5) else { break }
                let arrival = DispatchTime.now().uptimeNanoseconds / 1000
                received += 1
                // What the client used to subtract: its own clock, the host's
                // stamp, no origin in common.
                ages.append(Double(arrival &- packet.timestampMicros) / 1000)
                // What one clock says, which is the only honest reading of
                // these two numbers.
                truth.append(Double(arrival - stamp) / 1000)
            }
            receiver.close()
            sender.close()
            if received != count {
                say("  FAIL: rtt: " + String(received) + " of " + String(count) + " datagrams arrived")
                ok = false
            }
        } catch {
            say("  FAIL: rtt: " + String(describing: error))
            return false
        }

        /// The old filter and the old average: the age has to be positive and
        /// under five seconds, and what survives is averaged over thirty.
        func admitted(_ offsetMs: Double) -> (share: Double, mean: Double) {
            var kept = 0
            var sum = 0.0
            for age in ages {
                let shifted = age + offsetMs
                if shifted > 0, shifted < 5_000 { kept += 1; sum += shifted }
            }
            return (Double(kept) / Double(max(1, ages.count)),
                    kept > 0 ? sum / Double(kept) : 0)
        }

        let oneWay = median(truth)
        say("  one-way delay on one clock: " + f(oneWay) + " ms over " + String(ages.count) + " datagrams")
        // The same datagrams, read the old way, for the origin differences two
        // machines actually bring. Same clock is the loopback case and the only
        // one the old code ever got right.
        var rows: [String] = []
        for offset in [0.0, 1_000.0, 3_200.0, 8_000.0, -8_000.0] {
            let got = admitted(offset)
            rows.append(String(format: "%+.1f s -> %.0f%% kept, mean %.2f ms",
                               offset / 1000, got.share * 100, got.mean))
        }
        say("  the old arithmetic, by the difference between the two boot times:")
        for row in rows { say("    " + row) }

        let shared = admitted(0)
        let lucky = admitted(3_200)
        let typical = admitted(-8_000)
        if shared.share < 0.99 || shared.mean > 5 {
            say("  FAIL: rtt: with one clock the old arithmetic should read the delay, not "
                + f(shared.mean) + " ms")
            ok = false
        }
        if typical.share != 0 {
            say("  FAIL: rtt: a boot time eight seconds away was not filtered out")
            ok = false
        }
        // The number that survived the filter is the boot-time difference with
        // the transfer time lost inside it, so it has to be orders away from
        // what the link is doing.
        if lucky.share < 0.99 || lucky.mean < 100 * max(oneWay, 0.01) {
            say("  FAIL: rtt: the old arithmetic did not produce a boot offset (" + f(lucky.mean) + " ms)")
            ok = false
        }

        // 3. What the stall timer is told. Before: the average above, which is
        //    zero whenever the filter threw everything away - the usual case -
        //    and a boot time when it did not. After: the measured round trip.
        let beforeQuiet = ClientSession.patience(rttMs: typical.mean)
        let beforeLucky = ClientSession.patience(rttMs: lucky.mean)
        let afterLoopback = ClientSession.patience(rttMs: estimator.currentMs)
        say("  patience before: " + f(beforeQuiet) + " s with the filter's usual answer (0 ms), "
            + f(beforeLucky) + " s when a boot time got through (" + f(lucky.mean) + " ms)")
        var table: [String] = []
        for rtt in [0.0, 40.0, 150.0, 400.0, 1_000.0] {
            table.append(f(rtt) + " ms -> " + f(ClientSession.patience(rttMs: rtt)) + " s")
        }
        say("  patience now: " + f(afterLoopback) + " s from the measured "
            + f(estimator.currentMs) + " ms; " + table.joined(separator: ", "))
        if ClientSession.patience(rttMs: estimator.currentMs) < 1.6 {
            say("  FAIL: rtt: patience fell below the heartbeat floor")
            ok = false
        }
        if ClientSession.patience(rttMs: 150) <= ClientSession.patience(rttMs: 10) {
            say("  FAIL: rtt: a slower link did not buy the stall timer any allowance")
            ok = false
        }
        if ClientSession.patience(rttMs: 60_000) > 3.6 {
            say("  FAIL: rtt: patience has no ceiling")
            ok = false
        }

        // 4. The plumbing a session actually runs, rather than the message alone:
        //    the client's own probe timer, the advertisement that turns it on, and
        //    the estimator the stall timer reads. A bare channel stands in for the
        //    host's echo; everything downstream of it is the real client.
        do {
            let port = try Ports.free()
            var advertised = StreamSettings()
            advertised.width = 640
            advertised.height = 360
            let host = try ControlChannel.listen(port: port)
            host.onMessage = { message in
                switch message {
                case .ping(let probe):
                    // The host's three lines, as HostSession runs them.
                    _ = host.send(pong: probe)
                case .configure:
                    // And the advertisement that tells a new client it answers.
                    var state = HostSessionState(hostName: "loopback",
                                                 displays: [HostDisplay(id: 1, name: "loopback",
                                                                        width: 640, height: 360,
                                                                        scale: 1, main: true)],
                                                 displayID: 1, settings: advertised,
                                                 configured: true, error: nil)
                    state.rtt = true
                    _ = host.send(hostState: state)
                default:
                    break
                }
            }
            DispatchQueue.global().async { _ = try? host.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)

            let channel = try ControlChannel(host: "127.0.0.1", port: port)
            // Its own numbers: the session binds a receiver on each of these, and
            // an offset from an ephemeral port runs off the end of UInt16.
            let videoPort = try Ports.free()
            let audioPort = try Ports.free()
            let session = try ClientSession(settings: advertised, channel: channel,
                                            videoPort: videoPort, audioPort: audioPort)
            // The session's own probes are wall-clock measurements too, and a
            // stalled first sample seeds the average with the stall, so the machine
            // is sampled across them as well.
            let plumbing = PauseSampler(seconds: 10)
            plumbing.start()
            session.start()
            // Two and a half seconds at two a second: the first ping is a quarter
            // of a second in, and a client that has not measured anything keeps
            // the floor.
            Thread.sleep(forTimeInterval: 2.5)
            let samples = session.rttSamples
            let smoothed = session.rttMs
            let inSession = plumbing.stop()
            session.stop()
            host.close()
            say("  rtt in a session: " + String(samples) + " probes answered, smoothed "
                + f(smoothed) + " ms, patience " + f(ClientSession.patience(rttMs: smoothed)) + " s")
            if samples < 3 {
                say("  FAIL: rtt: the session's own probe produced " + String(samples) + " samples")
                ok = false
            }
            // Loose on purpose: the first probe goes out while the session is
            // still starting up - the view, the clipboard, the audio device -
            // and the first sample seeds the average outright, so a loopback
            // round trip can read a few milliseconds for the first few seconds.
            // What this has to catch is the plumbing being absent, not its
            // precision; part 1 above is the precision.
            say("  machine during the session's probes: " + inSession.why)
            if smoothed <= 0 {
                say("  FAIL: rtt: the session's round trip read " + f(smoothed) + " ms over loopback")
                ok = false
            }
            if wallClock("rtt: the session's round trip read " + f(smoothed) + " ms over loopback",
                         observed: smoothed, limit: 25, allowance: inSession.pauseMs,
                         stalls: inSession, unit: " ms",
                         so: "the session's own probe is not measuring a round trip") {
                ok = false
            }
        } catch {
            say("  FAIL: rtt in a session: " + String(describing: error))
            ok = false
        }

        return ok
    }


    // MARK: - pacing

    /// What the pacer does with a keyframe, measured rather than argued.
    ///
    /// One 300 KB frame - the audit's keyframe on its 6 Mbps link, which is
    /// about 400 ms of wire time - driven through the real fragmenter and the
    /// real pacer onto a real UDP socket, with three things counted on the far
    /// side of that socket: how long the send took, the longest run of
    /// datagrams that arrived back to back, and how many of them a bottleneck
    /// kept. The last one is the whole point: a burst is only a defect when
    /// something downstream has a queue.
    ///
    /// The old path is measured too, and so is the obvious fix that was not
    /// taken: the exempted keyframe (the whole frame handed to the socket in one
    /// loop) and the deleted spend(_:maxWait:) arithmetic (wait for the
    /// deficit, but never more than 0.12 s of it, then send everything anyway).
    /// A number that does not move is not a fix, so all three are run.
    private static func pacingTest() -> Bool {
        var settings = StreamSettings()
        settings.bitrate = 6_000_000
        settings.frameRate = 60
        guard let pacer = Pacer(settings: settings) else {
            say("  FAIL: no pacer for a 6 Mbps profile")
            return false
        }
        guard let wireRate = Pacer.wireRate(settings) else {
            say("  FAIL: pacing: no wire rate for a 6 Mbps profile")
            return false
        }

        // A keyframe's worth of bytes, fragmented and protected exactly as the
        // encoder's own keyframe is.
        var payload = Data(count: 300_000)
        payload.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<raw.count { base[i] = UInt8(truncatingIfNeeded: i / 7) }
        }
        let fragments = VideoFragmenter.fragments(for: payload, frameIndex: 1,
                                                  timestampMicros: 0, keyframe: true,
                                                  mtu: settings.packetSize,
                                                  parityOverhead: settings.fecOverhead)
        guard fragments.count > 200 else {
            say("  FAIL: pacing: 300 KB made only " + String(fragments.count) + " datagrams")
            return false
        }
        let wireBytes = fragments.reduce(0) { $0 + VideoPacket.headerSize + $1.payload.count }
        let wireTime = Double(wireBytes) / wireRate

        // A steady delta frame, for the loop that runs while the keyframe is on
        // the wire: this is what the encode queue actually does at 60 Hz.
        let delta = VideoFragmenter.fragments(for: Data(count: 12_500), frameIndex: 2,
                                              timestampMicros: 0, keyframe: false,
                                              mtu: settings.packetSize,
                                              parityOverhead: settings.fecOverhead)

        say("  pacing: " + String(fragments.count) + " datagrams, " + String(wireBytes)
            + " bytes, " + String(format: "%.0f", wireTime * 1000) + " ms of wire time at 6 Mbps")

        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

        /// One run: a real sender, a real receiver, and a closure that hands the
        /// socket the frame. Returns how long the caller was held, how long the
        /// wire took, the longest back-to-back run and what arrived.
        func measure(buffer: Int32, drainPerSecond: Double, settle: Double = 0.05,
                     hand: (VideoSender) -> Double) -> (held: Double, wall: Double, run: Int, bunched: Double, received: Int, machine: Stalls) {
            do {
                let sink = try PacingSink(buffer: buffer, drainPerSecond: drainPerSecond)
                sink.start()
                Thread.sleep(forTimeInterval: 0.02)
                // The sink asked for port 0 and read the number back off the
                // socket, so the sender is pointed at what the kernel gave this
                // one rather than at a number written down for every run on the
                // machine.
                let sender = try VideoSender(host: "127.0.0.1", port: sink.port)
                // The machine is sampled across the send, which is the window these
                // numbers describe: a reader kept off a core is what batches its
                // wake-ups, and a pacer kept off a core is what hands the socket
                // everything it owed at once.
                let sampler = PauseSampler(seconds: 30)
                sampler.start()
                let start = now()
                let held = hand(sender)
                let wall = now() - start
                let machine = sampler.stop()
                // Whatever is still in flight is read by a link that carries a
                // finite number of bytes a second, so give it the time it needs
                // to drain what the socket kept.
                Thread.sleep(forTimeInterval: settle)
                let got = sink.stop()
                return (held, wall, longestRun(got.stamps), bunched(got.stamps), got.count, machine)
            } catch {
                say("  FAIL: pacing: " + String(describing: error))
                return (0, 0, 0, 0, 0, Stalls())
            }
        }
        // A link that carries a little more than the pacer paces at, so the
        // paced case never queues and the burst case is the only thing the
        // queue ever sees.
        let bottleneck: Double = wireRate / 1_224 * 1.15
        let queueSettle = 0.2

        // One machine reading for the whole phase, because two of the rows below
        // are on the wire for only a few milliseconds - too short a window to
        // sample on its own - and the claim they carry is that a frame arrived as
        // one burst, which a machine that takes the reader away can split in two
        // however short the frame was.
        let phase = PauseSampler(seconds: 60)
        phase.start()

        var ok = true
        func report(_ name: String, _ line: String) { say("  " + name + ": " + line) }

        // 1. The exempted keyframe: one loop, every datagram, no pacing at all.
        let before = measure(buffer: 8 * 1024 * 1024, drainPerSecond: 0) { sender in
            let start = now()
            sender.send(fragments)
            return now() - start
        }
        let beforeBottleneck = measure(buffer: 32 * 1024, drainPerSecond: bottleneck, settle: queueSettle) { sender in
            let start = now()
            sender.send(fragments)
            return now() - start
        }
        report("keyframe exempt", String(format: "held %.1f ms, %.1f ms on the wire, %d back to back, %.0f%% of gaps under 0.5 ms, %d/%d through an 8 MB socket, %d/%d through a 32 KB bottleneck",
                                         before.held * 1000, before.wall * 1000, before.run, before.bunched * 100,
                                         before.received, fragments.count,
                                         beforeBottleneck.received, fragments.count))

        // 2. The obvious fix: wait for the deficit, capped, then send it all.
        //    Reproduces what spend(_:maxWait:) computed, on a full allowance.
        let capacity = max(64 * 1024, wireRate / Double(settings.frameRate) * 6)
        let naiveWait = min(max(0, Double(wireBytes) - capacity) / wireRate, 0.12)
        let naive = measure(buffer: 8 * 1024 * 1024, drainPerSecond: 0) { sender in
            let start = now()
            Thread.sleep(forTimeInterval: naiveWait)
            sender.send(fragments)
            return now() - start
        }
        let naiveBottleneck = measure(buffer: 32 * 1024, drainPerSecond: bottleneck, settle: queueSettle) { sender in
            let start = now()
            Thread.sleep(forTimeInterval: naiveWait)
            sender.send(fragments)
            return now() - start
        }
        report("maxWait raised", String(format: "held %.1f ms, %.1f ms on the wire, %d back to back, %.0f%% of gaps under 0.5 ms, %d/%d through an 8 MB socket, %d/%d through a 32 KB bottleneck",
                                        naive.held * 1000, naive.wall * 1000, naive.run, naive.bunched * 100,
                                        naive.received, fragments.count,
                                        naiveBottleneck.received, fragments.count))

        // 3. The pacer, as it now is: the keyframe is submitted - which is all
        //    the encode queue does with it - and the wire is paced.
        let after = measure(buffer: 8 * 1024 * 1024, drainPerSecond: 0, settle: 0.1) { sender in
            let start = now()
            pacer.send(fragments, through: sender)
            let held = now() - start
            // Waiting for the wire to go idle is the probe's business, not the
            // encode queue's: the wall time is measured, the hold is not.
            _ = pacer.waitUntilIdle(10)
            return held
        }
        let afterBottleneck = measure(buffer: 32 * 1024, drainPerSecond: bottleneck, settle: queueSettle) { sender in
            let start = now()
            pacer.send(fragments, through: sender)
            _ = pacer.waitUntilIdle(10)
            return now() - start
        }
        report("keyframe paced", String(format: "held %.2f ms, %.1f ms on the wire, %d back to back, %.1f%% of gaps under 0.5 ms, %d/%d through an 8 MB socket, %d/%d through a 32 KB bottleneck",
                                        after.held * 1000, afterBottleneck.wall * 1000, after.run, after.bunched * 100,
                                        after.received, fragments.count,
                                        afterBottleneck.received, fragments.count))

        // 4. And what the encode queue does while that 400 ms is on the wire:
        //    one capture interval at a time, through the gate the session runs.
        var skipped = 0
        var submitted = 0
        var loopReceived = 0
        let cadenceLoop = measure(buffer: 8 * 1024 * 1024, drainPerSecond: 0, settle: 0.1) { sender in
            var worst = 0.0
            var start = now()
            pacer.send(fragments, through: sender)
            worst = max(worst, now() - start)
            for _ in 0..<24 {
                Thread.sleep(forTimeInterval: 1.0 / 60)
                start = now()
                if pacer.isBusy {
                    skipped += 1
                } else {
                    submitted += 1
                    pacer.send(delta, through: sender)
                }
                worst = max(worst, now() - start)
            }
            _ = pacer.waitUntilIdle(10)
            return worst
        }
        loopReceived = cadenceLoop.received
        report("encode queue during that frame", String(format: "%d capture intervals, %d pictures skipped before encoding, %d encoded, worst hold %.2f ms, %d datagrams arrived",
                                                        24, skipped, submitted, cadenceLoop.held * 1000, loopReceived))

        // 4. The case the fix must not break: an ordinary stream, one frame per
        //    refresh, all of it within the allowance. Every frame has to leave
        //    at once and the wire must never still be carrying the last one,
        //    because that is when the encode queue starts skipping pictures.
        var steady = 0
        var steadySkipped = 0
        var steadyReceived = 0
        let cadence = 1.0 / 60
        var index: UInt32 = 10
        let steadyRun = measure(buffer: 8 * 1024 * 1024, drainPerSecond: 0, settle: 0.1) { sender in
            var worst = 0.0
            for _ in 0..<40 {
                Thread.sleep(forTimeInterval: cadence)
                let start = now()
                if pacer.isBusy {
                    steadySkipped += 1
                } else {
                    let frame = VideoFragmenter.fragments(for: Data(count: 14_000),
                                                          frameIndex: index, timestampMicros: 0,
                                                          keyframe: false, mtu: settings.packetSize,
                                                          parityOverhead: settings.fecOverhead)
                    index &+= 1
                    steady += frame.count
                    pacer.send(frame, through: sender)
                }
                worst = max(worst, now() - start)
            }
            _ = pacer.waitUntilIdle(2)
            return worst
        }
        steadyReceived = steadyRun.received
        report("steady stream", String(format: "40 frames at 60 Hz, %d datagrams, %d pictures skipped, %d/%d datagrams through the socket, worst hold %.2f ms",
                                       steady, steadySkipped, steadyReceived, steady, steadyRun.held * 1000))
        // 5. What the bucket is fed for. Same keyframe, same pacer, retuned to the
        //    parity a lossy link drives the controller to: the send must take the
        //    wire time that parity is worth, not the profile's.
        //
        //    Both numbers are printed because the defect was a ratio: the rate
        //    was priced at settings.fecOverhead while the fragments were built
        //    with congestion.overhead(keyframe:), which on a link losing a third
        //    of its fragments is 0.10 against 0.39 - the bucket fed 27% short -
        //    and on a lossless one, where parity falls to 0.00, the same mismatch
        //    prices 1.10 for 0.00 and hides.
        do {
            var lossy = Congestion(profileOverhead: max(0, settings.fecOverhead))
            for _ in 0..<10 {
                var report = LinkReport(received: 600, recovered: 0, dropped: 0,
                                        malformed: 0, resets: 0)
                report.erased = 400
                report.released = 100
                lossy.absorb(report)
            }
            let sentParity = lossy.overhead(keyframe: false)
            let profilePrice = Pacer.wireRate(settings) ?? 0
            let sentPrice = Pacer.wireRate(settings, parity: sentParity) ?? 0
            let sentWireTime = Double(wireBytes) / max(1, sentPrice)
            var wall = 0.0
            if let repriced = Pacer(settings: settings) {
                repriced.retune(parity: sentParity)
                let run = measure(buffer: 8 * 1024 * 1024, drainPerSecond: 0, settle: 0.1) { sender in
                    let start = now()
                    repriced.send(fragments, through: sender)
                    _ = repriced.waitUntilIdle(10)
                    return now() - start
                }
                wall = run.wall
            }
            say("  pacing: parity " + String(format: "%.3f", sentParity) + " priced "
                + String(format: "%.0f", sentPrice / 1000) + " KB/s against the profile's "
                + String(format: "%.0f", profilePrice / 1000) + " KB/s; the frame took "
                + String(format: "%.0f", wall * 1000) + " ms for "
                + String(format: "%.0f", sentWireTime * 1000) + " ms of wire time at that parity")
            if wall <= 0 {
                say("  FAIL: pacing: no pacer to retune to a measured parity")
                ok = false
            }
            if wall >= wireTime * 0.9 {
                say("  FAIL: pacing: the parity retune changed nothing - the frame still took "
                    + String(format: "%.0f", wall * 1000) + " ms against the "
                    + String(format: "%.0f", wireTime * 1000) + " ms the profile's rate prices it at")
                ok = false
            }
            if wallClock("the frame took " + String(format: "%.0f", wall * 1000)
                         + " ms at parity " + String(format: "%.3f", sentParity),
                         observed: wall * 1000, limit: sentWireTime * 1600,
                         allowance: 0, stalls: Stalls(), unit: " ms", digits: 0,
                         so: "the pacer is not pacing at the parity it was retuned with") {
                ok = false
            }
        }
        // 6. What the profile's number is: the WIRE budget. Parity is paid out
        //    of it, always. The division used to happen only when adaptation was
        //    on - and that is off by default - so a PINNED session whose link
        //    drove parity to its ceiling ran the encoder at the full profile
        //    rate and priced half as much again on the wire: 9.32 Mbps offered
        //    to a 4 Mbps link, 34 "reconnecting video" in 60 s and 0.40 fps
        //    delivered, measured on the session harness. The bar is the number
        //    the bucket is fed for: at most the profile, whatever the parity is.
        do {
            var pinned = Congestion(profileOverhead: max(0, settings.fecOverhead))
            for _ in 0..<10 {
                var report = LinkReport(received: 300, recovered: 0, dropped: 0,
                                        malformed: 0, resets: 0)
                report.erased = 700
                report.released = 100
                pinned.absorb(report)
            }
            let parity = pinned.overhead(keyframe: false)
            let target = pinned.bitrate(configured: settings.bitrate, adaptive: false)
            var encoderSettings = settings
            encoderSettings.bitrate = target
            let priced = Pacer.wireRate(encoderSettings, parity: parity) ?? 0
            let profilePriced = Pacer.wireRate(settings, parity: 0) ?? 0
            say("  pinned at the parity ceiling: parity " + String(format: "%.3f", parity)
                + " -> encoder " + String(target / 1000) + " kbps of a "
                + String(settings.bitrate / 1000) + " kbps profile, priced "
                + String(format: "%.0f", priced / 1000) + " KB/s on the wire against the profile's "
                + String(format: "%.0f", profilePriced / 1000) + " KB/s")
            if parity < 0.499 {
                say("  FAIL: the pinned case never reached the parity ceiling - parity "
                    + String(format: "%.3f", parity) + " of 0.500")
                ok = false
            }
            if target >= settings.bitrate {
                say("  FAIL: a pinned profile paid no parity out of its number - the encoder is at "
                    + String(target / 1000) + " kbps with parity at "
                    + String(format: "%.3f", parity))
                ok = false
            }
            // The 10 kbps the target is rounded to is 0.17% of this profile; the
            // defect is 50%, so the line is drawn an order of magnitude under it.
            if priced > profilePriced * 1.002 {
                say("  FAIL: a pinned profile with parity at its ceiling prices "
                    + String(format: "%.2f", priced / max(1, profilePriced))
                    + "x the profile on the wire")
                ok = false
            }
        }
        // 6b. Adaptive delivery pays in cadence before picture quality. At a
        //     75 fps / 8 Mbps profile, repeated frame loss must lower the
        //     effective frame rate while leaving the encoder's bitrate budget
        //     whole until cadence reaches its floor. Pinned mode must not move.
        do {
            let adaptive = Congestion(profileOverhead: 0.1)
            let configuredFps = 75
            let configuredBitrate = 8_000_000
            if adaptive.targetFrameRate(configured: configuredFps, adaptive: true) != configuredFps
                || adaptive.bitrate(configured: configuredBitrate, adaptive: true) != adaptive.bitrate(configured: configuredBitrate, adaptive: false) {
                say("  FAIL: adaptive cadence: changed a lossless profile")
                ok = false
            }
            var report = LinkReport(received: 600, recovered: 0, dropped: 10,
                                    malformed: 0, resets: 0)
            report.erased = 0
            report.released = 90
            adaptive.absorb(report)
            let cadence = adaptive.targetFrameRate(configured: configuredFps, adaptive: true)
            let pinnedFps = adaptive.targetFrameRate(configured: configuredFps, adaptive: false)
            let adaptiveKbps = adaptive.bitrate(configured: configuredBitrate, adaptive: true)
            let wholeKbps = adaptive.bitrate(configured: configuredBitrate, adaptive: false)
            say("  adaptive cadence: loss 10% -> target " + String(cadence) + " fps (was "
                + String(configuredFps) + "), encoder " + String(adaptiveKbps / 1000)
                + " kbps against pinned " + String(wholeKbps / 1000) + " kbps, pinned fps " + String(pinnedFps))
            if cadence >= configuredFps {
                say("  FAIL: adaptive cadence: frame loss did not lower the frame rate")
                ok = false
            }
            if adaptiveKbps != wholeKbps {
                say("  FAIL: adaptive cadence: bitrate fell before cadence reached its floor")
                ok = false
            }
            if pinnedFps != configuredFps
                || adaptive.bitrate(configured: configuredBitrate, adaptive: false) != wholeKbps {
                say("  FAIL: adaptive cadence: pinned mode was changed")
                ok = false
            }
        }
                let phaseStalls = phase.stop()
        say("  machine across those runs: " + phaseStalls.why)

        // The gate: the same frame, and the three paths it could take. The old
        // one has to look like the defect or the instrument is blind.
        // The longest run, as the datagrams it is missing. A reader the machine
        // took away in the middle of a burst reads that burst in two pieces, and the
        // share of the window it was away for is the share of the frame the longest
        // run can come up short by - so the allowance here is measured, in
        // datagrams, from the same phase. A paced send is 280 short, which is past
        // anything a busy machine allows.
        if wallClock("the exempted keyframe arrived as one burst of " + String(before.run),
                     observed: Double(fragments.count - before.run),
                     limit: Double(fragments.count - 200),
                     allowance: phaseStalls.lost * Double(fragments.count),
                     stalls: phaseStalls, unit: " datagrams", digits: 0,
                     so: "the instrument cannot see an unpaced frame") {
            ok = false
        }
        if before.received != fragments.count {
            say("  FAIL: pacing: an 8 MB socket lost datagrams it should have kept")
            ok = false
        }
        // A quarter of the frame is the line: the queue is 32 KB, so a burst
        // that kept more than that did not meet a bottleneck at all.
        if beforeBottleneck.received > fragments.count / 4 {
            say("  FAIL: the bottleneck kept " + String(beforeBottleneck.received)
                + " of a burst, so it is not measuring one")
            ok = false
        }
        if naiveBottleneck.received > fragments.count / 4 {
            say("  FAIL: the raised maxWait neither paced the frame nor lost it, so the row is wrong")
            ok = false
        }
        if wallClock("the raised maxWait arrived as one burst of " + String(naive.run),
                     observed: Double(fragments.count - naive.run),
                     limit: Double(fragments.count - 200),
                     allowance: phaseStalls.lost * Double(fragments.count),
                     stalls: phaseStalls, unit: " datagrams", digits: 0,
                     so: "the raised maxWait is not the defect it is meant to stand for") {
            ok = false
        }
        // A paced frame is one datagram per 1.45 ms; a burst is every gap under
        // half a millisecond. The share is the robust reading of the two (the
        // reader is a thread on the same Mac and can bunch a handful), so the
        // run is allowed the artefacts and the share is not.
        // The two readings that load moves, and the two allowances it earns. The
        // frame's own cadence is one datagram per interval, so a machine that takes
        // the reader off a core for p milliseconds hands it back p/interval of them
        // at once: that is the batching, and the run it makes. The share of gaps
        // under half a millisecond is the share of the window the reader was not
        // running for, so that is the share's allowance. On a quiet machine both
        // allowances are zero and these are the limits they have always been.
        let intervalMs = wireTime * 1000 / Double(fragments.count)
        let batch = after.machine.pauseMs / intervalMs
        if wallClock("the paced keyframe arrived " + String(after.run) + " back to back, "
                     + String(format: "%.1f%%", after.bunched * 100) + " of its gaps under 0.5 ms",
                     observed: Double(after.run), limit: 16, allowance: batch,
                     stalls: after.machine, unit: " datagrams", digits: 0,
                     so: "it was not paced over its wire time") {
            ok = false
        }
        if wallClock("the paced keyframe spent " + String(format: "%.1f%%", after.bunched * 100)
                     + " of its arrival gaps under 0.5 ms",
                     observed: after.bunched * 100, limit: 20,
                     allowance: after.machine.lost * 100,
                     stalls: after.machine, unit: "%", digits: 1,
                     so: "it arrived as a burst rather than at the pace it was sent at") {
            ok = false
        }
        if before.bunched < 0.9 || naive.bunched < 0.9 {
            say("  FAIL: the unpaced frame did not arrive as a burst, so the instrument cannot see one")
            ok = false
        }
        // The paced send has to take about the wire time its own bytes are
        // worth: faster means it was not paced, much slower means the pacer is
        // adding waiting of its own.
        // Too fast is a defect load cannot produce - a stalled machine makes a send
        // slower, never quicker - so the lower bound is judged always. Too slow is
        // the machine's business under load.
        if afterBottleneck.wall < wireTime * 0.85 {
            say("  FAIL: the paced send took " + String(format: "%.0f", afterBottleneck.wall * 1000)
                + " ms for " + String(format: "%.0f", wireTime * 1000) + " ms of wire time, "
                + "so it was not paced")
            ok = false
        }
        if wallClock("the paced send took " + String(format: "%.0f", afterBottleneck.wall * 1000)
                     + " ms for " + String(format: "%.0f", wireTime * 1000) + " ms of wire time",
                     observed: afterBottleneck.wall * 1000, limit: wireTime * 1600,
                     allowance: afterBottleneck.machine.pauseMs, stalls: afterBottleneck.machine,
                     unit: " ms", digits: 0,
                     so: "the pacer is adding waiting of its own") {
            ok = false
        }
        // The keyframe's datagrams plus whatever delta frames the cadence loop
        // managed to submit, counted rather than expected.
        if after.received != fragments.count {
            say("  FAIL: the paced keyframe arrived as " + String(after.received)
                + " datagrams, not " + String(fragments.count))
            ok = false
        }
        if loopReceived != fragments.count + submitted * delta.count {
            say("  FAIL: the cadence loop's keyframe arrived as " + String(loopReceived)
                + " datagrams, not " + String(fragments.count + submitted * delta.count))
            ok = false
        }
        // A socket that overflows is not the same defect as a pacer that bursts its
        // frame: what a held-back reader drops is the time it was away, less what
        // the 32 KB buffer can hold, and that is measurable in the same window. The
        // unpaced burst loses 254 of 282, an order past either allowance below.
        let lostBottleneck = Double(fragments.count - afterBottleneck.received)
            / Double(fragments.count) * 100
        if wallClock("the paced keyframe lost " + String(format: "%.1f", lostBottleneck)
                     + "% of its datagrams through a 32 KB bottleneck",
                     observed: lostBottleneck, limit: 0,
                     allowance: afterBottleneck.machine.lost * 100
                         + batch / Double(fragments.count) * 100,
                     stalls: afterBottleneck.machine, unit: "%", digits: 1,
                     so: "the pacer is not holding the frame inside the bottleneck") {
            ok = false
        }
        if wallClock("the wire was still busy for " + String(steadySkipped)
                     + " of 40 ordinary frames",
                     observed: Double(steadySkipped), limit: 0,
                     allowance: steadyRun.machine.pauseMs / (1000.0 / 60),
                     stalls: steadyRun.machine, unit: " frames", digits: 0,
                     so: "an ordinary frame waits") {
            ok = false
        }
        if steadyReceived != steady || steady == 0 {
            say("  FAIL: the steady stream lost " + String(steady - steadyReceived) + " datagrams")
            ok = false
        }
        // The encode queue's exposure. A queue hop is microseconds; the bound is
        // five milliseconds, so a machine under load still fails this gate only
        // if something is actually wrong.
        if wallClock("the encode queue was held " + String(format: "%.1f", after.held * 1000)
                     + " ms for one frame's submit",
                     observed: after.held * 1000, limit: 5,
                     allowance: after.machine.pauseMs, stalls: after.machine,
                     unit: " ms", digits: 1,
                     so: "a queue hop is microseconds, not milliseconds") {
            ok = false
        }
        if skipped == 0 {
            say("  FAIL: the wire was never busy during the capture cadence, so the gate was not exercised")
            ok = false
        }
        return ok
    }

    /// Share of datagrams that arrived less than a gap after the one before
    /// them, which is the same question as longestRun asked of the whole frame
    /// instead of its worst moment.
    ///
    /// It exists because the reader is a thread on the same Mac as the pacer:
    /// if it is descheduled for a few milliseconds it wakes holding several
    /// datagrams and stamps them microseconds apart, which reads as a burst
    /// that was never sent. The share of datagrams affected is a couple of
    /// percent and the longest run of a paced frame stays in single digits,
    /// where a real burst has every gap under the threshold.
    private static func bunched(_ stamps: [Double], gap: Double = 0.0005) -> Double {
        guard stamps.count > 1 else { return 0 }
        var caught = 0
        for i in 1..<stamps.count where (stamps[i] - stamps[i - 1]) < gap { caught += 1 }
        return Double(caught) / Double(stamps.count - 1)
    }

    /// Longest run of datagrams that arrived with less than a gap between them:
    /// what "back to back" means on the far side of a socket.
    private static func longestRun(_ stamps: [Double], gap: Double = 0.0005) -> Int {
        guard !stamps.isEmpty else { return 0 }
        var longest = 1
        var run = 1
        for i in 1..<stamps.count {
            run = (stamps[i] - stamps[i - 1]) < gap ? run + 1 : 1
            if run > longest { longest = run }
        }
        return longest
    }

    /// The far end of the link for the pacing measurement: a UDP socket and a
    /// reader whose cadence is the link's.
    ///
    /// A drain rate of zero reads as fast as the machine can and timestamps
    /// every datagram, which is how the send itself is observed. A number means
    /// the socket is the queue in front of a link that only carries that much:
    /// 32 KB at 6.5 Mbps is the bottleneck the audit describes, and what does
    /// not fit is dropped exactly as a router drops it.
    private final class PacingSink {
        private let fd: Int32
        private let lock = NSLock()
        private var stamps: [Double] = []
        private var running = true
        private let finished = DispatchSemaphore(value: 0)
        private let drainPerSecond: Double
        /// The port the kernel gave this sink, read back off the socket. The
        /// sender is pointed at this number; nothing here names one.
        let port: UInt16

        init(buffer: Int32, drainPerSecond: Double) throws {
            self.drainPerSecond = drainPerSecond
            let s = socket(AF_INET, SOCK_DGRAM, 0)
            guard s >= 0 else { throw TransportError.socket(errno) }
            var one: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var want = buffer
            setsockopt(s, SOL_SOCKET, SO_RCVBUF, &want, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            // Port 0: the kernel picks a free number, so two sinks - or two whole
            // suites - can never be told to share one.
            addr.sin_port = 0
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard ok == 0 else {
                let e = errno; Darwin.close(s); throw TransportError.bind(e)
            }
            let assigned = Self.assignedPort(s)
            guard let assigned else {
                let e = errno; Darwin.close(s); throw TransportError.bind(e)
            }
            fd = s
            port = assigned
        }

        /// What the kernel bound this socket to, read back off it rather than
        /// assumed from what was asked for.
        private static func assignedPort(_ fd: Int32) -> UInt16? {
            var assigned = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let read = withUnsafeMutablePointer(to: &assigned) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            guard read == 0 else { return nil }
            return UInt16(bigEndian: assigned.sin_port)
        }

        func start() {
            DispatchQueue.global(qos: .userInteractive).async { [self] in
                var chunk = [UInt8](repeating: 0, count: 2_048)
                var next = Date()
                let interval = drainPerSecond > 0 ? 1 / drainPerSecond : 0
                while true {
                    lock.lock(); let alive = running; lock.unlock()
                    guard alive else { break }
                    if interval > 0 {
                        let clock = Date()
                        if clock < next { usleep(200); continue }
                        next = clock.addingTimeInterval(interval)
                    }
                    if recv(fd, &chunk, chunk.count, MSG_DONTWAIT) > 0 {
                        lock.lock()
                        stamps.append(Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
                        lock.unlock()
                    }
                }
                finished.signal()
            }
        }

        func stop() -> (count: Int, stamps: [Double]) {
            lock.lock(); running = false; lock.unlock()
            _ = finished.wait(timeout: .now() + 2)
            lock.lock()
            let caught = stamps.sorted()
            lock.unlock()
            Darwin.close(fd)
            return (caught.count, caught)
        }
    }

    // MARK: - window render

    /// Puts a StreamView in a real window and feeds it a frame, to find out
    /// whether AppKit ever asks it to draw. Capture is not involved: the frame
    /// is synthetic, so this needs no permission.
    static func renderWindowCheck() -> Int32 {
        say("window render check")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let view = StreamView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        view.setStatus("check")
        // Let the status line and the window settle first: both draw, so a
        // baseline taken afterwards is what makes the counters below mean the
        // frame arrived rather than the window opening.
        let settle = Date().addingTimeInterval(0.3)
        while Date() < settle { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        let drawsBefore = view.drawCount
        let presentsBefore = view.presentCount

        // The real path: an encoded frame, decoded, converted for display, and
        // only then handed to the view. A hand-made buffer skips the two stages
        // that can fail in a session, which is why a window could be black with
        // frames decoding perfectly.
        var source: CVPixelBuffer?
        do {
            var settings = StreamSettings()
            settings.width = 640
            settings.height = 360
            settings.frameRate = 30
            settings.bitrate = 2_000_000
            settings = try settings.validated()
            let encoder = try AV1Encoder(settings: settings)
            let decoder = try AV1Decoder()
            let converter = try DisplayConverter()
            let w = settings.width, h = settings.height
            let luma = w * h, chroma = (w / 2) * (h / 2)
            var frame = [UInt8](repeating: 80, count: luma + chroma * 2)
            for i in 0..<luma { frame[i] = UInt8((i &* 5) & 0xFF) }
            for plane in 0..<2 {
                for i in 0..<chroma { frame[luma + plane * chroma + i] = plane == 0 ? 90 : 200 }
            }
            var packets: [Data] = []
            for _ in 0..<4 {
                packets += try frame.withUnsafeMutableBytes { try encoder.encode(i420: $0.baseAddress!) }
            }
            packets += try encoder.finish()
            for packet in packets {
                if let decoded = try decoder.decode(packet) {
                    source = try converter.convert(decoded)
                }
            }
            say("  pipeline: " + String(packets.count) + " packets, converted "
                + (source == nil ? "nothing" : "a frame"))
        } catch {
            say("  FAIL: display pipeline: " + String(describing: error))
            return 1
        }
        if let source { view.display(source) }

        let until = Date().addingTimeInterval(1.5)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }

        let drewFrame = view.drawCount > drawsBefore && view.presentCount > presentsBefore
        say("  frame drew " + String(view.drawCount - drawsBefore) + " time(s), presented "
            + String(view.presentCount - presentsBefore) + " time(s); total "
            + String(view.drawCount) + "/" + String(view.presentCount))

        // Closing is the part that used to take the process down.
        view.prepareForTeardown()
        window.close()
        let afterClose = Date().addingTimeInterval(0.6)
        while Date() < afterClose { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        say("  closed without crashing")

        if !drewFrame { say("  FAIL: the frame was handed to the view and never presented") }
        return drewFrame ? 0 : 1
    }

    // MARK: - encode benchmark

    /// The presets the default sweep times: M10, the one a session streams at,
    /// and the two neighbours that are a real comparison against it.
    ///
    /// Nothing below M7 can be one. At 1080p M6 measures 30 ms/frame (33 fps)
    /// against the 13.3 ms a 75 fps budget allows, and every preset under it is
    /// slower still, so no one picks one for a stream. They are still worth
    /// timing when the question is the encoder rather than the session, which
    /// is what `--bench-encode-all` is for.
    ///
    /// Clamped to the range the build implements, so a build that offers fewer
    /// presets moves the sweep with it rather than naming one it would clamp.
    static let benchmarkPresets: ClosedRange<Int> =
        max(StreamSettings.presetRange.lowerBound, 8)...StreamSettings.presetRange.upperBound

    /// Times the encoder over a fixed number of frames at a given size, so
    /// configuration choices are decided by measurement rather than by feel.
    ///
    /// The sweep is the range the settings offer, and that is the whole point
    /// of it: this build does not implement presets 11, 12 or 13 (see
    /// `StreamSettings.presetRange`), so the four rows this used to print for
    /// 10-13 were one encoder measured four times - 7,134 kbps at every one, to
    /// the byte (.agents/tmp/k2 §6) - and nobody could choose a preset from a
    /// table whose last three rows were the same row. A request above the range
    /// is now printed at the end rather than timed, because it is the row it
    /// clamps to.
    ///
    /// The default sweep is `benchmarkPresets`, not the whole ladder. The range
    /// the settings offer is 0...10 and the slow end of it is minutes - M0
    /// measured 688 ms/frame at 1080p, 52x the 13.3 ms a 75 fps budget allows,
    /// and the whole ladder took 148.8 s here - so a default that timed all
    /// eleven presets was a diagnostic nobody would sit through. `allPresets`
    /// is the whole range on request; either way the first line printed says
    /// which range ran, so a short sweep can never be read as the ladder.
    static func encodeBenchmark(allPresets: Bool = false) -> Int32 {
        let width = 1920, height = 1080, frames = 90
        let ladder = StreamSettings.presetRange
        let presets = allPresets ? ladder : Self.benchmarkPresets
        let scope = allPresets
            ? "the whole ladder (--bench-encode-all): expect minutes"
            : "the default sweep: the preset a session streams, and its neighbours;"
                + " --bench-encode-all times the whole ladder"
                + " " + String(ladder.lowerBound) + "-" + String(ladder.upperBound)
        print("encode benchmark: " + String(width) + "x" + String(height) + ", " + String(frames)
              + " frames, presets " + String(presets.lowerBound) + "-" + String(presets.upperBound)
              + " — " + scope)
        for preset in presets {
            let label = "preset " + String(preset)
            var settings = StreamSettings()
            settings.width = width
            settings.height = height
            settings.frameRate = 60
            settings.bitrate = 8_000_000
            settings.preset = preset
            settings.rateControl = .cbr
            guard let clean = try? settings.validated(),
                  let encoder = try? AV1Encoder(settings: clean) else {
                print("  " + label + ": could not create an encoder")
                continue
            }
            let luma = width * height, chroma = (width / 2) * (height / 2)
            var frame = [UInt8](repeating: 90, count: luma + chroma * 2)
            for i in stride(from: 0, to: luma, by: 7) { frame[i] = UInt8((i &* 5) & 0xFF) }
            func cpuSeconds() -> Double {
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
                    + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
            }
            let cpuBefore = cpuSeconds()
            let started = DispatchTime.now().uptimeNanoseconds
            var bytes = 0
            for f in 0..<frames {
                for y in stride(from: 0, to: height, by: 32) {
                    for x in 0..<width { frame[y * width + x] = UInt8((x &+ y &+ f &* 11) & 0xFF) }
                }
                if let packets = try? frame.withUnsafeMutableBytes({ try encoder.encode(i420: $0.baseAddress!) }) {
                    for packet in packets { bytes += packet.count }
                }
            }
            let cpuUsed = cpuSeconds() - cpuBefore
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
            let msPerFrame = elapsed / Double(frames) * 1000
            let fps = Double(frames) / elapsed
            let copyMs = Double(encoder.copyNanos) / 1e6 / Double(frames)
            let sendMs = Double(encoder.sendNanos) / 1e6 / Double(frames)
            let getMs = Double(encoder.getNanos) / 1e6 / Double(frames)
            let cores = cpuUsed / elapsed
            print("  " + label + ": " + String(format: "%.2f ms/frame (copy %.2f, send %.2f, get %.2f), %.0f fps, %.1f cores busy, %.1f Mbit",
                                              msPerFrame, copyMs, sendMs, getMs, fps, cores, Double(bytes) * 8 / elapsed / 1e6))
        }
        // A preset this build does not implement is not timed: it is the row it
        // clamps to, and timing it would be measuring the same encoder twice -
        // which is the defect, not the measurement.
        for asked in [11, 12, 13] {
            var settings = StreamSettings()
            settings.preset = asked
            let applied = (try? settings.validated())?.preset ?? -1
            print("  preset " + String(asked) + " is not implemented in this build: the settings clamp"
                  + " it to M" + String(applied) + ", timed above")
        }
        return 0
    }

    // MARK: - hostile wire numbers

    /// Inputs an unauthenticated peer can send today. None may trap: the old
    /// frame-index expression overflowed near UInt32.max and JSON doubles such
    /// as 1e300 trapped in the Int32/Int64 CGEvent conversions. Also checks the
    /// bounded assembler refuses oversized parity offsets and inconsistent
    /// metadata instead of growing without limit.
    private static func hostileWireTest() -> Bool {
        say("hostile wire numbers")
        var ok = true
        func fail(_ message: String) {
            say("  FAIL: " + message)
            ok = false
        }
        func packet(_ frame: UInt32, _ fragment: UInt16, of count: UInt16,
                    _ flags: VideoPacket.Flags = [], payload: Data = Data([1, 2, 3])) -> VideoPacket {
            VideoPacket(frameIndex: frame, fragmentIndex: fragment, fragmentCount: count,
                        flags: flags, timestampMicros: 0, totalBytes: UInt32(payload.count), payload: payload)
        }

        // A keyframe just below UInt32.max moves nextExpected to max-9. The old
        // "frameIndex > nextExpected + 30" overflowed on the next datagram.
        let edge = FrameAssembler(maxAgeSeconds: 1)
        let opener = edge.ingest(packet(UInt32.max - 10, 0, of: 1, [.keyframe]))
        let after = edge.ingest(packet(UInt32.max, 0, of: 1))
        if opener == nil || after != nil {
            fail("frame indices at the UInt32 boundary did not survive bounded release")
        }

        let mismatch = FrameAssembler(maxAgeSeconds: 1)
        _ = mismatch.ingest(packet(1, 0, of: 2, payload: Data([1, 2])))
        let before = mismatch.malformed
        _ = mismatch.ingest(packet(1, 1, of: 3, payload: Data([3, 4])))
        if mismatch.malformed == before {
            fail("a fragment that changed the frame's declared count was accepted")
        }

        let parity = FrameAssembler(maxAgeSeconds: 1)
        _ = parity.ingest(packet(2, 0, of: 2))
        let beforeParity = parity.malformed
        // Two data fragments are declared; parity offset 255 is this frame's
        // 256th parity shard, one past what SVT's sender can produce.
        _ = parity.ingest(packet(2, 2 + 255, of: 2, [.parity]))
        if parity.malformed == beforeParity {
            fail("a parity shard beyond the 255-shard ceiling was retained")
        }

        // Aggregate budget, not just per-frame counts: two 32-byte incomplete
        // frames fill a 64-byte assembler, a third must be refused.
        let budgeted = FrameAssembler(maxAgeSeconds: 2, maxBufferedBytes: 64)
        let chunk = Data(repeating: 7, count: 32)
        _ = budgeted.ingest(packet(0, 0, of: 2, payload: chunk))
        _ = budgeted.ingest(packet(1, 0, of: 2, payload: chunk))
        let beforeBudget = budgeted.malformed
        _ = budgeted.ingest(packet(2, 0, of: 2, payload: Data([9])))
        if budgeted.malformed == beforeBudget {
            fail("the aggregate payload byte budget was not enforced")
        }

        var scroll = InputEvent(kind: .scroll)
        scroll.dy = 1e300
        scroll.dx = -1e300
        scroll.x = 1e300
        scroll.y = -.infinity
        let safeScroll = InputInjector.sanitised(scroll)
        if !safeScroll.dy.isFinite || !safeScroll.dx.isFinite || abs(safeScroll.dy) > 1e9
            || abs(safeScroll.dx) > 1e9 || !safeScroll.x.isFinite || safeScroll.y != 0 {
            fail("hostile scroll values were not clamped")
        }
        _ = Int32(safeScroll.dy)
        _ = Int32(safeScroll.dx)
        var drag = InputEvent(kind: .mouseDrag)
        drag.dx = 1e300
        drag.dy = -1e300
        let safeDrag = InputInjector.sanitised(drag)
        _ = Int64(safeDrag.dx)
        _ = Int64(safeDrag.dy)
        let local = ["192.168.3.46", "10.0.0.2", "172.16.5.1", "169.254.1.2", "127.0.0.1"]
        let remote = ["100.64.10.10", "8.8.8.8", "172.32.0.1", "not-an-ip"]
        if !local.allSatisfy(NetworkAddress.isLocalNetworkIPv4)
            || remote.contains(where: NetworkAddress.isLocalNetworkIPv4) {
            fail("local-network clipboard policy misclassified an address")
        }
        say("  " + (ok ? "PASS" : "CHECK FAILED") + ": frame-index wrap, metadata, parity bound, finite input clamps and local-peer policy")
        return ok
    }

    // MARK: - keyframe on demand

    /// The client asks for a fresh starting point when it loses a frame. If the
    /// encoder does not actually emit a keyframe in response, the client asks
    /// again for ever, which is the retry loop that never recovered.
    private static func keyframeTest() -> Bool {
        do {
            var settings = StreamSettings()
            settings.width = 320
            settings.height = 240
            settings.frameRate = 30
            settings.bitrate = 1_000_000
            settings.rateControl = .cbr
            settings = try settings.validated()
            let encoder = try AV1Encoder(settings: settings)
            let w = settings.width, h = settings.height
            let luma = w * h, chroma = (w / 2) * (h / 2)
            var frame = [UInt8](repeating: 70, count: luma + chroma * 2)

            func encodeOne(_ seed: Int) throws -> Bool {
                for i in 0..<luma { frame[i] = UInt8((i &+ seed &* 13) & 0xFF) }
                var sawKeyframe = false
                for packet in try frame.withUnsafeMutableBytes({ try encoder.encode(i420: $0.baseAddress!) }) {
                    _ = packet
                    if encoder.lastPacketWasKeyframe { sawKeyframe = true }
                }
                return sawKeyframe
            }

            let first = try encodeOne(0)
            _ = try encodeOne(1)
            _ = try encodeOne(2)
            encoder.requestKeyframe()
            let forced = try encodeOne(3)
            say("  keyframe: first=" + String(first) + " on demand=" + String(forced))
            guard first, forced else {
                say("  FAIL: a requested keyframe was not produced")
                return false
            }
            return true
        } catch {
            say("  FAIL: keyframe: " + String(describing: error))
            return false
        }
    }

    // MARK: - the quality of an on-demand keyframe

    /// A synthetic page of scrolling text bars: the source on which the SVT
    /// rate-controller defect reproduced at 1080p (.agents/tmp/k1).
    private struct KeyframeDesk {
        let width: Int
        let height: Int
        private let pageRows = 540
        private let page: [UInt8]
        private let lumaBytes: Int
        private let chromaBytes: Int

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            lumaBytes = width * height
            chromaBytes = (width / 2) * (height / 2)
            var rows = [UInt8](repeating: 0, count: width * 540)
            for y in 0..<540 {
                let inText = (y % 18) >= 2 && (y % 18) <= 15
                let indent = 30 + (y / 18 * 37) % max(1, width / 4)
                let right = width - max(2, width / 40)
                for x in 0..<width {
                    var value: UInt8 = 236
                    if x < 24 {
                        value = 40
                    } else if inText, x > indent, x < right {
                        value = ((x &+ y &* 3) % 5 == 0) ? 20 : 236
                    }
                    rows[y * width + x] = value
                }
            }
            page = rows
        }

        /// The page scrolled two rows per picture, neutral chroma.
        func frame(_ index: Int) -> [UInt8] {
            var out = [UInt8](repeating: 128, count: lumaBytes + chromaBytes * 2)
            let offset = (index * 2) % pageRows
            out.withUnsafeMutableBufferPointer { destination in
                page.withUnsafeBufferPointer { source in
                    for y in 0..<height {
                        let from = ((y + offset) % pageRows) * width
                        (destination.baseAddress! + y * width)
                            .update(from: source.baseAddress! + from, count: width)
                    }
                }
            }
            return out
        }
    }

    /// The encoder must emit a keyframe when asked, and the picture must be
    /// usable. The presence check in keyframeTest passed on a build whose
    /// requested intra was a real AV1 keyframe coded at QP 59-63: 20.88 dB
    /// against a ~48 dB stream at 1080p. This test decodes the stream in order
    /// and scores the requested picture against the frame that was fed in. It
    /// fails on the unpatched SVT-AV1 and passes only with the tracked patch.
    private static func requestedKeyframeQualityTest() -> Bool {
        do {
            var settings = StreamSettings()
            settings.width = 1920
            settings.height = 1080
            settings.frameRate = 75
            settings.bitrate = 8_000_000
            settings.preset = 10
            settings.rateControl = .cbr
            settings.fecOverhead = 0
            let clean = try settings.validated()
            let encoder = try AV1Encoder(settings: clean)
            let decoder = try AV1Decoder()
            let desk = KeyframeDesk(width: clean.width, height: clean.height)
            let askAt = 200
            let pictures = 202
            var requested: Double?
            var baseline: [Double] = []
            var decoded = 0

            for index in 0..<pictures {
                if index == askAt { encoder.requestKeyframe() }
                var source = desk.frame(index)
                let packets = try source.withUnsafeMutableBytes {
                    try encoder.encode(i420: $0.baseAddress!)
                }
                let wasKeyframe = encoder.lastPacketWasKeyframe
                if index == askAt, !wasKeyframe {
                    say("  FAIL: keyframe quality: no keyframe was produced on demand")
                    return false
                }
                for packet in packets {
                    guard let picture = try decoder.decode(packet) else { continue }
                    decoded += 1
                    guard let score = lumaPSNR(source: source, decoded: picture,
                                               width: clean.width, height: clean.height) else { continue }
                    if index == askAt {
                        requested = score
                    } else if index > 0, abs(index - askAt) > 30 {
                        baseline.append(score)
                    }
                }
            }

            guard let requested, baseline.count > 100 else {
                say("  FAIL: keyframe quality: only \(decoded) pictures decoded, baseline \(baseline.count)")
                return false
            }
            let sorted = baseline.sorted()
            let median = sorted[sorted.count / 2]
            let floor = max(36.0, median - 6.0)
            say(String(format: "  keyframe quality: requested %.2f dB, stream median %.2f dB (floor %.2f)",
                       requested, median, floor))
            guard requested >= floor else {
                say("  FAIL: keyframe quality: the requested intra is below the stream by more than 6 dB")
                return false
            }
            return true
        } catch {
            say("  FAIL: keyframe quality: " + String(describing: error))
            return false
        }
    }

    // MARK: - the periodic intra

    /// The period, proved by counting instead of by trusting the number that
    /// went into the encoder.
    ///
    /// `intraPeriodSeconds` bounds how long a client waits for a usable
    /// refresh when an on-demand request is lost or cannot be served. Since the
    /// tracked SVT patch a requested intra is usable too (the quality test
    /// below proves it); the periodic one is still the unconditional floor.
    /// Nothing else here would notice the period going wrong, because the
    /// picture still arrives, just later than recovery assumes. SVT places the periodic intra where
    /// `picture_number % (intra_period_length + 1) == 0`, so the distance
    /// between two of them is one more than the number the encoder was handed.
    /// That off-by-one is asserted rather than assumed - it is a frame of the
    /// bound, and it is the sort of detail that is easy to be wrong about in a
    /// comment.
    ///
    /// Two frame rates, because the constant is in seconds and the encoder is
    /// given frames: the two agree only if the conversion is right, and a run
    /// long enough to cross two periods is the only thing that can tell. Cheap
    /// on purpose - a small picture at a low frame rate - so it can afford to be
    /// in every self test.
    private static func intraPeriodTest() -> Bool {
        var ok = true
        var summary: [String] = []
        // The period this app ships, written out rather than read off
        // `AV1Encoder.intraPeriodSeconds`, or this would only restate the
        // constant instead of testing it. Moving the period is meant to turn
        // this red so that it moves here, in the same commit, on purpose.
        let shippedSeconds = 10
        if AV1Encoder.intraPeriodSeconds != shippedSeconds {
            say("  FAIL: periodic intra: the encoder's period is "
                + String(AV1Encoder.intraPeriodSeconds) + " s, and this test states "
                + String(shippedSeconds) + " s")
            ok = false
        }
        for frameRate in [10, 20] {
            var settings = StreamSettings()
            settings.width = 320
            settings.height = 240
            settings.frameRate = frameRate
            settings.bitrate = 800_000
            settings.preset = 10
            settings.rateControl = .cbr
            settings.fecOverhead = 0
            guard let clean = try? settings.validated(),
                  let encoder = try? AV1Encoder(settings: clean) else {
                say("  FAIL: periodic intra: no encoder at " + String(frameRate) + " fps")
                return false
            }
            let width = clean.width, height = clean.height
            let luma = width * height, chroma = (width / 2) * (height / 2)
            var frame = [UInt8](repeating: 236, count: luma + chroma * 2)
            for i in 0..<(chroma * 2) { frame[luma + i] = 128 }
            // A bar that moves three pixels a frame: every picture differs, the
            // histogram does not, so none of this is a scene change that SVT
            // could turn into extra intras.
            let gap = frameRate * shippedSeconds + 1
            let frames = 2 * gap + 3
            var keyframes: [Int] = []
            var empty = 0
            for index in 0..<frames {
                let bar = (index * 3) % width
                for y in 0..<height {
                    let row = y * width
                    for x in 0..<width { frame[row + x] = 236 }
                    for step in 0..<40 where bar + step < width { frame[row + bar + step] = 30 }
                }
                do {
                    let packets = try frame.withUnsafeMutableBytes {
                        try encoder.encode(i420: $0.baseAddress!)
                    }
                    if packets.isEmpty {
                        empty += 1
                    } else if encoder.lastPacketWasKeyframe {
                        keyframes.append(index)
                    }
                } catch {
                    say("  FAIL: periodic intra: " + String(describing: error))
                    return false
                }
            }
            let expected = Array(stride(from: 0, to: frames, by: gap))
            let atTenSeconds = Array(stride(from: 0, to: frames, by: frameRate * 10 + 1))
            summary.append(String(frameRate) + " fps: "
                           + keyframes.map(String.init).joined(separator: ", ")
                           + " (every " + String(format: "%.2f", Double(gap) / Double(frameRate)) + " s)")
            if keyframes != expected {
                say("  FAIL: periodic intra at " + String(frameRate) + " fps: keyframes at ["
                    + keyframes.map(String.init).joined(separator: ", ") + "], not ["
                    + expected.map(String.init).joined(separator: ", ") + "] - a "
                    + String(shippedSeconds) + " s period is one every "
                    + String(gap) + " pictures; a 10 s period would have been one every "
                    + String(frameRate * 10 + 1) + " ("
                    + atTenSeconds.map(String.init).joined(separator: ", ") + ")")
                ok = false
            }
            if empty > 0 {
                say("  FAIL: periodic intra: " + String(empty) + " pictures produced no packet at "
                    + String(frameRate) + " fps, so the keyframes cannot be placed")
                ok = false
            }
        }
        if ok { say("  periodic intra: " + summary.joined(separator: "; ")) }
        return ok
    }

    // MARK: - input wire format

    /// The packed event has to survive a round trip, or input silently
    /// changes shape between a client and a host.
    private static func inputCodecTest() -> Bool {
        var event = InputEvent(kind: .mouseMove)
        event.x = 0.51234
        event.y = 0.41235
        event.flags = CGEventFlags.maskCommand.rawValue
        event.pointerConfined = true
        event.dx = 2.25
        event.dy = -1.5
        // Uptime in microseconds; milliseconds have to fit in 32 bits.
        event.timestampMicros = 1_796_198_200_573
        let body = event.packed
        guard let back = InputEvent.unpack(body[...]) else {
            say("  FAIL: packed event did not decode")
            return false
        }
        let same = back.kind == event.kind
            && abs(back.x - event.x) < 0.0001
            && abs(back.y - event.y) < 0.0001
            && back.flags == event.flags
            && back.pointerConfined
            && abs(back.dx - event.dx) < 0.001
            && abs(back.dy - event.dy) < 0.001
            && back.timestampMicros / 1000 == event.timestampMicros / 1000
        let frames = InputEvent.packedSize + 4
        guard same, frames <= 32 else {
            say("  FAIL: packed event changed shape")
            return false
        }
        // Relative motion is summed while it waits for the main thread; an
        // absolute move is still replaced by the newest position.
        let coalescer = InputCoalescer()
        var sent: [InputEvent] = []
        coalescer.send = { sent.append($0) }
        var first = InputEvent(kind: .mouseMove)
        first.pointerConfined = true
        first.dx = 1.25
        first.dy = -0.5
        var second = first
        second.dx = 2.5
        second.dy = 1.0
        coalescer.submit(first)
        coalescer.submit(second)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        guard sent.count == 1, abs(sent[0].dx - 3.75) < 0.001,
              abs(sent[0].dy - 0.5) < 0.001 else {
            say("  FAIL: relative motion was not summed: " + String(describing: sent.map { ($0.dx, $0.dy) }))
            return false
        }
        // The packed audio frame is the same shape and the same trap: a peer
        // that cannot read it has to skip it rather than treat the stream as
        // corrupt, and the Opus bytes have to arrive unaltered, because half an
        // Opus packet is noise.
        let opus = Data((0..<240).map { UInt8(truncatingIfNeeded: $0) })
        var audioFramed = ControlFraming.encode(audio: opus)
        var audioCorrupt = false
        let audioMessages = ControlFraming.drain(&audioFramed, corrupted: &audioCorrupt)
        guard !audioCorrupt, audioMessages.count == 1,
              case .audio(let returned) = audioMessages[0], returned == opus,
              ControlFraming.encode(audio: opus).count == opus.count + 5 else {
            say("  FAIL: packed audio did not round trip")
            return false
        }
        say("  input: " + String(frames) + " bytes on the wire, round trip ok")
        say("  audio frame: " + String(opus.count + 5) + " bytes on the wire for "
            + String(opus.count) + " of Opus, packed")
        return true
    }
    // MARK: - audio

    /// A tone has to survive Opus encode and decode, and the frames have to be
    /// the size the transport expects.
    private static func audioTest() -> Bool {
        do {
            let encoder = try OpusEncoder()
            let decoder = try OpusDecoder()
            let frames = AudioSettings.frameSamples
            let channels = Int(AudioSettings.channels)
            var pcm = [Int16](repeating: 0, count: Int(frames) * channels)
            var decodedTotal = 0
            var bytes = 0
            for step in 0..<10 {
                for i in 0..<Int(frames) {
                    let phase = Double(i + step * Int(frames)) / 48_000.0 * 440.0 * 2 * .pi
                    let value = Int16(sin(phase) * 12_000)
                    for channel in 0..<channels { pcm[i * channels + channel] = value }
                }
                let packet = try pcm.withUnsafeBufferPointer { try encoder.encode($0.baseAddress!) }
                bytes += packet.count
                let out = try decoder.decode(packet)
                decodedTotal += out.count / channels
            }
            say("  audio: " + String(bytes) + " bytes, " + String(decodedTotal) + " samples decoded")
            guard bytes > 0, decodedTotal >= Int(frames) * 5 else {
                say("  FAIL: audio did not round trip")
                return false
            }
            return true
        } catch {
            say("  FAIL: audio: " + String(describing: error))
            return false
        }
    }


    // MARK: - the audio path

    /// The audio path end to end on real sockets: Opus frames from the real
    /// encoder at the session's own settings, packed into Reed-Solomon blocks,
    /// sent as datagrams on the audio port, read back with one shard of every
    /// block missing, rebuilt from the parity, put back in order, decoded.
    ///
    /// Then the three things it has to do besides work: close a block the silence
    /// gate left half full so the tail of a phrase is not held, lose frames and
    /// keep moving when a block has more erasures than parity, and leave audio on
    /// the control stream for either kind of older peer - one that offers no
    /// port, and one that does not know the field exists.
    private static func audioPathTest() -> Bool {
        var ok = true
        let channels = Int(AudioSettings.channels)
        let frameSamples = Int(AudioSettings.frameSamples)
        let blockFrames = AudioWire.blockFrames

        /// Frames of a tone, encoded the way a session encodes them.
        func tone(_ count: Int) -> [Data] {
            guard let encoder = try? OpusEncoder() else { return [] }
            var frames: [Data] = []
            for step in 0..<count {
                var pcm = [Int16](repeating: 0, count: frameSamples * channels)
                for i in 0..<frameSamples {
                    let phase = Double(i + step * frameSamples) / 48_000.0 * 440.0 * 2 * .pi
                    let value = Int16(sin(phase) * 12_000)
                    for channel in 0..<channels { pcm[i * channels + channel] = value }
                }
                guard let frame = try? pcm.withUnsafeBufferPointer({
                    try encoder.encode($0.baseAddress!)
                }) else { return [] }
                frames.append(frame)
            }
            return frames
        }

        // 1. Encode, drop one shard of every block, send, receive, recover, decode.
        do {
            let port = try Ports.free()
            let frames = tone(12)
            guard frames.count == 12 else {
                say("  FAIL: audio path: the encoder produced " + String(frames.count) + " frames")
                return false
            }
            let receiver = try AudioReceiver(port: port)
            let sender = try AudioSender(host: "127.0.0.1", port: port)
            let packer = AudioBlockEncoder()
            var dropped = 0
            var datagrams = 0
            var blocksSeen = 0
            var mismatchedBase = 0
            var baseOfBlock: UInt16?
            for (index, frame) in frames.enumerated() {
                for packet in packer.push(frame, timestampMicros: UInt64(index) * 20_000,
                                          parityOverhead: 0.1) {
                    datagrams += 1
                    if packet.isParity {
                        // The parity shard names the block's first frame, which is
                        // the only way a receiver knows what it protects.
                        if let base = baseOfBlock, packet.blockBase != base { mismatchedBase += 1 }
                        blocksSeen += 1
                        baseOfBlock = nil
                    } else if packet.shardIndex == 0 {
                        baseOfBlock = packet.sequence
                    }
                    // The last data shard of every block is lost on the way.
                    if !packet.isParity, packet.shardIndex == UInt8(blockFrames - 1) {
                        dropped += 1
                        continue
                    }
                    sender.send(packet)
                }
            }
            let playout = AudioPlayout(maxAgeSeconds: 0.5)
            var delivered: [Data] = []
            let deadline = Date().addingTimeInterval(4)
            while delivered.count < frames.count, Date() < deadline {
                if let packet = receiver.receive(timeout: 0.2) {
                    delivered.append(contentsOf: playout.ingest(packet))
                } else {
                    delivered.append(contentsOf: playout.expire())
                }
            }
            let stats = playout.stats
            var decoded = 0
            var samples = 0
            var concealed = 0
            if let decoder = try? OpusDecoder() {
                for frame in delivered where (try? decoder.decode(frame)) != nil {
                    decoded += 1
                    samples += frameSamples
                }
                if let lost = try? decoder.conceal() {
                    concealed = lost.count
                }
            }
            sender.close()
            receiver.close()
            say("  audio path: " + String(datagrams) + " datagrams over UDP, " + String(dropped)
                + " shards lost, delivered " + String(delivered.count) + " of 12, recovered "
                + String(stats.recovered) + ", underruns " + String(stats.underruns)
                + ", decoded " + String(decoded) + " to " + String(samples) + " samples")
            if delivered.count != frames.count {
                say("  FAIL: audio path: " + String(delivered.count) + " frames out of 12 arrived")
                ok = false
            }
            if stats.recovered != dropped || dropped != blocksSeen {
                say("  FAIL: audio path: recovered " + String(stats.recovered) + " of "
                    + String(dropped) + " lost shards")
                ok = false
            }
            if stats.underruns != 0 || stats.late != 0 || stats.duplicates != 0 {
                say("  FAIL: audio path: the buffer reported an underrun on a clean block")
                ok = false
            }
            if mismatchedBase != 0 {
                say("  FAIL: audio path: a parity shard named the wrong block")
                ok = false
            }
            if decoded != frames.count || samples != frames.count * frameSamples || concealed != frameSamples * Int(AudioSettings.channels) {
                say("  FAIL: audio path: " + String(decoded) + " frames decoded to "
                    + String(samples) + " samples, concealment produced " + String(concealed))
                ok = false
            }
        } catch {
            say("  FAIL: audio path: " + String(describing: error))
            ok = false
        }

        // 2. A block the sender had to cut short, which is what the silence gate
        //    always leaves behind: two frames go out, the stream goes quiet, and
        //    the block is closed with its parity instead of waiting for a fifth
        //    second of silence to fill it. The two frames must arrive, and the
        //    two that were never sent must not be counted as loss.
        do {
            let port = try Ports.free()
            let frames = tone(2)
            guard frames.count == 2 else {
                say("  FAIL: audio path: the encoder produced " + String(frames.count) + " frames")
                return false
            }
            let receiver = try AudioReceiver(port: port)
            let sender = try AudioSender(host: "127.0.0.1", port: port)
            let packer = AudioBlockEncoder()
            for (index, frame) in frames.enumerated() {
                for packet in packer.push(frame, timestampMicros: UInt64(index) * 20_000,
                                          parityOverhead: 0.1) {
                    sender.send(packet)
                }
            }
            let flushed = packer.flush(timestampMicros: 1_000_000, parityOverhead: 0.1)
            let closedAt = Date()
            for packet in flushed { sender.send(packet) }
            let playout = AudioPlayout(maxAgeSeconds: 0.5)
            var delivered: [Data] = []
            let deadline = Date().addingTimeInterval(2)
            while delivered.count < 2, Date() < deadline {
                if let packet = receiver.receive(timeout: 0.2) {
                    delivered.append(contentsOf: playout.ingest(packet))
                } else {
                    delivered.append(contentsOf: playout.expire())
                }
            }
            let stats = playout.stats
            let latency = Date().timeIntervalSince(closedAt)
            sender.close()
            receiver.close()
            say("  audio path, short block: " + String(delivered.count) + " frames delivered from "
                + String(flushed.count) + " closing datagrams " + String(format: "%.0f", latency * 1000)
                + " ms after the block closed, underruns " + String(stats.underruns))
            if delivered.count != 2 || stats.underruns != 0 {
                say("  FAIL: audio path: a block closed early did not come back whole")
                ok = false
            }
            // The point of closing it is that it comes back now: three frames
            // that were never sent would otherwise hold these two until the
            // buffer aged the block out, which is a quarter of a second late.
            if latency > 0.3 {
                say("  FAIL: audio path: a block closed early waited for the buffer to expire")
                ok = false
            }
        } catch {
            say("  FAIL: audio path, short block: " + String(describing: error))
            ok = false
        }

        // 3. The order a short block's datagrams arrive in.
        //
        //    Both of the arrangements below were refuted by the audit against the
        //    committed code, and both are invisible to a socket test: what
        //    matters is which datagram the receiver sees first, so the arrivals
        //    are handed to the buffer in the order chosen here.
        //
        //    A short block is data, data, then the parity and the close marker -
        //    the parity last, so a reorder means the parity overtakes a data
        //    shard. The parity used to set the count to the two frames the block
        //    really had and the late data shard then raised it back to four, and
        //    completion could never be met: 249 ms with every datagram
        //    delivered. And with the parity lost, nothing said the block was
        //    over at all: the receiver waited 250 ms for two frames that were
        //    never encoded.
        do {
            let frames = tone(2)
            guard frames.count == 2 else {
                say("  FAIL: audio path, reordered: the encoder produced " + String(frames.count) + " frames")
                return false
            }
            let packer = AudioBlockEncoder()
            var sent = packer.push(frames[0], timestampMicros: 0, parityOverhead: 0.1)
            sent += packer.push(frames[1], timestampMicros: 20_000, parityOverhead: 0.1)
            sent += packer.flush(timestampMicros: 1_000_000, parityOverhead: 0.1)
            let closing = sent.filter { !$0.isData }
            let dataShards = sent.filter { $0.isData }

            /// Hands these datagrams over in this order and answers what came
            /// out before the buffer was given any help from the clock.
            func arrive(_ arrivals: [AudioPacket]) -> (frames: [Data], stats: AudioPlayoutStats, waited: Bool) {
                let playout = AudioPlayout(maxAgeSeconds: 0.25)
                var clock: UInt64 = 5_000_000_000
                var delivered: [Data] = []
                for packet in arrivals {
                    delivered += playout.ingest(packet, now: clock)
                    clock += 1_000_000
                }
                let before = delivered.count
                // Nothing more is coming. Only the buffer's expiry can release
                // what is left, and doing it by the clock is what a receiver
                // does after a quarter of a second of silence.
                let waitedFor = playout.expire(now: clock + 400_000_000)
                delivered += waitedFor
                return (delivered, playout.stats, before != delivered.count)
            }

            // Joining mid-block: a session's first datagram lands wherever it
            // lands, and starting at that frame instead of at the block's first
            // threw away the frames already in hand - 40 ms of the first phrase,
            // with every shard delivered.
            do {
                let frames = tone(4)
                guard frames.count == 4 else {
                    say("  FAIL: audio path, mid-block start: the encoder produced " + String(frames.count) + " frames")
                    return false
                }
                let packer = AudioBlockEncoder()
                var block: [AudioPacket] = []
                for (index, frame) in frames.enumerated() {
                    block += packer.push(frame, timestampMicros: UInt64(index) * 20_000,
                                         parityOverhead: 0.1)
                }
                let dataShards = block.filter { $0.isData }
                let lateFirst = Array(dataShards.suffix(2)) + Array(dataShards.prefix(2)) + block.filter { !$0.isData }
                let joined = arrive(lateFirst)
                say("  audio path, mid-block start: " + String(joined.frames.count) + " of 4 frames from "
                    + "the block's second half onwards, late " + String(joined.stats.late))
                if joined.frames.count != 4 || joined.stats.late != 0 {
                    say("  FAIL: audio path: joining a block mid-way dropped the frames already in hand")
                    ok = false
                }
            }

            let reordered = arrive(closing + dataShards)
            let parityLost = arrive(dataShards + closing.filter { $0.isEnd })
            let allLost = arrive(dataShards)

            say("  audio path, reordered: parity first " + String(reordered.frames.count) + " frames, "
                + (reordered.waited ? "waited for the buffer" : "closed at once")
                + "; parity lost, close marker arrives " + String(parityLost.frames.count) + " frames, "
                + (parityLost.waited ? "waited for the buffer" : "closed at once")
                + "; parity and marker lost " + String(allLost.frames.count) + " frames, "
                + (allLost.waited ? "waited for the buffer" : "closed at once")
                + ", underruns " + String(allLost.stats.underruns))
            if reordered.frames.count != 2 || reordered.waited {
                say("  FAIL: audio path: a parity that overtook the data held the block open")
                ok = false
            }
            if parityLost.frames.count != 2 || parityLost.waited {
                say("  FAIL: audio path: a short block whose parity was lost waited for frames that were never encoded")
                ok = false
            }
            // The cost that was accepted rather than paid for: with the parity
            // AND the close marker gone, nothing says the block is over, so the
            // tail waits for the buffer to expire - one datagram in ten thousand
            // at the loss the video controller sizes parity for, against 60-80 ms
            // on every frame if the sender held the block instead. It has to be
            // bounded and the frames have to arrive, late rather than never.
            if allLost.frames.count != 2 || !allLost.waited || allLost.stats.underruns != 0 {
                say("  FAIL: audio path: an unclosed short block neither waited for the buffer nor came back whole")
                ok = false
            }
            // No data datagram may be dropped for a block the receiver is still
            // waiting for, and none of the three orders may lose a frame.
            if reordered.stats.underruns != 0 || parityLost.stats.underruns != 0 {
                say("  FAIL: audio path: a reordered or parity-less short block lost a frame")
                ok = false
            }
        }

        // 4. More erasures than parity: two frames of a block are lost and cannot
        //    be rebuilt. They are counted and stepped over, and the next block
        //    plays - a datagram path loses things the control stream would not.
        do {
            let port = try Ports.free()
            let frames = tone(8)
            guard frames.count == 8 else {
                say("  FAIL: audio path: the encoder produced " + String(frames.count) + " frames")
                return false
            }
            let receiver = try AudioReceiver(port: port)
            let sender = try AudioSender(host: "127.0.0.1", port: port)
            let packer = AudioBlockEncoder()
            for (index, frame) in frames.enumerated() {
                for packet in packer.push(frame, timestampMicros: 0, parityOverhead: 0.1) {
                    // The first block reaches the receiver with two shards gone,
                    // which is one more than its single parity shard can rebuild.
                    if index / blockFrames == 0, !packet.isParity, packet.shardIndex >= 2 { continue }
                    sender.send(packet)
                }
            }
            let playout = AudioPlayout(maxAgeSeconds: 0.5)
            var delivered: [Data] = []
            let deadline = Date().addingTimeInterval(4)
            while delivered.count < 6, Date() < deadline {
                if let packet = receiver.receive(timeout: 0.2) {
                    delivered.append(contentsOf: playout.ingest(packet))
                } else {
                    delivered.append(contentsOf: playout.expire())
                }
            }
            let stats = playout.stats
            sender.close()
            receiver.close()
            say("  audio path, two erasures: delivered " + String(delivered.count)
                + " frames, underruns " + String(stats.underruns) + ", recovered "
                + String(stats.recovered))
            if delivered.count != 6 {
                say("  FAIL: audio path: an unrecoverable block did not fall through to the next")
                ok = false
            }
            if stats.underruns != 2 {
                say("  FAIL: audio path: the two lost frames were not counted as underruns")
                ok = false
            }
        } catch {
            say("  FAIL: audio path, two erasures: " + String(describing: error))
            ok = false
        }

        // 5. The verdict on the path itself.
        //
        //    Its own case because nothing else in this file can see it: the host
        //    has a socket, the socket takes every datagram, and a filtered port
        //    delivers none of them. What decides is the client's total moving
        //    while this host sends, so that is what is driven here.
        do {
            // A quiet system sends nothing, and must never be condemned.
            var quiet = AudioLiveness()
            for _ in 0..<5 { quiet.observe(clientTotal: 0, sent: false) }
            // Audio goes out and nothing arrives: one window is not enough, two
            // in a row is dead.
            var stalled = AudioLiveness()
            stalled.observe(clientTotal: 0, sent: true)
            let afterOne = stalled.dead
            stalled.observe(clientTotal: 0, sent: true)
            let afterTwo = stalled.dead
            // And a path that is delivering is never condemned, however long it
            // runs.
            var live = AudioLiveness()
            var total = 0
            for _ in 0..<10 {
                total += 24
                live.observe(clientTotal: total, sent: true)
            }
            // The window the host actually sees first, in about half of all tick
            // phases: the judge runs before the client's report lands, so nothing
            // was measured. It must not condemn, and the reports that follow it
            // are what the verdict is drawn from.
            var phased = AudioLiveness()
            phased.observe(clientTotal: 0, sent: true, reported: false)
            let earlyDead = phased.dead
            phased.observe(clientTotal: 38, sent: true)
            let lateDead = phased.dead
            phased.observe(clientTotal: 115, sent: true)
            phased.observe(clientTotal: 0, sent: true)   // a rebuild restarts the count
            phased.observe(clientTotal: 52, sent: true)
            // And a port that accepts every datagram and delivers none still
            // dies, on reports that arrive: an unmeasured window is not a free
            // pass for a path that is really dropping them.
            var filtered = AudioLiveness()
            filtered.observe(clientTotal: 0, sent: true, reported: false)
            let filteredEarly = filtered.dead
            for _ in 0..<2 { filtered.observe(clientTotal: 0, sent: true) }
            say("  audio path, liveness: quiet " + (quiet.dead ? "condemned" : "kept") + ", sent with "
                + "nothing arriving " + (afterOne ? "dead after one" : "alive after one")
                + " then " + (afterTwo ? "dead after two" : "alive after two")
                + ", delivering " + (live.confirmed ? "confirmed" : "never confirmed")
                + (live.dead ? ", condemned" : ", kept")
                + "; a late first report " + (earlyDead || lateDead ? "condemned it" : "kept it")
                + ", and a report carrying nothing " + (filteredEarly ? "condemned it at once" : "waited")
                + (filtered.dead ? " then died" : " then lived"))
            if quiet.dead || afterOne || !afterTwo {
                say("  FAIL: audio path: the liveness verdict does not match what the link did")
                ok = false
            }
            if !live.confirmed || live.dead {
                say("  FAIL: audio path: a delivering path was not believed")
                ok = false
            }
            if phased.dead {
                say("  FAIL: audio path: a window that measured nothing condemned a healthy path")
                ok = false
            }
            if !phased.confirmed {
                say("  FAIL: audio path: the first report that arrived did not confirm the path")
                ok = false
            }
            if filteredEarly || !filtered.dead {
                say("  FAIL: audio path: reports carrying nothing did not condemn a port that delivers nothing")
                ok = false
            }
        }

        // 6. The negotiation, and what an older peer reads.
        do {
            let port = try Ports.free()
            let host = try ControlChannel.listen(port: port)
            let offered = DispatchSemaphore(value: 0)
            var seenPort = -1
            host.onMessage = { message in
                if case .capabilities(let caps) = message {
                    seenPort = Int(caps.audioPort ?? 0)
                    offered.signal()
                }
            }
            DispatchQueue.global().async { _ = try? host.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)
            let negotiation = try ControlChannel(host: "127.0.0.1", port: port)
            // A port of its own rather than a number from the table: what this
            // case is about is that the field survives the channel, and an
            // occupied number would prove that just as well while making the
            // suite collide with whatever held it.
            let audioOffer = try Ports.free()
            _ = negotiation.send(capabilities: ClientCapabilities(audioPort: audioOffer))
            _ = offered.wait(timeout: .now() + 2)
            negotiation.close()
            host.close()

            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            // A client from before the audio path: no field, so nothing is offered.
            let oldClient = try encoder.encode(ClientCapabilities())
            let oldRead = try decoder.decode(ClientCapabilities.self, from: oldClient)
            // A host from before it: no field, so the client stays on the control
            // stream rather than waiting for datagrams that will never come.
            var state = HostSessionState(hostName: "loopback", displays: [], displayID: 1,
                                        settings: StreamSettings(), configured: true, error: nil)
            let oldHostState = try decoder.decode(HostSessionState.self,
                                                  from: encoder.encode(state))
            state.audioUDP = true
            let newHostState = try decoder.decode(HostSessionState.self,
                                                  from: encoder.encode(state))
            say("  audio path, negotiation: port offered " + String(seenPort) + ", old client reads "
                + (oldRead.audioPort == nil ? "no audio path" : "a port")
                + ", old host advertises " + (oldHostState.audioUDP == nil ? "nothing" : "a flag")
                + ", new host advertises " + (newHostState.audioUDP == true ? "the path" : "nothing"))
            if seenPort != Int(audioOffer) {
                say("  FAIL: audio path: the client's port did not survive the control channel")
                ok = false
            }
            if oldRead.audioPort != nil {
                say("  FAIL: audio path: a client that offers no port was read as offering one")
                ok = false
            }
            if oldHostState.audioUDP != nil || newHostState.audioUDP != true {
                say("  FAIL: audio path: the host's advertisement does not degrade")
                ok = false
            }
        } catch {
            say("  FAIL: audio path, negotiation: " + String(describing: error))
            ok = false
        }

        return ok
    }

    // MARK: - frame order

    /// Frames must come out in order, a lost frame must not stall the stream,
    /// and joining mid-stream must not wait for frame zero.
    private static func orderingTest() -> Bool {
        func frame(_ index: UInt32, keyframe: Bool = false, size: Int = 400) -> [VideoPacket] {
            let payload = Data(repeating: UInt8(index & 0xFF), count: size)
            return VideoFragmenter.fragments(for: payload, frameIndex: index,
                                             timestampMicros: 0, keyframe: keyframe,
                                             mtu: VideoPacket.defaultMTU, parityOverhead: 0)
        }

        // out of order arrival
        let assembler = FrameAssembler(maxAgeSeconds: 0.2)
        var produced: [UInt32] = []
        func drain(_ a: FrameAssembler) {
            while let data = a.pull() { produced.append(UInt32(data[data.startIndex])) }
        }
        for index in [UInt32(2), 0, 1] {
            for part in frame(index, keyframe: index == 0) {
                if let data = assembler.ingest(part) { produced.append(UInt32(data[data.startIndex])) }
                drain(assembler)
            }
        }
        guard produced == [0, 1, 2] else {
            say("  FAIL: frames released as " + String(describing: produced))
            return false
        }

        // a lost frame must be skipped rather than blocking everything
        let gapAssembler = FrameAssembler(maxAgeSeconds: 0.05)
        var afterGap: [UInt32] = []
        for index in [UInt32(0), 2, 3, 4] {
            for part in frame(index, keyframe: index == 0) {
                if let data = gapAssembler.ingest(part) { afterGap.append(UInt32(data[data.startIndex])) }
                while let data = gapAssembler.pull() { afterGap.append(UInt32(data[data.startIndex])) }
            }
        }
        Thread.sleep(forTimeInterval: 0.1)
        gapAssembler.expireStale()
        while let data = gapAssembler.pull() { afterGap.append(UInt32(data[data.startIndex])) }
        // Deltas after a gap reference a picture the decoder never had; they
        // must be dropped, not released as if they were valid.
        guard !afterGap.contains(2), !afterGap.contains(3), !afterGap.contains(4) else {
            say("  FAIL: a delta after a gap was released: " + String(describing: afterGap))
            return false
        }
        // The next keyframe starts a new chain and is released.
        var recovered: [UInt32] = []
        for part in frame(5, keyframe: true) {
            if let data = gapAssembler.ingest(part) { recovered.append(UInt32(data[data.startIndex])) }
            while let data = gapAssembler.pull() { recovered.append(UInt32(data[data.startIndex])) }
        }
        guard recovered.contains(5) else {
            say("  FAIL: a keyframe after a gap was not released: " + String(describing: recovered))
            return false
        }

        // a reset starts at the next keyframe, then continues with deltas
        let resetAssembler = FrameAssembler(maxAgeSeconds: 0.2)
        var beforeReset: UInt32?
        for part in frame(3, keyframe: true) {
            if let data = resetAssembler.ingest(part) { beforeReset = UInt32(data[data.startIndex]) }
        }
        resetAssembler.reset()
        var afterReset: UInt32?
        for part in frame(120) {
            if let data = resetAssembler.ingest(part) { afterReset = UInt32(data[data.startIndex]) }
        }
        guard afterReset == nil else {
            say("  FAIL: a delta after a reset was emitted: " + String(describing: afterReset))
            return false
        }
        for part in frame(121, keyframe: true) {
            if let data = resetAssembler.ingest(part) { afterReset = UInt32(data[data.startIndex]) }
        }
        guard afterReset == 121 else {
            say("  FAIL: after a reset the stream did not restart: " + String(describing: afterReset))
            return false
        }
        _ = beforeReset

        // joining mid-stream waits for a keyframe, then takes everything after
        let late = FrameAssembler(maxAgeSeconds: 0.2)
        var lateSeen: UInt32?
        for part in frame(200) {
            if let data = late.ingest(part) { lateSeen = UInt32(data[data.startIndex]) }
        }
        guard lateSeen == nil else {
            say("  FAIL: joining mid stream produced " + String(describing: lateSeen))
            return false
        }
        for part in frame(201, keyframe: true) {
            if let data = late.ingest(part) { lateSeen = UInt32(data[data.startIndex]) }
        }
        guard lateSeen == 201 else {
            say("  FAIL: the keyframe was not accepted: " + String(describing: lateSeen))
            return false
        }
        var afterKeyframe: UInt32?
        for part in frame(202) {
            if let data = late.ingest(part) { afterKeyframe = UInt32(data[data.startIndex]) }
        }
        guard afterKeyframe == 202 else {
            say("  FAIL: a keyframe did not resume the stream: " + String(describing: afterKeyframe))
            return false
        }
        say("  order: in order, gaps skipped, late join, reset ok")
        return true
    }

    // MARK: - clipboard

    private static func clipboardTest() -> Bool {
        let text = ClipboardPayload(text: String(repeating: "clipboard ", count: 200),
                                    imagePNG: nil, stamp: 42)
        guard let encoded = ControlFraming.encode(.clipboard(text)) else {
            say("  FAIL: clipboard framing")
            return false
        }
        var buffer = encoded
        var corrupt = false
        let messages = ControlFraming.drain(&buffer, corrupted: &corrupt)
        guard !corrupt, messages.count == 1,
              case .clipboard(let decoded) = messages[0],
              decoded == text, decoded.text?.count == text.text?.count else {
            say("  FAIL: clipboard did not round trip")
            return false
        }

        let image = ClipboardPayload(text: nil, imagePNG: Data(repeating: 0xAB, count: 4096), stamp: 43)
        var imageBuffer = ControlFraming.encode(.clipboard(image)) ?? Data()
        var imageCorrupt = false
        let imageMessages = ControlFraming.drain(&imageBuffer, corrupted: &imageCorrupt)
        guard !imageCorrupt, imageMessages.count == 1,
              case .clipboard(let returned) = imageMessages[0],
              returned.imagePNG?.count == 4096 else {
            say("  FAIL: clipboard image did not round trip")
            return false
        }
        say("  clipboard: text and image round trip")
        return true
    }

    // MARK: - the clipboard path

    /// The clipboard on its own connection.
    ///
    /// First both ways on real sockets, with the payload shape and the identity
    /// the echo guard compares unchanged: what travels is the same bytes, and
    /// only the connection is different.
    ///
    /// Then the measurement this exists for, and its red control. An input
    /// event is handed over on the client and decoded on the host at 120 Hz
    /// while a 4 MB screenshot is pasted - once on the clipboard's own
    /// connection, once on the control stream. The first has to be unaffected;
    /// the second has to stall the pointer by about the paste's own time on the
    /// wire, and the keyframe request sent behind it with it. That second run is
    /// what makes the test mean anything: put the clipboard back on the shared
    /// stream and the first run's numbers become the second's, and this fails.
    ///
    /// The two runs share a link that is a relay with a rate on it. On a
    /// loopback the paste is fifteen milliseconds, less than two input events
    /// apart, so a queue behind it is invisible and the test would pass
    /// whatever the code did. The relay is real sockets with a rate: the sender
    /// sees real TCP backpressure and the paste takes about a second, which is
    /// the number the audio path recorded on this same stream.
    private static func clipboardPathTest() -> Bool {
        var ok = true
        func f(_ value: Double, _ places: Int = 1) -> String {
            String(format: "%." + String(places) + "f", value)
        }

        // 1. Both ways, with the two roles the app runs: the client binds the
        //    port and advertises it, the host opens it.
        do {
            let port = try Ports.free()
            let client = try ClipboardStream.listen(port: port)
            let lock = NSLock()
            var heardByHost: [ClipboardPayload] = []
            var heardByClient: [ClipboardPayload] = []
            let textArrived = DispatchSemaphore(value: 0)
            let imageArrived = DispatchSemaphore(value: 0)
            client.onPayload = { payload in
                lock.lock(); heardByClient.append(payload); lock.unlock()
                imageArrived.signal()
            }
            DispatchQueue.global().async { _ = try? client.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)

            let host = try ClipboardStream.connect(host: "127.0.0.1", port: port)
            host.onPayload = { payload in
                lock.lock(); heardByHost.append(payload); lock.unlock()
                textArrived.signal()
            }
            host.startReading()
            Thread.sleep(forTimeInterval: 0.2)
            // Both ends have to know a peer is there: the host so a paste of its
            // own goes down this connection, the client so its paste leaves the
            // control stream.
            let connected = host.isConnected && client.isConnected

            let text = ClipboardPayload(text: String(repeating: "paste ", count: 600),
                                        imagePNG: nil, stamp: 7)
            let image = ClipboardPayload(text: nil,
                                         imagePNG: Data(repeating: 0x5C, count: 32_768),
                                         stamp: 8)
            _ = client.send(text)
            _ = textArrived.wait(timeout: .now() + 2)
            _ = host.send(image)
            _ = imageArrived.wait(timeout: .now() + 2)
            lock.lock()
            let toHost = heardByHost
            let toClient = heardByClient
            lock.unlock()
            host.close()
            client.close()

            say("  clipboard path: connected " + (connected ? "both ends" : "NO")
                + ", client to host " + String(toHost.count) + " payloads, host to client "
                + String(toClient.count) + ", framed " + String(ControlFraming.encode(.clipboard(text))?.count ?? 0)
                + " bytes")
            if !connected {
                say("  FAIL: clipboard path: a connection was not reported as connected")
                ok = false
            }
            if toHost.count != 1 || toHost.first != text {
                say("  FAIL: clipboard path: the text did not cross unchanged")
                ok = false
            }
            if toClient.count != 1 || toClient.first?.imagePNG?.count != 32_768 {
                say("  FAIL: clipboard path: the image did not come back whole")
                ok = false
            }
            // The identity the echo guard compares: same clip, same digest; a
            // different clip, a different one. Two machines copying the same
            // thing at each other is what this stops, and it has to keep
            // working now that the payload has a second way across.
            if let first = toHost.first, first.digest != text.digest {
                say("  FAIL: clipboard path: the clip's identity did not survive the connection")
                ok = false
            }
            if text.digest == image.digest {
                say("  FAIL: clipboard path: two different clips share one identity")
                ok = false
            }
        } catch {
            say("  FAIL: clipboard path: " + String(describing: error))
            ok = false
        }

        // 2. What a paste costs the pointer, and the keyframe request.
        do {
            // The link: 6 MB/s is an ordinary one, and it makes the 5.6 MB frame
            // below take about a second.
            let link = ThrottledLink(bytesPerSecond: 6_000_000)
            defer { link.close() }
            // Four ends of two links, all of them asked for: the two the suite
            // listens on itself, and the two it connects into, which the link
            // binds as port 0 and reports.
            let controlUpstream = try Ports.free()
            let clipboardUpstream = try Ports.free()
            let host = try ControlChannel.listen(port: controlUpstream)
            let clientSide = try ClipboardStream.listen(port: clipboardUpstream)
            let controlThrough = try link.open(upstream: controlUpstream)
            let clipboardThrough = try link.open(upstream: clipboardUpstream)
            let probe = ClipboardPauseProbe()
            host.onMessage = { message in probe.absorb(message) }
            clientSide.onPayload = { payload in probe.arrived(payload) }
            DispatchQueue.global().async { _ = try? host.acceptAndRead() }
            DispatchQueue.global().async { _ = try? clientSide.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)

            let control = try ControlChannel(host: "127.0.0.1", port: controlThrough)
            control.startReading()
            let clipboard = try ClipboardStream.connect(host: "127.0.0.1", port: clipboardThrough)
            clipboard.startReading()
            Thread.sleep(forTimeInterval: 0.3)

            let payload = ClipboardPayload(text: nil,
                                           imagePNG: Data(repeating: 0xA7, count: 4_194_304),
                                           stamp: 9)
            let framed = ControlFraming.encode(.clipboard(payload))?.count ?? 0

            func measure(onOwnConnection own: Bool) -> ClipboardPauseProbe.Window {
                probe.reset()
                var sequence: UInt16 = 0
                let queue = DispatchQueue(label: "dz.selftest.input")
                let ticker = DispatchSource.makeTimerSource(queue: queue)
                ticker.schedule(deadline: .now(), repeating: .milliseconds(8))
                ticker.setEventHandler {
                    sequence = sequence &+ 1
                    var event = InputEvent(kind: .mouseMove)
                    event.code = sequence
                    event.x = 0.5
                    event.y = 0.5
                    event.timestampMicros = ClipboardPauseProbe.now()
                    _ = control.sendPacked(event)
                }
                ticker.resume()
                Thread.sleep(forTimeInterval: 0.3)

                // The paste, from its own thread: the clipboard poll queue is
                // where the app does it, and it is blocked there while the frame
                // is built.
                let handedOver = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    probe.handOver()
                    if own {
                        _ = clipboard.send(payload)
                    } else {
                        _ = control.send(clipboard: payload)
                    }
                    handedOver.signal()
                }
                // A keyframe request behind it, from the thread the receive loop
                // would make it on. This is the request that pins the intra
                // period at five seconds, so its delay is the half of the defect
                // the pointer does not show.
                Thread.detachNewThread {
                    _ = handedOver.wait(timeout: .now() + 30)
                    usleep(20_000)
                    probe.expectKeyframe(from: ClipboardPauseProbe.now())
                    _ = control.sendRequestKeyframe()
                }
                probe.waitForPaste(30)
                Thread.sleep(forTimeInterval: 0.3)
                ticker.cancel()
                Thread.sleep(forTimeInterval: 0.05)
                return probe.window()
            }

            let own = measure(onOwnConnection: true)
            let shared = measure(onOwnConnection: false)

            say("  clipboard path, own connection: " + String(own.events) + " input events, e2e max "
                + f(own.maxEndToEnd) + " ms, gap max " + f(own.maxGap) + " ms, keyframe "
                + f(own.keyframe) + " ms, " + String(framed) + " bytes pasted in "
                + f(own.pasteSeconds, 2) + " s")
            say("  clipboard path, red control: " + String(shared.events) + " input events, e2e max "
                + f(shared.maxEndToEnd) + " ms, gap max " + f(shared.maxGap) + " ms, keyframe "
                + f(shared.keyframe) + " ms, " + String(framed) + " bytes pasted in "
                + f(shared.pasteSeconds, 2) + " s")

            guard own.events > 20, shared.events > 20 else {
                say("  FAIL: clipboard path: the pointer was not moving, so neither number means anything")
                return false
            }
            // The instrument's own check: if the link did not throttle, the red
            // control measures nothing and this has to say so rather than pass.
            if shared.pasteSeconds < 0.5 {
                say("  FAIL: clipboard path: the link did not throttle, so the red control proves nothing")
                ok = false
            }
            // The paste has to have crossed the connection it was given, and
            // only that one.
            if own.onOwnStream != 1 || own.onControl != 0 {
                say("  FAIL: clipboard path: a paste crossed the control stream while it had its own connection")
                ok = false
            }
            if shared.onControl != 1 || shared.onOwnStream != 0 {
                say("  FAIL: clipboard path: the red control did not put the paste back on the control stream")
                ok = false
            }
            // The red control: on the shared stream, the pointer waits for the
            // paste, and the keyframe request waits behind it.
            if shared.maxEndToEnd < shared.pasteSeconds * 400 {
                say("  FAIL: clipboard path: a paste on the control stream did not stall the pointer")
                ok = false
            }
            if shared.keyframe < shared.pasteSeconds * 400 {
                say("  FAIL: clipboard path: the keyframe request was not queued behind the paste")
                ok = false
            }
            // And with its own connection, neither waits: if the clipboard goes
            // back on the shared stream, these two are the numbers above and
            // this test fails.
            if own.maxEndToEnd > 250 || own.maxEndToEnd * 4 > shared.maxEndToEnd {
                say("  FAIL: clipboard path: the pointer stalled behind a paste on its own connection")
                ok = false
            }
            if own.keyframe > 250 {
                say("  FAIL: clipboard path: the keyframe request waited behind a paste on its own connection")
                ok = false
            }
        } catch {
            say("  FAIL: clipboard path, the pause: " + String(describing: error))
            ok = false
        }

        // 3. The negotiation, and what an older peer reads.
        do {
            let port = try Ports.free()
            let host = try ControlChannel.listen(port: port)
            let offered = DispatchSemaphore(value: 0)
            var seenPort = -1
            host.onMessage = { message in
                if case .capabilities(let caps) = message {
                    seenPort = Int(caps.clipboardPort ?? 0)
                    offered.signal()
                }
            }
            DispatchQueue.global().async { _ = try? host.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)
            let negotiation = try ControlChannel(host: "127.0.0.1", port: port)
            // A number of its own for the same reason as the audio path's: what
            // this holds fixed is the field, not a port.
            let clipboardOffer = try Ports.free()
            _ = negotiation.send(capabilities: ClientCapabilities(clipboardPort: clipboardOffer))
            _ = offered.wait(timeout: .now() + 2)
            negotiation.close()
            host.close()

            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            // A client from before this path: no field, so nothing is offered
            // and the host keeps the clipboard on the control stream.
            let oldClient = try decoder.decode(ClientCapabilities.self,
                                               from: encoder.encode(ClientCapabilities()))
            // A host from before it: no field, so a client that sees nil keeps
            // sending its own copies down the control stream rather than into a
            // connection nobody opened.
            var state = HostSessionState(hostName: "loopback", displays: [], displayID: 1,
                                        settings: StreamSettings(), configured: true, error: nil)
            let oldHost = try decoder.decode(HostSessionState.self, from: encoder.encode(state))
            state.clipboardStream = true
            let newHost = try decoder.decode(HostSessionState.self, from: encoder.encode(state))
            say("  clipboard path, negotiation: port offered " + String(seenPort) + ", old client reads "
                + (oldClient.clipboardPort == nil ? "no port" : "a port")
                + ", old host advertises " + (oldHost.clipboardStream == nil ? "nothing" : "a flag")
                + ", new host advertises "
                + (newHost.clipboardStream == true ? "the connection" : "nothing"))
            if seenPort != Int(clipboardOffer) {
                say("  FAIL: clipboard path: the client's port did not survive the control channel")
                ok = false
            }
            if oldClient.clipboardPort != nil {
                say("  FAIL: clipboard path: a client that offers no port was read as offering one")
                ok = false
            }
            if oldHost.clipboardStream != nil || newHost.clipboardStream != true {
                say("  FAIL: clipboard path: the host's advertisement does not degrade")
                ok = false
            }
        } catch {
            say("  FAIL: clipboard path, negotiation: " + String(describing: error))
            ok = false
        }

        return ok
    }

    // MARK: - the clipboard, packed

    /// The paste without the base64.
    ///
    /// The clipboard crossed as base64 inside a Codable JSON message, an
    /// encoding that only existed because the payload shared a stream with
    /// input, and an 8 MiB screenshot paid 2,796,204 bytes of alphabet for it.
    /// Behind a capability the same payload now crosses packed: a magic byte,
    /// flags, the stamp, then the image as itself. The JSON form is kept,
    /// because it is what a peer from before this decodes.
    ///
    /// What this case holds fixed is everything that is not the alphabet. The
    /// same bytes come out the far side, the clip keeps the identity the echo
    /// guard compares, the cap refuses the same clips, and each kind of older
    /// peer is still written something it decodes.
    ///
    /// The red control is the wire cost itself, and it is measured rather than
    /// asserted from memory: send the paste unpacked and the bytes on the wire
    /// are the JSON size, so the three checks below that say the alphabet is
    /// gone all go red. Verified by making the sender ignore the flag.
    private static func clipboardPackedTest() -> Bool {
        var ok = true
        func f(_ value: Double, _ places: Int = 2) -> String {
            String(format: "%." + String(places) + "f", value)
        }

        // 1. What a paste costs the wire, measured at a real socket.
        //
        // The relay is the link: whatever it forwards is what the paste cost,
        // and it has to be the frame the framing built, byte for byte, or the
        // number is about something other than what the app sends.
        do {
            // One-digit stamp, so this is the frame the board quotes
            // (11,184,874); the app's own sixteen-digit stamp is fifteen bytes
            // more in the JSON suffix and nothing in the packed header.
            let image = Data(repeating: 0xA7, count: 8 * 1024 * 1024)
            let payload = ClipboardPayload(text: nil, imagePNG: image, stamp: 7)
            let jsonFrame = ControlFraming.encode(clipboard: payload, packed: false) ?? Data()
            let packedFrame = ControlFraming.encode(clipboard: payload, packed: true) ?? Data()

            let link = ThrottledLink(bytesPerSecond: 1_000_000_000)
            defer { link.close() }
            // The client's own end, and the end the paste is written into: the
            // link binds the second as port 0 and reports what it got.
            let clientEnd = try Ports.free()
            let client = try ClipboardStream.listen(port: clientEnd)
            let through = try link.open(upstream: clientEnd)
            let arrived = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var heard: [ClipboardPayload] = []
            client.onPayload = { remote in
                lock.lock(); heard.append(remote); lock.unlock()
                arrived.signal()
            }
            DispatchQueue.global().async { _ = try? client.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)
            let host = try ClipboardStream.connect(host: "127.0.0.1", port: through)
            host.startReading()
            Thread.sleep(forTimeInterval: 0.3)

            func paste(_ packed: Bool) -> (wire: Int, payload: ClipboardPayload?) {
                lock.lock(); heard.removeAll(); lock.unlock()
                while arrived.wait(timeout: .now()) == .success {}
                link.resetCount()
                _ = host.send(payload, packed: packed)
                _ = arrived.wait(timeout: .now() + 30)
                Thread.sleep(forTimeInterval: 0.05)
                lock.lock()
                let got = heard.last
                lock.unlock()
                return (link.bytesForwarded, got)
            }
            let asJSON = paste(false)
            let asPacked = paste(true)
            host.close()
            client.close()

            let ratio = Double(asJSON.wire) / Double(max(1, asPacked.wire))
            say("  clipboard packed: an 8 MiB image is " + String(jsonFrame.count)
                + " bytes as JSON and " + String(packedFrame.count) + " packed; on the wire "
                + String(asJSON.wire) + " and " + String(asPacked.wire) + ", " + f(ratio, 4) + ":1")

            if asJSON.wire != jsonFrame.count || asPacked.wire != packedFrame.count {
                say("  FAIL: clipboard packed: the wire is not the frame the framing built")
                ok = false
            }
            // The image, not the alphabet: a header is all the packed form costs.
            if asPacked.wire > image.count + 64 {
                say("  FAIL: clipboard packed: the packed paste is carrying more than its image"
                    + " (" + String(asPacked.wire) + " bytes for " + String(image.count) + ")")
                ok = false
            }
            // And the JSON form is a third longer than the packed one, which is
            // the number this whole change is about.
            if asJSON.wire * 3 < asPacked.wire * 4 {
                say("  FAIL: clipboard packed: the JSON form is not a third longer"
                    + " (" + String(asJSON.wire) + " against " + String(asPacked.wire) + ")")
                ok = false
            }
            if asJSON.payload != payload || asPacked.payload != payload {
                say("  FAIL: clipboard packed: the paste did not cross byte-identical")
                ok = false
            }
            // The identity the echo guard compares, on the far side of both.
            if asPacked.payload?.digest != payload.digest {
                say("  FAIL: clipboard packed: the clip changed identity crossing packed")
                ok = false
            }
            if asJSON.payload?.digest != asPacked.payload?.digest {
                say("  FAIL: clipboard packed: the two forms disagree about the clip's identity")
                ok = false
            }

            // The other two shapes the payload can hold - text alone, and both
            // flavours in one clip, which the app never writes but the format
            // has to carry without reading one out of the middle of the other.
            func shape(_ clip: ClipboardPayload) -> Bool {
                guard let frame = ControlFraming.encode(clipboard: clip, packed: true) else { return false }
                var buffer = frame
                var corrupt = false
                let messages = ControlFraming.drain(&buffer, corrupted: &corrupt)
                guard !corrupt, let message = messages.first,
                      case .clipboard(let back) = message else { return false }
                return back == clip && back.digest == clip.digest
            }
            let textClip = ClipboardPayload(text: String(repeating: "paste ", count: 600),
                                            imagePNG: nil, stamp: 8)
            let bothClip = ClipboardPayload(text: "a caption",
                                            imagePNG: Data(repeating: 0x7E, count: 777), stamp: 9)
            // Neither flavour: the pasteboard read never produces one, but the
            // shortest body the format can write has to come back as itself.
            let emptyClip = ClipboardPayload(text: nil, imagePNG: nil, stamp: 10)
            say("  clipboard packed: a text clip is "
                + String(ControlFraming.encode(clipboard: textClip, packed: true)?.count ?? 0)
                + " bytes packed against "
                + String(ControlFraming.encode(clipboard: textClip, packed: false)?.count ?? 0)
                + " as JSON; both flavours and an empty clip "
                + (shape(bothClip) && shape(emptyClip) ? "round trip" : "DO NOT round trip"))
            if !shape(textClip) || !shape(bothClip) || !shape(emptyClip) {
                say("  FAIL: clipboard packed: a text clip or a clip with both flavours did not round trip")
                ok = false
            }
        } catch {
            say("  FAIL: clipboard packed, the wire: " + String(describing: error))
            ok = false
        }

        // 2. The cap, and the clip that sits on it.
        do {
            // The guard in front of the pasteboard read, walked to its own edge:
            // the largest image it takes, and the first one it refuses.
            var low = 0
            var high = ControlFraming.maxFrameBytes / 2
            while low + 1 < high {
                let middle = (low + high) / 2
                let probe = ClipboardPayload(text: nil, imagePNG: Data(count: middle), stamp: 1)
                if probe.fitsTheChannel { low = middle } else { high = middle }
            }
            let atCap = ClipboardPayload(text: nil, imagePNG: Data(count: low), stamp: 1)
            let overCap = ClipboardPayload(text: nil, imagePNG: Data(count: high), stamp: 1)
            let jsonFrame = ControlFraming.encode(clipboard: atCap, packed: false) ?? Data()
            let packedFrame = ControlFraming.encode(clipboard: atCap, packed: true) ?? Data()

            var jsonBuffer = jsonFrame
            var jsonCorrupt = false
            let jsonMessages = ControlFraming.drain(&jsonBuffer, corrupted: &jsonCorrupt)
            var packedBuffer = packedFrame
            var packedCorrupt = false
            let packedMessages = ControlFraming.drain(&packedBuffer, corrupted: &packedCorrupt)
            var jsonBack: ClipboardPayload?
            if let message = jsonMessages.first, case .clipboard(let got) = message { jsonBack = got }
            var packedBack: ClipboardPayload?
            if let message = packedMessages.first, case .clipboard(let got) = message { packedBack = got }

            say("  clipboard packed: cap " + String(low) + " bytes of image accepted, "
                + String(high) + " refused (estimate " + String(atCap.jsonEstimate)
                + " against " + String(overCap.jsonEstimate) + "); at the cap the frames are "
                + String(jsonFrame.count) + " and " + String(packedFrame.count)
                + " against a " + String(ControlFraming.maxFrameBytes) + " byte cap")

            if !atCap.fitsTheChannel {
                say("  FAIL: clipboard packed: a clip at the cap was refused")
                ok = false
            }
            if overCap.fitsTheChannel {
                say("  FAIL: clipboard packed: a clip over the cap was accepted")
                ok = false
            }
            if jsonFrame.count >= ControlFraming.maxFrameBytes
                || packedFrame.count >= ControlFraming.maxFrameBytes {
                say("  FAIL: clipboard packed: a clip the guard took does not fit the frame cap")
                ok = false
            }
            if jsonCorrupt || packedCorrupt || jsonBack?.imagePNG?.count != low
                || packedBack?.imagePNG?.count != low {
                say("  FAIL: clipboard packed: the clip at the cap did not come back whole")
                ok = false
            }
            // And the frame cap itself, which is the answer that ends a session
            // rather than a paste: one byte over is corruption, not a clip.
            var over = Data()
            let length = UInt32(ControlFraming.maxFrameBytes + 1)
            over.append(UInt8(truncatingIfNeeded: length >> 24))
            over.append(UInt8(truncatingIfNeeded: length >> 16))
            over.append(UInt8(truncatingIfNeeded: length >> 8))
            over.append(UInt8(truncatingIfNeeded: length))
            var overBuffer = over
            var overCorrupt = false
            _ = ControlFraming.drain(&overBuffer, corrupted: &overCorrupt)
            if !overCorrupt {
                say("  FAIL: clipboard packed: a frame over the cap was not refused")
                ok = false
            }
        }

        // 3. The echo guard, which is the identity and not the stream.
        do {
            let sync = ClipboardSync()
            let clip = ClipboardPayload(text: "copy, then echo", imagePNG: nil, stamp: 3)
            if sync.isEcho(clip) {
                say("  FAIL: clipboard packed: a clip was an echo before anything was announced")
                ok = false
            }
            sync.remember(clip)
            if !sync.isEcho(clip) {
                say("  FAIL: clipboard packed: the clip this side announced was not an echo")
                ok = false
            }
            // Universal Control hands the same bytes back with a new stamp; the
            // identity is the content, so that is still the same clip.
            var restamped = clip
            restamped.stamp = 99
            if !sync.isEcho(restamped) {
                say("  FAIL: clipboard packed: the same clip with a new stamp was not an echo")
                ok = false
            }
            if sync.isEcho(ClipboardPayload(text: "copy, then echo!", imagePNG: nil, stamp: 3)) {
                say("  FAIL: clipboard packed: a different clip was taken for the one announced")
                ok = false
            }
            // And the identity a clip leaves with is the one it arrives with,
            // whichever form it crossed in.
            let image = ClipboardPayload(text: nil, imagePNG: Data(repeating: 0x31, count: 4096),
                                         stamp: 5)
            let another = ClipboardSync()
            another.remember(image)
            var crossed = ControlFraming.encode(clipboard: image, packed: true) ?? Data()
            var corrupt = false
            let messages = ControlFraming.drain(&crossed, corrupted: &corrupt)
            var back: ClipboardPayload?
            if let message = messages.first, case .clipboard(let got) = message { back = got }
            if let back, !another.isEcho(back) {
                say("  FAIL: clipboard packed: the clip lost its identity on the packed wire")
                ok = false
            }
        }

        // 4. The negotiation: what each kind of peer is read as, and what it is
        //    then written - the older peer's bytes checked with the older
        //    peer's decoder, which is JSON and a brace.
        do {
            let port = try Ports.free()
            let hostChannel = try ControlChannel.listen(port: port)
            let offered = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var heardCapabilities: [ClientCapabilities] = []
            hostChannel.onMessage = { message in
                if case .capabilities(let caps) = message {
                    lock.lock(); heardCapabilities.append(caps); lock.unlock()
                    offered.signal()
                }
            }
            DispatchQueue.global().async { _ = try? hostChannel.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.2)
            let clientChannel = try ControlChannel(host: "127.0.0.1", port: port)
            // A client from before the packed form writes no such key at all,
            // which is exactly what an all-default capability encodes to.
            _ = clientChannel.send(capabilities: ClientCapabilities())
            _ = offered.wait(timeout: .now() + 2)
            _ = clientChannel.send(capabilities: ClientCapabilities(binaryClipboard: true))
            _ = offered.wait(timeout: .now() + 2)
            clientChannel.close()
            hostChannel.close()
            lock.lock()
            let onTheWire = heardCapabilities
            lock.unlock()
            let oldClient = onTheWire.first
            let newClient = onTheWire.count > 1 ? onTheWire[1] : nil

            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            var state = HostSessionState(hostName: "loopback", displays: [], displayID: 1,
                                        settings: StreamSettings(), configured: true, error: nil)
            let oldHost = try decoder.decode(HostSessionState.self, from: encoder.encode(state))
            state.binaryClipboard = true
            let newHost = try decoder.decode(HostSessionState.self, from: encoder.encode(state))
            // The older peer's message really is the older peer's: no key.
            if String(data: try encoder.encode(ClientCapabilities()), encoding: .utf8)?
                .contains("binaryClipboard") == true {
                say("  FAIL: clipboard packed: a client from before the form still writes the key")
                ok = false
            }

            // The paste, in whatever form the peer's own answer selects - the
            // decision the two ends make from this field and nothing else - and
            // then read with that peer's decoder.
            let paste = ClipboardPayload(text: nil, imagePNG: Data(repeating: 0x44, count: 1024),
                                         stamp: 6)
            func written(_ packed: Bool) -> (bytes: Int, json: Bool, decoded: ClipboardPayload?) {
                guard let frame = ControlFraming.encode(clipboard: paste, packed: packed) else {
                    return (0, false, nil)
                }
                var buffer = frame
                var corrupt = false
                let messages = ControlFraming.drain(&buffer, corrupted: &corrupt)
                var got: ClipboardPayload?
                if let message = messages.first, case .clipboard(let payload) = message { got = payload }
                return (frame.count, frame.dropFirst(4).first == UInt8(ascii: "{"), got)
            }
            let toOldClient = written(oldClient?.readsPackedClipboard == true)
            let toNewClient = written(newClient?.readsPackedClipboard == true)
            let toOldHost = written(oldHost.readsPackedClipboard)
            let toNewHost = written(newHost.readsPackedClipboard)

            say("  clipboard packed, negotiation: old client reads "
                + (oldClient?.binaryClipboard == nil ? "no form" : "packed")
                + " (written " + String(toOldClient.bytes) + " bytes, "
                + (toOldClient.json ? "JSON" : "packed") + "), new client reads "
                + (newClient?.binaryClipboard == true ? "packed" : "no form")
                + " (written " + String(toNewClient.bytes) + " bytes, "
                + (toNewClient.json ? "JSON" : "packed") + "); old host reads "
                + (oldHost.binaryClipboard == nil ? "no form" : "packed")
                + " (written " + String(toOldHost.bytes) + " bytes, "
                + (toOldHost.json ? "JSON" : "packed") + "), new host reads "
                + (newHost.binaryClipboard == true ? "packed" : "no form")
                + " (written " + String(toNewHost.bytes) + " bytes, "
                + (toNewHost.json ? "JSON" : "packed") + ")")

            if oldClient?.binaryClipboard != nil || oldClient?.readsPackedClipboard != false {
                say("  FAIL: clipboard packed: a client from before the form was read as offering it")
                ok = false
            }
            if newClient?.binaryClipboard != true || newClient?.readsPackedClipboard != true {
                say("  FAIL: clipboard packed: a client that reads the packed form was not heard")
                ok = false
            }
            if oldHost.binaryClipboard != nil || oldHost.readsPackedClipboard != false
                || newHost.binaryClipboard != true || newHost.readsPackedClipboard != true {
                say("  FAIL: clipboard packed: the host's answer does not degrade")
                ok = false
            }
            // The old peer has to get a frame its decoder takes: JSON, and it
            // parses. That is the whole compatibility claim.
            if !toOldClient.json || toOldClient.decoded != paste
                || !toOldHost.json || toOldHost.decoded != paste {
                say("  FAIL: clipboard packed: an older peer was written something it cannot decode")
                ok = false
            }
            // The new one gets packed, which means the alphabet is gone - and
            // still decodes to the same clip.
            if toNewClient.json || toNewClient.decoded != paste
                || toNewHost.json || toNewHost.decoded != paste {
                say("  FAIL: clipboard packed: a peer that reads the packed form was written JSON")
                ok = false
            }
            if toNewClient.bytes >= toOldClient.bytes || toNewHost.bytes >= toOldHost.bytes {
                say("  FAIL: clipboard packed: the packed form is not smaller than the JSON one")
                ok = false
            }
        } catch {
            say("  FAIL: clipboard packed, the negotiation: " + String(describing: error))
            ok = false
        }

        return ok
    }

    // MARK: - capture

    /// Whether screen capture can run at all on this machine. Exit 0 captured
    /// frames, 2 no Screen Recording grant, 1 a real failure.
    static func captureCheck() -> Int32 {
        say("capture check")
        let trusted = CGPreflightScreenCaptureAccess()
        say("  Screen Recording: " + (trusted ? "granted" : "NOT granted"))
        guard trusted else {
            say("  capture cannot be tested until this app is granted Screen Recording")
            return 2
        }

        var settings = StreamSettings()
        settings.width = 640
        settings.height = 360
        settings.frameRate = 30
        let source = ScreenSource(settings: settings)
        let got = DispatchSemaphore(value: 0)
        var frames = 0
        var firstSize = ""
        source.onFrame = { buffer in
            frames += 1
            if frames == 1 {
                let w = CVPixelBufferGetWidth(buffer)
                let h = CVPixelBufferGetHeight(buffer)
                firstSize = String(w) + "x" + String(h)
            }
            got.signal()
        }
        source.onError = { error in say("  capture error: " + String(describing: error)) }

        let started = DispatchSemaphore(value: 0)
        Task {
            do {
                try await source.start()
            } catch {
                say("  start failed: " + String(describing: error))
                started.signal()
                return
            }
            started.signal()
        }
        _ = started.wait(timeout: .now() + 10)

        var captured = 0
        while captured < 3, got.wait(timeout: .now() + 3) == .success {
            captured += 1
        }
        source.stop()
        let sizeText = firstSize.isEmpty ? "none" : firstSize
        say("  captured " + String(captured) + " frames, first " + sizeText)
        return captured > 0 ? 0 : 1
    }

    // MARK: - configuration

    private static func configurationTest() -> Bool {
        var settings = StreamSettings()
        settings.width = 1280
        settings.height = 720
        settings.frameRate = 60
        settings.bitrate = 4_000_000
        settings = (try? settings.validated()) ?? settings

        let display = HostDisplay(id: 7, name: "Test", width: 1920, height: 1080,
                                  scale: 2, main: true)
        let state = HostSessionState(hostName: "host", displays: [display],
                                     displayID: 7, settings: settings,
                                     configured: true, error: nil)
        guard let encoded = ControlFraming.encode(.hostState(state)),
              let decoded = ControlFraming.encode(.configure(settings)) else {
            say("  FAIL: configuration framing")
            return false
        }
        var hostBuffer = encoded
        var configBuffer = decoded
        var corrupt = false
        let hostMessages = ControlFraming.drain(&hostBuffer, corrupted: &corrupt)
        let configMessages = ControlFraming.drain(&configBuffer, corrupted: &corrupt)
        guard !corrupt, hostMessages.count == 1, configMessages.count == 1,
              case .hostState(let returned) = hostMessages[0],
              case .configure(let requested) = configMessages[0],
              returned == state, requested == settings else {
            say("  FAIL: configuration did not round trip")
            return false
        }

        let numeric = NetworkAddress.ipv4("127.0.0.1")
        let named = NetworkAddress.ipv4("localhost")
        guard numeric == "127.0.0.1", named == "127.0.0.1" else {
            say("  FAIL: host name resolution")
            return false
        }

        let normalized = SavedHost.normalizedAddress(" https://example.test/ ")
        guard normalized == "example.test" else {
            say("  FAIL: saved host address normalization")
            return false
        }
        say("  configuration: protocol, host state and address resolution ok")
        return true
    }

    // MARK: - the preset a user picks is the preset that runs

    /// Presets 11, 12 and 13 do not exist in this build, and the settings used
    /// to offer them.
    ///
    /// `enc_handle.c:4266-4276` maps anything above M10 back to M10 unless
    /// `rtc` is set, which dz never sets, and it says so only on stderr:
    /// `Svt[warn]: Preset M12 is mapped to M10.` So a profile could say 13 and
    /// encode at 10, and an encode benchmark across presets 10-13 measured the
    /// same encoder four times - 7,134 kbps at every one of them, to the byte
    /// (.agents/tmp/k2 §6). The range is 0...10 now and `validated()` clamps
    /// anything else, which on its own is only a statement about dz's
    /// arithmetic. So the question this test asks is what the encoder says.
    ///
    /// The library prints the preset it will actually run before it encodes
    /// anything, in its own config summary: `SVT [config]: preset / tune /
    /// pred struct : 10 / PSNR / low delay`. That line is read here out of the
    /// encoder's own words, with fd 2 held open for the length of one encoder's
    /// construction, and it is the number compared against the settings.
    ///
    /// Two controls keep that reading from being a tautology. The same
    /// configuration with no dz clamp in the way - what a profile carrying 12
    /// used to reach - must report M10 *and* the mapping warning, which is the
    /// defect itself reproduced in the suite; and the same at M9 must report 9,
    /// so an instrument that can only ever say 10 fails here instead of
    /// passing. Through dz's path nothing is mapped at all, so no warning may
    /// appear: "impossible to hit from a valid profile" is measured here rather
    /// than argued.
    ///
    /// The raw control also holds the ceiling. If a future SVT build implements
    /// M12 the warning stops, this goes red, and `StreamSettings.presetRange`
    /// is widened on purpose instead of silently.
    private static func presetClampTest() -> Bool {
        var ok = true
        // Stated, not read off `StreamSettings.presetRange`: a test that reads
        // the constant it guards only restates it.
        let implemented = 0...10
        if StreamSettings.presetRange != implemented {
            say("  FAIL: presets: the settings offer "
                + String(describing: StreamSettings.presetRange)
                + ", and this test states 0...10")
            ok = false
        }

        // What `validated()` answers, value by value - the values, not the
        // intent, including the two a saved profile is most likely to carry.
        var rows: [String] = []
        for asked in [-4, 0, 7, 10, 11, 12, 13, 99] {
            var settings = StreamSettings()
            settings.preset = asked
            rows.append(String(asked) + " -> " + String((try? settings.validated())?.preset ?? -1))
        }
        say("  presets: validated() clamps " + rows.joined(separator: ", "))
        for (asked, want) in [(11, 10), (12, 10), (13, 10), (99, 10), (10, 10), (7, 7), (0, 0), (-4, 0)] {
            var settings = StreamSettings()
            settings.preset = asked
            let got = (try? settings.validated())?.preset ?? -1
            if got != want {
                say("  FAIL: presets: " + String(asked) + " was clamped to " + String(got)
                    + ", not " + String(want))
                ok = false
            }
        }

        // A profile saved while the range ran to 13 still decodes, and the rest
        // of it survives the clamp: this is the path a saved profile takes - the
        // decoder hands the field back as it was written, validated() is what
        // makes it runnable.
        var saved = StreamSettings()
        saved.width = 320
        saved.height = 240
        saved.frameRate = 30
        saved.bitrate = 1_000_000
        saved.preset = 12
        var restored: StreamSettings?
        if let data = try? JSONEncoder().encode(saved),
           let decoded = try? JSONDecoder().decode(StreamSettings.self, from: data),
           let clean = try? decoded.validated() {
            restored = clean
        }
        guard let profile = restored else {
            say("  FAIL: presets: a profile carrying preset 12 no longer decodes")
            return false
        }
        if profile.preset != 10 {
            say("  FAIL: presets: a profile carrying 12 decoded to " + String(profile.preset)
                + ", not 10")
            ok = false
        }
        if profile.width != 320 || profile.height != 240 || profile.frameRate != 30 {
            say("  FAIL: presets: clamping the preset changed the rest of the profile")
            ok = false
        }

        // The encoder's own report, through dz's path. The profile above says
        // 12; the encoder must be handed 10, the library must agree, and the
        // mapping warning must not appear at all.
        var applied = -1
        let shipped = captureStderr {
            guard let encoder = try? AV1Encoder(settings: profile) else { return }
            applied = encoder.appliedPreset
            let w = profile.width, h = profile.height
            var frame = [UInt8](repeating: 96, count: w * h + (w / 2) * (h / 2) * 2)
            for i in stride(from: 0, to: w * h, by: 5) { frame[i] = UInt8(truncatingIfNeeded: i &* 7) }
            for _ in 0..<4 {
                _ = try? frame.withUnsafeMutableBytes { try encoder.encode(i420: $0.baseAddress!) }
            }
            _ = try? encoder.finish()
        }
        let shippedPreset = presetReported(by: shipped)
        say("  presets: a profile carrying 12 -> dz configured M" + String(applied)
            + ", the encoder reports M" + (shippedPreset.map(String.init) ?? "nothing")
            + ", mapping warning: " + (shipped.contains("is mapped to") ? "PRESENT" : "none"))
        if applied != 10 {
            say("  FAIL: presets: the encoder was configured with M" + String(applied) + ", not M10")
            ok = false
        }
        if shippedPreset != 10 {
            say("  FAIL: presets: the encoder reports M"
                + (shippedPreset.map(String.init) ?? "nothing (it printed no preset at all)")
                + ", not M10")
            ok = false
        }
        if shipped.contains("is mapped to") {
            say("  FAIL: presets: the library had to map the preset, so an unimplemented one reached it")
            ok = false
        }

        // The controls. Nothing in the app builds an encoder this way any more:
        // it is the shape of the configuration that used to reach the library.
        let raw12 = captureStderr { rawPresetReport(12) }
        let raw9 = captureStderr { rawPresetReport(9) }
        let report12 = presetReported(by: raw12)
        let report9 = presetReported(by: raw9)
        say("  presets: with no clamp in the way, M12 -> the encoder reports M"
            + (report12.map(String.init) ?? "nothing") + ", "
            + (raw12.contains("Preset M12 is mapped to M10")
               ? "\"Svt[warn]: Preset M12 is mapped to M10\""
               : "no mapping warning"))
        say("  presets: with no clamp in the way, M9 -> the encoder reports M"
            + (report9.map(String.init) ?? "nothing"))
        if report12 != 10 {
            say("  FAIL: presets: an unclamped M12 did not report M10 ("
                + (report12.map(String.init) ?? "nothing") + "), so this test is not reading the encoder")
            ok = false
        }
        if !raw12.contains("Preset M12 is mapped to M10") {
            say("  FAIL: presets: M12 no longer maps to M10, so this build's ceiling has moved: widen"
                + " StreamSettings.presetRange to the encoder's own report on purpose")
            ok = false
        }
        if report9 != 9 {
            say("  FAIL: presets: an unclamped M9 did not report M9 ("
                + (report9.map(String.init) ?? "nothing") + "), so the reading cannot tell presets apart")
            ok = false
        }

        return ok
    }

    /// The preset the library says it will run, out of its own config summary.
    ///
    /// `svt_av1_enc_set_parameter` prints `SVT [config]: preset / tune / pred
    /// struct : 10 / PSNR / low delay` for every encoder it is given, after the
    /// mapping, so the number in it is the library's answer to "which preset am
    /// I running" and not dz's.
    private static func presetReported(by stderr: String) -> Int? {
        for line in stderr.split(separator: "\n") where line.contains("preset / tune / pred struct") {
            guard let field = line.split(separator: ":").last,
                  let first = field.split(separator: "/").first else { continue }
            if let value = Int(first.trimmingCharacters(in: .whitespaces)) { return value }
        }
        return nil
    }

    /// The library on a preset dz would no longer hand it.
    ///
    /// No clamp anywhere in between: this is what a profile carrying 12 used to
    /// reach, and it is the control that keeps `presetClampTest`'s reading
    /// honest. Both the config summary and the mapping warning are produced by
    /// `svt_av1_enc_set_parameter`, so nothing is encoded - a 320x240 encoder
    /// comes up in milliseconds.
    private static func rawPresetReport(_ preset: Int) {
        var handle: UnsafeMutablePointer<EbComponentType>?
        var cfg = EbSvtAv1EncConfiguration()
        guard svt_av1_enc_init_handle(&handle, &cfg) == EB_ErrorNone, let handle else { return }
        cfg.source_width = 320
        cfg.source_height = 240
        cfg.frame_rate_numerator = 30
        cfg.frame_rate_denominator = 1
        cfg.encoder_bit_depth = UInt32(EB_EIGHT_BIT.rawValue)
        cfg.encoder_color_format = EB_YUV420
        // The line under test: the preset, untouched.
        cfg.enc_mode = Int8(preset)
        cfg.rate_control_mode = UInt8(SVT_AV1_RC_MODE_CBR.rawValue)
        cfg.target_bit_rate = 1_000_000
        cfg.pred_structure = UInt8(SVT_AV1_PRED_LOW_DELAY_B.rawValue)
        cfg.intra_period_length = 150
        if svt_av1_enc_set_parameter(handle, &cfg) == EB_ErrorNone {
            _ = svt_av1_enc_init(handle)
        }
        _ = svt_av1_enc_deinit(handle)
        _ = svt_av1_enc_deinit_handle(handle)
    }

    /// Everything the encoder library writes to stderr while `body` runs.
    ///
    /// The library's only statement about the preset it will run - and about a
    /// preset it refuses to run - goes to stderr, so the only honest way to ask
    /// it is to read its own words. fd 2 is pointed at a pipe for the length of
    /// the call, and a thread of its own drains it, because a library that
    /// prints while an encoder is being built must not be handed a pipe that
    /// can fill up.
    ///
    /// Said rather than hidden: anything else written to stderr inside `body`
    /// comes back in the string and does not reach the console, so `body` is
    /// kept to the encoder and `say` stays out of it.
    private static func captureStderr(_ body: () -> Void) -> String {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else {
            body()
            return ""
        }
        let saved = dup(STDERR_FILENO)
        guard saved >= 0 else {
            close(fds[0])
            close(fds[1])
            body()
            return ""
        }
        fflush(stderr)
        guard dup2(fds[1], STDERR_FILENO) >= 0 else {
            close(fds[0])
            close(fds[1])
            close(saved)
            body()
            return ""
        }
        close(fds[1])
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var text = Data()
        let reader = Thread {
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let filled = read(fds[0], &buffer, buffer.count)
                if filled <= 0 { break }
                lock.lock()
                text.append(contentsOf: buffer[0..<filled])
                lock.unlock()
            }
            done.signal()
        }
        reader.start()
        body()
        fflush(stderr)
        // Restoring fd 2 is also what closes the pipe: it was the last writer.
        dup2(saved, STDERR_FILENO)
        close(saved)
        done.wait()
        close(fds[0])
        lock.lock()
        let captured = String(decoding: text, as: UTF8.self)
        lock.unlock()
        return captured
    }

    // MARK: - rate control

    private static func rateControlTest() -> Bool {
        do {
            var settings = StreamSettings()
            settings.width = 320
            settings.height = 240
            settings.frameRate = 30
            settings.bitrate = 1_000_000
            settings.preset = 10
            settings.rateControl = .vbr
            settings = try settings.validated()
            let encoder = try AV1Encoder(settings: settings)
            let decoder = try AV1Decoder()
            let w = settings.width, h = settings.height
            let luma = w * h, chroma = (w / 2) * (h / 2)
            var frame = [UInt8](repeating: 64, count: luma + chroma * 2)
            var decoded = 0
            for value in 0..<6 {
                for i in 0..<luma { frame[i] = UInt8((value * 25 + i % 256) & 0xFF) }
                for packet in try frame.withUnsafeMutableBytes({ try encoder.encode(i420: $0.baseAddress!) }) {
                    if try decoder.decode(packet) != nil { decoded += 1 }
                }
            }
            for packet in try encoder.finish() {
                if try decoder.decode(packet) != nil { decoded += 1 }
            }
            say("  VBR: decoded " + String(decoded) + " frames")
            return decoded > 0
        } catch {
            say("  FAIL: VBR: " + String(describing: error))
            return false
        }
    }

    // MARK: - the profile is a ceiling

    /// What the encoder emits has to land on the profile, not above it.
    ///
    /// A profile is a number a person pinned and a link was sized for, and the
    /// pacer can only be honest about a wire the encoder filled honestly. The
    /// encoder does not: SVT's one-pass CBR cuts a picture's target when the
    /// bucket is short by at most under_shoot_pct/2 per cent
    /// (pass2_strategy.c:376-413, "target -= (target * pct_low) / 200" with
    /// pct_low clamped to that field), which is 12.5% at the library's default of
    /// 25 for CBR, so a stream that runs further over than that can never be
    /// brought back. Measured on this source, 1280x720 at 60 fps and a 6 Mbps
    /// profile: +14.6% with the library's default and +0.2% with AV1Encoder's
    /// settings. It is a steady state and not a hunt: the same rate in the first
    /// half of the run and the second.
    ///
    /// The source is the one that reproduces it: a flat desktop with a noise
    /// floor of fresh random bytes over the top quarter of the luma plane on
    /// every picture, which is a capture of something moving with grain on it.
    /// A still desktop is not a test of a rate: it encodes to a tenth of the
    /// profile and never exercises the loop at all. The share is chosen so the
    /// content still fits inside the profile - at a 35% floor the encoder is
    /// already spending what its coarsest quantiser costs and no setting helps.
    private static func bitrateCeilingTest() -> Bool {
        var settings = StreamSettings()
        settings.width = 1280
        settings.height = 720
        settings.frameRate = 60
        settings.bitrate = 6_000_000
        settings.preset = 10
        settings.rateControl = .cbr
        settings.fecOverhead = 0
        guard let clean = try? settings.validated(),
              let encoder = try? AV1Encoder(settings: clean) else {
            say("  FAIL: bitrate ceiling: could not build an encoder")
            return false
        }

        let w = clean.width, h = clean.height
        let luma = w * h
        let chroma = (w / 2) * (h / 2)
        let noisy = luma * 25 / 100
        let pictures = 600
        var frame = [UInt8](repeating: 236, count: luma + chroma * 2)
        for i in 0..<(chroma * 2) { frame[luma + i] = 128 }
        var bytes = 0
        var packets = 0
        // A deterministic generator, so a rerun is byte-identical and the number
        // this prints is the same number every time it is read. Not a plain
        // linear-congruential sequence: consecutive draws from one lie on a
        // lattice, neighbouring samples stay correlated, and the encoder predicts
        // them - measured here at +1.5% instead of +15%, which is a test of
        // nothing. SplitMix64 avalanches, so every sample is independent.
        for index in 0..<pictures {
            for i in 0..<noisy {
                var x = (UInt64(truncatingIfNeeded: i) &* 0x9E37_79B9_7F4A_7C15)
                    ^ (UInt64(truncatingIfNeeded: index) &* 0xBF58_476D_1CE4_E5B9)
                x ^= x >> 30
                x = x &* 0xBF58_476D_1CE4_E5B9
                x ^= x >> 27
                x = x &* 0x94D0_49BB_1331_11EB
                x ^= x >> 31
                frame[i] = UInt8(truncatingIfNeeded: x >> 56)
            }
            guard let out = try? frame.withUnsafeMutableBytes({
                try encoder.encode(i420: $0.baseAddress!)
            }) else {
                say("  FAIL: bitrate ceiling: the encoder refused a picture")
                return false
            }
            packets += out.count
            for packet in out { bytes += packet.count }
        }
        for packet in (try? encoder.finish()) ?? [] {
            packets += 1
            bytes += packet.count
        }

        let profile = Double(clean.bitrate) / 1000
        let achieved = Double(bytes) * 8 * Double(clean.frameRate) / Double(pictures) / 1000
        let error = 100 * (achieved - profile) / profile
        say(String(format: "  bitrate ceiling: %.0f kbps against a %.0f kbps profile — %+.1f%%"
                   + " (%.2f kB a picture, %d packets in %d pictures)",
                   achieved, profile, error, Double(bytes) / Double(pictures) / 1000,
                   packets, pictures))
        // Five per cent, because a profile is a budget and not a hint: the pacer
        // and the parity budget are both sized from it, so a stream that runs
        // wide of it makes the wire dishonest no matter how correct they are.
        guard abs(error) <= 5 else {
            say(String(format: "  FAIL: the encoder spent %+.1f%% of the profile, not within 5%%", error))
            return false
        }
        return true
    }

    // MARK: - render

    /// Compiles the window's shader and runs it offscreen, so the drawing path
    /// is proven without a window. The only thing left untested after this is
    /// whether a window appears on a screen.
    /// The client view is a CAMetalLayer and must present SDR only. dz sends
    /// 8-bit AV1 with no HDR metadata; leaving the layer's colour space to the
    /// display is what let an EDR-capable client raise headroom for an SDR
    /// stream. Assert the actual backing layer, before any frame arrives.
    private static func rendererColorTest() -> Bool {
        let view = StreamView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        guard let layer = view.layer as? CAMetalLayer else {
            say("  FAIL: renderer colour: the view has no CAMetalLayer")
            return false
        }
        let expected = CGColorSpace.sRGB as String
        let actual = layer.colorspace?.name as String?
        let sdr = !layer.wantsExtendedDynamicRangeContent
        let eightBit = layer.pixelFormat == .bgra8Unorm
        var modernSDR = true
        var modernText = ""
        if #available(macOS 26.0, *) {
            // 0 is CoreVideo/Quartz 'untagged', not zero headroom. SDR white
            // is a 1.0 headroom multiple; values between 0 and 1 are undefined.
            // Automatic tone mapping lets the compositor map SDR white down
            // when WindowServer engages EDR; the private controls clamp the
            // layer out of EDR altogether.
            let strength = layer.responds(to: NSSelectorFromString("contentsEDRStrength"))
                ? layer.value(forKey: "contentsEDRStrength") as? Double : nil
            let toneSDR = layer.responds(to: NSSelectorFromString("toneMapToStandardDynamicRange"))
                ? layer.value(forKey: "toneMapToStandardDynamicRange") as? Bool : nil
            let edrClamped = (strength ?? 0) == 0 && (toneSDR ?? true) == true
            modernSDR = layer.preferredDynamicRange == .standard && layer.contentsHeadroom == 1
                && layer.toneMapMode == .automatic && edrClamped
            modernText = ", preferredDynamicRange " + layer.preferredDynamicRange.rawValue
                + ", contentsHeadroom " + String(format: "%.1f", layer.contentsHeadroom)
                + ", toneMapMode " + layer.toneMapMode.rawValue
        }
        say("  renderer colour: " + (sdr ? "EDR off" : "EDR requested")
            + ", colour space " + (actual ?? "unset")
            + ", pixel format " + String(describing: layer.pixelFormat) + modernText)
        guard sdr, eightBit, actual == expected, modernSDR, layer.edrMetadata == nil else {
            say("  FAIL: renderer colour: the client layer is not pinned to 8-bit SDR sRGB")
            return false
        }
        return true
    }

    private static func renderTest() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            say("  FAIL: no Metal device")
            return false
        }
        do {
            let library = try device.makeLibrary(source: StreamShaders.source, options: nil)
            guard let vertexFn = library.makeFunction(name: "vertex_main"),
                  let fragmentFn = library.makeFunction(name: "fragment_main") else {
                say("  FAIL: shader functions missing")
                return false
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFn
            descriptor.fragmentFunction = fragmentFn
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)

            let size = 64
            let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: size, height: size,
                                                                  mipmapped: false)
            target.usage = [.renderTarget, .shaderRead]
            target.storageMode = .managed
            guard let targetTexture = device.makeTexture(descriptor: target) else {
                say("  FAIL: no render target")
                return false
            }

            // A red source buffer, exactly as the decoder would hand over.
            var source: CVPixelBuffer?
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                                             kCVPixelBufferMetalCompatibilityKey as String: true]
            guard CVPixelBufferCreate(kCFAllocatorDefault, size, size,
                                      kCVPixelFormatType_32BGRA,
                                      attributes as CFDictionary, &source) == kCVReturnSuccess,
                  let source else {
                say("  FAIL: no source buffer")
                return false
            }
            CVPixelBufferLockBaseAddress(source, [])
            let rowBytes = CVPixelBufferGetBytesPerRow(source)
            let pixels = CVPixelBufferGetBaseAddress(source)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<size {
                for x in 0..<size {
                    let p = y * rowBytes + x * 4
                    pixels[p] = 0; pixels[p + 1] = 0; pixels[p + 2] = 255; pixels[p + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(source, [])

            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
            guard let cache else { say("  FAIL: no texture cache"); return false }
            var reference: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, source, nil,
                                                      .bgra8Unorm, size, size, 0, &reference)
            guard let reference, let sourceTexture = CVMetalTextureGetTexture(reference) else {
                say("  FAIL: could not wrap the buffer as a texture")
                return false
            }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = targetTexture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

            guard let buffer = queue.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else {
                say("  FAIL: no encoder")
                return false
            }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(sourceTexture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            if let blit = buffer.makeBlitCommandEncoder() {
                blit.synchronize(resource: targetTexture)
                blit.endEncoding()
            }
            buffer.commit()
            buffer.waitUntilCompleted()

            var readback = [UInt8](repeating: 0, count: size * size * 4)
            targetTexture.getBytes(&readback, bytesPerRow: size * 4,
                                   from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            let mid = (size / 2) * size * 4 + (size / 2) * 4
            let b = Int(readback[mid]), g = Int(readback[mid + 1]), r = Int(readback[mid + 2])
            say("  render: centre pixel RGB(" + String(r) + ", " + String(g) + ", " + String(b) + ")")
            guard r > 180, g < 90, b < 90 else {
                say("  FAIL: shader did not draw the source texture")
                return false
            }
            return true
        } catch {
            say("  FAIL: render: " + String(describing: error))
            return false
        }
    }

    // MARK: - resolution switch

    /// Headless state checks for a resolution switch. The picture on screen
    /// must stay the last valid one while the host announces the next shape,
    /// and the geometry gate must already admit that new shape on the main
    /// thread even when the announcement itself came from a control/decoder
    /// thread. No window is shown: the renderer state is inspected directly.
    private static func resolutionSwitchTest() -> Bool {
        var ok = true
        func fail(_ message: String) {
            say("  FAIL: resolution switch: " + message)
            ok = false
        }
        func makeBuffer(_ width: Int, _ height: Int) -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            let attributes: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                      kCVPixelFormatType_32BGRA,
                                      attributes as CFDictionary, &buffer) == kCVReturnSuccess else {
                return nil
            }
            return buffer
        }
        func storedFrame(_ view: StreamView) -> CVPixelBuffer? {
            for child in Mirror(reflecting: view).children where child.label == "currentFrame" {
                let value = Mirror(reflecting: child.value)
                if value.displayStyle == .optional {
                    guard let first = value.children.first else { return nil }
                    return (first.value as! CVPixelBuffer)
                }
                return (child.value as! CVPixelBuffer)
            }
            return nil
        }
        guard let oldFrame = makeBuffer(640, 360), let staleFrame = makeBuffer(640, 360),
              let newFrame = makeBuffer(800, 500), let resumedFrame = makeBuffer(640, 360),
              let gateOld = makeBuffer(640, 360), let gateNew = makeBuffer(800, 500) else {
            say("  FAIL: resolution switch: could not make synthetic BGRA frames")
            return false
        }

        // 1. Announcing a new shape must not blank a picture that still fits
        // the current drawable. Hold the last valid frame until its replacement
        // arrives, then swap before the window is resized for the new shape.
        let view = StreamView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        defer { view.prepareForTeardown() }
        view.expectGeometry(width: 640, height: 360)
        view.display(oldFrame)
        guard storedFrame(view) === oldFrame else {
            say("  FAIL: resolution switch: setup did not install the 640x360 frame")
            return false
        }
        view.expectGeometry(width: 800, height: 500)
        let held = storedFrame(view)
        let heldSame = held === oldFrame
        say("  switch held last picture across announcement: " + (heldSame ? "yes" : "no"))
        if !heldSame {
            fail("geometry announcement cleared the valid picture before the replacement frame arrived")
        }
        view.display(staleFrame)
        if storedFrame(view) === staleFrame {
            fail("a stale old-shape frame was admitted while switching to 800x500")
        }
        view.display(newFrame)
        let committed = storedFrame(view) === newFrame
        say("  switch admitted replacement only when it arrived: " + (committed ? "yes" : "no"))
        if !committed {
            fail("the matching replacement frame was not installed")
        }
        let switchedPicture = view.pictureRect
        let expectedWidth = view.bounds.height * (800.0 / 500.0)
        if abs(switchedPicture.width - expectedWidth) > 0.5 {
            fail("picture aspect stayed on the old shape after the replacement arrived")
        }

        // A switch that fails before a replacement arrives puts the old target
        // back. The retained picture is still valid for that target and the
        // next old-shape frame must resume immediately, with no black gap.
        let reverted = StreamView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        defer { reverted.prepareForTeardown() }
        reverted.expectGeometry(width: 640, height: 360)
        reverted.display(oldFrame)
        reverted.expectGeometry(width: 800, height: 500)
        reverted.expectGeometry(width: 640, height: 360)
        if storedFrame(reverted) !== oldFrame {
            fail("a failed switch back to 640x360 discarded the still-valid retained picture")
        }
        reverted.display(resumedFrame)
        if storedFrame(reverted) !== resumedFrame {
            fail("old-shape frames did not resume after the target reverted")
        }
        if reverted.pictureRect != reverted.bounds {
            fail("restored picture was letterboxed inside its own shape")
        }

        // 2. The geometry gate is part of renderer state and must change before
        // any main-thread draw can consume a new-shape frame. A control or
        // decoder thread can announce and a queued main draw can arrive in the
        // same turn; deferring the gate update to another main block drops the
        // first matching picture against the shape being replaced.
        let gated = StreamView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        defer { gated.prepareForTeardown() }
        var notifications: [NSSize] = []
        gated.onStreamSizeChange = { size in
            notifications.append(size)
            return false
        }
        gated.expectGeometry(width: 640, height: 360)
        gated.display(gateOld)
        guard storedFrame(gated) === gateOld else {
            say("  FAIL: resolution switch: gate setup did not install the old frame")
            return false
        }
        let announced = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            gated.expectGeometry(width: 800, height: 500)
            announced.signal()
        }
        announced.wait()
        gated.display(gateNew)
        let gateAdmitted = storedFrame(gated) === gateNew
        say("  switch admitted new frame announced off-main: " + (gateAdmitted ? "yes" : "no")
            + " (" + notifications.map { String(Int($0.width)) + "x" + String(Int($0.height)) }.joined(separator: ", ") + ")")
        if !gateAdmitted {
            fail("off-main geometry announcement was deferred, so the next main-thread frame was dropped by the stale expected size")
        }
        let gatePicture = gated.pictureRect
        let gateExpectedWidth = gated.bounds.height * (800.0 / 500.0)
        if abs(gatePicture.width - gateExpectedWidth) > 0.5 {
            fail("accepted replacement did not update the pointer picture aspect")
        }
        if !notifications.contains(where: { $0.width == 800 && $0.height == 500 }) {
            fail("accepted replacement did not notify the window-size handler")
        }
        // Drain the status work queued by the off-main announcement.
        let settled = Date().addingTimeInterval(0.05)
        while Date() < settled { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        say("  resolution switch: " + (ok ? "PASS" : "FAIL"))
        return ok
    }

    // MARK: - quality

    /// What the bytes bought, on a picture like the one this app streams.
    ///
    /// The wire tests can only say what a frame costs. This says what it is
    /// worth: a synthetic screen of flat panels, hard edges and thin
    /// text-like bars, encoded at a known bitrate and scored against the
    /// source. PSNR over luma is the first-order answer, and the point is not
    /// the absolute number but that it is the same yardstick for every
    /// configuration: --bench-quality runs the same picture through the
    /// encoder settings, which is how they get decided.
    private static func qualityTest() -> Bool {
        guard let psnr = measureQuality(width: 960, height: 540, bitrate: 1_500_000,
                                       tune: AV1Encoder.tune,
                                       screenContentMode: AV1Encoder.screenContentMode) else {
            say("  FAIL: quality: could not encode a picture")
            return false
        }
        say("  quality: 960x540 @ 1.5 Mbps, PSNR " + String(format: "%.2f", psnr) + " dB")
        guard psnr > 30 else {
            say("  FAIL: quality: " + String(format: "%.2f", psnr) + " dB is below 30")
            return false
        }
        return true
    }

    /// The same picture at every encoder configuration that changes the
    /// picture, so the two settings that were inherited by accident can be
    /// chosen by a number.
    static func qualityBenchmark() -> Int32 {
        say("dz quality benchmark — PSNR on a synthetic desktop, higher is better")
        var best = -Double.infinity
        var bestName = ""
        for tune in [1, 0] {
            for screenContent in [false, true] {
                let name = "tune=" + (tune == 0 ? "VQ" : "PSNR")
                    + " screenContent=" + (screenContent ? "on" : "off")
                guard let psnr = measureQuality(width: 960, height: 540, bitrate: 1_500_000,
                                                tune: tune, screenContentMode: screenContent) else {
                    say("  " + name + " -> failed")
                    continue
                }
                say("  " + name + " -> " + String(format: "%.2f", psnr) + " dB")
                if psnr > best { best = psnr; bestName = name }
            }
        }
        if !bestName.isEmpty { say("  best: " + bestName + " at " + String(format: "%.2f", best) + " dB") }
        return 0
    }

    private static func measureQuality(width: Int, height: Int, bitrate: Int,
                                       tune: Int, screenContentMode: Bool) -> Double? {
        var settings = StreamSettings()
        settings.width = width
        settings.height = height
        settings.frameRate = 30
        settings.bitrate = bitrate
        settings.preset = 10
        settings.rateControl = .cbr
        settings.fecOverhead = 0
        guard let clean = try? settings.validated(),
              let encoder = try? AV1Encoder(settings: clean, tune: tune,
                                            screenContentMode: screenContentMode),
              let decoder = try? AV1Decoder() else { return nil }

        let lumaBytes = width * height
        let chroma = (width / 2) * (height / 2)
        var frame = [UInt8](repeating: 0, count: lumaBytes + chroma * 2)
        var total = 0.0
        var scored = 0
        for index in 0..<6 {
            drawDesktop(into: &frame, width: width, height: height, frame: index)
            guard let packets = try? frame.withUnsafeMutableBytes({
                try encoder.encode(i420: $0.baseAddress!)
            }) else { return nil }
            for packet in packets {
                guard let picture = try? decoder.decode(packet),
                      let psnr = lumaPSNR(source: frame, decoded: picture,
                                          width: width, height: height) else { continue }
                total += psnr
                scored += 1
            }
        }
        guard scored > 0 else { return nil }
        return total / Double(scored)
    }

    /// A synthetic desktop: a flat panel with a gradient to catch banding, a
    /// bright page, thin dark bars where text would be, and a caret. Not a
    /// photograph, because a photograph is not what this app streams.
    private static func drawDesktop(into frame: inout [UInt8], width: Int, height: Int, frame index: Int) {
        let lumaBytes = width * height
        let chroma = (width / 2) * (height / 2)
        // Neutral chroma: 128 is grey, and colour error is not what this
        // scores.
        for i in 0..<(chroma * 2) { frame[lumaBytes + i] = 128 }
        let panel = width / 3
        for y in 0..<height {
            for x in 0..<width {
                var value: UInt8 = x < panel ? UInt8(min(255, 60 + x * 120 / max(1, panel))) : 235
                // Text lines, shifted per frame so the encoder has something
                // to predict rather than a still picture.
                if y % 14 >= 4, y % 14 <= 10, (y / 14) % 2 == 0 {
                    let start = 40 + (index * 3) % 80
                    if x > start, x < width - 40, (x / 7) % 3 != 0 { value = 25 }
                }
                // A caret, moving the way one does while someone types.
                if y > height / 2, y < height / 2 + 24,
                   x > 100 + index * 6, x < 102 + index * 6 { value = 10 }
                frame[y * width + x] = value
            }
        }
    }

    /// PSNR over the luma plane against the frame that was encoded.
    private static func lumaPSNR(source: [UInt8], decoded: CVPixelBuffer,
                                 width: Int, height: Int) -> Double? {
        guard CVPixelBufferLockBaseAddress(decoded, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(decoded, 0) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        let rows = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        for y in 0..<height {
            let start = y * width
            let target = y * stride
            for x in 0..<width {
                let difference = Double(Int(source[start + x]) - Int(rows[target + x]))
                sum += difference * difference
            }
        }
        let mse = sum / Double(width * height)
        guard mse > 0 else { return 99 }
        return 10 * log10(255.0 * 255.0 / mse)
    }
    // MARK: - display switch

    /// What changing the shared display does, measured on the shipped path.
    ///
    /// A reconstruction, and the reason is measured rather than assumed:
    /// CGGetOnlineDisplayList reports exactly one display on this machine (the
    /// monitor, online) and CGPreflightScreenCaptureAccess says Screen
    /// Recording is not granted, so even that one cannot be captured here. What
    /// is real below is everything except the pixels: the host's own transaction
    /// (a real control channel, a real client connection, the switch itself, the
    /// capture failure and its retries), the real client session, the real
    /// NSWindow and CAMetalLayer, and both displays' own geometry as
    /// CoreGraphics reports it. The second display is the internal panel: it is
    /// registered (1512x982 points, 3024x1964 pixels at 2x) and offline in
    /// clamshell, so its rectangle is the one a switch to it would use.
    private static func displaySwitchTest() -> Bool {
        say("display switch (reconstructed: one display online, Screen Recording not granted)")
        var ok = true
        func fail(_ message: String) {
            say("  FAIL: " + message)
            ok = false
        }
        func note(_ message: String) { say("  NOTE: " + message) }

        // The displays this Mac knows about. The online one is where a switch
        // can land; the offline one is what the switch would come from.
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var onlineCount: UInt32 = 0
        CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount)
        let online = Array(onlineIDs.prefix(Int(onlineCount)))
        let monitorID = online.first ?? CGMainDisplayID()
        let monitorPoints = CGDisplayBounds(monitorID)
        guard let monitorMode = CGDisplayCopyDisplayMode(monitorID) else {
            say("  FAIL: no display mode for the online display")
            return false
        }
        let monitorPixels = (Int(monitorMode.pixelWidth), Int(monitorMode.pixelHeight))

        var panelID: CGDirectDisplayID?
        var panelPixels = (0, 0)
        var panelPoints = CGRect.zero
        for candidate in UInt32(1)...UInt32(16) where !online.contains(candidate) {
            guard let mode = CGDisplayCopyDisplayMode(candidate) else { continue }
            let bounds = CGDisplayBounds(candidate)
            guard bounds.width >= 100, bounds.height >= 100, bounds != monitorPoints else { continue }
            panelID = candidate
            panelPixels = (Int(mode.pixelWidth), Int(mode.pixelHeight))
            panelPoints = bounds
            break
        }
        guard let panelID, panelPoints.width > 0 else {
            note("only one display is registered on this machine, so there is no second geometry to switch to")
            return true
        }
        say("  displays: " + String(format: "%u online %dx%d at %dx%d points", monitorID,
                                    monitorPixels.0, monitorPixels.1,
                                    Int(monitorPoints.width), Int(monitorPoints.height)))
        say("            " + String(format: "%u offline %dx%d at %dx%d points", panelID,
                                       panelPixels.0, panelPixels.1,
                                       Int(panelPoints.width), Int(panelPoints.height)))

        // 1. The policy a stopped stream is judged by: doubling, then reported.
        let delays = (1...CaptureRecovery.maxAttempts).map { CaptureRecovery.delay(after: $0) }
        let expectedDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 4]
        say("  capture retry delays: " + delays.map { String(format: "%.2fs", $0) }.joined(separator: ", "))
        if zip(delays, expectedDelays).contains(where: { abs($0 - $1) > 0.0001 }) {
            fail("the retry delays are not the doubling sequence " + "\(expectedDelays)")
        }
        if (1..<CaptureRecovery.maxAttempts).contains(where: { !CaptureRecovery.retries(after: $0) }) {
            fail("a retry was refused before the last attempt")
        }
        if CaptureRecovery.retries(after: CaptureRecovery.maxAttempts) {
            fail("a stream that has failed \(CaptureRecovery.maxAttempts) times is still retried")
        }

        // 2. The client end: a real session, a real window, the real handler.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        final class SizeLog {
            private let lock = NSLock()
            private var sizes: [NSSize] = []
            func record(_ size: NSSize) { lock.lock(); sizes.append(size); lock.unlock() }
            var all: [NSSize] { lock.lock(); defer { lock.unlock() }; return sizes }
        }
        final class HostStateLog {
            private let lock = NSLock()
            private var states: [HostSessionState] = []
            func record(_ message: ControlMessage) {
                guard case .hostState(let state) = message else { return }
                lock.lock(); states.append(state); lock.unlock()
            }
            var count: Int { lock.lock(); defer { lock.unlock() }; return states.count }
        }

        struct Snapshot {
            var content: NSSize
            var view: NSSize
            var drawable: NSSize
            var aspect: NSSize
            var picture: NSRect
            var scale: CGFloat
            var text: String {
                String(format: "window %.0fx%.0f, view %.0fx%.0f, drawable %.0fx%.0f, "
                       + "aspect %.3f, picture %.0fx%.0f",
                       content.width, content.height, view.width, view.height,
                       drawable.width, drawable.height,
                       aspect.width / max(aspect.height, 1),
                       picture.width, picture.height)
            }
        }
        func snapshot() -> Snapshot? {
            guard let window = SessionController.shared.window,
                  let view = SessionController.shared.streamView,
                  let layer = view.layer as? CAMetalLayer else { return nil }
            return Snapshot(content: window.contentLayoutRect.size, view: view.bounds.size,
                            drawable: layer.drawableSize, aspect: window.contentAspectRatio,
                            picture: view.pictureRect, scale: window.backingScaleFactor)
        }
        func pump(_ seconds: TimeInterval) {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }

        var panelSettings = StreamSettings()
        panelSettings.width = panelPixels.0
        panelSettings.height = panelPixels.1
        panelSettings.frameRate = 60
        panelSettings.bitrate = 8_000_000
        panelSettings.audioKbps = 0
        let panelDisplay = HostDisplay(id: panelID, name: "Built-in Retina Display",
                                       width: panelPixels.0, height: panelPixels.1, scale: 2, main: false)
        let monitorDisplay = HostDisplay(id: monitorID, name: "Monitor",
                                         width: monitorPixels.0, height: monitorPixels.1, scale: 1,
                                         main: monitorID == CGMainDisplayID())

        do {
            let controlPort = try Ports.free()
            let listener = try ControlChannel.listen(port: controlPort)
            DispatchQueue.global().async { _ = try? listener.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.15)

            let channel = try ControlChannel(host: "127.0.0.1", port: controlPort)
            let session = try ClientSession(settings: panelSettings, channel: channel,
                                            videoPort: try Ports.free(), audioPort: try Ports.free(),
                                            clipboardPort: try Ports.free())
            let sizes = SizeLog()
            // The wiring under test, exactly as SessionController.finishConnect
            // sets it: decoded frames carry the shape of the picture, and the
            // view asks the controller to fit the window before it draws them.
            session.view.onStreamSizeChange = { size in
                sizes.record(size)
                return SessionController.shared.applyStreamSize(size)
            }
            // Geometry-only check: build the real window off-screen. A visible
            // resize demo on the user's desktop is not part of testing whether
            // the view and controller agree about frame dimensions.
            SessionController.shared.showWindow(for: session.view,
                                                size: NSSize(width: panelPixels.0, height: panelPixels.1),
                                                show: false)
            session.start()
            Thread.sleep(forTimeInterval: 0.35)
            // A decoded frame of the given pixel size, on the main thread, the
            // way ClientSession hands one to the view. Its content does not
            // matter here: only the shape and the resize it triggers do.
            func deliverFrame(_ pixels: (Int, Int)) {
                let attributes: [String: Any] = [
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ]
                var buffer: CVPixelBuffer?
                guard CVPixelBufferCreate(kCFAllocatorDefault, pixels.0, pixels.1,
                                          kCVPixelFormatType_32BGRA,
                                          attributes as CFDictionary, &buffer) == kCVReturnSuccess,
                      let buffer else {
                    fail("could not make a \(pixels.0)x\(pixels.1) frame")
                    return
                }
                session.view.display(buffer)
            }

            let withPanel = HostSessionState(hostName: "switch instrument",
                                             displays: [panelDisplay, monitorDisplay],
                                             displayID: panelID, settings: panelSettings,
                                             configured: true, error: nil)
            _ = listener.send(hostState: withPanel)
            pump(0.4)
            deliverFrame(panelPixels)
            guard let opened = snapshot() else {
                say("  FAIL: the client window did not come up")
                return false
            }
            say("  before, sharing \(panelPixels.0)x\(panelPixels.1): " + opened.text)

            var withMonitor = withPanel
            withMonitor.displayID = monitorID
            withMonitor.settings.width = monitorPixels.0
            withMonitor.settings.height = monitorPixels.1
            _ = listener.send(hostState: withMonitor)
            pump(0.5)
            deliverFrame(monitorPixels)
            let sawMonitor = sizes.all.contains { $0.width == CGFloat(monitorPixels.0) }
            if !sawMonitor {
                fail("the new frame's shape did not reach the window")
            }
            guard let switched = snapshot() else {
                say("  FAIL: the client window went away")
                return false
            }
            say("  after,  sharing \(monitorPixels.0)x\(monitorPixels.1): " + switched.text)

            let wantedHeight = (opened.content.width * CGFloat(monitorPixels.1)
                                / CGFloat(monitorPixels.0)).rounded()
            if abs(switched.content.width - opened.content.width) > 1 {
                fail("the window changed width on a switch: \(opened.content.width) -> \(switched.content.width)")
            }
            if abs(switched.content.height - wantedHeight) > 2 {
                fail("the window is \(switched.content.height) tall, not the new shape's \(wantedHeight)")
            }
            let wantedAspect = CGFloat(monitorPixels.0) / CGFloat(monitorPixels.1)
            if abs(switched.aspect.width / max(switched.aspect.height, 1) - wantedAspect) > 0.001 {
                fail("contentAspectRatio is \(switched.aspect), not the new stream's")
            }
            if abs(switched.view.width - switched.content.width) > 0.5
                || abs(switched.view.height - switched.content.height) > 0.5 {
                fail("the view is \(switched.view) inside a \(switched.content) content view")
            }
            if abs(switched.drawable.width - switched.view.width * switched.scale) > 0.5
                || abs(switched.drawable.height - switched.view.height * switched.scale) > 0.5 {
                fail("the drawable is \(switched.drawable), not the view at \(switched.scale)x")
            }
            if abs(switched.picture.width - switched.view.width) > 0.5
                || abs(switched.picture.height - switched.view.height) > 0.5 {
                fail("the picture is letterboxed in a window that has the stream's own shape")
            }

            // Back, and again: a switch is not a one-way trip.
            _ = listener.send(hostState: withPanel)
            pump(0.4)
            deliverFrame(panelPixels)
            guard let back = snapshot() else { return false }
            say("  back,   sharing \(panelPixels.0)x\(panelPixels.1): " + back.text)
            if abs(back.content.height - opened.content.height) > 2
                || abs(back.content.width - opened.content.width) > 1 {
                fail("switching back did not restore the window: \(back.text)")
            }
            for _ in 0..<2 {
                _ = listener.send(hostState: withMonitor)
                pump(0.25)
                deliverFrame(monitorPixels)
                _ = listener.send(hostState: withPanel)
                pump(0.25)
                deliverFrame(panelPixels)
            }
            guard let again = snapshot() else { return false }
            if abs(again.content.height - opened.content.height) > 2 {
                fail("the window drifted over repeated switches: \(again.text)")
            }

            session.stop()
            SessionController.shared.stop()
            listener.close()
            say("  frame shape -> window: " + String(sizes.all.count) + " size change(s) seen ("
                + sizes.all.map { String(format: "%.0fx%.0f", $0.width, $0.height) }
                    .joined(separator: ", ") + ")")
        } catch {
            say("  FAIL: client switch: " + String(describing: error))
            ok = false
        }

        // 3. The host end: what a switch is allowed to change, and what it says
        //    when the display it is asked for is not there.
        do {
            let hostPort = try Ports.free()
            let host = try HostSession(settings: panelSettings, displayID: panelID,
                                       videoPort: try Ports.free(), controlPort: hostPort,
                                       audioPort: try Ports.free())
            let before = host.pointerBounds
            say("  pointer while sharing " + String(panelID) + ": " + NSStringFromRect(before))
            if before != panelPoints {
                fail("the pointer maps into " + NSStringFromRect(before)
                     + ", not the shared display's " + NSStringFromRect(panelPoints))
            }
            let started = DispatchSemaphore(value: 0)
            Task {
                do { try await host.start() } catch {
                    NSLog("dz: host did not start: %@", "\(error)")
                }
                started.signal()
            }
            if started.wait(timeout: .now() + 5) == .timedOut {
                fail("the host session did not start")
                return false
            }
            let viewer = try ControlChannel(host: "127.0.0.1", port: hostPort)
            let states = HostStateLog()
            viewer.onMessage = { states.record($0) }
            viewer.startReading()
            Thread.sleep(forTimeInterval: 0.4)

            // A display that is not connected is refused at once, on the
            // caller's own thread: measured before anything is retrying, so the
            // answer is the rejection and never a later capture failure.
            let seeded = host.state
            host.switchDisplay(to: 3)
            let refused = host.state
            say("  a display that is not connected: display " + String(refused.displayID)
                + ", error " + (refused.error ?? "none"))
            if refused.displayID != seeded.displayID {
                fail("an absent display was accepted as a switch target")
            }
            if refused.error == nil {
                fail("an absent display was refused without saying why")
            } else if let error = refused.error, !error.contains("no longer connected") {
                fail("an absent display was not reported as such: " + error)
            }

            host.switchDisplay(to: monitorID)
            var switched: HostSessionState?
            for _ in 0..<60 {
                let state = host.state
                if state.displayID == monitorID, state.error != nil { switched = state; break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard let switched else {
                fail("the host never reported the switch to " + String(monitorID))
                host.stop()
                viewer.close()
                return false
            }
            say("  the host's own switch: display \(switched.displayID), "
                + "\(switched.settings.width)x\(switched.settings.height), "
                + "configured \(switched.configured), error \(switched.error ?? "none")")
            if switched.settings.width != monitorPixels.0 || switched.settings.height != monitorPixels.1 {
                fail("the switched session streams \(switched.settings.width)x\(switched.settings.height), "
                     + "not the display's \(monitorPixels.0)x\(monitorPixels.1)")
            }
            if switched.configured {
                fail("a session with no capture running reports itself as configured")
            }
            if let error = switched.error, !error.contains("capture is not running (attempt ") {
                fail("the capture failure is not reported with its attempt: \(error)")
            }
            let mapped = host.pointerBounds
            if mapped != monitorPoints {
                fail("the pointer still maps into " + NSStringFromRect(mapped)
                     + " after switching to " + String(monitorID))
            }
            say("  pointer after the switch: " + NSStringFromRect(mapped))
            if mapped == before {
                fail("the pointer's rectangle did not follow the display")
            }

            // It restarts, and the state says so: a second and a half is three
            // attempts on the delays above.
            Thread.sleep(forTimeInterval: 1.6)
            let retried = host.state
            let attempt = Self.attemptNumber(retried.error) ?? 0
            say("  after 1.6s of retries: attempt \(attempt), " + String(states.count)
                + " hostState broadcast(s), error \(retried.error ?? "none")")
            if attempt < 3 {
                fail("a failed capture was retried \(attempt) time(s) in 1.6s, not three")
            }
            if states.count < 3 {
                fail("only \(states.count) hostState broadcast(s): the retries are not reported")
            }

            // Switching again is safe, and starts the attempts over.
            for _ in 0..<2 {
                host.switchDisplay(to: monitorID)
                Thread.sleep(forTimeInterval: 0.4)
            }
            let repeated = host.state
            if repeated.displayID != monitorID || repeated.configured {
                fail("a repeated switch left the session in \(repeated.displayID)/\(repeated.configured)")
            }
            say("  two more switches: display \(repeated.displayID), attempt "
                + "\(Self.attemptNumber(repeated.error) ?? 0)")

            let atStop = states.count
            host.stop()
            viewer.close()
            Thread.sleep(forTimeInterval: 1.0)
            if states.count != atStop {
                fail("the host kept retrying after it was stopped (\(atStop) -> \(states.count))")
            }
            say("  stopped: no further capture attempts")
        } catch {
            say("  FAIL: host switch: " + String(describing: error))
            ok = false
        }

        say(ok ? "  PASS" : "  FAIL: a switch did not behave")
        return ok
    }

    /// One owner: only the host that is sharing decides what it shares.
    ///
    /// Measured on the wire with a real host session and a real viewer, because
    /// that is the path the old client's picker used: the viewer sends .display
    /// for a display the host is not on, and nothing changes. The owner's own
    /// switch is then called through the same method the host's picker uses, and
    /// it does move the session - the request is refused, not the mechanism.
    private static func displayOwnershipTest() -> Bool {
        say("display ownership")
        var ok = true
        func fail(_ message: String) {
            say("  FAIL: " + message)
            ok = false
        }

        // The rule both the endpoint and the page read.
        let hostMay = SessionController.maySwitchSharedDisplay(as: .host)
        let clientMay = SessionController.maySwitchSharedDisplay(as: .client)
        let idleMay = SessionController.maySwitchSharedDisplay(as: nil)
        say("  may switch the display: host \(hostMay), client \(clientMay), idle \(idleMay)")
        if !hostMay { fail("the host cannot switch what it shares") }
        if clientMay || idleMay { fail("something other than a sharing host may switch the display") }

        // Two distinct displays, or "no change" would prove nothing: the
        // session starts on one and the viewer asks for the other.
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var onlineCount: UInt32 = 0
        CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount)
        let online = Array(onlineIDs.prefix(Int(onlineCount)))
        guard let targetID = online.first else {
            say("  FAIL: no online display to ask for")
            return false
        }
        var seedID: CGDirectDisplayID?
        for candidate in UInt32(1)...UInt32(16) where !online.contains(candidate) {
            let bounds = CGDisplayBounds(candidate)
            if bounds.width >= 100, bounds.height >= 100 { seedID = candidate; break }
        }
        if seedID == nil, online.count > 1 { seedID = online[1] }
        guard let seedID, seedID != targetID else {
            say("  NOTE: one display only, so a viewer's .display has no second target and the wire half is not measurable here")
            say(ok ? "  PASS" : "  FAIL")
            return ok
        }

        var settings = StreamSettings()
        settings.width = 1280
        settings.height = 720
        settings.frameRate = 30
        settings.bitrate = 2_000_000
        settings.audioKbps = 0
        do {
            let port = try Ports.free()
            let host = try HostSession(settings: settings, displayID: seedID,
                                       videoPort: try Ports.free(), controlPort: port,
                                       audioPort: try Ports.free())
            let started = DispatchSemaphore(value: 0)
            Task {
                do { try await host.start() } catch {
                    NSLog("dz: host did not start: %@", "\(error)")
                }
                started.signal()
            }
            if started.wait(timeout: .now() + 5) == .timedOut {
                fail("the host session did not start")
                return false
            }
            let viewer = try ControlChannel(host: "127.0.0.1", port: port)
            viewer.startReading()
            Thread.sleep(forTimeInterval: 0.4)

            let before = host.state
            _ = viewer.send(display: UInt32(targetID))
            Thread.sleep(forTimeInterval: 0.8)
            let after = host.state
            say("  a viewer's .display " + String(targetID) + ": display "
                + String(before.displayID) + " -> " + String(after.displayID)
                + ", error " + (after.error ?? "none"))
            if after.displayID != before.displayID {
                fail("a viewer's .display changed what the host shares")
            }
            if after.error != nil {
                fail("a viewer's .display made the host rebuild: " + (after.error ?? ""))
            }

            // The owner's own path is the same call the host's picker makes.
            host.switchDisplay(to: targetID)
            var moved = false
            for _ in 0..<60 {
                if host.state.displayID == targetID { moved = true; break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            say("  the host's own switch to " + String(targetID) + ": "
                + (moved ? "obeyed" : "not obeyed"))
            if !moved { fail("the host's own switch did not happen") }

            host.stop()
            viewer.close()
        } catch {
            say("  FAIL: display ownership: " + String(describing: error))
            ok = false
        }
        say(ok ? "  PASS" : "  FAIL: the display had more than one owner")
        return ok
    }

    /// The remote file tool's one boundary: nothing it resolves may leave the
    /// shared folder. A symlink inside the folder is the case a lexical check
    /// misses, including when the final component does not exist yet.
    private static func filesContainmentTest() -> Bool {
        say("remote files containment")
        var ok = true
        func fail(_ message: String) {
            say("  FAIL: " + message)
            ok = false
        }
        func expectEscaped(_ label: String, _ body: () throws -> Void) {
            do {
                try body()
                fail(label + " was allowed")
            } catch let error as Files.Failure {
                if case .escaped = error { return }
                fail(label + " failed with the wrong error: \(error)")
            } catch {
                fail(label + " failed with \(error)")
            }
        }

        let previous = MCPServer.shareFolder
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("dz-files-test-" + UUID().uuidString)
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        defer {
            MCPServer.shareFolder = previous
            try? FileManager.default.removeItem(at: base)
        }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            MCPServer.shareFolder = root.path

            try Files.write("inside/new.txt", data: Data("hello".utf8))
            let read = try Files.read("inside/new.txt")
            if String(data: read, encoding: .utf8) != "hello" {
                fail("a plain write/read round trip changed the contents")
            }

            // A directory symlink to outside, with the target file not yet in
            // existence: the case resolvingSymlinksInPath left unresolved.
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("escape"), withDestinationURL: outside)
            expectEscaped("resolve through a directory symlink") {
                _ = try Files.resolve("escape/new.txt")
            }
            expectEscaped("write through a directory symlink") {
                try Files.write("escape/new.txt", data: Data("bad".utf8))
            }
            expectEscaped("mkdir through a directory symlink") {
                try Files.makeDirectory("escape/sub")
            }
            if FileManager.default.fileExists(atPath: outside.appendingPathComponent("new.txt").path) {
                fail("write created a file outside the shared folder")
            }

            // A dangling link, which fileExists does not see as existing.
            try FileManager.default.createSymbolicLink(
                atPath: root.appendingPathComponent("dangling").path,
                withDestinationPath: outside.appendingPathComponent("missing").path)
            expectEscaped("write through a dangling symlink") {
                try Files.write("dangling/x", data: Data("x".utf8))
            }
            // Lexical climb, which never reaches the filesystem.
            expectEscaped("resolve with .. escaping the root") {
                _ = try Files.resolve("../outside/new.txt")
            }
            say("  write/read inside, all four escapes refused")
        } catch {
            fail("setup: \(error)")
        }
        say(ok ? "  PASS" : "  FAIL: remote files escaped the shared folder")
        return ok
    }

    /// The client window is a normal titled resizable window eligible for a
    /// native fullscreen Space, and the app is a regular app for its lifetime
    /// so that Space has a menu bar to reveal at the top edge. Closing the
    /// window returns dz to the menubar-only accessory app. The title stays the
    /// app's own word.
    private static func windowModeTest() -> Bool {
        say("client window modes")
        var ok = true
        func fail(_ message: String) {
            say("  FAIL: " + message)
            ok = false
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let view = StreamView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        SessionController.shared.showWindow(for: view, size: NSSize(width: 320, height: 200), show: false)
        guard let window = SessionController.shared.window else {
            say("  FAIL: the client window was not created")
            return false
        }
        if app.activationPolicy() != .regular {
            fail("the client window is not a regular app: \(app.activationPolicy().rawValue)")
        }
        if window.title != "dz" { fail("the window title is \(window.title), not dz") }
        if window.colorSpace?.localizedName != NSColorSpace.sRGB.localizedName {
            fail("the client window colour space is \(String(describing: window.colorSpace?.localizedName)), not sRGB")
        }
        if !window.styleMask.contains(.titled) || !window.styleMask.contains(.resizable) {
            fail("the client window is not a normal titled resizable window: \(window.styleMask)")
        }
        if !window.collectionBehavior.contains(.fullScreenPrimary) {
            fail("the client window cannot enter a native fullscreen Space")
        }
        if window.touchBar == nil || (window.touchBar?.defaultItemIdentifiers.isEmpty ?? true) {
            fail("the client window has no Touch Bar pointer control")
        }
        if SessionController.shared.isFullScreen { fail("a new window started fullscreen") }
        say("  regular app, titled resizable window, fullScreenPrimary")
        SessionController.shared.stop()
        if app.activationPolicy() != .accessory {
            fail("closing the client window left dz a regular app: \(app.activationPolicy().rawValue)")
        }
        say(ok ? "  PASS" : "  FAIL: the client window mode did not restore")
        return ok
    }

    /// The attempt number in a capture failure's sentence, or nil.
    private static func attemptNumber(_ text: String?) -> Int? {
        guard let text, let range = text.range(of: "attempt ") else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    // MARK: - frame clock

    /// The per-frame clock, measured through the real path: a real window, a
    /// real CAMetalLayer, a real session, real video over loopback UDP.
    ///
    ///     DZ_FRAME_TRACE=1 dz.app/Contents/MacOS/dz --selftest
    ///
    /// One row per frame, every stamp on this machine's own uptime clock:
    /// arrival, the end of decode and the BGRA convert, the queue for the main
    /// thread, the main thread picking it up, the draw, the layer taking it, and
    /// the time the display itself says it presented it. Nothing here decides
    /// when a frame is shown - it is the instrument the held playout decision
    /// would be judged by, so it measures the shipped path rather than a
    /// stand-in for it.
    ///
    /// It is opt-in because it opens a window and runs a session for five
    /// seconds: a gate that does that while it judges is not a gate.
    private static func frameClockTest() -> Bool {
        say("frame clock (real window, real layer, loopback video)")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        var settings = StreamSettings()
        settings.width = 640
        settings.height = 360
        settings.frameRate = 60
        settings.bitrate = 4_000_000
        settings.preset = 10

        do {
            settings = try settings.validated()
        } catch {
            say("  FAIL: profile: " + String(describing: error))
            return false
        }

        let listener: ControlChannel
        let session: ClientSession
        // Where the host half below sends: the client's own receiver, so this has
        // to be the number the session bound rather than one written here.
        let videoPort: UInt16
        do {
            let controlPort = try Ports.free()
            listener = try ControlChannel.listen(port: controlPort)
            // A listener that reads and answers nothing: this end is the host's
            // video path and its sockets, not its control protocol.
            DispatchQueue.global().async { _ = try? listener.acceptAndRead() }
            Thread.sleep(forTimeInterval: 0.15)
            let channel = try ControlChannel(host: "127.0.0.1", port: controlPort)
            // The client binds all three itself - a video receiver, an audio
            // receiver and a clipboard listener - so each has to be a port that
            // is actually free.
            videoPort = try Ports.free()
            let audioPort = try Ports.free()
            let clipboardPort = try Ports.free()
            session = try ClientSession(settings: settings, channel: channel,
                                        videoPort: videoPort,
                                        audioPort: audioPort, clipboardPort: clipboardPort)
        } catch {
            say("  FAIL: session: " + String(describing: error))
            return false
        }

        let view = session.view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: settings.width,
                                                 height: settings.height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "dz frame clock"
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        // The compositor hands out drawables to a window it can see, and a
        // menubar app is not frontmost on its own.
        app.activate(ignoringOtherApps: true)
        session.start()
        say("  session started; window fronted")

        // The host half, as much as one Mac needs of it: encode and send on a
        // thread of its own, at 60 Hz and then all at once.
        let steadySeconds = 4.0
        let burstFrames = 40
        let gate = NSLock()
        var finished = false
        var bursting = false
        var sampled = false
        let encoder = try? AV1Encoder(settings: settings)
        let sender = try? VideoSender(host: "127.0.0.1", port: videoPort)
        let width = settings.width, height = settings.height
        let luma = width * height, chroma = (width / 2) * (height / 2)
        let packetSize = settings.packetSize
        let parity = settings.fecOverhead

        DispatchQueue.global(qos: .userInitiated).async {
            var picture = [UInt8](repeating: 0, count: luma + chroma * 2)
            var index: UInt32 = 0
            func send(_ f: Int) {
                for y in 0..<height {
                    let row = y * width
                    for x in 0..<width { picture[row + x] = UInt8((x &+ y &+ f &* 4) & 0xFF) }
                }
                for i in 0..<(chroma * 2) { picture[luma + i] = 128 }
                guard let encoder, let sender else { return }
                var scratch = picture
                let packets = (try? scratch.withUnsafeMutableBytes { raw -> [Data] in
                    try encoder.encode(i420: raw.baseAddress!)
                }) ?? []
                for packet in packets {
                    let parts = VideoFragmenter.fragments(for: packet, frameIndex: index,
                                                          timestampMicros: UInt64(index) * 16_666,
                                                          keyframe: index % 120 == 0,
                                                          mtu: packetSize,
                                                          parityOverhead: parity)
                    sender.send(parts)
                }
                index &+= 1
            }
            let start = Date()
            var f = 0
            while Date().timeIntervalSince(start) < steadySeconds {
                send(f); f += 1
                Thread.sleep(forTimeInterval: 1.0 / 60.0)
            }
            // Long enough that the steady phase is fully drawn before it is
            // counted, so the two halves of the report are exact.
            Thread.sleep(forTimeInterval: 0.35)
            gate.lock(); bursting = true; gate.unlock()
            while true {
                gate.lock(); let ready = sampled; gate.unlock()
                if ready { break }
                Thread.sleep(forTimeInterval: 0.004)
            }
            // No gap at all: this is what makes presented and coalesced
            // different numbers on a single slot.
            for _ in 0..<burstFrames { send(f); f += 1 }
            Thread.sleep(forTimeInterval: 0.5)
            gate.lock(); finished = true; gate.unlock()
        }

        // Two threads of the harness's own, because the main one is busy being
        // the thing under measurement.
        //
        // The frame path runs on the application's own run loop, which is the
        // one a stream draws on. A hand-pumped \`RunLoop.run(mode:before:)\` is
        // not the same thing: it returns without draining the main queue in this
        // process even when the queue has blocks waiting, and a trace taken on
        // it measures the harness instead of the session. (The pre-existing
        // --render-check mode pumps by hand and today draws nothing, which is
        // the same defect from the other side.) NSApplication.run() does service
        // the queue - checked below, per run - but it does not return here, so
        // nothing that matters may be waiting on it.
        var steady: (decoded: Int, presented: Int, coalesced: Int, dropped: Int)?
        let sampler = DispatchQueue(label: "dz.trace.sample")
        sampler.async {
            while true {
                gate.lock()
                let started = bursting
                let ready = sampled
                gate.unlock()
                if started, !ready {
                    steady = session.frameCounts
                    gate.lock(); sampled = true; gate.unlock()
                    return
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        let reporter = DispatchQueue(label: "dz.trace.report")
        reporter.async {
            // The steady phase, its drain, the burst, and the last presents.
            Thread.sleep(forTimeInterval: steadySeconds + 2.5)
            gate.lock(); finished = true; gate.unlock()

            // Run the real readout tick once so DZ_DIAG's client diagnostic is
            // exercised on these measured frames, not only compiled.
            session.noteSecond()
            let traces = session.recentFrameTraces
            let total = session.frameCounts
            let before = steady ?? (0, 0, 0, 0)

            // What the ring holds, one line per frame: the four stamps the
            // decision needs, the two splits that say where the time went, and
            // the time the display itself reports.
            let presented = traces.filter { $0.presented != 0 && $0.handed != 0 }
            say("  clock: one row per frame, milliseconds from that frame's own arrival")
            say("    seq  decode  queued   main   draw  layer  screen   receive->layer  receive->screen  main")
            // Every subtraction here is guarded: these are unsigned counts of
            // microseconds and an unset stamp is zero, so a bare difference
            // traps rather than printing a dash.
            func ms(_ value: UInt64, from base: UInt64) -> String {
                guard base != 0, value >= base else { return "     —" }
                return String(format: "%6.2f", Double(value - base) / 1000)
            }
            var shown = 0
            for trace in traces where trace.handed != 0 && shown < 10 {
                say("    " + String(format: "%4d", Int(truncatingIfNeeded: trace.seq))
                    + " " + ms(trace.decodeEnd, from: trace.arrival)
                    + " " + ms(trace.dispatch, from: trace.arrival)
                    + " " + ms(trace.mainRan, from: trace.arrival)
                    + " " + ms(trace.drawStart, from: trace.arrival)
                    + " " + ms(trace.handed, from: trace.arrival)
                    + " " + ms(trace.presented, from: trace.arrival)
                    + "     " + ms(trace.handed, from: trace.arrival)
                    + "           " + ms(trace.presented, from: trace.arrival)
                    + "     " + (trace.displayOnMain ? "yes" : "NO")
                    + (trace.coalesced ? "  coalesced" : ""))
                shown += 1
            }
            let neverDrawn = traces.filter { $0.handed == 0 }
            for trace in neverDrawn.prefix(4) {
                say("    " + String(format: "%4d", Int(truncatingIfNeeded: trace.seq))
                    + " decoded at +" + ms(trace.decodeEnd, from: trace.arrival)
                    + " ms and never reached the layer" + (trace.coalesced ? " (coalesced)" : " (no draw)"))
            }

            func span(_ label: String, _ values: [UInt64]) -> String {
                guard !values.isEmpty else { return label + ": n=0" }
                let sorted = values.sorted()
                func at(_ share: Double) -> Double {
                    let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * share).rounded())))
                    return Double(sorted[index]) / 1000
                }
                return String(format: "%@ median %.2f ms (p05 %.2f, p95 %.2f, max %.2f, n=%d)",
                              label, at(0.5), at(0.05), at(0.95), at(1.0), sorted.count)
            }
            var receiveToLayer: [UInt64] = [], receiveToScreen: [UInt64] = []
            var queued: [UInt64] = [], mainToDraw: [UInt64] = [], layerToScreen: [UInt64] = []
            var mainToLayer: [UInt64] = []
            var decodeTo: [UInt64] = []
            for trace in traces where trace.decodeEnd >= trace.arrival {
                decodeTo.append(trace.decodeEnd - trace.arrival)
            }
            for trace in presented {
                if trace.handed >= trace.arrival { receiveToLayer.append(trace.handed - trace.arrival) }
                if trace.presented >= trace.arrival { receiveToScreen.append(trace.presented - trace.arrival) }
                // A frame that replaced another in the slot inherited an
                // already-pending dispatch and has no stamp of its own, so it
                // has no queue wait to report either.
                if trace.dispatch != 0, trace.mainRan >= trace.dispatch {
                    queued.append(trace.mainRan - trace.dispatch)
                    mainToLayer.append(trace.handed - trace.mainRan)
                }
                if trace.drawStart >= trace.mainRan { mainToDraw.append(trace.drawStart - trace.mainRan) }
                if trace.presented >= trace.handed { layerToScreen.append(trace.presented - trace.handed) }
            }
            say("  " + span("decode+convert ", decodeTo))
            say("  " + span("receive->layer ", receiveToLayer))
            say("  " + span("receive->screen", receiveToScreen))
            say("  " + span("main queue wait", queued))
            say("  " + span("main->draw     ", mainToDraw))
            say("  " + span("main->layer    ", mainToLayer))
            say("  " + span("layer->screen  ", layerToScreen))
            // The tail is the symptom: an idle main thread makes one extra turn
            // cheap, and a busy one makes it a refresh.
            let slowDraw = mainToDraw.filter { $0 > 1000 }.count
            let slowHand = receiveToLayer.filter { $0 > 2000 }.count
            say("  frames whose draw started more than 1 ms after the main thread had them: "
                + String(slowDraw) + " of " + String(mainToDraw.count))
            say("  frames that took more than 2 ms from arrival to the layer: "
                + String(slowHand) + " of " + String(receiveToLayer.count))

            // The counters, split either side of the burst: this is the
            // difference the old single counter could not show.
            say("  counters at the end of the steady phase: "
                + String(before.decoded) + " decoded, " + String(before.presented) + " presented, "
                + String(before.coalesced) + " coalesced")
            let burstDecoded = total.decoded - before.decoded
            let burstPresented = total.presented - before.presented
            let burstCoalesced = total.coalesced - before.coalesced
            say("  counters over the burst of " + String(burstFrames) + " back to back: "
                + String(burstDecoded) + " decoded, " + String(burstPresented) + " presented, "
                + String(burstCoalesced) + " coalesced")
            say("  totals: " + String(total.decoded) + " decoded, " + String(total.presented)
                + " presented, " + String(total.coalesced) + " coalesced, "
                + String(total.dropped) + " refused by the decoder")
            // Coalescing in the single slot is one thing; a frame replaced in the
            // view after the slot let it through is another, and the second is
            // what a second main-queue hop could add. It has to be zero in both
            // builds or the frames presented are not the same frames.
            say("  frames replaced in the view before they were drawn: "
                + String(view.supersededCount))
            let entered = traces.filter { $0.handed != 0 }
            let onMain = entered.filter { $0.displayOnMain }.count
            say("  display entered on the main thread: " + String(onMain) + " of "
                + String(entered.count) + " frames that reached display()")
            // Order: a frame may be dropped, but an older one may never be drawn
            // after a newer one. Sorted by the moment the layer took them, the
            // sequence numbers have to climb.
            var reordered = 0
            var lastSeq: UInt64 = 0
            for trace in entered.sorted(by: { $0.handed < $1.handed }) {
                if trace.seq < lastSeq { reordered += 1 }
                lastSeq = trace.seq
            }
            say("  frames drawn out of order: " + String(reordered) + " of " + String(entered.count))

            var ok = true
            if total.decoded == 0 {
                say("  FAIL: nothing decoded, so the clock measured nothing")
                ok = false
            }
            if total.presented == 0 {
                say("  FAIL: nothing reached the layer, so there is no presented time to report")
                ok = false
            }
            if total.coalesced == 0 || burstCoalesced == 0 {
                say("  FAIL: a burst of " + String(burstFrames)
                    + " frames coalesced nothing, so the two counters cannot be told apart")
                ok = false
            }
            if total.presented + total.coalesced > total.decoded {
                say("  FAIL: more frames reached an outcome than were decoded")
                ok = false
            }
            if reordered != 0 {
                say("  FAIL: frames reached the layer out of order")
                ok = false
            }

            // Closing is part of the path: a teardown that faults would take the
            // trace with it. It is AppKit's, so it goes to the main queue.
            DispatchQueue.main.async {
                session.stop()
                view.prepareForTeardown()
                window.close()
            }
            Thread.sleep(forTimeInterval: 0.8)
            listener.close()
            say("  closed without crashing")
            say("  frame clock: " + (ok ? "PASS" : "FAIL")
                + " (this run stops here; --selftest without DZ_FRAME_TRACE is the gate)")
            exit(ok ? 0 : 1)
        }

        // A main thread that has something to do, which is what a session's
        // main thread has: the event tap, AppKit's own transactions, the panel
        // and the stall timer all run on it. Left idle, the redundant second hop
        // costs one queue drain - tens of microseconds - and hides in the
        // jitter. The question the defect actually poses is what that hop costs
        // when the main thread is busy, so this can be measured both ways. The
        // load is the same for both builds and is declared in the output.
        let loaded = ProcessInfo.processInfo.environment["DZ_FRAME_LOAD"] != nil
        if loaded {
            func spin() {
                let deadline = DispatchTime.now().uptimeNanoseconds + 400_000
                while DispatchTime.now().uptimeNanoseconds < deadline { }
                gate.lock(); let carry = !finished; gate.unlock()
                guard carry else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { spin() }
            }
            DispatchQueue.main.async { spin() }
        }
        say("  main thread: " + (loaded
            ? "busy, 0.4 ms of its own work every 2 ms (DZ_FRAME_LOAD)"
            : "idle (DZ_FRAME_LOAD=1 measures it busy)"))
        say("  measuring: " + String(format: "%.1f", steadySeconds) + " s at 60 Hz, then a burst of "
            + String(burstFrames) + " frames; reporting from a thread of its own")
        app.run()
        // The reporter exits the process, so this only runs if the run loop
        // returns, which it has not on this build.
        return true
    }
    private static func say(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

/// What the pointer and the keyframe request saw while a paste was in flight.
///
/// One lock: the control channel's read thread and the clipboard's write, and
/// the test thread reading the result. Both ends of every trip are this
/// machine's monotonic clock, so an input event's age is the time from the
/// client handing it over to the host having decoded it, which is the whole of
/// what a person calls input latency.
final class ClipboardPauseProbe {
    struct Window {
        var events = 0
        var maxEndToEnd = 0.0
        var maxGap = 0.0
        /// How long the keyframe request waited, or -1 if it never came.
        var keyframe = -1.0
        var pasteSeconds = 0.0
        var onOwnStream = 0
        var onControl = 0
    }

    private let lock = NSLock()
    private var inputs: [(at: UInt64, sent: UInt64)] = []
    private var keyframeAsked: UInt64 = 0
    private var keyframeAt: UInt64 = 0
    private var handedAt: UInt64 = 0
    private var pasteAt: UInt64 = 0
    private var onOwnStream = 0
    private var onControl = 0
    private let pasted = DispatchSemaphore(value: 0)

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

    /// Everything the control channel delivers. A clipboard payload reaching
    /// here is the defect this test is about, so it is counted as well as timed.
    func absorb(_ message: ControlMessage) {
        lock.lock()
        switch message {
        case .input(let event):
            inputs.append((Self.now(), event.timestampMicros))
        case .requestKeyframe:
            if keyframeAt == 0, keyframeAsked > 0 { keyframeAt = Self.now() }
        case .clipboard:
            onControl += 1
            notePasteLocked()
        default:
            break
        }
        lock.unlock()
    }

    /// A payload that arrived on the clipboard's own connection.
    func arrived(_ payload: ClipboardPayload) {
        lock.lock()
        onOwnStream += 1
        notePasteLocked()
        lock.unlock()
    }

    private func notePasteLocked() {
        if pasteAt == 0 { pasteAt = Self.now() }
        pasted.signal()
    }

    /// Stamps the moment the paste is handed to the stream, from the thread
    /// that hands it over.
    func handOver() {
        lock.lock()
        handedAt = Self.now()
        lock.unlock()
    }

    /// Stamps the moment the keyframe request goes out.
    func expectKeyframe(from asked: UInt64) {
        lock.lock()
        keyframeAsked = asked
        lock.unlock()
    }

    func waitForPaste(_ seconds: Double) { _ = pasted.wait(timeout: .now() + seconds) }

    func reset() {
        lock.lock()
        inputs.removeAll()
        keyframeAsked = 0
        keyframeAt = 0
        handedAt = 0
        pasteAt = 0
        onOwnStream = 0
        onControl = 0
        lock.unlock()
        // A paste from the run before must not answer for this one.
        while pasted.wait(timeout: .now()) == .success {}
    }

    func window() -> Window {
        lock.lock(); defer { lock.unlock() }
        var out = Window()
        out.events = inputs.count
        out.onOwnStream = onOwnStream
        out.onControl = onControl
        var previous: UInt64 = 0
        for input in inputs {
            if input.sent > 0, input.at >= input.sent {
                out.maxEndToEnd = max(out.maxEndToEnd, Double(input.at - input.sent) / 1000)
            }
            if previous > 0 {
                out.maxGap = max(out.maxGap, Double(input.at - previous) / 1000)
            }
            previous = input.at
        }
        if keyframeAsked > 0, keyframeAt >= keyframeAsked {
            out.keyframe = Double(keyframeAt - keyframeAsked) / 1000
        }
        if handedAt > 0, pasteAt >= handedAt {
            out.pasteSeconds = Double(pasteAt - handedAt) / 1_000_000
        }
        return out
    }
}

/// A real socket with a rate on it: the clipboard test's link.
///
/// A loopback paste of five megabytes takes fifteen milliseconds, which is less
/// than two input events apart, so a queue behind it would be invisible and the
/// test would pass whatever the code did. This forwards TCP at a fixed rate
/// over real sockets, so the sender sees real backpressure and a paste takes
/// the second it takes on a real link. It is the only simulated thing in the
/// test, and it simulates the link rather than the code: the same bytes, the
/// same frames, a different speed. Every connection opened on one of these
/// shares the same bucket, so two connections contend for one link the way they
/// would on the wire.
final class ThrottledLink {
    private let lock = NSLock()
    private let bytesPerSecond: Double
    /// When the next byte may go, shared by every connection on this link.
    private var free: UInt64 = 0
    private var listeners: [Int32] = []
    /// Bytes the connection's own direction carried, which is the wire cost of
    /// whatever was sent through this link. Counted rather than inferred: the
    /// relay forwards complete TCP bytes, so the total is the frame the app
    /// wrote, with no per-connection header and nothing imagined.
    private var forwarded = 0

    var bytesForwarded: Int { lock.lock(); defer { lock.unlock() }; return forwarded }
    func resetCount() { lock.lock(); forwarded = 0; lock.unlock() }

    init(bytesPerSecond: Double) { self.bytesPerSecond = max(1, bytesPerSecond) }

    /// Listens on a port of the kernel's choosing and forwards every connection
    /// to the one behind it, returning the port it was given.
    ///
    /// The number is read back off the listening socket rather than named here.
    /// A fixed one is a claim about the whole machine, and it stops being true as
    /// soon as anything else holds it - which is exactly how this suite came to
    /// fail with `Address already in use` while the machine was busy.
    func open(upstream: UInt16) throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { let error = errno; Darwin.close(fd); throw ControlError.bind(error) }
        guard Darwin.listen(fd, 4) == 0 else {
            let error = errno; Darwin.close(fd); throw ControlError.bind(error)
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let read = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard read == 0 else {
            let error = errno; Darwin.close(fd); throw ControlError.bind(error)
        }
        let port = UInt16(bigEndian: assigned.sin_port)
        lock.lock(); listeners.append(fd); lock.unlock()
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            while true {
                let peer = accept(fd, nil, nil)
                guard peer >= 0 else { return }
                setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                guard let upstreamFd = Self.connect(port: upstream) else {
                    Darwin.close(peer)
                    continue
                }
                setsockopt(upstreamFd, SOL_SOCKET, SO_NOSIGPIPE, &one,
                           socklen_t(MemoryLayout<Int32>.size))
                // Counted one way only: the direction a paste travels, which
                // is the one this link is asked to price.
                Thread.detachNewThread { [weak self] in
                    self?.pump(peer, upstreamFd, counted: true)
                }
                Thread.detachNewThread { [weak self] in
                    self?.pump(upstreamFd, peer, counted: false)
                }
            }
        }
        return port
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        for fd in listeners { Darwin.close(fd) }
        listeners.removeAll()
    }

    private static func connect(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard let text = NetworkAddress.ipv4("127.0.0.1"),
              inet_pton(AF_INET, text, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return nil
        }
        let ok = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { Darwin.close(fd); return nil }
        return fd
    }

    /// Forwards until the source closes, paying the bucket for every byte
    /// before it goes out again. The sleep is the rate: the sender upstream of
    /// this fills its socket and waits, which is the queue the test is about.
    private func pump(_ source: Int32, _ dest: Int32, counted: Bool) {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = recv(source, &buffer, buffer.count, 0)
            if count <= 0 { break }
            if counted {
                lock.lock()
                forwarded += count
                lock.unlock()
            }
            let duration = UInt64(Double(count) / bytesPerSecond * 1_000_000)
            lock.lock()
            let at = max(ClipboardPauseProbe.now(), free)
            free = at + duration
            lock.unlock()
            let now = ClipboardPauseProbe.now()
            if at > now { usleep(useconds_t(min(at - now, 1_000_000))) }
            var sent = 0
            while sent < count {
                let wrote = buffer.withUnsafeBytes { raw -> Int in
                    Darwin.send(dest, raw.baseAddress!.advanced(by: sent), count - sent, 0)
                }
                if wrote > 0 { sent += wrote; continue }
                if wrote < 0 && errno == EINTR { continue }
                break
            }
            if sent < count { break }
        }
        shutdown(dest, SHUT_WR)
    }
}
