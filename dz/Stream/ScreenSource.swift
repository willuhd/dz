//
//  ScreenSource.swift
//  dz
//
//  Continuous screen capture for the host side.
//
//  Captures a display as bi-planar video-range 4:2:0, which is half the bytes
//  of BGRA and converts to the planar I420 the encoder wants in one GPU pass.
//  Frames arrive on a private queue and are handed straight to the caller; the
//  queue is deliberately shallow, because a deep one buys smoothness by
//  spending latency, and latency is the thing we have least of.
//

import Foundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import AVFoundation

enum CaptureError: Error, CustomStringConvertible {
    case noDisplay
    case notAuthorized
    case stream(String)

    var description: String {
        switch self {
        case .noDisplay: return "no display to capture"
        case .notAuthorized: return "Screen Recording permission is not granted"
        case .stream(let m): return "capture stream failed: \(m)"
        }
    }
}

final class ScreenSource: NSObject, SCStreamOutput {
    /// Called once per captured frame, on the capture queue.
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// Called once per capture error, so the host can surface it in the UI.
    var onError: ((Error) -> Void)?
    /// Called with each block of captured system audio.
    var onAudio: ((AVAudioPCMBuffer) -> Void)?

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "dz.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "dz.capture.audio", qos: .userInteractive)
    private let settings: StreamSettings
    private let displayID: CGDirectDisplayID

    init(settings: StreamSettings, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        self.settings = settings
        self.displayID = displayID
        super.init()
    }

    /// Starts capture. Throws rather than prompting: the caller decides when to
    /// ask the user for Screen Recording.
    func start() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureError.notAuthorized }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.stream(error.localizedDescription)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID })
                ?? content.displays.first else {
            throw CaptureError.noDisplay
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        // Capture at the size we stream, so nothing is rescaled twice.
        config.width = settings.width
        config.height = settings.height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = false
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.captureResolution = .best
        config.queueDepth = 3
        // Pin the cadence instead of accepting whatever the display does.
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.frameRate))

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try? stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try await stream.startCapture()
        } catch {
            throw CaptureError.stream(error.localizedDescription)
        }
        self.stream = stream
    }

    func stop() {
        let running = stream
        stream = nil
        guard let running else { return }
        Task { try? await running.stopCapture() }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .audio {
            guard sampleBuffer.isValid, let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
            onAudio?(pcm)
            return
        }
        guard type == .screen, sampleBuffer.isValid else { return }
        // .idle means the screen did not change; sending it again would spend
        // bits on a picture the client already has.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: raw),
           status != .complete {
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(buffer)
    }

    /// The capture layer hands over a CMSampleBuffer holding an audio buffer
    /// list; this copies it into something the encoder can read.
    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            return nil
        }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let format = AVAudioFormat(streamDescription: withUnsafePointer(to: asbd) { $0 }) else {
            return nil
        }
        // The encoder wants one fixed format, so anything captured is converted
        // to 48 kHz stereo float here rather than downstream.
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(AudioSettings.sampleRate),
                                         channels: AVAudioChannelCount(AudioSettings.channels),
                                         interleaved: false) else { return nil }
        guard let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        source.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0,
                                                           frameCount: Int32(frames),
                                                           into: source.mutableAudioBufferList) == noErr else {
            return nil
        }
        if format.sampleRate == target.sampleRate, format.channelCount == target.channelCount,
           format.commonFormat == .pcmFormatFloat32, !format.isInterleaved {
            return source
        }
        guard let converter = AVAudioConverter(from: format, to: target) else { return nil }
        let ratio = target.sampleRate / format.sampleRate
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            status.pointee = .haveData
            return source
        }
        return error == nil ? converted : nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
