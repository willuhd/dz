import Cocoa
import QuartzCore
import WebKit

// MARK: - web UI (dz/index.html, transparent over native glass)
// In order: the copy in the bundle, then the file beside the sources
// (#filePath, dev), then a fallback so the server never returns an empty page.
let webUIHTML: String = {
    let fallback = "<!DOCTYPE html><html><body><h1>dz</h1><p>UI file (index.html) not found. Server is running.</p></body></html>"
    let bundled = Bundle.main.path(forResource: "index", ofType: "html")
        .flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
    let beside = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("index.html")
    return bundled ?? (try? String(contentsOf: beside, encoding: .utf8)) ?? fallback
}()

// MARK: – native drag source for the permission icon
final class AppDragView: NSView, NSDraggingSource {
    let fileURL: URL
    init(fileURL: URL) {
        self.fileURL = fileURL
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(fileURL.absoluteString, forType: .fileURL)
        let drag = NSDraggingItem(pasteboardWriter: item)
        let icon = NSWorkspace.shared.icon(forFile: fileURL.path)
        icon.size = NSSize(width: 32, height: 32)
        drag.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [drag], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

/// The app's own icon, drawn by AppKit at whatever size the page asks for.
///
/// Not a base64 PNG: the page's only copy is 40 pixels wide and goes visibly
/// soft, corners included, scaled to a 52 point slot on Retina. `NSWorkspace`
/// draws the real image crisply at any size, like the drag view beside it.
final class AppIconView: NSImageView {
    init(fileURL: URL) {
        super.init(frame: .zero)
        wantsLayer = true
        image = NSWorkspace.shared.icon(forFile: fileURL.path)
        imageScaling = .scaleProportionallyUpOrDown
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// The popover's content view. Flipped, because the page reports both overlay
/// rects measured from its own top-left: in an unflipped view they would land
/// mirrored. It sizes nothing and holds nothing but the page and those overlays.
final class TopAnchoredView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: – menubar UI
final class PopoverVC: NSViewController, WKNavigationDelegate, WKScriptMessageHandler {
    /// The panel is laid out for this width, and so is the page.
    static let panelWidth: CGFloat = 380
    /// A page that never reports a height is revealed anyway after this long.
    private static let revealFallbackDelay: TimeInterval = 0.5
    /// The shortest the panel may be: a row of controls plus the arrow.
    private static let minimumPanelHeight: CGFloat = 58
    /// Between two CLAMPED heights this small, a slide is not worth its ten
    /// frames: the change lands in one call. The page's own report can be far
    /// bigger than this and still land here - under a screen ceiling the clamp
    /// is what is small - so the two ends compared below are the heights both
    /// ends come out as, not the numbers the page reported.
    private static let animateThreshold: CGFloat = 0.5
    private static let rememberedHeightKey = "panelHeight"

    var webView: WKWebView!
    /// The slide's 60Hz timer, while one is in flight. It holds no height of its
    /// own: it only hands applyHeight the frames between two reported heights.
    /// Added to the run loop in the common modes - see slide() for why.
    private var slideTimer: Timer?
    /// The height the slide in flight is heading for, unclamped: what it lands on
    /// when something interrupts it, so an interruption settles rather than stalls.
    private var slideTarget: CGFloat?
    /// Whether the page is currently hiding its scrollbar for a height change.
    private var resizing = false
    /// The screen the panel was last sized for. A window posts a screen change
    /// while it is only being placed, so a real move is told apart by comparing
    /// the screens rather than by trusting the notification.
    private var panelScreen: NSScreen?
    private var revealed = false
    /// The two overlays the page places by rect, created on first ask.
    private var permDrag: NSView?
    private var aboutIcon: NSView?
    private var aboutIconVisible = false
    private var aboutIconFadeGeneration = 0

    private static func rememberedHeight() -> CGFloat {
        let stored = UserDefaults.standard.double(forKey: rememberedHeightKey)
        // With no hosts the page is just the head, the same height as the
        // credits/About panel. Start there instead of flashing a tall panel
        // before the page reports its real height.
        return stored > 0 ? CGFloat(stored) : minimumPanelHeight
    }

    func url() -> URL { URL(string: "http://127.0.0.1:\(MCPServer.shared.port)/")! }

    override func loadView() {
        // Single material: the popover window's own glass, no inner effect view
        // (its edge is the seam at the arrow).
        let fx = TopAnchoredView()
        fx.wantsLayer = true
        fx.layer?.isOpaque = false
        fx.layer?.backgroundColor = NSColor.clear.cgColor
        // The window can be shorter than the page while it animates open.
        fx.layer?.masksToBounds = true
        view = fx
        // The size the panel opens at: remembered, clamped once through
        // boundedHeight, and written by applyHeight below like any other height.
        //
        // After `view = fx`, always: screenBudget() asks the view for its window,
        // and asking before the view exists re-enters loadView until the stack ends.
        let opening = boundedHeight(Self.rememberedHeight())
        // Given its opening frame now, not by the popover later: the page is
        // added with autoresizing margins pinned, and a container that starts at
        // zero height would pin the page that much taller than the panel forever.
        fx.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: opening)

        let wm = WKWebViewConfiguration()
        wm.websiteDataStore = .nonPersistent()
        wm.userContentController.add(self, name: "dzHeight")
        wm.userContentController.add(self, name: "dzPermRect")
        wm.userContentController.add(self, name: "dzAboutIcon")
        let token = MCPServer.shared.uiToken.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let tokenScript = WKUserScript(source: "window.__DZ_UI_TOKEN = \"\(token)\"",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true)
        wm.userContentController.addUserScript(tokenScript)
        // The page is the container: it fills it by autoresizing and never asks
        // for a height of its own, so applyHeight is the only thing that moves
        // either of them.
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: opening),
                            configuration: wm)
        webView.underPageBackgroundColor = .clear
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.isOpaque = false
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        webView.layer?.borderWidth = 0
        webView.layer?.shadowOpacity = 0
        // Autoresized, not constrained: the page is exactly the container's box.
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        fx.addSubview(webView)
        // Not a report: the seed comes from the store, so it neither slides nor
        // is written back. The page says what the height really is in a moment.
        applyHeight(Self.rememberedHeight(), persist: false)
        // The ceiling under the panel can change while the panel is up - a display
        // rearranged, added or re-resolved - and the page has no resize listener to
        // report again, so the stored height is re-applied instead. See
        // reapplyRememberedHeight().
        NotificationCenter.default.addObserver(self, selector: #selector(displayParametersChanged),
                                               name: NSApplication.didChangeScreenParametersNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChangedScreen(_:)),
                                               name: NSWindow.didChangeScreenNotification, object: nil)
        // Hidden until the page has measured itself: a cold open's first frame
        // should not be the guess above.
        webView.isHidden = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealFallbackDelay) { [weak self] in
            self?.reveal()
        }
        webView.navigationDelegate = self
        webView.load(URLRequest(url: url()))
    }

    /// The panel is going away: land the slide in flight on its target.
    ///
    /// Nothing else ends a slide but a report, and the page does not report again
    /// while the panel is closed. So without this the remaining frames keep writing
    /// the size of a window nobody is looking at, and the panel comes back at
    /// whatever height the last frame had reached instead of the height the page
    /// asked for.
    private func settleSlide() {
        guard slideTimer != nil else { setResizing(false); return }
        slideTimer?.invalidate()
        slideTimer = nil
        if let target = slideTarget { applyHeight(target, persist: true) }
        slideTarget = nil
        setResizing(false)
    }

    /// NSViewController tells this side when its view leaves the popover's window,
    /// which is what closing the panel is; a popover that is merely hidden keeps
    /// the view where it is.
    override func viewWillDisappear() {
        super.viewWillDisappear()
        settleSlide()
    }

    /// The panel is on another screen from now on. Its budget is that screen's, and
    /// nothing else re-clamps the height it is holding.
    @objc private func windowChangedScreen(_ note: Notification) {
        // Not `note.object === view.window`: the notification a popover posts while
        // it is being placed comes from a window beside its own, so the screens are
        // compared instead of the windows' identity. The first sighting only records
        // one: an opening panel has not moved yet.
        guard let screen = view.window?.screen else { return }
        guard screen !== panelScreen else { return }
        let firstSighting = panelScreen == nil
        panelScreen = screen
        guard !firstSighting else { return }
        reapplyRememberedHeight()
    }

    /// The displays were rearranged, added, removed or re-resolved: the ceiling
    /// under the panel may be a different number on the same screen.
    @objc private func displayParametersChanged() {
        panelScreen = view.window?.screen
        reapplyRememberedHeight()
    }

    /// Puts the height the page reported back on the panel, clamped by the screen it
    /// is on now.
    ///
    /// The stored height is RAW - applyHeight puts the current screen's ceiling back
    /// on whenever the value is used - so a panel clamped to a short screen's budget
    /// grows to the reported height when it reaches a taller one, exactly as the page
    /// asked, without the page having to report again. An interruption, not a new
    /// report: it neither slides nor is written back.
    private func reapplyRememberedHeight() {
        // A slide in flight knows a newer report than the store does: the store is
        // written when a slide lands, so taking it here would put back the height of
        // the report before the one being animated.
        let pending = slideTarget
        slideTimer?.invalidate()
        slideTimer = nil
        slideTarget = nil
        setResizing(true)
        applyHeight(pending ?? Self.rememberedHeight(), persist: pending != nil)
        setResizing(false)
    }

    /// Shows the page the first time it is ready to be seen.
    private func reveal() {
        guard !revealed else { return }
        revealed = true
        webView.isHidden = false
    }

    /// The panel is this tall: the one place the size is written.
    ///
    /// Clamped here and nowhere else, and the value stored is the height the page
    /// reported rather than the ceiling that applied to it - boundedHeight puts
    /// the current screen's ceiling back on when the value is used.
    ///
    /// The popover takes this as its content size and resizes itself, the window
    /// and the page in one frame, so nothing else holds a copy of the height to
    /// keep in step. AppKit does not interpolate that resize (it jumps with
    /// popover.animates on or off), so a slide is ten calls of this, not one.
    ///
    /// `persist` is for the call that carries the page's own report; the frames
    /// never carry it, or the remembered height becomes whichever frame the panel
    /// was passing through when it was closed.
    private func applyHeight(_ height: CGFloat, persist: Bool) {
        if persist { UserDefaults.standard.set(Double(height), forKey: Self.rememberedHeightKey) }
        preferredContentSize = NSSize(width: Self.panelWidth, height: boundedHeight(height))
    }

    /// The page hides its scrollbar while the panel is between heights. The
    /// class goes on both html and body because WebKit's root scroller is the
    /// viewport and the page's own overflow is on body.
    private func setResizing(_ resizing: Bool) {
        guard self.resizing != resizing else { return }
        self.resizing = resizing
        guard let webView else { return }
        let js = "document.documentElement.classList.toggle('resizing', \(resizing));"
            + "document.body.classList.toggle('resizing', \(resizing))"
        webView.evaluateJavaScript(js)
    }

    /// Slides the panel to `height` in ten steps at 1/60s, on the ease-out the
    /// old 60Hz timer drew - `1 - pow(1 - t, 3)` - and lands the last step on the
    /// exact target rather than on the ease's approach to it, so the panel ends
    /// on the page's own height.
    ///
    /// A timer here and not in the page: WebKit throttles requestAnimationFrame
    /// in an occluded web view, and a menubar popover can be shown while it is
    /// occluded, so a page-driven slide can stall half-way with nothing left to
    /// finish it. AppKit applies each step in the frame it is written, so ten
    /// writes are the slide.
    ///
    /// In the common run-loop modes, not the default one: AppDelegate opens an
    /// NSAlert with runModal() while this page is live, and a modal loop services
    /// only its own mode. A default-mode timer is suspended there, which leaves a
    /// slide frozen half-way and the panel between two heights until the alert
    /// goes away.
    ///
    /// A new target cancels a slide in flight and starts from wherever the last
    /// frame left the panel; within animateThreshold it lands in one call. Every
    /// call carries a report of the page's own height, so the height that lands is
    /// also the one stored; the frames in between store nothing.
    private func slide(to height: CGFloat) {
        slideTimer?.invalidate()
        slideTimer = nil
        let from = preferredContentSize.height
        let target = boundedHeight(height)
        guard abs(target - from) > Self.animateThreshold else {
            slideTarget = nil
            applyHeight(height, persist: true)
            setResizing(false)
            return
        }
        slideTarget = height
        setResizing(true)
        let steps = 10
        var step = 0
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            step += 1
            guard step < steps else {
                timer.invalidate()
                self.slideTimer = nil
                self.slideTarget = nil
                self.applyHeight(height, persist: true)
                self.setResizing(false)
                return
            }
            let t = Double(step) / Double(steps)
            let eased = 1 - pow(1 - t, 3)
            self.applyHeight(from + (target - from) * CGFloat(eased), persist: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        slideTimer = timer
    }

    /// The tallest the panel may be on the screen it is on: that screen's
    /// usable height, less the menubar and the arrow.
    ///
    /// No floor. One here would be a second clamp beside boundedHeight, and on
    /// a display short enough to reach it it would name a ceiling taller than
    /// the screen. 58 is the panel's floor, and it sits inside that one clamp.
    private var screenBudget: CGFloat {
        guard let screen = view.window?.screen ?? NSScreen.main else { return 720 }
        return screen.visibleFrame.height - 96
    }

    /// One bound for every panel height, the seed included. What is stored is
    /// the height the page reports, so the ceiling here belongs to whichever
    /// screen is current when the value is used: one key, not one per screen.
    /// A stored value may also be +inf - a page can report it and it passes
    /// rememberedHeight()'s `stored > 0` - and a non-finite size reaches AppKit
    /// as a broken panel: this guard must not be simplified.
    private func boundedHeight(_ raw: CGFloat) -> CGFloat {
        max(Self.minimumPanelHeight, min(screenBudget, raw))
    }

    /// One router, one body shape per channel: a channel names exactly one thing
    /// to do, so no case falls through into the next.
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        // A height is the page saying how tall it is: a number, and nothing here
        // reads a rect out of it.
        case "dzHeight":
            let raw = (message.body as? NSNumber).map { CGFloat(truncating: $0) }
                ?? (message.body as? Double).map { CGFloat($0) }
            guard let raw else { return }
            reveal()
            slide(to: raw)
        // dzAboutIcon and dzPermRect carry the same payload and differ only in
        // the view they place, so both go through place().
        case "dzAboutIcon", "dzPermRect":
            guard let dict = message.body as? [String: Any] else { return }
            let rect = Self.pageRect(dict)
            if message.name == "dzAboutIcon" {
                placeAboutIcon(rect)
            } else {
                place(&permDrag, rect: rect) { AppDragView(fileURL: Bundle.main.bundleURL) }
            }
        default:
            break
        }
    }

    /// The page's payload as a rect, or nil when it wants that view hidden. The
    /// rect is used exactly as reported: nothing is rounded or clamped.
    private static func pageRect(_ dict: [String: Any]) -> NSRect? {
        let show = (dict["show"] as? Bool) ?? ((dict["show"] as? NSNumber)?.boolValue ?? false)
        guard show,
              let x = (dict["x"] as? NSNumber)?.doubleValue, let y = (dict["y"] as? NSNumber)?.doubleValue,
              let w = (dict["width"] as? NSNumber)?.doubleValue, let h = (dict["height"] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return NSRect(x: x, y: y, width: w, height: h)
    }

    /// The About icon is a native view over the page, so the page's own fade
    /// cannot animate it. Match the page's transition by fading its alpha.
    private func placeAboutIcon(_ rect: NSRect?) {
        aboutIconFadeGeneration &+= 1
        let generation = aboutIconFadeGeneration
        if let rect {
            if aboutIcon == nil {
                let overlay = AppIconView(fileURL: Bundle.main.bundleURL)
                overlay.autoresizingMask = []
                overlay.alphaValue = 0
                view.addSubview(overlay, positioned: .above, relativeTo: webView)
                aboutIcon = overlay
            }
            guard let icon = aboutIcon else { return }
            icon.frame = rect
            icon.isHidden = false
            aboutIconVisible = true
            if icon.alphaValue >= 0.999 { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                icon.animator().alphaValue = 1
            })
        } else {
            guard let icon = aboutIcon, !icon.isHidden else {
                aboutIconVisible = false
                return
            }
            aboutIconVisible = false
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                icon.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak icon] in
                guard let self, let icon, self.aboutIconFadeGeneration == generation,
                      !self.aboutIconVisible else { return }
                icon.isHidden = true
            })
        }
    }

    /// Shows one overlay where the page put it, or hides it when it has gone.
    private func place(_ slot: inout NSView?, rect: NSRect?, make: () -> NSView) {
        guard let rect else { slot?.isHidden = true; return }
        if slot == nil {
            let overlay = make()
            overlay.autoresizingMask = []
            view.addSubview(overlay, positioned: .above, relativeTo: webView)
            slot = overlay
        }
        slot?.frame = rect
        slot?.isHidden = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { clog("webview fail: \(error.localizedDescription)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { clog("webview provisional fail: \(error.localizedDescription)") }

    /// Repaints the page from native state. `force` is for opening: if the page
    /// is not up yet it is loaded rather than refreshed.
    func refresh(force: Bool) {
        guard isViewLoaded else { return }
        guard webView.url?.absoluteString == url().absoluteString else {
            if force { webView.load(URLRequest(url: url())) }
            return
        }
        webView.evaluateJavaScript(force ? "refresh(true)" : "refresh()")
    }
}
