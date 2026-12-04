//
//  Audio.swift
//  dz
//
//  Opus audio, the same codec Moonlight and Sunshine carry.
//
//  Ten to twenty millisecond frames at 48 kHz stereo, which is what a voice
//  rate codec is good at and what every one of those tools settled on. The
//  frames ride the control channel rather than UDP: they are small, they are
//  useless if late, and the channel is already ordered and reliable.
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
    /// 20 ms at 48 kHz.
    static let frameSamples = 960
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

    init(bitrate: Int = AudioSettings.bitrate) throws {
        var error: Int32 = 0
        decoder = opus_decoder_create(AudioSettings.sampleRate, AudioSettings.channels, &error)
        guard error == OPUS_OK, decoder != nil else { throw AudioError.decoder(error) }
        samples = [Int16](repeating: 0, count: Int(AudioSettings.frameSamples) * Int(AudioSettings.channels))
    }

    func decode(_ packet: Data) throws -> [Int16] {
        guard let decoder else { throw AudioError.decoder(OPUS_BAD_ARG) }
        let decoded = packet.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return opus_decode(decoder, base, Int32(packet.count), &samples,
                               Int32(AudioSettings.frameSamples), 0)
        }
        guard decoded > 0 else { throw AudioError.decoder(decoded) }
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
    /// phrase is not cut off. Frames are 20 ms.
    private static let silenceHold = 25
    private var quietFrames = 0
    private var sending = true

    init(bitrate: Int) throws { encoder = try OpusEncoder(bitrate: bitrate) }

    /// Returns one packet for every complete 20 ms frame that is now available.
    ///
    /// ScreenCaptureKit delivers audio continuously whether or not anything is
    /// playing, so silence would otherwise be encoded and carried at fifty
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
        if pending.count > perFrame * 20 { pending.removeAll() }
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
            guard let format, !samples.isEmpty else { return }
            playLocked(samples, format: format)
        }
    }

    private func playLocked(_ samples: [Int16], format: AVAudioFormat) {
        if !started {
            do { try engine.start() } catch {
                NSLog("dz: could not start audio output: %@", String(describing: error))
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
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.queuedFrames -= Int(frames)
            }
        }
        if queuedFrames > Int(AudioSettings.frameSamples) * 20 {
            queuedFrames = 0
            player.stop()
            player.play()
        }
    }

    func stop() {
        player.stop()
        engine.stop()
        queue.sync {
            queuedFrames = 0
        }
        started = false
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

        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0

        for frame in 0..<frames {
            for channel in 0..<channels {
                var value: Float = 0
                if isInterleaved {
                    guard buffers.count > 0, let data = buffers[0].mData else { continue }
                    let sourceChannels = max(1, Int(asbd.mChannelsPerFrame))
                    let index = frame * sourceChannels + min(channel, sourceChannels - 1)
                    if isFloat {
                        let pointer = data.assumingMemoryBound(to: Float.self)
                        value = pointer[index]
                    } else {
                        let pointer = data.assumingMemoryBound(to: Int16.self)
                        value = Float(pointer[index]) / 32768
                    }
                } else {
                    guard channel < buffers.count, let data = buffers[channel].mData else { continue }
                    if isFloat {
                        let pointer = data.assumingMemoryBound(to: Float.self)
                        value = pointer[frame]
                    } else {
                        let pointer = data.assumingMemoryBound(to: Int16.self)
                        value = Float(pointer[frame]) / 32768
                    }
                }
                let clamped = max(-1, min(1, value))
                out[frame * channels + channel] = Int16(clamped * 32767)
            }
        }
        return out
    }
}
