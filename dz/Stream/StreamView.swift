//
//  StreamView.swift
//  dz
//
//  Draws decoded frames with AVFoundation's native sample-buffer video layer.
//  Each decoded/converted BGRA CVPixelBuffer is wrapped, zero-copy, in a ready
//  CMSampleBuffer with the DisplayImmediately attachment and enqueued on the
//  layer's sample-buffer renderer. The layer presents it in sync with the
//  display; there is no app-owned drawable, command buffer, shader or texture
//  cache in this path.
//
//  The stream is 8-bit SDR BGRA end to end. AVSampleBufferDisplayLayer is a
//  CALayer, so it is pinned explicitly to standard dynamic range: on macOS 26
//  its default preferredDynamicRange is high, which is not what an SDR desktop
//  stream wants. No EDR/HDR metadata is attached to the layer or its buffers.
//
//  AVSampleBufferDisplayLayer has no per-frame "presented" callback. Its
//  readyForDisplay notification only marks readiness for the first frame; for
//  the counters, an accepted enqueue is treated as presented with best-effort
//  timestamps in FrameTrace. Session's decoder-side slot still counts frames
//  coalesced before they reach this view, exactly as before.
//

import Cocoa
import AVFoundation
import CoreMedia
import CoreVideo

/// One frame's clock.
///
/// Every stamp is this Mac's own uptime in microseconds. A frame's present time
/// used to come from the Metal drawable; the native sample-buffer layer has no
/// per-frame presentation callback, so `presented` here is a best-effort stamp
/// taken when the layer accepted the sample buffer. Nothing here decides when a
/// frame is shown; it records the path it took.
struct FrameTrace {
    /// Matches a decode with the present that followed it. Never zero once set.
    var seq: UInt64 = 0
    /// The whole frame was released to the decoder: the datagram that
    /// completed it had just arrived.
    var arrival: UInt64 = 0
    /// Decode and the BGRA convert had both finished.
    var decodeEnd: UInt64 = 0
    /// Queued for the main thread. Stamped on the receive thread, so the
    /// difference from `mainRan` is the main thread's backlog, not its work.
    var dispatch: UInt64 = 0
    /// The main thread picked the frame up.
    var mainRan: UInt64 = 0
    /// Rendering this frame began: building its sample buffer.
    var drawStart: UInt64 = 0
    /// The ready CMSampleBuffer was handed to the sample-buffer renderer.
    var handed: UInt64 = 0
    /// Best-effort present stamp: when the native layer accepted the buffer.
    /// Zero for a frame that never reached the layer.
    var presented: UInt64 = 0
    /// A newer frame took this one's place before it reached the layer.
    var coalesced = false
    /// Whether `display` was entered on the main thread. The session hands
    /// frames over through the main queue. Measured per frame rather than
    /// assumed, because it is what keeps the hand-off free of a second hop.
    var displayOnMain = false
}

final class StreamView: NSView {
    /// The view's backing layer, an AVSampleBufferDisplayLayer. Video is drawn
    /// only by the native layer; the status line is a CATextLayer sublayer.
    private var videoLayer: AVSampleBufferDisplayLayer?
    /// Latest accepted picture. Kept so the layer can be shown again after the
    /// compositor discards its output, without counting a new present.
    private var currentFrame: CVPixelBuffer?
    /// A frame handed over from a non-main thread, waiting for the main thread.
    /// Only one waits: a newer one replaces it and the older is reported as
    /// superseded, so a decode queue can never build an unbounded backlog here.
    private var pendingFrame: (buffer: CVPixelBuffer, trace: FrameTrace)?
    private var pendingTrace: FrameTrace?
    private var drainScheduled = false
    /// Frames the layer accepted for presentation. The native layer gives no
    /// per-frame callback, so this counts accepted enqueues: the closest
    /// available measure of frames handed to the display.
    private var presentedFrames = 0
    /// Frames handed over from a background thread and replaced before the
    /// main thread could enqueue them.
    private var supersededFrames = 0
    private var statusText = "Waiting for frames..."
    private var statusLayer: CATextLayer?
    private var framesSeen = 0
    private var frameAspect: Double = 16.0 / 9.0
    private var lastFrameWidth = 0
    private var lastFrameHeight = 0
    /// While a stream is changing geometry, the renderer refuses pictures of
    /// any other size. The old-resolution picture is flushed from the native
    /// layer at the same moment, so an in-flight buffer cannot be drawn
    /// stretched or flash between shapes.
    private var expectedFrameSize: (width: Int, height: Int)?
    private var geometrySwitchPending = false
    /// Show the status line even though frames have been drawn.
    private var statusForced = false
    /// Set by teardown. Any frame still in flight is dropped rather than
    /// dispatched onto a view that is going away.
    private var tornDown = false
    /// Counts visits to the layer's enqueue path, so a headless check can tell
    /// whether frames reached the native renderer.
    private(set) var drawCount = 0
    private(set) var presentCount = 0
    private var lastLayerErrorDescription: String?
    private let stateLock = NSLock()

    /// A frame's completed clock. With the native sample-buffer layer there is
    /// no per-frame display callback, so this is called when the layer accepts
    /// the sample buffer, on the thread that enqueued it.
    var onPresented: ((FrameTrace) -> Void)?
    /// A frame that was handed over on a background thread and never reached
    /// the layer, because a newer one took its place.
    var onSuperseded: ((FrameTrace) -> Void)?
    /// The decoded picture changed its pixel dimensions. The handler is asked
    /// to fit the window to the new shape. Its answer is kept in the signature
    /// for existing callers, but the native layer does not draw on a resize, so
    /// the new frame is always enqueued here afterwards.
    var onStreamSizeChange: ((NSSize) -> Bool)?

    /// The two counters above, for a reader that is not the main thread.
    var presentedCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return presentedFrames
    }
    var supersededCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return supersededFrames
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // The backing layer is a video layer managed by AVFoundation; AppKit
        // must never try to draw ordinary view contents into it.
        layerContentsRedrawPolicy = .never
    }

    /// The stream is 8-bit SDR BGRA end to end. Pin the native layer to standard
    /// dynamic range on every API macOS offers. macOS 26 defaults CALayers to
    /// `preferredDynamicRange == .high`; leaving that alone lets the compositor
    /// treat the video as HDR-capable and raise SDR white/headroom on an HDR
    /// panel. There is no EDR metadata to set on AVSampleBufferDisplayLayer;
    /// the BGRA sample buffers carry none either.
    static func pinToSDR(_ layer: CALayer) {
        layer.wantsExtendedDynamicRangeContent = false
        if #available(macOS 26.0, *) {
            layer.preferredDynamicRange = .standard
            layer.contentsHeadroom = 0
        }
    }

    private static func configureVideoLayer(_ layer: AVSampleBufferDisplayLayer) {
        layer.isOpaque = true
        layer.backgroundColor = CGColor.black
        // Letterbox inside the view exactly as the old viewport did; pointer
        // coordinates are mapped through pictureRect using the same aspect.
        layer.videoGravity = .resizeAspect
        pinToSDR(layer)
    }

    override func makeBackingLayer() -> CALayer {
        let layer = AVSampleBufferDisplayLayer()
        Self.configureVideoLayer(layer)
        return layer
    }

    private func setupIfNeeded() {
        guard !tornDown, statusLayer == nil else { return }
        guard let backing = (videoLayer ?? (layer as? AVSampleBufferDisplayLayer)) else { return }
        videoLayer = backing
        Self.configureVideoLayer(backing)

        let text = CATextLayer()
        text.fontSize = 13
        text.alignmentMode = .center
        text.foregroundColor = NSColor.white.withAlphaComponent(0.75).cgColor
        text.contentsScale = 2
        Self.pinToSDR(text)
        backing.addSublayer(text)
        statusLayer = text

        updateLayerGeometry()
        updateStatusLayer()
    }

    /// Stops the native renderer and releases what the view owns while the
    /// window is still alive. Called on the main thread before the window goes
    /// away; dropping a live sample-buffer layer with samples in flight is what
    /// this ordering avoids.
    func prepareForTeardown() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.prepareForTeardown() }
            return
        }
        tornDown = true
        NotificationCenter.default.removeObserver(self)
        removeInputTap()
        removeKeyFallback()
        // Never leave the pointer hidden behind us.
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        onInput = nil
        onLocalShortcut = nil
        stateLock.lock()
        currentFrame = nil
        pendingFrame = nil
        pendingTrace = nil
        drainScheduled = false
        framesSeen = 0
        stateLock.unlock()

        if let backing = videoLayer ?? (layer as? AVSampleBufferDisplayLayer) {
            let renderer = backing.sampleBufferRenderer
            if renderer.status != .unknown {
                renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
        videoLayer = nil
        statusLayer?.removeFromSuperlayer()
        statusLayer = nil
        lastLayerErrorDescription = nil
    }

    /// What to show before the first frame, so a viewer knows what stage it is
    /// at rather than staring at black.
    func setStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusText = text
            self.statusForced = !text.isEmpty
            self.updateStatusLayer()
        }
    }

    private func updateStatusLayer() {
        guard let statusLayer else { return }
        let show = framesSeen == 0 || statusForced
        statusLayer.isHidden = !show
        guard show else { return }
        let scale = window?.backingScaleFactor ?? 2
        statusLayer.contentsScale = scale
        statusLayer.string = statusText
        statusLayer.frame = CGRect(x: 0, y: (bounds.height - 20) / 2,
                                   width: bounds.width, height: 20)
    }

    /// The native layer's contents scale follows the display it is on. Its
    /// bounds are the view's bounds, maintained by AppKit; the video gravity
    /// handles any letterboxing inside them.
    private func updateLayerGeometry() {
        guard let backing = videoLayer ?? (layer as? AVSampleBufferDisplayLayer) else { return }
        let scale = window?.backingScaleFactor ?? 2
        if backing.contentsScale != scale {
            backing.contentsScale = scale
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerGeometry()
        updateStatusLayer()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerGeometry()
        updateStatusLayer()
    }

    /// Coming back on screen shows the newest frame again if the compositor
    /// discarded the layer's output while it was hidden. Normally the native
    /// layer keeps its image and this does nothing.
    @objc private func windowOcclusionChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.window else { return }
        if window.occlusionState.contains(.visible) { recoverDisplayIfNeeded() }
    }

    private func recoverDisplayIfNeeded() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.recoverDisplayIfNeeded() }
            return
        }
        guard !tornDown, let backing = videoLayer ?? (layer as? AVSampleBufferDisplayLayer), !backing.isHidden else { return }
        let renderer = backing.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
        var ready = renderer.status == .rendering
        if #available(macOS 14.4, *) { ready = backing.isReadyForDisplay }
        guard !ready else { return }
        guard let frame = currentFrame, let sample = Self.makeSampleBuffer(from: frame) else { return }
        drawCount += 1
        renderer.enqueue(sample)
        if renderer.status != .failed { presentCount += 1 }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// Announce the geometry the host is switching to. Called on every host
    /// state; only a changed target clears the picture and arms the gate. The
    /// native layer is flushed with its displayed image removed, so the old
    /// resolution cannot remain stretched across the switch.
    func expectGeometry(width: Int, height: Int) {
        let apply = { [weak self] in
            guard let self, !self.tornDown else { return }
            self.stateLock.lock()
            let changed = self.expectedFrameSize?.width != width || self.expectedFrameSize?.height != height
            if changed {
                self.expectedFrameSize = (width, height)
                self.geometrySwitchPending = true
                self.currentFrame = nil
                self.pendingFrame = nil
                self.pendingTrace = nil
                self.lastFrameWidth = 0
                self.lastFrameHeight = 0
            }
            self.stateLock.unlock()
            if changed {
                self.clearDisplayedPicture()
                self.setStatus("Switching to " + String(width) + " × " + String(height) + "…")
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func clearDisplayedPicture() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.clearDisplayedPicture() }
            return
        }
        guard let backing = videoLayer ?? (layer as? AVSampleBufferDisplayLayer) else { return }
        let renderer = backing.sampleBufferRenderer
        if renderer.status != .unknown {
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
        // Keep the old decoded image from being recomposited in the bars while
        // the window and layer change format. The next accepted frame of the
        // new geometry reveals the layer again immediately before enqueue.
        backing.isHidden = true
    }

    /// Hands a decoded frame to the display. Safe to call from the decode queue.
    func display(_ buffer: CVPixelBuffer, trace: FrameTrace = FrameTrace()) {
        guard !tornDown else { return }
        var trace = trace
        trace.displayOnMain = Thread.isMainThread
        if Thread.isMainThread {
            deliverOnMain(buffer, trace: trace)
        } else {
            acceptFromBackground(buffer, trace: trace)
        }
    }

    /// One waiting slot for a frame that arrived off the main thread. A newer
    /// frame replaces the waiting one, which is reported as superseded; only a
    /// single main-thread drain is kept scheduled.
    private func acceptFromBackground(_ buffer: CVPixelBuffer, trace: FrameTrace) {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        var replaced: FrameTrace?
        var schedule = false
        stateLock.lock()
        if tornDown {
            stateLock.unlock()
            return
        }
        if let target = expectedFrameSize, target.width != w || target.height != h {
            stateLock.unlock()
            return
        }
        if let waiting = pendingTrace {
            supersededFrames += 1
            replaced = waiting
        }
        pendingFrame = (buffer, trace)
        pendingTrace = trace
        if !drainScheduled {
            drainScheduled = true
            schedule = true
        }
        stateLock.unlock()
        if let replaced { onSuperseded?(replaced) }
        if schedule {
            DispatchQueue.main.async { [weak self] in self?.drainPendingFrame() }
        }
    }

    private func drainPendingFrame() {
        stateLock.lock()
        let pending = pendingFrame
        pendingFrame = nil
        drainScheduled = false
        if let pending, pendingTrace?.seq == pending.trace.seq { pendingTrace = nil }
        stateLock.unlock()
        guard let pending else { return }
        deliverOnMain(pending.buffer, trace: pending.trace)
    }

    /// Wraps a BGRA IOSurface-backed pixel buffer in a ready CMSampleBuffer and
    /// marks it DisplayImmediately. No HDR/EDR metadata is attached.
    static func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            NSLog("dz: native renderer expects BGRA pixel buffers")
            return nil
        }
        var format: CMVideoFormatDescription?
        var status = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                                  imageBuffer: pixelBuffer,
                                                                  formatDescriptionOut: &format)
        guard status == noErr, let format else {
            NSLog("dz: could not describe the BGRA frame for display (%d)", status)
            return nil
        }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: .invalid,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                          imageBuffer: pixelBuffer,
                                                          formatDescription: format,
                                                          sampleTiming: &timing,
                                                          sampleBufferOut: &sample)
        guard status == noErr, let sample else {
            NSLog("dz: could not wrap the BGRA frame as a sample buffer (%d)", status)
            return nil
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0,
              let raw = CFArrayGetValueAtIndex(attachments, 0) else {
            NSLog("dz: could not attach display-immediately to the sample buffer")
            return nil
        }
        let dictionary = Unmanaged<CFMutableDictionary>
            .fromOpaque(UnsafeMutableRawPointer(mutating: raw)).takeUnretainedValue()
        CFDictionarySetValue(dictionary,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }

    private static func clockMicros() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1000
    }

    /// The real draw: update the view's picture state on the main thread, wrap
    /// the pixel buffer as a ready sample buffer and enqueue it on the native
    /// layer's renderer. Mirrors the decoder's hand-off; no extra queue hop.
    private func deliverOnMain(_ buffer: CVPixelBuffer, trace incoming: FrameTrace) {
        setupIfNeeded()
        guard let backing = videoLayer ?? (layer as? AVSampleBufferDisplayLayer), !tornDown else { return }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        var replaced: FrameTrace?
        var frameSizeChanged = false
        var hideStatus = false
        stateLock.lock()
        guard !tornDown else {
            stateLock.unlock()
            return
        }
        if let target = expectedFrameSize, target.width != w || target.height != h {
            // Old-shape packets already on the wire and stale blocks are common
            // during a switch. They must not reach the layer.
            stateLock.unlock()
            return
        }
        if geometrySwitchPending { geometrySwitchPending = false }
        // A frame waiting from a background caller is about to be replaced by
        // this newer main-thread frame.
        if pendingFrame != nil {
            if let waiting = pendingTrace {
                supersededFrames += 1
                replaced = waiting
            }
            pendingFrame = nil
            pendingTrace = nil
        }
        currentFrame = buffer
        if w > 0, h > 0 { frameAspect = Double(w) / Double(h) }
        if w > 0, h > 0, w != lastFrameWidth || h != lastFrameHeight {
            lastFrameWidth = w
            lastFrameHeight = h
            frameSizeChanged = true
        }
        framesSeen += 1
        let first = framesSeen == 1
        if first || statusForced { hideStatus = true }
        stateLock.unlock()
        if let replaced { onSuperseded?(replaced) }
        // When the picture's shape changes the window follows the frame. The
        // native layer does not draw on resize, so the frame is still enqueued
        // below regardless of what the handler answers.
        if frameSizeChanged, let onStreamSizeChange {
            _ = onStreamSizeChange(NSSize(width: w, height: h))
        }
        guard !tornDown else { return }
        let drawStart = Self.clockMicros()
        guard let sample = Self.makeSampleBuffer(from: buffer) else { return }
        let renderer = backing.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
        backing.isHidden = false
        // Reassert SDR on every enqueue. Entering a fullscreen Space or receiving
        // a new format can make AVFoundation revisit dynamic-range defaults; the
        // layer must stay standard for the entire session, not only at creation.
        Self.pinToSDR(backing)
        backing.isHidden = false
        drawCount += 1
        var done = incoming
        done.drawStart = drawStart
        done.handed = Self.clockMicros()
        renderer.enqueue(sample)
        if renderer.status == .failed {
            let description = renderer.error.map { String(describing: $0) } ?? "unknown error"
            if description != lastLayerErrorDescription {
                NSLog("dz: sample buffer layer could not render: %@", description)
                lastLayerErrorDescription = description
            }
            return
        }
        lastLayerErrorDescription = nil
        presentCount += 1
        done.presented = Self.clockMicros()
        stateLock.lock()
        presentedFrames += 1
        stateLock.unlock()
        if hideStatus {
            statusForced = false
            statusLayer?.isHidden = true
        }
        onPresented?(done)
    }

    // MARK: - Input

    /// Everything the user does in this view, for the client to ship to the host.
    var onInput: ((InputEvent) -> Void)?

    /// Locked confines and hides the cursor for games; free is ordinary desktop use.
    var pointerCapture: PointerCapture = .free {
        didSet { applyPointerCapture() }
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        setupIfNeeded()
        updateLayerGeometry()
        updateStatusLayer()
        recoverDisplayIfNeeded()
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero,
                                           options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }
        applyPointerCapture()
        installInputTap()
        installKeyFallback()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowOcclusionChanged(_:)),
                                                   name: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window)
        }
    }

    private var inputTap: InputTap?
    /// Control-Option chords handled on this Mac instead of the host.
    var onLocalShortcut: ((UInt16) -> Bool)?

    /// Captures every key and gesture before the local system can act on it.
    /// Without this the client's own Spotlight opens on Command-Space and the
    /// client's own desktop changes on Control-arrow.
    private func installInputTap() {
        guard inputTap == nil else { return }
        let tap = InputTap.shared
        tap.shouldCapture = { [weak self] in
            guard let self else { return false }
            return self.window?.isKeyWindow == true
        }
        tap.onEvent = { [weak self] event in self?.onInput?(event) }
        tap.onLocalShortcut = { [weak self] code in self?.onLocalShortcut?(code) ?? false }
        if tap.start() {
            inputTap = tap
            InputTapStatus.shared.update(installed: true, reason: nil)
        } else {
            // Without the tap, keys still work through the view, but anything
            // the system handles itself (Command-Space, the Fn modifier, a
            // three finger swipe) never reaches us. Saying so is the difference
            // between a bug report and a permission prompt.
            let trusted = AXIsProcessTrusted()
            InputTapStatus.shared.update(installed: false,
                                         reason: trusted
                                            ? "the event tap could not be created"
                                            : "Accessibility is not granted to this app")
            NSLog("dz: input tap unavailable (%@); system shortcuts stay local",
                  InputTapStatus.shared.reason ?? "")
        }
    }

    /// Captures keys at the application level when the session tap is not
    /// available.
    ///
    /// A local monitor cannot take a gesture away from the window server, but
    /// it does run before the application acts on a key, which is enough to
    /// swallow Command-Space and the Fn modifier and forward them. Without this
    /// the fallback path only carried ordinary typing.
    private var keyFallback: Any?

    private func installKeyFallback() {
        guard keyFallback == nil, inputTap == nil else { return }
        keyFallback = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true else { return event }
            if event.type == .keyDown,
               event.modifierFlags.contains(.control), event.modifierFlags.contains(.option) {
                if event.keyCode == 3 { _ = self.onLocalShortcut?(3); return nil }
                if event.keyCode == 15 { _ = self.onLocalShortcut?(15); return nil }
            }
            let kind: InputEvent.Kind = event.type == .keyDown ? .keyDown
                : (event.type == .keyUp ? .keyUp : .flagsChanged)
            var out = InputEvent(kind: kind)
            out.code = event.keyCode
            out.flags = self.cgFlags(event.modifierFlags)
            out.isRepeat = event.isARepeat
            out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
            InputLog.capture(out)
            self.onInput?(out)
            return nil
        }
    }

    private func removeKeyFallback() {
        if let keyFallback { NSEvent.removeMonitor(keyFallback) }
        keyFallback = nil
    }

    private func removeInputTap() {
        inputTap?.stop()
        inputTap = nil
    }

    private func applyPointerCapture() {
        switch pointerCapture {
        case .locked:
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
        case .free:
            CGAssociateMouseAndMouseCursorPosition(1)
            // Unhide is counted; a hide left over from an earlier state would
            // otherwise keep the pointer invisible after unlocking.
            NSCursor.unhide()
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    /// Where the picture actually sits inside the view.
    ///
    /// A stream whose shape differs from the window is letterboxed, so the
    /// picture no longer fills the view and a pointer position has to be mapped
    /// into the picture rather than into the view, or clicks land offset from
    /// where the pointer appears to be.
    var pictureRect: CGRect {
        guard bounds.width > 1, bounds.height > 1, frameAspect.isFinite, frameAspect > 0.01 else {
            return bounds
        }
        let viewAspect = bounds.width / bounds.height
        if abs(viewAspect - frameAspect) < 0.001 { return bounds }
        if viewAspect > frameAspect {
            let width = bounds.height * frameAspect
            return CGRect(x: (bounds.width - width) / 2, y: 0, width: width, height: bounds.height)
        }
        let height = bounds.width / frameAspect
        return CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    /// The same rect in the units the render pass understands.
    ///
    /// The triangle covers the drawable, so the viewport is what decides the
    /// picture's shape: aimed at `pictureRect`, the frame is drawn at the
    /// stream's aspect and the clear colour is left around it. Fullscreen
    /// therefore letterboxes instead of stretching the picture away from the
    /// pointer, which is mapped through the same rect.
    private func pictureViewport(drawableSize: CGSize) -> MTLViewport {
        let rect = pictureRect
        let scale = Double(drawableSize.width) / Double(max(bounds.width, 1))
        func pixels(_ value: CGFloat) -> Double { (Double(value) * scale).rounded() }
        return MTLViewport(originX: pixels(rect.minX), originY: pixels(rect.minY),
                           width: max(1, pixels(rect.width)), height: max(1, pixels(rect.height)),
                           znear: 0, zfar: 1)
    }

    /// Position in the session, normalised 0...1 across the picture.
    private func normalized(_ point: NSPoint) -> (Double, Double) {
        let picture = pictureRect
        guard picture.width > 0, picture.height > 0 else { return (0, 0) }
        let x = (point.x - picture.minX) / picture.width
        let y = (point.y - picture.minY) / picture.height
        return (min(max(Double(x), 0), 1), min(max(Double(y), 0), 1))
    }

    /// NSEvent carries Fn as .function; CGEvent calls it maskSecondaryFn. This
    /// mapping is the thing the game-streaming protocols have no slot for.
    private func cgFlags(_ flags: NSEvent.ModifierFlags) -> UInt64 {
        var out: CGEventFlags = []
        if flags.contains(.shift) { out.insert(.maskShift) }
        if flags.contains(.control) { out.insert(.maskControl) }
        if flags.contains(.option) { out.insert(.maskAlternate) }
        if flags.contains(.command) { out.insert(.maskCommand) }
        if flags.contains(.function) { out.insert(.maskSecondaryFn) }
        if flags.contains(.capsLock) { out.insert(.maskAlphaShift) }
        return out.rawValue
    }

    private func keyEvent(_ kind: InputEvent.Kind, _ event: NSEvent) -> InputEvent {
        var out = InputEvent(kind: kind)
        out.code = event.keyCode
        out.flags = cgFlags(event.modifierFlags)
        out.isRepeat = event.isARepeat
        if kind != .flagsChanged {
        }
        out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
        return out
    }

    /// NSEvent and CGEvent number their scroll phases differently, so they are
    /// translated rather than passed through. Passing through works for began
    /// and then quietly breaks momentum.
    private func scrollPhase(_ phase: NSEvent.Phase) -> UInt8 {
        if phase.contains(.began) { return 1 }
        if phase.contains(.changed) { return 2 }
        if phase.contains(.ended) { return 4 }
        if phase.contains(.cancelled) { return 8 }
        if phase.contains(.mayBegin) { return 128 }
        return 0
    }

    private func momentumPhase(_ phase: NSEvent.Phase) -> UInt8 {
        if phase.contains(.began) { return 1 }
        if phase.contains(.changed) { return 2 }
        if phase.contains(.ended) { return 3 }
        return 0
    }

    private func mouseEvent(_ kind: InputEvent.Kind, _ event: NSEvent, button: UInt16 = 0) -> InputEvent {
        var out = InputEvent(kind: kind)
        out.code = button
        out.flags = cgFlags(event.modifierFlags)
        let (x, y) = normalized(convert(event.locationInWindow, from: nil))
        out.x = x
        out.y = y
        if pointerCapture == .locked {
            out.dx = Double(event.deltaX)
            out.dy = Double(event.deltaY)
        }
        out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
        return out
    }

    override func keyDown(with event: NSEvent) { onInput?(keyEvent(.keyDown, event)) }
    override func keyUp(with event: NSEvent) { onInput?(keyEvent(.keyUp, event)) }
    override func flagsChanged(with event: NSEvent) { onInput?(keyEvent(.flagsChanged, event)) }

    override func mouseMoved(with event: NSEvent) { onInput?(mouseEvent(.mouseMove, event)) }
    override func mouseDragged(with event: NSEvent) { onInput?(mouseEvent(.mouseDrag, event)) }
    override func mouseDown(with event: NSEvent) { onInput?(mouseEvent(.mouseDown, event)) }
    override func mouseUp(with event: NSEvent) { onInput?(mouseEvent(.mouseUp, event)) }
    override func rightMouseDown(with event: NSEvent) { onInput?(mouseEvent(.mouseDown, event, button: 1)) }
    override func rightMouseUp(with event: NSEvent) { onInput?(mouseEvent(.mouseUp, event, button: 1)) }
    override func otherMouseDown(with event: NSEvent) { onInput?(mouseEvent(.mouseDown, event, button: 2)) }
    override func otherMouseUp(with event: NSEvent) { onInput?(mouseEvent(.mouseUp, event, button: 2)) }

    override func scrollWheel(with event: NSEvent) {
        var out = mouseEvent(.scroll, event)
        out.dx = Double(event.scrollingDeltaX)
        out.dy = Double(event.scrollingDeltaY)
        out.continuous = event.hasPreciseScrollingDeltas
        out.phase = scrollPhase(event.phase)
        out.momentumPhase = momentumPhase(event.momentumPhase)
        onInput?(out)
    }

    override func magnify(with event: NSEvent) {
        var out = InputEvent(kind: .magnify)
        out.magnification = Double(event.magnification)
        // Without a phase the host posts an unphased zoom, which every
        // application ignores: NSEvent and CGSGesturePhase number their phases
        // differently, so this has to be translated rather than copied.
        out.phase = scrollPhase(event.phase)
        out.flags = cgFlags(event.modifierFlags)
        out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
        InputLog.capture(out)
        onInput?(out)
    }

}
