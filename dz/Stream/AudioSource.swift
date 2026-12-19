//
//  AudioSource.swift
//  dz
//
//  System audio capture, on its own capture stream.
//
//  Audio cannot ride the video stream. Turning audio on changes how that stream
//  delivers pictures: the idle suppression that stops a still screen from being
//  encoded sixty times a second stops applying, and the host burns two cores
//  encoding a picture that has not changed. A separate stream keeps the video
//  stream behaving exactly as it does with audio off.
//

import Foundation
import CoreMedia
import ScreenCaptureKit

final class AudioSource: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Called with each captured block of audio.
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onError: ((Error) -> Void)?

    private var stream: SCStream?
    /// start() awaits ScreenCaptureKit twice before it can publish its stream.
    /// stop() used to see nil during that window and return, then start resumed
    /// and installed a live capture nobody owned. A generation makes a stopped
    /// start retire the stream it created instead.
    private let stateLock = NSLock()
    private var generation: UInt64 = 0
    private let queue = DispatchQueue(label: "dz.audio.capture", qos: .userInteractive)
    private let displayID: CGDirectDisplayID

    init(displayID: CGDirectDisplayID = CGMainDisplayID()) {
        self.displayID = displayID
        super.init()
    }

    func start() async throws {
        stateLock.lock(); generation &+= 1; let mine = generation; stateLock.unlock()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }
        let config = SCStreamConfiguration()
        // Audio only: no screen output is added below, so nothing is encoded
        // here and the video stream keeps its own cadence.
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(AudioSettings.sampleRate)
        config.channelCount = Int(AudioSettings.channels)

        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await stream.startCapture()
        stateLock.lock()
        let stillWanted = generation == mine
        if stillWanted { self.stream = stream }
        stateLock.unlock()
        guard stillWanted else {
            // stop() happened while startCapture was in flight. Retire the
            // stream this call created; do not publish it to the session.
            try? await stream.stopCapture()
            return
        }
    }

    func stop() {
        stateLock.lock()
        generation &+= 1
        let running = stream
        stream = nil
        stateLock.unlock()
        guard let running else { return }
        Task { try? await running.stopCapture() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        // A retired stream can deliver buffered samples while stopCapture is
        // still in flight. Only the currently published stream may feed the
        // session; otherwise old audio can enter a new client's AudioPipe.
        stateLock.lock(); let current = self.stream === stream; stateLock.unlock()
        guard current else { return }
        onAudio?(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.lock(); let current = self.stream === stream; stateLock.unlock()
        guard current else { return }
        onError?(error)
    }
}
