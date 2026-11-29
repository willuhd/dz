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

    init() throws {
        var error: Int32 = 0
        // Restricted low delay is the mode meant for this: no lookahead, which
        // is the whole point of an audio path that sits next to a video one.
        encoder = opus_encoder_create(AudioSettings.sampleRate, AudioSettings.channels,
                                      OPUS_APPLICATION_RESTRICTED_LOWDELAY, &error)
        guard error == OPUS_OK, let created = encoder else { throw AudioError.encoder(error) }
        dz_opus_tune(created)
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

    init() throws {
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

    init() throws { encoder = try OpusEncoder() }

    /// Returns one packet for every complete 20 ms frame that is now available.
    func push(_ samples: [Int16]) -> [Data] {
        pending.append(contentsOf: samples)
        let perFrame = frameSamples * Int(AudioSettings.channels)
        var packets: [Data] = []
        while pending.count >= perFrame {
            let frame = Array(pending.prefix(perFrame))
            pending.removeFirst(perFrame)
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

    init() {
        format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                               sampleRate: Double(AudioSettings.sampleRate),
                               channels: AVAudioChannelCount(AudioSettings.channels),
                               interleaved: true)
        guard let format else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1
    }

    func play(_ samples: [Int16]) {
        guard let format, !samples.isEmpty else { return }
        if !started {
            do { try engine.start() } catch {
                NSLog("dz: could not start audio output: %@", String(describing: error))
                return
            }
            player.play()
            started = true
        }
        let frames = AVAudioFrameCount(samples.count / Int(AudioSettings.channels))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.int16ChannelData else { return }
        buffer.frameLength = frames
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channel[0].update(from: base, count: samples.count)
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    func stop() {
        player.stop()
        engine.stop()
        started = false
    }
}

/// Converts captured audio to the fixed format Opus wants.
enum AudioInput {
    /// The PCM the encoder needs, from any buffer the capture layer hands over.
    static func samples(from buffer: AVAudioPCMBuffer) -> [Int16]? {
        guard let source = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return nil }
        var out = [Int16](repeating: 0, count: frames * Int(AudioSettings.channels))
        for frame in 0..<frames {
            for channel in 0..<Int(AudioSettings.channels) {
                let value = source[min(channel, channels - 1)][frame]
                let clamped = max(-1, min(1, value))
                out[frame * Int(AudioSettings.channels) + channel] = Int16(clamped * 32767)
            }
        }
        return out
    }
}
