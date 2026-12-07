import Cocoa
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
        image = NSWorkspace.shared.icon(forFile: fileURL.path)
        imageScaling = .scaleProportionallyUpOrDown
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// A container whose origin is its top-left, so a subview at y = 0 is at the
/// top. Placing anything "at the top" without flipping is how the page ended up
/// moving instead of staying put.
final class TopAnchoredView: NSView {
    override var isFlipped: Bool { true }

    /// Laid out by hand: the page always starts at the container's top edge,
    /// which is what makes the panel resize around it without it moving.
    var pageView: NSView?
    var pageHeight: CGFloat = 360 {
        didSet { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let frame = NSRect(x: 0, y: 0, width: bounds.width, height: pageHeight)
        guard let pageView, pageView.frame != frame else { return }
        pageView.frame = frame
    }
}

// MARK: – menubar UI
final class PopoverVC: NSViewController, WKNavigationDelegate, WKScriptMessageHandler {
    /// The panel is laid out for this width, and so is the page.
    static let panelWidth: CGFloat = 380
    /// A page that never reports a height is revealed anyway after this long.
    private static let revealFallbackDelay: TimeInterval = 0.5
    /// The shortest the panel may be: a row of controls plus the arrow.
    private static let minimumPanelHeight: CGFloat = 58
    /// A height change this small is not worth sliding: jump to it instead.
    private static let animateThreshold: CGFloat = 0.5
    /// Both already this close to the target: there is nothing to do at all.
    private static let settleTolerance: CGFloat = 0.01
    private static let rememberedHeightKey = "panelHeight"

    var webView: WKWebView!
    /// The web view keeps its final height; the popover window reveals it, so
    /// nothing reflows while the height animates.
    private var container: TopAnchoredView { view as! TopAnchoredView }
    var onHeight: ((CGFloat) -> Void)?
    private var heightConstraint: NSLayoutConstraint!
    private var heightTimer: Timer?
    /// The height the page last asked for, kept so the popover opens at the
    /// size it was rather than at a guess.
    private var lastHeight: CGFloat = PopoverVC.rememberedHeight()
    private var revealed = false
    /// The two overlays the page places by rect, created on first ask.
    private var permDrag: NSView?
    private var aboutIcon: NSView?

    private static func rememberedHeight() -> CGFloat {
        let stored = UserDefaults.standard.double(forKey: rememberedHeightKey)
        return stored > 0 ? CGFloat(stored) : 320
    }

    func url() -> URL { URL(string: "http://127.0.0.1:\(MCPServer.shared.port)/")! }

    override func loadView() {
        // Single material: the popover window's own glass, no inner effect view
        // (its edge is the seam at the arrow).
        let fx = TopAnchoredView()
        fx.wantsLayer = true
        fx.layer?.isOpaque = false
        fx.layer?.backgroundColor = NSColor.clear.cgColor
        fx.translatesAutoresizingMaskIntoConstraints = false
        // The window can be shorter than the page while it animates open.
        fx.layer?.masksToBounds = true
        view = fx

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
        webView = WKWebView(frame: .zero, configuration: wm)
        webView.underPageBackgroundColor = .clear
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.isOpaque = false
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        webView.layer?.borderWidth = 0
        webView.layer?.shadowOpacity = 0
        // Positioned by hand in the flipped container: top-left is top-left.
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width]
        fx.addSubview(webView)
        let opening = boundedHeight(lastHeight)
        heightConstraint = fx.heightAnchor.constraint(equalToConstant: opening)
        NSLayoutConstraint.activate([
            fx.widthAnchor.constraint(equalToConstant: Self.panelWidth),
            heightConstraint,
        ])
        fx.pageView = webView
        fx.pageHeight = opening
        applyHeight(opening)
        // Hidden until the page has measured itself: a cold open's first frame
        // should not be the guess above.
        webView.isHidden = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealFallbackDelay) { [weak self] in
            self?.reveal()
        }
        webView.navigationDelegate = self
        webView.load(URLRequest(url: url()))
    }

    /// Shows the page the first time it is ready to be seen.
    private func reveal() {
        guard !revealed else { return }
        revealed = true
        webView.isHidden = false
    }

    /// The panel is this tall - constraint, preferred size and page together.
    private func applyHeight(_ h: CGFloat) {
        heightConstraint.constant = h
        preferredContentSize = NSSize(width: Self.panelWidth, height: h)
        onHeight?(h)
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
    /// rememberedHeight()'s `stored > 0` - and a non-finite constraint aborts
    /// the app at launch: this guard must not be simplified.
    private func boundedHeight(_ raw: CGFloat) -> CGFloat {
        max(Self.minimumPanelHeight, min(screenBudget, raw))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "dzHeight" {
            let raw = (message.body as? NSNumber).map { CGFloat(truncating: $0) }
                ?? (message.body as? Double).map { CGFloat($0) }
            guard let raw else { return }
            let height = boundedHeight(raw)
            reveal()
            // The page's own height, not the ceiling that applied to it:
            // boundedHeight puts the current screen's ceiling back on.
            UserDefaults.standard.set(Double(raw), forKey: Self.rememberedHeightKey)
            // Nothing to animate, but the popover still has to agree with the view.
            guard abs(height - lastHeight) > Self.animateThreshold else { settle(to: height); return }
            lastHeight = height
            // The page takes its final height once and is anchored at the top,
            // then the panel animates to match.
            container.pageHeight = height
            container.layoutSubtreeIfNeeded()
            animate(to: height)
        }
        // dzAboutIcon and dzPermRect carry the same payload and differ only in
        // the view they place, so both go through place().
        guard let dict = message.body as? [String: Any] else { return }
        let rect = Self.pageRect(dict)
        switch message.name {
        case "dzAboutIcon": place(&aboutIcon, rect: rect) { AppIconView(fileURL: Bundle.main.bundleURL) }
        case "dzPermRect": place(&permDrag, rect: rect) { AppDragView(fileURL: Bundle.main.bundleURL) }
        default: break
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

    /// Brings the window and the view to one height when there is nothing to
    /// animate between them: both move in one call.
    private func settle(to height: CGFloat) {
        guard abs(heightConstraint.constant - height) > Self.settleTolerance
                || abs(preferredContentSize.height - height) > Self.settleTolerance else { return }
        applyHeight(height)
    }

    /// Steps the height at the display rate, keeping preferredContentSize and
    /// the layout constraint at the same value on every frame.
    private func animate(to height: CGFloat) {
        heightTimer?.invalidate()
        let from = heightConstraint.constant
        guard abs(from - height) > Self.animateThreshold else { settle(to: height); return }
        let steps = 10
        var step = 0
        heightTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            step += 1
            let t = min(1.0, Double(step) / Double(steps))
            let eased = 1 - pow(1 - t, 3)
            self.applyHeight(from + (height - from) * CGFloat(eased))
            if step >= steps { timer.invalidate() }
        }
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
