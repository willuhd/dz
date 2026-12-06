import Cocoa
import WebKit

// MARK: - web UI (dz/index.html, transparent over native glass)
// Single source of truth is dz/index.html, copied into the bundle as a
// resource. At runtime try, in order: the bundled copy, then the file beside
// the sources (#filePath, dev), then a minimal fallback so the server never
// returns an empty page.
let webUIHTML: String = {
    // 1) bundle resource
    if let path = Bundle.main.path(forResource: "index", ofType: "html"),
       let s = try? String(contentsOfFile: path, encoding: .utf8) {
        return s
    }
    // 2) dev: index.html beside this file (ad-hoc personal build)
    let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let candidate = here.appendingPathComponent("index.html")
    if let s = try? String(contentsOf: candidate, encoding: .utf8) {
        return s
    }
    // 3) fallback: server is up, UI file missing - keep the page non-empty
    return "<!DOCTYPE html><html><body><h1>dz</h1><p>UI file (index.html) not found. Server is running.</p></body></html>"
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
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {}
}

/// The app's own icon, drawn by AppKit at whatever size the page asks for.
///
/// The page could draw the icon as a base64 PNG, but the only copy it has is 40
/// pixels wide: scaled to a 52 point slot on a Retina display it is visibly soft
/// and its rounded corners break up. `NSWorkspace` hands back the real image and
/// draws it crisply at any size, which is the same source the drag-to-Settings
/// view uses - this one simply does not drag.
final class AppIconView: NSImageView {
    init(fileURL: URL) {
        super.init(frame: .zero)
        image = NSWorkspace.shared.icon(forFile: fileURL.path)
        imageScaling = .scaleProportionallyUpOrDown
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// A container whose origin is its top-left.
///
/// AppKit's default origin is the bottom-left, so a subview placed at y = 0
/// sits at the bottom. Positioning anything "at the top" without flipping is
/// how the page ended up moving instead of staying put.
final class TopAnchoredView: NSView {
    override var isFlipped: Bool { true }

    /// Laid out by hand: the page keeps its own height and always starts at the
    /// container's top edge, which is what makes the panel resize around it
    /// without the page moving.
    var pageView: NSView?
    var pageHeight: CGFloat = 360 {
        didSet { needsLayout = true }
    }

    override func layout() {
        super.layout()
        guard let pageView else { return }
        let width = bounds.width
        if pageView.frame.width != width || pageView.frame.height != pageHeight {
            pageView.frame = NSRect(x: 0, y: 0, width: width, height: pageHeight)
        }
    }
}

// MARK: – menubar UI
final class PopoverVC: NSViewController, WKNavigationDelegate, WKScriptMessageHandler {
    var webView: WKWebView!
    /// The web view keeps its final height; the popover window reveals it, so
    /// nothing reflows while the height animates.
    private var container: TopAnchoredView { view as! TopAnchoredView }
    var onHeight: ((CGFloat) -> Void)?
    private var heightConstraint: NSLayoutConstraint!
    private var heightTimer: Timer?
    /// Last height handed to the popover, so a repeat is ignored.
    /// The height the page last asked for, kept across appearances so the
    /// popover opens at the size it was rather than at a guess.
    private static let rememberedHeightKey = "panelHeight"
    private var lastHeight: CGFloat = PopoverVC.rememberedHeight()
    private var revealed = false

    private static func rememberedHeight() -> CGFloat {
        let stored = UserDefaults.standard.double(forKey: rememberedHeightKey)
        return stored > 0 ? CGFloat(stored) : 320
    }
    private var permDrag: AppDragView?
    private var aboutIcon: AppIconView?

    func url() -> URL { URL(string: "http://127.0.0.1:\(MCPServer.shared.port)/")! }

    override func loadView() {
        // Single material: the popover window's own glass. No inner effect view
        // (its edge is the seam at the arrow). Plain layer-backed container just
        // hosts the WebView layer so it composites and renders.
        let fx = TopAnchoredView()
        fx.wantsLayer = true
        fx.layer?.isOpaque = false
        fx.layer?.backgroundColor = NSColor.clear.cgColor
        fx.translatesAutoresizingMaskIntoConstraints = false
        // Clipping is the whole trick: the window can be shorter than the page
        // while it animates open.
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
        // Positioned by hand in viewDidLayout, so its top-left is where the
        // panel's top-left is no matter how tall either of them is.
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width]
        // While the window is shorter than the page, the web view must not
        // scroll or rubber-band itself into view; that is the quick jitter
        // during a height change.
        if let scroll = webView.enclosingScrollView {
            scroll.hasVerticalScroller = false
            scroll.hasHorizontalScroller = false
            scroll.verticalScrollElasticity = .none
            scroll.horizontalScrollElasticity = .none
        }
        fx.addSubview(webView)
        // The content view needs a defined height for layout, and the popover
        // sizes itself from preferredContentSize. Both are driven by the same
        // animation so there is never a second opinion about how tall it is.
        let opening = lastHeight
        heightConstraint = fx.heightAnchor.constraint(equalToConstant: opening)
        NSLayoutConstraint.activate([
            fx.widthAnchor.constraint(equalToConstant: 380),
            heightConstraint,
        ])
        fx.pageView = webView
        fx.pageHeight = opening
        preferredContentSize = NSSize(width: 380, height: opening)
        // Hidden until the page has measured itself: the first frame of a cold
        // open should not be the guess above.
        webView.isHidden = true
        // A page that never reports would leave the panel invisible, so the
        // view is shown anyway after a moment; the height then corrects itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.revealed else { return }
            self.revealed = true
            self.webView.isHidden = false
        }
        webView.navigationDelegate = self
        webView.load(URLRequest(url: url()))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "dzHeight" {
            let raw: CGFloat
            if let n = message.body as? NSNumber { raw = CGFloat(truncating: n) }
            else if let d = message.body as? Double { raw = CGFloat(d) }
            else { return }
            // The page measures its own height and the page is the only thing
            // that clamps it. This window owns one number: the smallest it is
            // willing to be, which is a row of controls plus the arrow.
            let height = max(58, min(720, raw))
            if !revealed {
                revealed = true
                webView.isHidden = false
            }
            UserDefaults.standard.set(Double(height), forKey: Self.rememberedHeightKey)
            guard abs(height - lastHeight) > 0.5 else {
                // Nothing to animate, but the popover still has to agree with
                // the view - silently, in one step, or not at all.
                settle(to: height)
                return
            }
            lastHeight = height
            // The page takes its final height once and is anchored at the top,
            // then the panel animates to match. preferredContentSize and the
            // height constraint are stepped together so the popover and its
            // content view never disagree about the height.
            container.pageHeight = height
            container.layoutSubtreeIfNeeded()
            animate(to: height)
            return
        }
        if message.name == "dzAboutIcon" {
            guard let dict = message.body as? [String: Any] else { return }
            let show = (dict["show"] as? Bool) ?? ((dict["show"] as? NSNumber)?.boolValue ?? false)
            guard show,
                  let x = (dict["x"] as? NSNumber)?.doubleValue,
                  let y = (dict["y"] as? NSNumber)?.doubleValue,
                  let w = (dict["width"] as? NSNumber)?.doubleValue,
                  let h = (dict["height"] as? NSNumber)?.doubleValue,
                  w > 0, h > 0 else {
                aboutIcon?.isHidden = true
                return
            }
            if aboutIcon == nil {
                let icon = AppIconView(fileURL: Bundle.main.bundleURL)
                icon.autoresizingMask = []
                view.addSubview(icon, positioned: .above, relativeTo: webView)
                aboutIcon = icon
            }
            // The container is flipped, so the page's coordinates are its own.
            aboutIcon?.frame = NSRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
            aboutIcon?.isHidden = false
            return
        }
        guard message.name == "dzPermRect", let dict = message.body as? [String: Any] else { return }
        let show = (dict["show"] as? Bool) ?? ((dict["show"] as? NSNumber)?.boolValue ?? false)
        guard show,
              let x = (dict["x"] as? NSNumber)?.doubleValue,
              let y = (dict["y"] as? NSNumber)?.doubleValue,
              let w = (dict["width"] as? NSNumber)?.doubleValue,
              let h = (dict["height"] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else {
            permDrag?.isHidden = true
            return
        }
        if permDrag == nil {
            let drag = AppDragView(fileURL: Bundle.main.bundleURL)
            drag.autoresizingMask = []
            view.addSubview(drag, positioned: .above, relativeTo: webView)
            permDrag = drag
        }
        // The container is flipped, so the page's own coordinates are the
        // container's; no flipping of y is needed here.
        permDrag?.frame = NSRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
        permDrag?.isHidden = false
    }

    /// Steps the height at the display rate, keeping preferredContentSize and
    /// the layout constraint at the same value on every frame.
    /// Brings the window and the view to one height when there is nothing to
    /// animate between them. Both move in the same call, so the page never sees a
    /// window taller or shorter than itself.
    private func settle(to height: CGFloat) {
        guard abs(heightConstraint.constant - height) > 0.01
                || abs(preferredContentSize.height - height) > 0.01 else { return }
        heightConstraint.constant = height
        preferredContentSize = NSSize(width: 380, height: height)
        onHeight?(height)
    }

    private func animate(to height: CGFloat) {
        heightTimer?.invalidate()
        let from = heightConstraint.constant
        guard abs(from - height) > 0.5 else { settle(to: height); return }
        let steps = 10
        var step = 0
        heightTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            step += 1
            let t = min(1.0, Double(step) / Double(steps))
            let eased = 1 - pow(1 - t, 3)
            let current = from + (height - from) * CGFloat(eased)
            self.heightConstraint.constant = current
            self.preferredContentSize = NSSize(width: 380, height: current)
            self.onHeight?(current)
            if step >= steps { timer.invalidate() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { clog("webview fail: \(error.localizedDescription)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { clog("webview provisional fail: \(error.localizedDescription)") }
    func updateTable() {
        guard isViewLoaded else { return }
        if webView.url?.absoluteString == url().absoluteString {
            webView.evaluateJavaScript("refresh()")
        }
    }
    func refresh() {
        guard isViewLoaded else { return }
        if webView.url?.absoluteString == url().absoluteString {
            webView.evaluateJavaScript("refresh(true)")
        } else {
            webView.load(URLRequest(url: url()))
        }
    }
}
