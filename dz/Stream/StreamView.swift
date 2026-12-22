//
//  StreamView.swift
//  dz
//
//  Draws decoded frames. The decoder's buffer is wrapped as a Metal texture
//  through a texture cache, so the picture is uploaded rather than copied, and
//  the frame is presented from the next drawable.
//
//  Rendering is driven explicitly, from the frame, the resize and the status
//  change. AppKit never calls draw for a view whose backing layer is a
//  CAMetalLayer, so a render path that lived there would simply never run.
//
//  The shader is compiled at runtime rather than from a .metal file: it is a
//  dozen lines and this keeps the target free of another build setting. A
//  failure to compile or to build the pipeline is logged rather than swallowed.
//

import Cocoa
import Metal
import MetalKit
import CoreVideo

/// One frame's clock.
///
/// Every stamp is this Mac's own uptime in microseconds, and
/// `drawable.presentedTime` is reported on that same mach clock, so these
/// numbers subtract from each other with no second origin anywhere - the
/// mistake commit 3fa586d deleted from the control channel. Nothing here
/// decides when a frame is shown; it records when it was.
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
    /// `renderNow` began. The difference from `mainRan` is the hop this frame
    /// paid between "on the main thread" and "being drawn".
    var drawStart: UInt64 = 0
    /// `present` was called on a drawable.
    var handed: UInt64 = 0
    /// What the display itself says, from `drawable.presentedTime`. Zero until
    /// the layer presents the frame, and zero for a frame that never got there.
    var presented: UInt64 = 0
    /// A newer frame took this one's place and it never reached the layer.
    var coalesced = false
    /// Whether `display` was entered on the main thread. It is: the decode loop
    /// hands over through the main queue. Measured per frame rather than
    /// assumed, because it is what makes a second main-queue hop inside
    /// `display` a re-queue of work that is already there.
    var displayOnMain = false
}

final class StreamView: NSView {
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var metalLayer: CAMetalLayer?
    /// Direct-to-Display scanout of an opaque Metal layer in native fullscreen
    /// can engage an EDR-capable panel's headroom on Intel macOS 15 even when
    /// the layer is SDR. Marking the layer non-opaque forces WindowServer to
    /// composite it instead of scanning it straight to the display.
    private var fullScreenCompositing = false
    private var pipeline: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private var currentFrame: CVPixelBuffer?
    /// The clock that came with `currentFrame`, cleared as soon as the frame is
    /// handed to the layer so a later redraw of the same picture is not counted
    /// as another present.
    private var currentTrace: FrameTrace?
    /// Handed over and not drawn yet. A newer frame replacing it means this one
    /// was decoded, converted and never shown.
    private var pendingTrace: FrameTrace?
    /// Frames the layer says it presented, counted from the display's own
    /// callback: the only event that proves a frame reached the display.
    /// `presentCount` above counts the call into the layer instead, which also
    /// counts a frame that was handed over at a moment nothing was composited.
    private var presentedFrames = 0
    /// Frames handed over and then replaced before they were drawn.
    private var supersededFrames = 0
    private var statusText = "Waiting for frames..."
    private var statusLayer: CATextLayer?
    private var framesSeen = 0
    private var frameAspect: Double = 16.0 / 9.0
    private var lastFrameWidth = 0
    private var lastFrameHeight = 0
    /// While a stream is changing geometry, the renderer refuses pictures of
    /// any other size. The last valid picture stays on screen until the first
    /// picture of the announced shape arrives; it is never drawn into the new
    /// shape's drawable. The gate itself is updated synchronously under
    /// `stateLock`, so a main-thread hand-off cannot race a deferred update.
    private var expectedFrameSize: (width: Int, height: Int)?
    /// Show the status line even though frames have been drawn.
    private var statusForced = false
    /// Set by teardown. Any frame still in flight is dropped rather than
    /// dispatched onto a view that is going away.
    private var tornDown = false
    /// Counts draw calls, so a headless check can tell whether AppKit ever
    /// asked us to render.
    private(set) var drawCount = 0
    private(set) var presentCount = 0
    private let stateLock = NSLock()

    /// A frame's completed clock, on whatever thread the layer reports the
    /// present: the moment the display put it on screen, on the same clock the
    /// frame arrived on.
    var onPresented: ((FrameTrace) -> Void)?
    /// A frame that was handed over and never drawn, because a newer one took
    /// its place.
    var onSuperseded: ((FrameTrace) -> Void)?
    /// The decoded picture changed its pixel dimensions. The handler is asked
    /// to fit the window to the new shape and answers whether it resized the
    /// view; when it did, the resize has already drawn the new frame. This is
    /// what makes the window follow the picture the host is actually sending,
    /// not only the size the host last reported in its state message.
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
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        super.init(frame: frame)
        wantsLayer = true
    }

    /// Everything Metal is built here rather than in init.
    ///
    /// A view outside a window has no backing layer yet, so configuring in
    /// init silently did nothing: no pipeline, no texture cache, no drawable,
    /// and a window that stayed blank while input on the same view worked.
    /// The view's backing layer is the Metal layer. This is the arrangement
    /// that drew correctly, so it is kept rather than replaced with a sublayer.
    /// This stream is 8-bit SDR AV1 end to end. Pin the presentation layer to
    /// SDR sRGB so the window cannot ask the compositor for EDR headroom just
    /// because the client display happens to be HDR-capable. dz sends no HDR
    /// metadata and has no tone-mapping path; EDR here is never picture content.
    private static let sdrColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    /// State the SDR contract on every layer that presents this stream.
    ///
    /// The stream is 8-bit SDR. Standard dynamic range keeps Core Animation
    /// from expanding the drawable to display headroom; automatic tone mapping
    /// lets the compositor map SDR white down to the display's SDR white when
    /// the system engages EDR for a fullscreen presentation. Headroom is a
    /// multiple of SDR white, so 1.0 is SDR-only and 0 means "untagged" (not
    /// zero headroom). Metal reads colourspace/EDR metadata when a drawable is
    /// requested, so renderNow calls this before every nextDrawable().
    ///
    /// The private Core Animation EDR controls are the final clamp: public
    /// preferredDynamicRange/contentsHeadroom describe the content as SDR, but
    /// WindowServer can still treat a fullscreen CAMetalLayer as EDR-capable.
    /// Setting contentsEDRStrength to 0 and toneMapToStandardDynamicRange to
    /// true keeps the layer out of EDR even when the display has headroom.
    /// They are SPI, so each setter is guarded by responds(to:).
    @discardableResult
    static func pinToSDR(_ layer: CALayer) -> Bool {
        var changed = false
        if layer.wantsExtendedDynamicRangeContent {
            layer.wantsExtendedDynamicRangeContent = false
            changed = true
        }
        if #available(macOS 15.0, *) {
            if layer.toneMapMode != .automatic {
                layer.toneMapMode = .automatic
                changed = true
            }
        }
        if #available(macOS 26.0, *) {
            if layer.preferredDynamicRange != .standard {
                layer.preferredDynamicRange = .standard
                changed = true
            }
            if layer.contentsHeadroom != 1 {
                layer.contentsHeadroom = 1
                changed = true
            }
        }
        if let metal = layer as? CAMetalLayer {
            let current = metal.colorspace?.name as String?
            let wanted = Self.sdrColorSpace?.name as String?
            if current != wanted {
                metal.colorspace = Self.sdrColorSpace
                changed = true
            }
            if metal.edrMetadata != nil {
                metal.edrMetadata = nil
                changed = true
            }
        }
        if clampEDR(layer) { changed = true }
        return changed
    }

    /// Private Core Animation EDR controls. Each selector is checked before
    /// use so an OS that lacks one is left alone.
    private static func clampEDR(_ layer: CALayer) -> Bool {
        var changed = false
        func set(_ key: String, _ value: Any, current: Any?) {
            let setter = "set" + key.prefix(1).uppercased() + String(key.dropFirst()) + ":"
            guard layer.responds(to: NSSelectorFromString(setter)) else { return }
            if let current = current as? NSNumber, let value = value as? NSNumber, current.isEqual(value) { return }
            layer.setValue(value, forKey: key)
            changed = true
        }
        let strength = layer.responds(to: NSSelectorFromString("contentsEDRStrength"))
            ? layer.value(forKey: "contentsEDRStrength") : nil
        set("contentsEDRStrength", 0.0, current: strength)
        let tone = layer.responds(to: NSSelectorFromString("toneMapToStandardDynamicRange"))
            ? layer.value(forKey: "toneMapToStandardDynamicRange") : nil
        set("toneMapToStandardDynamicRange", true, current: tone)
        let contentsMax = layer.responds(to: NSSelectorFromString("contentsMaximumDesiredEDR"))
            ? layer.value(forKey: "contentsMaximumDesiredEDR") : nil
        set("contentsMaximumDesiredEDR", 1.0, current: contentsMax)
        let displayMax = layer.responds(to: NSSelectorFromString("displayMaximumDesiredEDR"))
            ? layer.value(forKey: "displayMaximumDesiredEDR") : nil
        set("displayMaximumDesiredEDR", 1.0, current: displayMax)
        return changed
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.isOpaque = true
        Self.pinToSDR(layer)
        return layer
    }

    private func setupIfNeeded() {
        guard pipeline == nil, let device, let metalLayer = layer as? CAMetalLayer else { return }
        if responds(to: NSSelectorFromString("setWantsExtendedDynamicRange:")) {
            setValue(false, forKey: "wantsExtendedDynamicRange")
        }
        self.metalLayer = metalLayer
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        // Also asserted at the point the drawable is configured: SDR is a
        // property of this renderer, not a default inherited from the display.
        Self.pinToSDR(metalLayer)
        updateFullScreenCompositing()
        // Left at its default, which lets nextDrawable give up and return nil.
        // Turning the timeout off makes a window that is not being composited -
        // a Space switch, a minimised window, a sleeping display - park the main
        // thread inside Metal, and that is also the thread every key event and
        // the session event tap run on.
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        buildPipeline(device: device, pixelFormat: metalLayer.pixelFormat)

        let text = CATextLayer()
        text.fontSize = 13
        text.alignmentMode = .center
        text.foregroundColor = NSColor.white.withAlphaComponent(0.75).cgColor
        text.contentsScale = 2
        Self.pinToSDR(text)
        metalLayer.addSublayer(text)
        statusLayer = text

        updateDrawableSize()
        updateStatusLayer()
    }

    /// Re-state SDR on the presentation layers and the client window.
    ///
    /// Native fullscreen, moving to another display and system HDR policy
    /// changes can all revisit the compositor's presentation choices. The
    /// stream has no extended-range picture to restore, so enforcement is
    /// always SDR, including when macOS says suppression has ended.
    ///
    /// The changes are committed in a disabled-actions transaction and flushed
    /// before the next drawable is requested: CALayer changes otherwise commit
    /// at the end of the run loop, after the drawable has already been made.
    private func applySDRPolicy() {
        var changed = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let metalLayer { changed = Self.pinToSDR(metalLayer) || changed }
        if let statusLayer { changed = Self.pinToSDR(statusLayer) || changed }
        if let window, window.colorSpace?.localizedName != NSColorSpace.sRGB.localizedName {
            window.colorSpace = .sRGB
            changed = true
        }
        CATransaction.commit()
        if changed { CATransaction.flush() }
    }

    /// Apply the policy immediately and submit a fresh drawable so the
    /// compositor sees the presentation under the restored SDR state. Called
    /// on fullscreen/backing/screen transitions and by the app delegate when
    /// macOS 26 asks applications to suppress HDR content (and when it ends
    /// that request).
    func enforceSDRPresentation() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.enforceSDRPresentation() }
            return
        }
        guard !tornDown else { return }
        applySDRPolicy()
        renderNow()
    }

    /// Optional diagnostic for the Intel client: `DZ_EDR_LOG=1` prints the
    /// display headroom and the presentation layer's EDR state on transitions.
    private func logEDRState(_ tag: String) {
        guard ProcessInfo.processInfo.environment["DZ_EDR_LOG"] == "1" else { return }
        let screen = window?.screen ?? NSScreen.main
        let potential = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 0
        let current = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 0
        var suppress = -1
        if #available(macOS 26.0, *) {
            suppress = NSApp.applicationShouldSuppressHighDynamicRangeContent ? 1 : 0
        }
        let strength = metalLayer?.responds(to: NSSelectorFromString("contentsEDRStrength")) == true
            ? metalLayer?.value(forKey: "contentsEDRStrength") : nil
        let toneSDR = metalLayer?.responds(to: NSSelectorFromString("toneMapToStandardDynamicRange")) == true
            ? metalLayer?.value(forKey: "toneMapToStandardDynamicRange") : nil
        var pref = "?"
        var headroom: CGFloat = -1
        var toneMode = "?"
        if #available(macOS 26.0, *) {
            pref = metalLayer?.preferredDynamicRange.rawValue ?? "?"
            headroom = metalLayer?.contentsHeadroom ?? -1
        }
        if #available(macOS 15.0, *) {
            toneMode = metalLayer?.toneMapMode.rawValue ?? "?"
        }
        let policy = NSApp.activationPolicy() == .regular ? "regular" : "accessory"
        let full = window?.styleMask.contains(.fullScreen) == true ? 1 : 0
        NSLog("dz: EDR[%@] potential=%.3f current=%.3f suppress=%d strength=%@ toneSDR=%@ pref=%@ headroom=%.2f toneMode=%@ policy=%@ full=%d",
              tag, potential, current, suppress,
              String(describing: strength ?? "nil"), String(describing: toneSDR ?? "nil"),
              pref, headroom, toneMode, policy, full)
    }

    /// Releases the Metal objects while the layer they belong to is still
    /// alive.
    ///
    /// Tearing a CAMetalLayer down with a texture cache still holding images
    /// from its device faults on close. Doing it in this order, on the main
    /// thread, before the window goes away, is what keeps the process alive.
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
        pointerCapture = .free
        onInput = nil
        onLocalShortcut = nil
        stateLock.lock()
        currentFrame = nil
        currentTrace = nil
        pendingTrace = nil
        expectedFrameSize = nil
        lastFrameWidth = 0
        lastFrameHeight = 0
        frameAspect = 16.0 / 9.0
        framesSeen = 0
        stateLock.unlock()

        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        textureCache = nil
        pipeline = nil
        statusLayer?.removeFromSuperlayer()
        statusLayer = nil
        metalLayer = nil
    }

    /// What to show before the first frame, so a viewer knows what stage it is
    /// at rather than staring at black.
    func setStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusText = text
            self.statusForced = !text.isEmpty
            self.updateStatusLayer()
            self.renderNow()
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

    /// A CAMetalLayer renders into whatever its drawable size says. Left at
    /// zero, which is the default, every nextDrawable returns nil and the view
    /// stays blank however many frames arrive.
    private func updateDrawableSize() {
        guard let metalLayer else { return }
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let drawable = CGSize(width: size.width * scale, height: size.height * scale)
        if metalLayer.drawableSize != drawable {
            metalLayer.drawableSize = drawable
            metalLayer.needsDisplayOnBoundsChange = true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        updateStatusLayer()
        renderNow()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applySDRPolicy()
        updateDrawableSize()
        needsDisplay = true
        renderNow()
    }

    /// True while the window is being composited.
    ///
    /// AppKit's visible flag is not the same thing: a window is still visible on
    /// a Space that is not the active one, and the compositor is not handing out
    /// drawables then.
    private var isComposited: Bool {
        guard let window, window.isVisible else { return false }
        return window.occlusionState.contains(.visible)
    }

    /// Coming back on screen draws the newest frame, because nothing was drawn
    /// while it was away.
    @objc private func windowOcclusionChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.window else { return }
        if window.occlusionState.contains(.visible) {
            applySDRPolicy()
            renderNow()
        }
    }

    /// Fullscreen Spaces and screen moves revisit how the compositor treats
    /// the window. Restore SDR before drawing again. Backing-property changes
    /// have their own view callback below.
    @objc private func windowPresentationChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.window else { return }
        let name = notification.name
        let fullScreen: Bool?
        switch name {
        case NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
             NSWindow.willExitFullScreenNotification:
            fullScreen = true
        case NSWindow.didExitFullScreenNotification:
            fullScreen = false
        default:
            fullScreen = nil
        }
        updateFullScreenCompositing(fullScreen: fullScreen)
        enforceSDRPresentation()
        // AppKit can revisit the window/layer state after the transition
        // notification. Re-assert once the run loop settles and again after
        // the fullscreen animation.
        DispatchQueue.main.async { [weak self] in
            self?.updateFullScreenCompositing(fullScreen: fullScreen)
            self?.enforceSDRPresentation()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.updateFullScreenCompositing(fullScreen: fullScreen)
            self?.enforceSDRPresentation()
        }
    }

    /// Whether this Mac needs the fullscreen compositing workaround for its
    /// current display. Only Intel Macs on an EDR-capable panel have shown the
    /// Direct-to-Display brightness lift; Apple Silicon and SDR panels keep
    /// the direct path.
    private var shouldCompositeFullScreen: Bool {
#if arch(x86_64)
        guard let screen = window?.screen ?? NSScreen.main else { return true }
        return screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0
#else
        return false
#endif
    }

    /// Switch the Metal layer between direct scanout (opaque) and WindowServer
    /// compositing (non-opaque). The picture is unchanged; the layer already
    /// presents opaque pixels.
    private func updateFullScreenCompositing(fullScreen: Bool? = nil) {
        let inFullScreen = fullScreen ?? (window?.styleMask.contains(.fullScreen) ?? false)
        let composite = inFullScreen && shouldCompositeFullScreen
        let opaque = !composite
        guard let metalLayer,
              metalLayer.isOpaque != opaque || fullScreenCompositing != composite else { return }
        fullScreenCompositing = composite
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.isOpaque = opaque
        CATransaction.commit()
        CATransaction.flush()
    }

    /// A display-mode or screen-parameters change can alter EDR headroom on
    /// the screen showing the session. Re-state SDR and redraw under it.
    @objc private func screenParametersChanged(_ notification: Notification) {
        guard window != nil else { return }
        enforceSDRPresentation()
        DispatchQueue.main.async { [weak self] in self?.enforceSDRPresentation() }
    }


    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// Announce the geometry the host is switching to. Called from the
    /// control/decoder thread as well as from main, so the gate itself changes
    /// synchronously under the lock: a matching frame queued for main after
    /// this call must not be rejected against the shape being replaced.
    ///
    /// The picture already on screen is kept while the new shape is pending.
    /// Window bounds still have its shape, so redrawing it during that wait is
    /// correct and avoids a black frame. The cache and the picture are replaced
    /// together when the first matching frame arrives, before the window is
    /// resized for it, so old pixels never enter a new-shape drawable. A failed
    /// switch that restores the old target finds that picture still valid.
    func expectGeometry(width: Int, height: Int) {
        stateLock.lock()
        let changed = expectedFrameSize?.width != width || expectedFrameSize?.height != height
        var waitingForReplacement = false
        if changed {
            expectedFrameSize = (width, height)
            let pictureMatchesTarget = currentFrame != nil
                && lastFrameWidth == width && lastFrameHeight == height
            waitingForReplacement = !pictureMatchesTarget
        }
        stateLock.unlock()
        guard changed else { return }
        let status = waitingForReplacement
            ? "Switching to " + String(width) + " × " + String(height) + "…"
            : ""
        // setStatus always hops to main; nothing else here touches AppKit.
        setStatus(status)
    }

    /// Hands a decoded frame to the display. Safe to call from the decode queue.
    func display(_ buffer: CVPixelBuffer, trace: FrameTrace = FrameTrace()) {
        guard !tornDown else { return }
        var trace = trace
        trace.displayOnMain = Thread.isMainThread
        var replaced: FrameTrace?
        stateLock.lock()
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        if let target = expectedFrameSize, target.width != w || target.height != h {
            // Old-shape packets already on the wire and stale main-thread
            // blocks are common during a switch. They must not reach the layer.
            stateLock.unlock()
            return
        }
        // A frame still waiting to be drawn is about to be replaced: it was
        // decoded, converted and will never be shown. Counting it here is what
        // separates presented frames from decoded ones.
        if let waiting = pendingTrace {
            supersededFrames += 1
            replaced = waiting
        }
        currentTrace = trace
        pendingTrace = trace
        currentFrame = buffer
        var frameSizeChanged = false
        if w > 0, h > 0 { frameAspect = Double(w) / Double(h) }
        // A texture cache keeps the images it made, and those images belong to
        // the pool they came from. After a resolution change the old pool is
        // gone but its surfaces would stay pinned here.
        if w > 0, h > 0, w != lastFrameWidth || h != lastFrameHeight {
            lastFrameWidth = w
            lastFrameHeight = h
            frameSizeChanged = true
            if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
        }
        framesSeen += 1
        let first = framesSeen == 1
        stateLock.unlock()
        if let replaced { onSuperseded?(replaced) }
        if first || statusForced {
            DispatchQueue.main.async { [weak self] in
                self?.statusForced = false
                self?.statusLayer?.isHidden = true
            }
        }
        // The frame is already on the main thread here. The decode loop hands it
        // over through DispatchQueue.main.async - that is the hop that leaves the
        // receive queue - and this is only ever reached from that block, which
        // the clock in FrameTrace confirms frame by frame (displayOnMain was true
        // for every frame that got here). Re-queueing it there drew every frame
        // one run-loop turn later than it needed to be.
        //
        // What that turn costs is what the main thread was doing when the block
        // landed. Idle, it is one queue drain: the draw began 0.04 ms (median,
        // p95 0.06) after the main thread had the frame, against 0.02 ms (p95
        // 0.03) now. Busy with 0.4 ms of its own work every 2 ms, it is that
        // turn's worth of whatever is ahead of it: 0.04 ms median but 0.42 ms at
        // the 95th percentile, against 0.02 ms median and 0.03 ms at the 95th
        // with the hop gone. renderNow() takes the hop itself when it is called
        // off the main thread, so this stays safe from anywhere else - it just
        // takes one hop instead of two.
        //
        // When the picture's shape changes, the window follows the frame that
        // has just been installed above. The handler resizes the window, and
        // that resize already draws this frame; drawing it again here would
        // present the same picture twice. A stable picture goes straight to
        // renderNow, exactly as before.
        var renderedByResize = false
        if frameSizeChanged, let onStreamSizeChange {
            let size = NSSize(width: w, height: h)
            if Thread.isMainThread {
                renderedByResize = onStreamSizeChange(size)
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if !onStreamSizeChange(size) { self.renderNow() }
                }
                return
            }
        }
        if !renderedByResize { renderNow() }
    }

    private func buildPipeline(device: MTLDevice, pixelFormat: MTLPixelFormat) {
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: StreamShaders.source, options: nil)
        } catch {
            NSLog("dz: shader failed to compile: %@", String(describing: error))
            return
        }
        guard let vertexFn = library.makeFunction(name: "vertex_main"),
              let fragmentFn = library.makeFunction(name: "fragment_main") else {
            NSLog("dz: shader is missing its entry points")
            return
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            // Saying so is the difference between a black window and a
            // diagnosable one: a transient failure used to be permanent and
            // silent, because nothing ever tried again.
            NSLog("dz: render pipeline failed: %@", String(describing: error))
            pipeline = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        renderNow()
    }

    /// Draws the current frame and presents it.
    ///
    /// AppKit never calls draw for a view whose backing layer is a
    /// CAMetalLayer, so rendering is driven from here instead: when a frame
    /// arrives, when the view resizes, and when status changes.
    func renderNow() {
        guard !tornDown else { return }
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.renderNow() }
            return
        }
        // Drawing to a window nobody is compositing is what turned a Space
        // switch into a stall, so it is skipped rather than waited out.
        guard isComposited else { return }
        // Build first, then look: the guard came before the only constructor,
        // so one failed build left a black window for the rest of the launch.
        setupIfNeeded()
        guard pipeline != nil else { return }
        // Audit the SDR contract before asking Metal for the drawable. A
        // fullscreen Space or display change may have revisited the layer's
        // presentation defaults since the last draw.
        applySDRPolicy()
        drawCount += 1
        let drawStart = DispatchTime.now().uptimeNanoseconds / 1000
        updateDrawableSize()
        guard let device, let queue, let pipeline, let textureCache,
              let metalLayer,
              metalLayer.drawableSize.width > 0, metalLayer.drawableSize.height > 0,
              let drawable = metalLayer.nextDrawable(),
              let commandBuffer = queue.makeCommandBuffer() else { return }

        stateLock.lock()
        let frame = currentFrame
        let frameTrace = currentTrace
        stateLock.unlock()
        let viewport = pictureViewport(drawableSize: metalLayer.drawableSize)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        if let frame {
            var textureRef: CVMetalTexture?
            let width = CVPixelBufferGetWidth(frame)
            let height = CVPixelBufferGetHeight(frame)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, frame, nil,
                                                      .bgra8Unorm, width, height, 0, &textureRef)
            if textureRef == nil {
                NSLog("dz: could not wrap the decoded buffer as a texture")
            }
            if let textureRef, let texture = CVMetalTextureGetTexture(textureRef) {
                encoder.setRenderPipelineState(pipeline)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setViewport(viewport)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }

        encoder.endEncoding()
        presentCount += 1
        // The frame's clock ends at the display, not at the commit: the layer is
        // asked for the time it actually presented, which is a refresh boundary
        // rather than "now", and is the number a playout decision would be
        // judged on. The handler runs on the layer's own thread.
        if var trace = frameTrace {
            trace.drawStart = drawStart
            trace.handed = DispatchTime.now().uptimeNanoseconds / 1000
            drawable.addPresentedHandler { [weak self] drawable in
                guard let self else { return }
                var done = trace
                done.presented = UInt64(max(0, drawable.presentedTime) * 1_000_000)
                self.stateLock.lock()
                self.presentedFrames += 1
                self.stateLock.unlock()
                self.onPresented?(done)
            }
            stateLock.lock()
            // Handed: a redraw of the same picture (a resize, coming back on
            // screen) draws the frame again and must not count as another
            // present.
            if currentTrace?.seq == trace.seq { currentTrace = nil }
            if pendingTrace?.seq == trace.seq { pendingTrace = nil }
            stateLock.unlock()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        _ = device
    }

    // MARK: - Input

    /// Everything the user does in this view, for the client to ship to the host.
    var onInput: ((InputEvent) -> Void)?

    /// Locked confines and hides the cursor for games; free is ordinary desktop use.
    var onPointerCaptureChange: ((PointerCapture) -> Void)?
    var pointerCapture: PointerCapture = .free {
        didSet {
            applyPointerCapture()
            onPointerCaptureChange?(pointerCapture)
        }
    }
    private var pointerLockActive = false
    private var savedCursorPosition: CGPoint?
    private var cgCursorHidden = false
    private var nsCursorHidden = false
    private var suppressMotionUntil = Date.distantPast
    private var heldButtons: Set<UInt16> = []

    override var acceptsFirstResponder: Bool { true }

    /// A click that activates the window is still a click on the remote Mac.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        window?.acceptsMouseMovedEvents = true
        setupIfNeeded()
        updateDrawableSize()
        renderNow()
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
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(windowOcclusionChanged(_:)),
                               name: NSWindow.didChangeOcclusionStateNotification,
                               object: window)
            for name in [NSWindow.willEnterFullScreenNotification,
                         NSWindow.didEnterFullScreenNotification,
                         NSWindow.willExitFullScreenNotification,
                         NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeScreenNotification] {
                center.addObserver(self, selector: #selector(windowPresentationChanged(_:)),
                                   name: name, object: window)
            }
            center.addObserver(self, selector: #selector(screenParametersChanged(_:)),
                               name: NSApplication.didChangeScreenParametersNotification,
                               object: nil)
            center.addObserver(self, selector: #selector(windowResignedKey(_:)),
                               name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(applicationResignedActive(_:)),
                               name: NSApplication.didResignActiveNotification, object: nil)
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
                if event.keyCode == 37 { _ = self.onLocalShortcut?(37); return nil }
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

    private var currentDisplayID: CGDirectDisplayID {
        if let screen = window?.screen,
           let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(number.uint32Value)
        }
        return CGMainDisplayID()
    }

    private func warpCursorToPictureCenter() {
        guard let window else { return }
        let rect = pictureRect
        let viewPoint = NSPoint(x: rect.midX, y: rect.midY)
        let windowPoint = convert(viewPoint, to: nil)
        let screenPoint = window.convertToScreen(NSRect(origin: windowPoint, size: .zero)).origin
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        CGWarpMouseCursorPosition(CGPoint(x: screenPoint.x, y: mainHeight - screenPoint.y))
    }

    private func releaseHeldButtons() {
        for button in heldButtons {
            var out = InputEvent(kind: .mouseUp)
            out.code = button
            out.pointerConfined = true
            out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
            onInput?(out)
        }
        heldButtons.removeAll()
    }

    private func applyPointerCapture() {
        switch pointerCapture {
        case .locked:
            guard !pointerLockActive, let window, window.isVisible else { return }
            if !window.isKeyWindow { window.makeKey() }
            pointerLockActive = true
            savedCursorPosition = CGEvent(source: nil)?.location
            warpCursorToPictureCenter()
            CGAssociateMouseAndMouseCursorPosition(0)
            if !nsCursorHidden {
                NSCursor.hide()
                nsCursorHidden = true
            }
            if !cgCursorHidden {
                CGDisplayHideCursor(currentDisplayID)
                cgCursorHidden = true
            }
            suppressMotionUntil = Date().addingTimeInterval(0.15)
        case .free:
            guard pointerLockActive else { return }
            pointerLockActive = false
            CGAssociateMouseAndMouseCursorPosition(1)
            if cgCursorHidden {
                CGDisplayShowCursor(currentDisplayID)
                cgCursorHidden = false
            }
            if nsCursorHidden {
                NSCursor.unhide()
                nsCursorHidden = false
            }
            NSCursor.setHiddenUntilMouseMoves(false)
            if let saved = savedCursorPosition {
                CGWarpMouseCursorPosition(saved)
                savedCursorPosition = nil
            }
            suppressMotionUntil = Date().addingTimeInterval(0.15)
            releaseHeldButtons()
        }
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        if pointerCapture == .locked { pointerCapture = .free }
    }

    @objc private func applicationResignedActive(_ notification: Notification) {
        if pointerCapture == .locked { pointerCapture = .free }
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
            out.pointerConfined = true
            out.dx = Double(event.deltaX)
            out.dy = Double(event.deltaY)
        }
        out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
        return out
    }

    override func keyDown(with event: NSEvent) { onInput?(keyEvent(.keyDown, event)) }
    override func keyUp(with event: NSEvent) { onInput?(keyEvent(.keyUp, event)) }
    override func flagsChanged(with event: NSEvent) { onInput?(keyEvent(.flagsChanged, event)) }

    private func sendMouse(_ kind: InputEvent.Kind, _ event: NSEvent, button: UInt16 = 0) {
        if kind == .mouseMove || kind == .mouseDrag {
            if pointerCapture == .locked, Date() < suppressMotionUntil { return }
        }
        onInput?(mouseEvent(kind, event, button: button))
    }

    override func mouseMoved(with event: NSEvent) { sendMouse(.mouseMove, event) }
    override func mouseDragged(with event: NSEvent) { sendMouse(.mouseDrag, event) }
    override func rightMouseDragged(with event: NSEvent) { sendMouse(.mouseDrag, event, button: 1) }
    override func otherMouseDragged(with event: NSEvent) { sendMouse(.mouseDrag, event, button: 2) }
    override func mouseDown(with event: NSEvent) { heldButtons.insert(0); sendMouse(.mouseDown, event) }
    override func mouseUp(with event: NSEvent) { heldButtons.remove(0); sendMouse(.mouseUp, event) }
    override func rightMouseDown(with event: NSEvent) { heldButtons.insert(1); sendMouse(.mouseDown, event, button: 1) }
    override func rightMouseUp(with event: NSEvent) { heldButtons.remove(1); sendMouse(.mouseUp, event, button: 1) }
    override func otherMouseDown(with event: NSEvent) { heldButtons.insert(2); sendMouse(.mouseDown, event, button: 2) }
    override func otherMouseUp(with event: NSEvent) { heldButtons.remove(2); sendMouse(.mouseUp, event, button: 2) }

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
