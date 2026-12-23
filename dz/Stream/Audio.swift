//
//  Audio.swift
//  dz
//
//  Opus audio, the same codec Moonlight and Sunshine carry.
//
//  Ten millisecond frames at 48 kHz stereo, which is what a voice rate codec
//  is good at and what every one of those tools settled on.
//
//  These frames used to ride the control channel rather than UDP, on the
//  argument that they are small, that they are useless if late, and that the
//  channel was already ordered and reliable. The argument was right about audio
//  and wrong about the channel: the control stream also carries input and a
//  clipboard that accepts twelve megabytes, so a paste put a hundred frames a
//  second - and the pointer - behind a screenshot. Both references carry audio on a UDP
//  port of its own with parity across frames, and so does this file now, in the
//  section at the bottom: its own port, its own framing, a block of frames with
//  Reed-Solomon parity sized from the loss the link measured, and a playout
//  buffer that puts arrivals back in order and counts the ones that never came.
//
//  What is here above that section is untouched: the codec, its settings, and
//  the silence gate that stops a quiet system from spending a hundred frames a
//  second on nothing. Nothing below decides *what* to encode, only how an
//  encoded frame reaches the other end.
//
//  libopus is not a codec whose hot paths could be rewritten here the way the
//  rest of this app is written; it is a mature DSP library and the only sane
//  choice is to call it.
//

import Foundation
import CoreAudio
import AVFoundation

enum AudioSettings {
    static let sampleRate: Int32 = 48_000
    static let channels: Int32 = 2
    /// 10 ms at 48 kHz. Ten milliseconds halves the per-datagram header cost
    /// of 5 ms frames while keeping a four-frame parity block at 40 ms, short
    /// enough for interactive audio and still decodable by older peers that
    /// accept up to 20 ms packets.
    static let frameSamples = 480
    static let bitrate = 96_000
}

enum AudioError: Error, CustomStringConvertible {
    case encoder(Int32)
    case decoder(Int32)
    case conversion

    var description: String {
        switch self {
        case .encoder(let c): return "opus encoder failed: " + String(c)
        case .decoder(let c): return "opus decoder failed: " + String(c)
        case .conversion: return "could not convert audio to 48 kHz stereo"
        }
    }
}

/// Turns 48 kHz stereo into Opus frames.
final class OpusEncoder {
    private var encoder: OpaquePointer?
    private let capacity = 4_000
    private var buffer: [UInt8]

    init(bitrate: Int = AudioSettings.bitrate) throws {
        var error: Int32 = 0
        // Restricted low delay is the mode meant for this: no lookahead, which
        // is the whole point of an audio path that sits next to a video one.
        encoder = opus_encoder_create(AudioSettings.sampleRate, AudioSettings.channels,
                                      OPUS_APPLICATION_RESTRICTED_LOWDELAY, &error)
        guard error == OPUS_OK, let created = encoder else { throw AudioError.encoder(error) }
        dz_opus_tune(created, Int32(bitrate))
        buffer = [UInt8](repeating: 0, count: capacity)
    }

    /// Encodes exactly one frame of interleaved stereo samples.
    func encode(_ samples: UnsafePointer<Int16>) throws -> Data {
        guard let encoder else { throw AudioError.encoder(OPUS_BAD_ARG) }
        let written = opus_encode(encoder, samples, Int32(AudioSettings.frameSamples),
                                  &buffer, Int32(capacity))
        guard written > 0 else { throw AudioError.encoder(written) }
        return Data(buffer[0..<Int(written)])
    }

    deinit {
        if let encoder { opus_encoder_destroy(encoder) }
    }
}

/// Turns Opus frames back into 48 kHz stereo.
final class OpusDecoder {
    private var decoder: OpaquePointer?
    private var samples: [Int16]
    /// Duration of the last packet this decoder accepted. 10 ms for this
    /// build; older peers may send 5 ms or 20 ms. PLC must fill one frame of
    /// the peer's duration, not always dz's own constant.
    private var lastFrameSamples = Int(AudioSettings.frameSamples)

    init(bitrate: Int = AudioSettings.bitrate) throws {
        var error: Int32 = 0
        decoder = opus_decoder_create(AudioSettings.sampleRate, AudioSettings.channels, &error)
        guard error == OPUS_OK, decoder != nil else { throw AudioError.decoder(error) }
        samples = [Int16](repeating: 0, count: Self.maxFrameSamples * Int(AudioSettings.channels))
    }

    /// Opus packet-loss concealment: ask the decoder for one extrapolated
    /// frame without input, used at a known underrun so a gap becomes softened
    /// audio rather than a hard splice or stale replay.
    /// libopus requires the output capacity passed to opus_decode to hold the
    /// packet's own duration. dz now sends 10 ms/480-sample packets; older
    /// peers may send 5 ms/240 or 20 ms/960. Capacity is therefore the largest
    /// legal 20 ms frame; the return value tells us how many samples were
    /// actually produced. Previously this buffer followed frameSamples, so a
    /// new client rejected every old host audio packet with
    /// OPUS_BUFFER_TOO_SMALL.
    static let maxFrameSamples = 960

    func conceal() throws -> [Int16] {
        guard let decoder else { throw AudioError.decoder(OPUS_BAD_ARG) }
        let decoded = opus_decode(decoder, nil, 0, &samples,
                                  Int32(lastFrameSamples), 0)
        guard decoded > 0 else { throw AudioError.decoder(decoded) }
        return Array(samples[0..<(Int(decoded) * Int(AudioSettings.channels))])
    }

    func decode(_ packet: Data) throws -> [Int16] {
        guard let decoder else { throw AudioError.decoder(OPUS_BAD_ARG) }
        let decoded = packet.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return opus_decode(decoder, base, Int32(packet.count), &samples,
                               Int32(Self.maxFrameSamples), 0)
        }
        guard decoded > 0 else { throw AudioError.decoder(decoded) }
        lastFrameSamples = Int(decoded)
        return Array(samples[0..<(Int(decoded) * Int(AudioSettings.channels))])
    }

    deinit {
        if let decoder { opus_decoder_destroy(decoder) }
    }
}

/// Host side: gathers captured samples and emits Opus packets of a fixed size.
final class AudioPipe {
    private let encoder: OpusEncoder
    private var pending: [Int16] = []
    private let frameSamples = Int(AudioSettings.frameSamples)
    /// A frame whose loudest sample is under this is silence: 64 of 32768 is
    /// about -54 dBFS, below anything a speaker, a call or a player produces.
    private static let silencePeak: Int16 = 64
    /// How long sound has to be absent before sending stops, so the tail of a
    /// phrase is not cut off. Frames are 10 ms: 50 frames is the same 500 ms
    /// hold the old 25 twenty-millisecond frames gave.
    private static let silenceHold = 50
    private var quietFrames = 0
    private var sending = true

    init(bitrate: Int) throws { encoder = try OpusEncoder(bitrate: bitrate) }

    /// Returns one packet for every complete 10 ms frame that is now available.
    ///
    /// ScreenCaptureKit delivers audio continuously whether or not anything is
    /// playing, so silence would otherwise be encoded and carried at a hundred
    /// messages a second for the whole session. Nothing is sent while the
    /// system is quiet; the receiver simply plays what arrives, and the first
    /// packet after a pause resumes it.
    func push(_ samples: [Int16]) -> [Data] {
        pending.append(contentsOf: samples)
        let perFrame = frameSamples * Int(AudioSettings.channels)
        var packets: [Data] = []
        while pending.count >= perFrame {
            let frame = Array(pending.prefix(perFrame))
            pending.removeFirst(perFrame)
            let peak = frame.reduce(Int16(0)) { loudest, sample in
                let magnitude = sample == Int16.min ? Int16.max : abs(sample)
                return magnitude > loudest ? magnitude : loudest
            }
            if peak < Self.silencePeak {
                quietFrames += 1
                if quietFrames > Self.silenceHold { sending = false }
            } else {
                quietFrames = 0
                sending = true
            }
            guard sending else { continue }
            if let packet = try? frame.withUnsafeBufferPointer({ try encoder.encode($0.baseAddress!) }) {
                packets.append(packet)
            }
        }
        // A stream that has stalled should not replay stale audio later.
        if pending.count > perFrame * 40 { pending.removeAll() }
        return packets
    }
}

/// Client side: plays decoded frames.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat?
    private var started = false
    private let queue = DispatchQueue(label: "dz.audio.play")
    private var queuedFrames = 0
    /// True once stop() has run. Playback work queued behind stop (the
    /// session's audio decode queue is asynchronous) must not restart the
    /// engine or player, so every play checks this on the same serial queue
    /// that owns all AVAudioEngine/player/started state.
    private var stopped = false
    private var playbackGeneration = 0
    private var reportedStartFailure = false

    init() {
        // Float, not Int16: the engine's mixer is happiest with the standard
        // format, and the conversion is a scaling multiply.
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                               sampleRate: Double(AudioSettings.sampleRate),
                               channels: AVAudioChannelCount(AudioSettings.channels),
                               interleaved: false)
        guard let format else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1
    }

    func play(_ samples: [Int16]) {
        queue.sync {
            guard !stopped, let format, !samples.isEmpty else { return }
            playLocked(samples, format: format)
        }
    }

    private func playLocked(_ samples: [Int16], format: AVAudioFormat) {
        if !started {
            do {
                try engine.start()
                reportedStartFailure = false
            } catch {
                if !reportedStartFailure {
                    NSLog("dz: could not start audio output: %@", String(describing: error))
                    reportedStartFailure = true
                }
                return
            }
            player.play()
            started = true
        }
        let frames = AVAudioFrameCount(samples.count / Int(AudioSettings.channels))
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = frames
        for index in 0..<samples.count {
            channels[index % Int(AudioSettings.channels)][index / Int(AudioSettings.channels)] =
                Float(samples[index]) / 32768
        }
        // A burst that arrives late is better dropped than played. Without a
        // bound, a stalled stream queues seconds of stale sound and resumes
        // into a queue that replays the past.
        queuedFrames += Int(frames)
        let generation = playbackGeneration
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped, self.playbackGeneration == generation else { return }
                self.queuedFrames -= Int(frames)
            }
        }
        if queuedFrames > Int(AudioSettings.sampleRate) * 2 / 5 {
            playbackGeneration &+= 1
            queuedFrames = 0
            player.stop()
            player.play()
        }
    }

    func stop() {
        // Serialize with play/playLocked and drain any playback already in
        // progress. Setting stopped on the same queue makes later play() calls
        // a no-op instead of restarting the engine after teardown.
        queue.sync {
            stopped = true
            playbackGeneration &+= 1
            player.stop()
            engine.stop()
            queuedFrames = 0
            started = false
            reportedStartFailure = false
        }
    }
}

/// Reads captured audio as interleaved stereo, without guessing at formats.
///
/// The previous version built an AVAudioFormat from the sample buffer's
/// description and copied into an AVAudioPCMBuffer sized from it. If the two
/// disagreed about interleaving or sample type, the copy wrote past the buffer.
/// This walks the audio buffer list that the sample buffer actually holds and
/// handles the layouts capture really produces.
enum AudioInput {
    static func samples(from sampleBuffer: CMSampleBuffer) -> [Int16]? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            return nil
        }
        // Resampling is not attempted: capture delivers what the display does,
        // and anything other than 48 kHz is declined rather than mangled.
        guard Int(asbd.mSampleRate) == Int(AudioSettings.sampleRate) else { return nil }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return nil }

        var listSize = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &listSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: nil) == noErr, listSize > 0 else { return nil }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize,
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: list,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &block) == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let channels = Int(AudioSettings.channels)
        var out = [Int16](repeating: 0, count: frames * channels)

        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let bits = Int(asbd.mBitsPerChannel)
        let sourceChannels = Int(asbd.mChannelsPerFrame)
        guard sourceChannels > 0 else { return nil }
        let bytesPerSample = bits / 8
        if isFloat {
            guard bits == 32 else { return nil }
        } else {
            guard bits == 16 || bits == 32,
                  asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 else { return nil }
        }
        func sample(_ data: UnsafeMutableRawPointer, _ index: Int) -> Float {
            if isFloat {
                return data.assumingMemoryBound(to: Float.self)[index]
            }
            if bits == 16 {
                return Float(data.assumingMemoryBound(to: Int16.self)[index]) / 32768
            }
            return Float(data.assumingMemoryBound(to: Int32.self)[index]) / 2_147_483_648
        }

        if isInterleaved {
            guard buffers.count > 0, let data = buffers[0].mData,
                  Int(buffers[0].mDataByteSize) >= frames * sourceChannels * bytesPerSample else { return nil }
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let index = frame * sourceChannels + min(channel, sourceChannels - 1)
                    let clamped = max(-1, min(1, sample(data, index)))
                    out[frame * channels + channel] = Int16(clamped * 32767)
                }
            }
        } else {
            var channelData: [UnsafeMutableRawPointer] = []
            for channel in 0..<channels {
                let sourceChannel = min(channel, sourceChannels - 1)
                guard sourceChannel < buffers.count, let data = buffers[sourceChannel].mData,
                      Int(buffers[sourceChannel].mDataByteSize) >= frames * bytesPerSample else { return nil }
                channelData.append(data)
            }
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let clamped = max(-1, min(1, sample(channelData[channel], frame)))
                    out[frame * channels + channel] = Int16(clamped * 32767)
                }
            }
        }
        return out
    }
}

// MARK: - the audio path

/// The audio path's own datagram format.
///
/// Audio used to ride the control stream, which is ordered, reliable, and shared
/// with the clipboard: one pasted screenshot is a twelve megabyte frame on that
/// stream, and a hundred audio frames a second queued behind it. This is the same
/// Opus payload on a socket of its own, with sixteen bytes of header in front of
/// it - a sequence number, the capture stamp, and the shard's place in its block.
///
/// A datagram holds one Opus frame. At these settings a 10 ms frame is about
/// 120 bytes, so nothing is fragmented and nothing waits behind anything.
///
/// A block ends one of two ways. It filled, and its parity leaves with the last
/// frame; or the stream went quiet mid-block, and a close marker says so - a
/// header with the block's real length and no shard. The second one is not
/// optional: a receiver holds frames until their block is finished, and a block
/// that is never finished holds the tail of a phrase until the buffer gives up
/// on it. Sixteen bytes is the whole cost, and it is sent whether or not the
/// block has parity, because the user with parity off is the one who needs it
/// most - with no parity there is nothing else to close with.
enum AudioWire {
    /// "dz", so a stray datagram on the port is dropped rather than parsed.
    static let magic: UInt16 = 0x647A
    static let version: UInt8 = 1
    /// magic(2) version(1) flags(1) sequence(2) frames(1) shard(1) stamp(8).
    static let headerSize = 16
    /// Frames of audio in one Reed-Solomon block.
    ///
    /// The block is the price parity charges: all of a block's parity leaves as
    /// the block closes, so the first frame of a block can be rebuilt no sooner
    /// than its last. Four 10 ms frames is a 40 ms span; the first frames wait
    /// for the block close (~30 ms), and parity is still a minimum one shard
    /// per block when FEC is on.
    static let blockFrames = 4
    /// A datagram no larger than this never depends on IP fragmentation. An Opus
    /// frame at even the profile's 512 kbit/s ceiling (640 B) fits.
    static let maxDatagram = 1_400
}

/// One datagram of the audio path: a fixed header, then one shard.
///
/// A shard is an Opus frame or a parity block. Parity sits at and above
/// `dataCount` in `shardIndex`, the way the video path marks its own, so a
/// receiver tells them apart without any extra negotiation.
struct AudioPacket: Equatable {
    struct Flags: OptionSet {
        let rawValue: UInt8
        static let parity = Flags(rawValue: 1 << 0)
        /// The block-closing marker: the block ends at `dataCount` frames and
        /// nothing more will follow. It carries no shard - a header and sixteen
        /// bytes on the wire - and it is sent whether or not the block has
        /// parity, because a block that is never closed is a receiver waiting
        /// for frames that were never encoded.
        static let end = Flags(rawValue: 1 << 1)
    }

    var flags: Flags = []
    /// Data: this frame's number. Parity and the close marker: the number of the
    /// block's first frame.
    var sequence: UInt16
    /// Frames of audio in the block. On a data datagram this is the block size
    /// and nothing more - the frame is sent before the sender knows whether the
    /// block will be filled - while the parity and the close marker carry the
    /// number the block really had, which is the one that decides when it is
    /// done.
    var dataCount: UInt8
    /// Data: 0 ..< dataCount. Parity: dataCount and up, one per parity shard.
    var shardIndex: UInt8
    /// The host's capture stamp for the block's first frame. Carried for the log
    /// and for the probe; like the video path's, nothing subtracts it from a
    /// local clock, because the two machines do not share one.
    var timestampMicros: UInt64
    /// Two bytes of length, then the shard.
    var payload: Data

    var isParity: Bool { flags.contains(.parity) }
    var isEnd: Bool { flags.contains(.end) }
    /// A datagram that carries a frame, as opposed to one that describes the
    /// block: only a data shard has a place of its own inside the block, and
    /// only a data shard's count can be an underestimate.
    var isData: Bool { !isParity && !isEnd }
    /// The sequence of the first frame this datagram protects.
    var blockBase: UInt16 { isData ? sequence &- UInt16(truncatingIfNeeded: shardIndex) : sequence }

    /// A shard with its own length in front of it.
    ///
    /// Reed-Solomon needs equal length blocks and Opus frames are variable rate,
    /// so a rebuilt shard comes back padded to the longest one in its block. The
    /// padding cannot simply be dropped: trailing zero bytes after a valid Opus
    /// packet are not padding to the codec - it reads the packet's length from
    /// the frames it declares - so a recovered frame has to say where it stops.
    /// Two bytes in front of every shard does that, and it is one byte a frame
    /// more than the four byte length prefix this path used to carry.
    static func shard(_ frame: Data) -> Data {
        var out = Data(capacity: 2 + frame.count)
        let length = UInt16(clamping: frame.count)
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(frame)
        return out
    }

    /// The frame inside a shard, without whatever Reed-Solomon padding followed.
    static func frame(in shard: Data) -> Data? {
        guard shard.count >= 2 else { return nil }
        let head = [UInt8](shard.prefix(2))
        let length = Int(UInt16(head[0]) << 8 | UInt16(head[1]))
        guard length > 0, shard.count >= 2 + length else { return nil }
        return Data(shard.dropFirst(2).prefix(length))
    }

    func encoded() -> Data {
        var out = Data(capacity: AudioWire.headerSize + payload.count)
        out.append(UInt8(truncatingIfNeeded: AudioWire.magic >> 8))
        out.append(UInt8(truncatingIfNeeded: AudioWire.magic))
        out.append(AudioWire.version)
        out.append(flags.rawValue)
        out.append(UInt8(truncatingIfNeeded: sequence >> 8))
        out.append(UInt8(truncatingIfNeeded: sequence))
        out.append(dataCount)
        out.append(shardIndex)
        for shift in [56, 48, 40, 32, 24, 16, 8, 0] {
            out.append(UInt8(truncatingIfNeeded: timestampMicros >> UInt64(shift)))
        }
        out.append(payload)
        return out
    }

    static func decode(_ datagram: Data) -> AudioPacket? {
        // A close marker is a header and nothing else, which is the one datagram
        // on this path that carries no payload.
        guard datagram.count >= AudioWire.headerSize, datagram.count <= AudioWire.maxDatagram else {
            return nil
        }
        let bytes = [UInt8](datagram)
        guard UInt16(bytes[0]) << 8 | UInt16(bytes[1]) == AudioWire.magic,
              bytes[2] == AudioWire.version else { return nil }
        let flags = Flags(rawValue: bytes[3])
        let sequence = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let dataCount = bytes[6]
        let shardIndex = bytes[7]
        var stamp: UInt64 = 0
        for index in 8..<16 { stamp = stamp << 8 | UInt64(bytes[index]) }
        guard dataCount > 0, Int(dataCount) <= AudioWire.blockFrames else { return nil }
        // A data shard sits below the frame count; parity and the close marker
        // sit at or above it.
        if flags.contains(.parity) || flags.contains(.end) {
            guard shardIndex >= dataCount else { return nil }
        } else {
            guard shardIndex < dataCount else { return nil }
        }
        let payload = Data(bytes[AudioWire.headerSize...])
        guard flags.contains(.end) || !payload.isEmpty else { return nil }
        return AudioPacket(flags: flags, sequence: sequence, dataCount: dataCount,
                           shardIndex: shardIndex, timestampMicros: stamp,
                           payload: payload)
    }
}

/// Host side: packs frames into blocks and appends the parity shards.
///
/// The ratio is not a setting. It is the same congestion controller that sizes
/// the video path's parity, fed by the same once-a-second report of what the
/// link lost: audio and video cross the same link, so the loss the controller
/// measured is the loss audio is about to see. The controller's answer is a
/// fraction, and a block of four turns it into shards - one shard from any loss
/// above zero, two at the 25% the fraction must exceed to ask for them. That is
/// the granularity of a small block, not a different policy.
final class AudioBlockEncoder {
    /// Two threads, and they do not wait for each other.
    ///
    /// Every frame is packed on the audio queue. A client disconnect resets this
    /// from the control queue, where an audio callback may already be half way
    /// through push(), and a block that was cut in half while being flushed
    /// crashed the process: driving those two threads produced
    /// "UnsafeMutablePointer.initialize overlapping range",
    /// "__DataStorage deallocated with non-zero retain count" and SIGSEGV on
    /// every run. The comment here used to say this is only ever touched on
    /// audioQueue and needs no lock, and reset() was not. So it has one, and
    /// every entry point takes it.
    private let lock = NSLock()
    private var shards: [Data] = []
    private var baseSequence: UInt16 = 0
    private var baseStamp: UInt64 = 0
    private var sequence: UInt16 = 0
    /// Frames that did not fit a datagram, and blocks whose parity did not.
    /// Neither can happen at the profile's own ceiling; both are counted rather
    /// than left to be discovered as a missing frame.
    private var overlongCount = 0

    var overlong: Int { lock.lock(); defer { lock.unlock() }; return overlongCount }

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return !shards.isEmpty }
    /// When the last frame was added, so a block left open by a quiet stream can
    /// be closed rather than held.
    var lastFrameMicros: UInt64 { lock.lock(); defer { lock.unlock() }; return lastFrameTime }

    private var lastFrameTime: UInt64 = 0

    func reset() {
        lock.lock(); defer { lock.unlock() }
        shards.removeAll()
        sequence = 0
        lastFrameTime = 0
    }

    /// Closes a half-filled block.
    ///
    /// A block of four assumes four frames arrive in a row, and over a UDP path
    /// that is true right up until the host goes quiet: the silence gate stops
    /// sending mid-block, and a block that waits for the next sound holds the
    /// tail of a phrase for as long as the silence lasts. So the parity shards
    /// of an interrupted block carry the number of frames it actually has,
    /// which makes the block finished as far as a receiver is concerned - the
    /// same field, read as "this is all there is" instead of "this is the
    /// maximum".
    func flush(timestampMicros: UInt64, parityOverhead: Double) -> [AudioPacket] {
        lock.lock(); defer { lock.unlock() }
        guard !shards.isEmpty else { return [] }
        let count = UInt8(shards.count)
        var out: [AudioPacket] = []
        // A block that was cut short still wants parity: it is as able to lose
        // a datagram as any other.
        let parity = FEC.parityCount(for: shards.count, overhead: parityOverhead)
        if parity > 0 {
            for (offset, block) in FEC.encode(data: shards, parity: parity).enumerated() {
                guard AudioWire.headerSize + block.count <= AudioWire.maxDatagram else {
                    overlongCount += 1
                    continue
                }
                out.append(AudioPacket(flags: .parity, sequence: baseSequence,
                                       dataCount: count,
                                       shardIndex: count &+ UInt8(offset),
                                       timestampMicros: baseStamp, payload: block))
            }
        }
        // The close, whatever the parity is. This datagram is what makes a cut
        // short block finishable: sixteen bytes that say how many frames it has
        // and that there will be no more. With parity on it is the second copy
        // of that fact, and the cheap one - when the parity is the datagram the
        // link drops, this is what stops the tail waiting 250 ms for frames that
        // were never encoded; with parity off it is the only copy, and without
        // it the close was inert for exactly the user who turned parity off.
        out.append(AudioPacket(flags: .end, sequence: baseSequence, dataCount: count,
                               shardIndex: count, timestampMicros: baseStamp,
                               payload: Data()))
        shards.removeAll(keepingCapacity: true)
        lastFrameTime = timestampMicros
        return out
    }

    /// The datagrams one frame produces: its own shard, and the block's parity
    /// when this frame closes a block.
    func push(_ frame: Data, timestampMicros: UInt64, parityOverhead: Double) -> [AudioPacket] {
        lock.lock(); defer { lock.unlock() }
        let shard = AudioPacket.shard(frame)
        guard AudioWire.headerSize + shard.count <= AudioWire.maxDatagram else {
            overlongCount += 1
            return []
        }
        if shards.isEmpty {
            baseSequence = sequence
            baseStamp = timestampMicros
        }
        var out = [AudioPacket(flags: [], sequence: sequence,
                               dataCount: UInt8(AudioWire.blockFrames),
                               shardIndex: UInt8(shards.count),
                               timestampMicros: timestampMicros, payload: shard)]
        shards.append(shard)
        sequence &+= 1
        lastFrameTime = timestampMicros
        guard shards.count == AudioWire.blockFrames else { return out }

        let parity = FEC.parityCount(for: shards.count, overhead: parityOverhead)
        if parity > 0 {
            for (offset, block) in FEC.encode(data: shards, parity: parity).enumerated() {
                guard AudioWire.headerSize + block.count <= AudioWire.maxDatagram else {
                    overlongCount += 1
                    continue
                }
                out.append(AudioPacket(flags: .parity, sequence: baseSequence,
                                       dataCount: UInt8(shards.count),
                                       shardIndex: UInt8(shards.count + offset),
                                       timestampMicros: baseStamp, payload: block))
            }
        }
        shards.removeAll(keepingCapacity: true)
        return out
    }
}

/// One-way audio sender: the host's own socket on the audio port.
///
/// Every method here is called from the audio queue and from nowhere else, so
/// the counters are lock-backed for the reader. What they say is limited on purpose: a
/// sendto only fails when the socket itself is broken. A filtered port accepts
/// every datagram and delivers none, so "delivered" is not a thing this end can
/// measure - that is what AudioLiveness is for.
final class AudioSender {
    private var fd: Int32 = -1
    private var to = sockaddr_in()
    /// Datagrams the socket took, and ones it refused. Written on the audio
    /// queue by send(), read on the stats queue by judgeAudioPath(); behind a
    /// lock so the liveness verdict is not a data race. The same lock owns fd
    /// and the sockaddr during send/close: the stats queue could close this
    /// sender while the audio queue was inside sendto, leaving it writing to a
    /// closed (and possibly reused) descriptor. sendto on this UDP socket is
    /// non-blocking in practice, so holding the lock across it is bounded.
    private var sentCount = 0
    private var failedCount = 0
    private let statLock = NSLock()
    var sent: Int { statLock.lock(); defer { statLock.unlock() }; return sentCount }
    var failed: Int { statLock.lock(); defer { statLock.unlock() }; return failedCount }

    init(host: String, port: UInt16) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw TransportError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // A hundred datagrams a second never fill this, but a paste on the
        // control stream must not be able to make the audio socket block either.
        var buffer: Int32 = 512 * 1024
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

    /// Hands one datagram to the kernel and says whether it took it whole.
    ///
    /// The answer used to be discarded here. It cannot see the failure this path
    /// actually has - dropped datagrams - but a socket that has gone away is
    /// worth counting rather than pretending.
    @discardableResult
    func send(_ packet: AudioPacket) -> Bool {
        let datagram = packet.encoded()
        statLock.lock(); defer { statLock.unlock() }
        guard fd >= 0 else { failedCount += 1; return false }
        var written = -1
        datagram.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var addr = to
            withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    written = sendto(fd, base, datagram.count, 0, sa,
                                     socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard written == datagram.count else { failedCount += 1; return false }
        sentCount += 1
        return true
    }

    func send(_ packets: [AudioPacket]) { for packet in packets { send(packet) } }

    func close() {
        statLock.lock(); defer { statLock.unlock() }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    deinit { close() }
}

/// Whether the audio path is delivering, judged from the one end that can see a
/// datagram arrive.
///
/// The host's socket being open proves only that the client bound a port. A
/// filtered UDP port accepts every datagram and delivers none - measured at 100
/// of 100 - so the host saw a working socket, the panel was told the fast path
/// was on, and the session was silent from the first second to the last. The
/// only counter that could have noticed lived on the client and nothing read it.
///
/// The client now reports its own audio totals once a second on the control
/// stream, which is a connection that is working by definition if the report
/// arrives at all. So the measurement both ends can make is: this host sent
/// audio in a window, and the client's total did not move. One such window is a
/// lost report or an overtaking datagram; two in a row, with frames still going
/// out, is a port that is not delivering.
struct AudioLiveness: Equatable {
    /// Windows of "sent, and nothing arrived" before the path is dead. One
    /// second each, so the user is silent for about two rather than for the
    /// session. Windows that measured nothing do not count towards it.
    static let deadAfter = 2

    /// Whether a report has ever shown this host's audio arriving.
    private(set) var confirmed = false
    /// Consecutive windows that carried audio and no arrival.
    private(set) var stalled = 0
    /// The path is dead: fall back to the control stream and stay there.
    private(set) var dead = false
    /// The client's total as of the previous report. Zero is a real reading and
    /// the baseline both: the host zeroes its own accumulator at the moment it
    /// opens the socket, so zero means "nothing has arrived since the socket
    /// opened" rather than "no report yet". Seeding this at -1 to mean "not
    /// seen" made the first window impossible to pass - a path that had sent
    /// audio and received a report like every other one still counted as a
    /// stall, because nothing can be larger than a number that does not exist.
    private var lastTotal: Int

    /// baseline is the client's cumulative total already observed on an earlier
    /// socket in this session. A mid-session capability renegotiation keeps
    /// that total, so restarting at zero made the first positive report look
    /// like growth and falsely confirmed a dead replacement socket.
    init(baseline: Int = 0) {
        lastTotal = max(0, baseline)
    }

    /// One window of the judge: the client's running total of datagrams it has
    /// received on its own socket, whether audio went out since the last look,
    /// and whether a report arrived at all. A quiet system sends nothing, which
    /// is why the window is keyed on sends rather than on time alone.
    ///
    /// A window with no report in it is not a verdict. The report travels on the
    /// control stream, which is not the path being judged, so a lost one says
    /// nothing about the audio port - and counting it as "sent, and nothing
    /// arrived" condemned a healthy socket the first time a report was late.
    mutating func observe(clientTotal: Int, sent: Bool, reported: Bool = true) {
        guard !dead else { return }
        guard reported else { return }
        let grew = clientTotal > lastTotal
        lastTotal = clientTotal
        if grew {
            confirmed = true
            stalled = 0
            return
        }
        guard sent else { return }
        stalled += 1
        if stalled >= Self.deadAfter { dead = true }
    }
}

/// One-way audio receiver: the client's socket on the audio port.
final class AudioReceiver {
    /// Guarded by `lock`: receive() holds it across recv, so close() waits for
    /// the in-flight recv to return (at most the receive timeout) instead of
    /// closing the fd under a blocked recv and risking fd reuse. scratch,
    /// appliedTimeout and malformed are owned by the same lock.
    private let lock = NSLock()
    private var fd: Int32 = -1
    // One byte larger than the maximum, so recv reports an oversized datagram
    // as more than maxDatagram instead of silently truncating it to a length
    // the decoder would accept.
    private var scratch = [UInt8](repeating: 0, count: AudioWire.maxDatagram + 1)
    private var appliedTimeout: TimeInterval = -1
    /// Datagrams the link dropped are invisible here; datagrams the port
    /// rejected are not, and a malformed one is counted rather than fatal.
    private var malformedCount = 0
    var malformed: Int { lock.lock(); defer { lock.unlock() }; return malformedCount }

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw TransportError.socket(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var buffer: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else {
            let error = errno
            Darwin.close(fd); fd = -1
            throw TransportError.bind(error)
        }
    }

    /// Blocks until a datagram arrives or the timeout expires.
    func receive(timeout: TimeInterval) -> AudioPacket? {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return nil }
        if timeout != appliedTimeout {
            var tv = timeval(tv_sec: Int(timeout),
                             tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            appliedTimeout = timeout
        }
        let count = recv(fd, &scratch, scratch.count, 0)
        guard count > 0 else { return nil }
        guard count <= AudioWire.maxDatagram else {
            malformedCount += 1
            return nil
        }
        let datagram = scratch.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: count) }
        guard let packet = AudioPacket.decode(datagram) else {
            malformedCount += 1
            return nil
        }
        return packet
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    deinit { close() }
}

/// What the playout buffer has done, for the log and for the gate.
struct AudioPlayoutStats: Equatable {
    var received = 0
    var delivered = 0
    var recovered = 0
    /// Frames the buffer had to give up on: it was waiting for one and the
    /// stream moved past it without it. This is the number that says what the
    /// path sounds like. A hole at the very end of a stream is not counted -
    /// nothing followed it, so nothing knows it was a hole and not the end.
    var underruns = 0
    /// Frames that arrived after they had been given up on.
    var late = 0
    var duplicates = 0
    var buffered = 0
    var blocks = 0
}

/// Receiver side: turns datagrams back into an ordered stream of Opus frames.
///
/// A datagram path reorders and loses where the control stream did not, so
/// frames are held until their block closes - the parity for a block leaves as
/// the block closes, which makes that the last moment a missing frame can still
/// be rebuilt - and then released in sequence order. A frame still missing after
/// that is counted as an underrun and stepped over, so one lost frame costs one
/// frame of sound rather than stalling the stream.
///
/// Two rules are what makes a block finishable at all, and both were missing:
/// the frame count on a DATA datagram is the block size, because the frame left
/// before the sender knew whether the block would be filled, so it may never
/// raise a count the parity or the close marker has already settled; and an
/// arrived parity or marker is final, because a data shard that overtook one
/// used to make a block that could never complete.
///
/// This is buffer certification, not a presentation policy: it holds frames
/// until they can be played in order, counts what never came, and hands frames
/// on immediately. When a frame should be *presented* is a separate decision and
/// is not taken here.
final class AudioPlayout {
    private struct Block {
        var data: [UInt8: Data] = [:]
        var parity: [UInt8: Data] = [:]
        var dataCount: UInt8
        /// Whether the count above is the block's real length rather than the
        /// block size a data datagram can only ever promise. Once the parity or
        /// the close marker has said how long the block is, that answer is
        /// final, and a data shard that arrives afterwards must not undo it.
        var closed = false
        var first: UInt64
    }

    private let lock = NSLock()
    private let maxAgeNanos: UInt64
    /// When true, a lost frame releases an empty marker in order so the
    /// decoder can run Opus packet-loss concealment before later frames are
    /// queued. Tests that inspect only decoded payloads leave this off.
    private let emitConcealmentMarkers: Bool
    /// Blocks held before the oldest is given up on. Eight is 320 ms of audio in
    /// flight, far past any reordering a link produces.
    private let maxBlocks = 8

    private var blocks: [Int64: Block] = [:]
    private var ready: [Int64: Data] = [:]
    private var readyBytes = 0
    private let maxReadyFrames = 256
    private let maxReadyBytes = 2 * 1024 * 1024
    private var nextSequence: Int64 = 0
    private var started = false
    /// Bases of blocks that have been closed (completed, expired or evicted).
    /// A shard for one of these is a straggler and must not reopen the block.
    /// This used to be one high-water mark (`closedThrough`), which dropped
    /// data for an older block still open when a newer block closed, and whose
    /// -1 sentinel also dropped the first block's mid-block data shards.
    /// Entries at or below `nextSequence` are pruned by advance().
    private var closedBases: Set<Int64> = []
    private var closedOrder: [Int64] = []
    private let maxClosedBases = 64
    /// Sixteen bits wrap every eleven minutes at a hundred frames a second, so
    /// the wire's sequence is unwrapped on arrival and everything after that
    /// compares one monotonic count.
    private var highest: Int64 = -1

    private var stat = AudioPlayoutStats()

    init(maxAgeSeconds: Double = 1.0, emitConcealmentMarkers: Bool = false) {
        maxAgeNanos = UInt64(max(0.05, maxAgeSeconds) * 1_000_000_000)
        self.emitConcealmentMarkers = emitConcealmentMarkers
    }

    var stats: AudioPlayoutStats {
        lock.lock(); defer { lock.unlock() }
        var out = stat
        out.buffered = ready.count
        out.blocks = blocks.count
        return out
    }

    /// Returns the frames that can now be played, in order.
    func ingest(_ packet: AudioPacket,
                now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        stat.received += 1
        let own = unwrap(packet.sequence)
        // A data shard names its own frame; the parity and the close marker name
        // the block's first frame, which is the same number either way once the
        // shard's place is subtracted from the sequence.
        let base = packet.isData ? own - Int64(packet.shardIndex) : own
        // Joining a stream already running: the first datagram seen is where this
        // side starts, at the BLOCK's first frame rather than at the frame that
        // happened to arrive first. Starting at the arrival threw away the rest
        // of a block joined mid-way - 40 ms of the first phrase, with every
        // shard in hand - which is what close()'s sequence < nextSequence test
        // then did to them.
        if !started {
            started = true
            nextSequence = base
        }
        // A data shard for a frame already handed on or a block already closed
        // is late. Parity and the close marker for a closed block are ignored
        // without opening a block for something that has already finished.
        let closed = base < nextSequence || closedBases.contains(base)
        if packet.isData, closed {
            stat.late += 1
            return advance()
        }
        if !packet.isData, closed {
            return advance()
        }
        var block = blocks[base] ?? Block(dataCount: packet.dataCount, first: now)
        if packet.isData {
            if block.data[packet.shardIndex] != nil {
                stat.duplicates += 1
                return advance()
            }
            block.data[packet.shardIndex] = packet.payload
            // An upper bound from this path and no more: the frame went out
            // before the sender knew whether the block would be filled. Only the
            // parity and the close marker carry the real length.
            if !block.closed { block.dataCount = max(block.dataCount, packet.dataCount) }
        } else {
            if packet.isParity {
                if let existing = block.parity[packet.shardIndex] {
                    if existing != packet.payload { stat.duplicates += 1 }
                } else {
                    block.parity[packet.shardIndex] = packet.payload
                }
            }
            // Parity and the close marker both say how many frames the block
            // really has, and the first one is final. A later duplicate must
            // not shrink or expand an already-final block or rewrite its
            // parity equations.
            if block.closed {
                if packet.dataCount != block.dataCount { stat.duplicates += 1 }
            } else {
                block.dataCount = packet.dataCount
                block.closed = true
            }
        }
        blocks[base] = block

        // A block that can be completed is completed now. Older blocks are not
        // closed just because a newer one finished: a reordered link can
        // deliver a newer block before an older block's parity, and closing the
        // older block here discarded frames its parity could still rebuild.
        // Let it complete or expire on its own.
        if complete(base, block) {
            close(base)
        } else if blocks.count > maxBlocks {
            if let oldest = blocks.keys.min() { close(oldest) }
        }
        // Older blocks are no longer closed just because a newer one finished,
        // so expire them here as well as on receive timeouts: a steady stream
        // never times out, and an incomplete block would otherwise hold the
        // ordered queue and its bytes for ever.
        expireLocked(now: now)
        return advance()
    }

    /// Gives up on blocks that have waited longer than the buffer allows, and on
    /// the frame being waited for behind them.
    func expire(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        expireLocked(now: now)
        return advance()
    }

    /// Closes blocks older than the buffer allows. Caller holds the lock.
    private func expireLocked(now: UInt64) {
        let stale = blocks.filter { now &- $0.value.first > maxAgeNanos }.keys.sorted()
        for base in stale { close(base) }
    }

    private func complete(_ base: Int64, _ block: Block) -> Bool {
        let missing = (0..<Int(block.dataCount)).filter { block.data[UInt8($0)] == nil }
        if missing.isEmpty { return true }
        return missing.count <= block.parity.count
    }

    /// Rebuilds what it can, hands the block's frames to the ordered queue, and
    /// forgets the block.
    private func close(_ base: Int64) {
        guard let block = blocks.removeValue(forKey: base) else { return }
        if closedBases.insert(base).inserted {
            closedOrder.append(base)
            if closedOrder.count > maxClosedBases {
                closedBases.remove(closedOrder.removeFirst())
            }
        }
        var shards: [UInt8: Data] = block.data
        let missing = (0..<block.dataCount).filter { shards[$0] == nil }
        if !missing.isEmpty, !block.parity.isEmpty {
            var known: [Int: Data] = [:]
            for (index, shard) in block.data { known[Int(index)] = shard }
            var parity: [Int: Data] = [:]
            for (index, shard) in block.parity { parity[Int(index) - Int(block.dataCount)] = shard }
            if missing.count <= parity.count,
               let rebuilt = try? FEC.decode(received: known, dataCount: Int(block.dataCount),
                                             parity: parity) {
                for index in missing { shards[index] = rebuilt[Int(index)] }
                stat.recovered += missing.count
            }
        }
        for index in 0..<block.dataCount {
            let sequence = base + Int64(index)
            guard let shard = shards[index], let frame = AudioPacket.frame(in: shard) else { continue }
            if started, sequence < nextSequence {
                stat.late += 1
                continue
            }
            if ready[sequence] == nil {
                if ready.count >= maxReadyFrames || readyBytes + frame.count > maxReadyBytes {
                    if let farthest = ready.keys.max() {
                        if let dropped = ready.removeValue(forKey: farthest) {
                            readyBytes -= dropped.count
                        }
                    }
                }
                ready[sequence] = frame
                readyBytes += frame.count
            }
        }
    }

    /// Releases everything that is now in order.
    private func advance() -> [Data] {
        var out: [Data] = []
        guard started else { return out }
        while true {
            if let frame = ready.removeValue(forKey: nextSequence) {
                readyBytes -= frame.count
                stat.delivered += 1
                out.append(frame)
                nextSequence += 1
                continue
            }
            // Nothing is in order. If a block still pending could deliver the
            // frame being waited for, wait for it; if nothing can, it is lost.
            guard !ready.isEmpty, !pending(nextSequence) else { break }
            // Before anything has played, a hole is where this stream started
            // rather than a frame that was lost: the first datagram of a session
            // lands in the middle of a block by definition, and calling its
            // earlier frames losses would report every connect as damage.
            if stat.delivered == 0 {
                if let nearest = nextDeliverableSequence(), nearest > nextSequence {
                    nextSequence = nearest
                } else {
                    nextSequence += 1
                }
                continue
            }
            let nearest = nextDeliverableSequence() ?? nextSequence + 1
            let gap = max(1, Int(min(nearest - nextSequence, Int64(Int32.max))))
            if gap > 16 {
                // A wild sequence jump must not synthesize a concealment frame
                // for every missing number. Skip the hole and count it once.
                stat.underruns += gap
                nextSequence = nearest
                continue
            }
            stat.underruns += 1
            if emitConcealmentMarkers { out.append(Data()) }
            nextSequence += 1
        }
        // A closed block at or below nextSequence is rejected by the
        // nextSequence test from now on; drop its marker so this set stays
        // bounded by the reordering window.
        if !closedBases.isEmpty {
            closedBases = Set(closedBases.filter { $0 >= nextSequence })
            closedOrder.removeAll { !closedBases.contains($0) }
        }
        return out
    }

    private func nextDeliverableSequence() -> Int64? {
        var next: Int64?
        for key in ready.keys where key > nextSequence {
            next = min(next ?? key, key)
        }
        for base in blocks.keys where base > nextSequence {
            next = min(next ?? base, base)
        }
        return next
    }

    /// Whether any block still in hand holds, or can rebuild, this sequence.
    private func pending(_ sequence: Int64) -> Bool {
        for (base, block) in blocks {
            if sequence >= base, sequence < base + Int64(block.dataCount) { return true }
        }
        return false
    }

    private func unwrap(_ sequence: UInt16) -> Int64 {
        guard highest >= 0 else {
            highest = Int64(sequence)
            return highest
        }
        let delta = Int64(Int16(truncatingIfNeeded: sequence &- UInt16(truncatingIfNeeded: highest)))
        let value = highest + delta
        if value > highest { highest = value }
        return value
    }
}
