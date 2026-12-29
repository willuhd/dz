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

enum CaptureError: Error, CustomStringConvertible {
    /// The display asked for is not in the shareable content: it is gone, or it
    /// belongs to a session that was configured before it went away.
    ///
    /// This used to be a silent fall back to "whichever display came first",
    /// which shares a screen nobody chose and looks like a wrong picture rather
    /// than a missing one.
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

/// When a capture stream that stopped is worth starting again.
///
/// A stream stops for reasons that heal - a display was woken, a WindowServer
/// hiccup, a session that lost its surface - and for reasons that do not: a
/// permission taken away or a display unplugged. Nothing on this side can tell
/// them apart before trying, so it tries on a doubling delay and then stops,
/// leaving the reason on the session's state. What it must never do is what it
/// did before: log a line and leave the session looking configured while
/// nothing captures.
enum CaptureRecovery {
    /// Attempts made before a stream that will not start is reported and left
    /// alone. Six is a minute and a quarter on the delays below - long enough
    /// to ride out a display wake, short enough that a revoked permission does
    /// not retry for ever.
    static let maxAttempts = 6

    /// The wait before attempt `attempt` (1-based): 0.25, 0.5, 1, 2, 4, 4.
    static func delay(after attempt: Int) -> TimeInterval {
        guard attempt > 1 else { return 0.25 }
        return min(4, 0.25 * pow(2, Double(attempt - 1)))
    }

    /// Whether another attempt is worth making after `attempt` consecutive
    /// failures.
    static func retries(after attempt: Int) -> Bool { attempt < maxAttempts }
}

final class ScreenSource: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Called once per captured frame, on the capture queue.
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// Called once per capture error, so the host can surface it in the UI.
    var onError: ((Error) -> Void)?

    private var stream: SCStream?
    /// The configuration the running stream was built with, so a cursor
    /// visibility change can be applied without rebuilding capture.
    private var configuration: SCStreamConfiguration?
    /// The last complete picture, so the host can encode a heartbeat on a
    /// still screen even when ScreenCaptureKit sends only idle frames.
    private var lastFrame: CVPixelBuffer?
    /// When any sample (including an idle one) last arrived. A static screen
    /// is not a stalled capture stream.
    private var lastActivityAt = Date()
    private var cursorUpdate: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var stopped = false
    /// Whether the host cursor is included in captured frames. Off in free
    /// mode so the client's local cursor is the only pointer; on in locked
    /// mode so the host's pointer is what the client sees.
    private var showsCursor = false
    /// Guards `stream`, `configuration` and `showsCursor`: capture is started
    /// and stopped from the session's encode queue and cleared from
    /// ScreenCaptureKit's own delegate queue when a stream dies, and those are
    /// two threads.
    private let streamLock = NSLock()
    private let queue = DispatchQueue(label: "dz.capture", qos: .userInteractive)
    private let settings: StreamSettings
    /// The display this source captures. Fixed for the life of the object: a
    /// different display is a different source, because the filter, the size
    /// and the cadence all come from it.
    private let displayID: CGDirectDisplayID

    init(settings: StreamSettings, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        self.settings = settings
        self.displayID = displayID
        super.init()
    }

    var capturingDisplay: CGDirectDisplayID { displayID }

    /// The newest complete picture, for the host's heartbeat.
    func latestFrame() -> CVPixelBuffer? {
        streamLock.lock(); defer { streamLock.unlock() }
        return lastFrame
    }

    /// How long since any sample arrived, idle included.
    func activityAge() -> TimeInterval {
        streamLock.lock(); defer { streamLock.unlock() }
        return Date().timeIntervalSince(lastActivityAt)
    }

    /// Takes the stream out of the way and returns it, so exactly one caller
    /// can stop a given stream however many of them ask.
    private func takeStream() -> SCStream? {
        streamLock.lock(); defer { streamLock.unlock() }
        let running = stream
        stream = nil
        configuration = nil
        return running
    }

    /// Shows or hides the host cursor in the captured picture. Safe before
    /// capture starts and while it is running.
    func setShowsCursor(_ show: Bool) {
        streamLock.lock()
        showsCursor = show
        let running = stream
        let previous = cursorUpdate
        var nextConfig: SCStreamConfiguration?
        if let base = configuration {
            let config = (base.copy() as? SCStreamConfiguration) ?? base
            config.showsCursor = show
            configuration = config
            nextConfig = config
        }
        let update: Task<Void, Never>? = if let running, let config = nextConfig {
            Task {
                _ = await previous?.value
                try? await running.updateConfiguration(config)
            }
        } else {
            nil
        }
        cursorUpdate = update
        streamLock.unlock()
    }

    /// The display's refresh rate, or 60 when it cannot be read.
    static func refreshRate(for displayID: CGDirectDisplayID) -> Int {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return 60 }
        let rate = mode.refreshRate
        guard rate > 1, rate < 500 else { return 60 }
        return Int(rate.rounded())
    }

    /// Starts capture. Throws rather than prompting: the caller decides when to
    /// ask the user for Screen Recording.
    ///
    /// Safe to call again after a stream stopped: the previous one is retired
    /// first, so a restart cannot leave two streams on one source fighting over
    /// the same callback.
    func start() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureError.notAuthorized }
        streamLock.lock()
        if stopped { streamLock.unlock(); return }
        generation &+= 1
        let mine = generation
        streamLock.unlock()
        // A stream that is still up would keep delivering to the same handler
        // and be leaked when the new one replaced it. Its stop is awaited here
        // rather than fired and forgotten, because the new stream is about to
        // take its place.
        if let previous = takeStream() {
            try? await previous.stopCapture()
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.stream(error.localizedDescription)
        }
        streamLock.lock()
        let stillWanted = !stopped && generation == mine
        streamLock.unlock()
        guard stillWanted else { return }
        // The display that was asked for, or nothing. Falling back to the first
        // display in the list shares a different screen than the one chosen and
        // the picture is the only place that shows it.
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.noDisplay
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        // Capture at the size we stream, so nothing is rescaled twice.
        config.width = settings.width
        config.height = settings.height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.captureResolution = .best
        config.queueDepth = 3
        // The capture cadence is capped at what the display can actually show.
        // Asking for more made ScreenCaptureKit deliver duplicated frames at
        // the requested rate, so a 240 setting spun the capture pipeline four
        // times faster than the panel and burned power producing copies of a
        // picture that had not changed.
        let refresh = display.displayID == 0 ? 60 : Self.refreshRate(for: display.displayID)
        let cadence = max(1, min(settings.frameRate, refresh))
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(cadence))

        // The delegate is this object: with nil, ScreenCaptureKit has nobody to
        // tell when it stops, so a revoked permission or a sleeping display
        // looked exactly like a static screen.
        // SCStream copies its configuration at init; setting showsCursor
        // afterwards left the default (true) in force, so the host cursor was
        // captured in free mode while the client drew its own.
        config.showsCursor = showsCursor
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            throw CaptureError.stream(error.localizedDescription)
        }
        // Published before the start is awaited, so a stop that arrives while
        // the stream is coming up retires this one rather than nothing.
        streamLock.lock()
        let stillWantedAtPublish = !stopped && generation == mine
        if stillWantedAtPublish {
            configuration = config
            self.stream = stream
            lastActivityAt = Date()
        }
        streamLock.unlock()
        guard stillWantedAtPublish else {
            try? await stream.stopCapture()
            return
        }
        do {
            try await stream.startCapture()
        } catch {
            streamLock.lock()
            if self.stream === stream {
                self.stream = nil
                self.configuration = nil
            }
            let aborted = stopped || generation != mine
            streamLock.unlock()
            if aborted { return }
            throw CaptureError.stream(error.localizedDescription)
        }
        streamLock.lock()
        let stillCurrent = !stopped && generation == mine && self.stream === stream
        if !stillCurrent, self.stream === stream {
            self.stream = nil
            self.configuration = nil
        }
        streamLock.unlock()
        guard stillCurrent else {
            try? await stream.stopCapture()
            return
        }
    }

    func stop() {
        streamLock.lock()
        generation &+= 1
        stopped = true
        let running = stream
        stream = nil
        configuration = nil
        lastFrame = nil
        streamLock.unlock()
        guard let running else { return }
        Task { try? await running.stopCapture() }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        streamLock.lock()
        let current = self.stream
        if current === stream { lastActivityAt = Date() }
        streamLock.unlock()
        guard current === stream else { return }
        // .idle means the screen did not change; sending it again would spend
        // bits on a picture the client already has. The host's heartbeat timer
        // still needs the last complete picture, so keep it here.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: raw),
           status != .complete {
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        streamLock.lock()
        if self.stream === stream { lastFrame = buffer }
        streamLock.unlock()
        onFrame?(buffer)
    }

    /// A stream stopped by itself: a revoked permission, a display that went
    /// away, a WindowServer hiccup.
    ///
    /// The stream is retired before anything is reported, so the owner can start
    /// this source again; and a callback from a stream that was already retired
    /// (our own stop, or a rebuild that replaced it) is ignored rather than
    /// reported as a failure of the stream that is running now.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        streamLock.lock()
        let current = self.stream
        if current === stream {
            self.stream = nil
            self.configuration = nil
        }
        streamLock.unlock()
        guard current === stream else { return }
        onError?(error)
    }
}
