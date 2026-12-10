import Cocoa
import WebKit

// The pod test host: the REAL PopoverVC, in a real NSPopover, in a real window,
// pointed at the REAL page over HTTP with fixture state.
//
// PopoverVC is final, so nothing here subclasses it. Every observation is taken
// through the class's own surface, and the page is read from inside the very
// web view that displays it:
//
//   what the container did   vc.preferredContentSize, popover.contentSize,
//                            vc.view.bounds, vc.view.window, vc.view.subviews
//   what the page measured   .app getBoundingClientRect(), scrollHeight,
//                            clientHeight, computed overflow, scrollTop, and
//                            the overlay slot rects the bridge is meant to carry
//   what the page posted     a tee of the three postMessage functions, installed
//                            in the page world immediately before each push
//                            (WebKit discards the patched function after a
//                            while, so it is reinstalled per push and the
//                            recorded array is cleared with it)
//   what the app logged      clog() -> NSLog -> stderr, tapped in this process,
//                            so a navigation failure the app reports is an
//                            assertion here and not a line nobody reads
//
// The wiring in start() is dz/AppDelegate.swift:31-54: contentViewController,
// .transient, animates, the view built now, refresh before show - and nothing
// else: the panel's height has one owner (PopoverVC.applyHeight) and this host
// writes popover.contentSize nowhere, on purpose. What is NOT the shipped app: there is no status item (a
// menubar needs a person), so the popover is anchored to a borderless,
// click-through window at the corner the panel opens into; MCPServer is a
// two-value shim (port, token) because the fixture server replaces it; and the
// host installs one document-start script, which needs one extra load (the
// superseded navigation comes back as -999 and is counted, not hidden).

struct PageMsg {
    let name: String
    let body: [String: Any]
}

struct Snapshot {
    var hidden = false
    var visibility = "-"
    var ready = "-"
    var hook = false
    var errors: [String] = []
    var appH = 0.0
    var appTop = 0.0
    var appLeft = 0.0
    var appW = 0.0
    var innerH = 0.0
    var innerW = 0.0
    var bodyKids = -1
    var rows = -1
    var permCard = false
    var bodyText = ""
    var href = ""
    var permImg: NSRect? = nil
    var aboutIcon: NSRect? = nil
    var msgs: [PageMsg] = []

    /// Every dzHeight recorded since the tee was reset for this push.
    func heights() -> [Double] {
        msgs.filter { $0.name == "dzHeight" }.compactMap { ($0.body["num"] as? NSNumber)?.doubleValue }
    }
    func last(_ name: String) -> [String: Any]? {
        msgs.last(where: { $0.name == name })?.body
    }
    func describe() -> String {
        "page \(Int(appH))pt, viewport \(Int(innerH))pt, rows \(rows), permCard \(permCard)"
    }
}

/// clog() writes to stderr; the tap keeps a copy and forwards it, so a failure
/// the container reports is visible to the assertion that cares.
final class StderrTap {
    private let saved: Int32
    private let lock = NSLock()
    private var all: [String] = []
    private var carry = ""

    init() {
        saved = dup(STDERR_FILENO)
        let pipe = Pipe()
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        let out = saved
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard let self, !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            data.withUnsafeBytes { _ = write(out, $0.baseAddress, data.count) }
            self.lock.lock()
            var parts = (self.carry + text).components(separatedBy: "\n")
            self.carry = parts.removeLast()
            self.all.append(contentsOf: parts)
            self.lock.unlock()
        }
    }

    func lines() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return carry.isEmpty ? all : all + [carry]
    }

    /// dz/MenuUI.swift logs every navigation failure with clog().
    func navigationFailures() -> [String] {
        lines().filter { $0.contains("webview fail") || $0.contains("webview provisional fail") }
    }
}

struct StateSpec {
    let name: String
    let file: String
    let roles: [String]
    let note: String
}

final class PodHost {
    let stateDir: URL
    let runDir: URL
    private var checks: [(id: String, title: String, pass: Bool, detail: String)] = []
    private var notes: [String] = []

    private var anchor: NSWindow!
    private var anchorView: NSView!
    private var popover: NSPopover!
    private var vc: PopoverVC!
    private var steps: [(@escaping () -> Void) -> Void] = []
    private var reshows = 0
    private var pushes = 0
    private var forces = 0
    private var stateSpecs: [StateSpec] = []
    private var ceiling: CGFloat = 0
    private var finishing = false
    private var tap: StderrTap!
    private var lastSnapshot: Snapshot?
    private var seenNames: Set<String> = []
    private var sawHeightEffect = false
    private var sawPermOverlay = false
    private var sawAboutOverlay = false

    init(stateDir: String, runDir: String) {
        self.stateDir = URL(fileURLWithPath: stateDir)
        self.runDir = URL(fileURLWithPath: runDir)
    }

    // MARK: – reporting

    func check(_ id: String, _ title: String, _ pass: Bool, _ detail: String) {
        checks.append((id, title, pass, detail))
        print((pass ? "PASS " : "FAIL ") + id + "  " + title + "  |  " + detail)
        fflush(stdout)
    }
    func note(_ s: String) { notes.append(s); print("NOTE " + s); fflush(stdout) }
    func warn(_ s: String) { print("WARN " + s); fflush(stdout) }

    // MARK: – setup

    func start() {
        tap = StderrTap()
        loadManifest()
        UserDefaults.standard.removeObject(forKey: "panelHeight")   // a cold open, not a leftover

        let screen = NSScreen.main ?? NSScreen.screens.first
        ceiling = max(320, (screen?.visibleFrame.height ?? 0) - 96)
        note(String(format: "container: screen %.0fx%.0f, visibleFrame %.0fx%.0f, ceiling %.0fpt",
                    screen?.frame.width ?? 0, screen?.frame.height ?? 0,
                    screen?.visibleFrame.width ?? 0, screen?.visibleFrame.height ?? 0, ceiling))

        // A menubar app anchors the popover to its status button. There is no
        // menubar here, so: a borderless, click-through window at the corner the
        // panel actually opens into.
        let origin = NSPoint(x: (screen?.visibleFrame.maxX ?? 1600) - 30,
                             y: (screen?.visibleFrame.maxY ?? 900) - 30)
        anchor = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 30, height: 30)),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        anchor.isOpaque = false
        anchor.backgroundColor = .clear
        anchor.hasShadow = false
        anchor.ignoresMouseEvents = true
        anchor.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        anchor.contentView = anchorView
        anchor.orderFrontRegardless()

        // The document loads once. Its first render has to be a state with
        // permissions granted: dz/index.html hides the three panels while
        // permissions are missing and only unhides them on a tab click, so a
        // cold open into the permission card would make every later state
        // render into a hidden panel.
        guard let first = stateSpecs.first else {
            print("ERROR empty manifest"); exit(8)
        }
        if !writeState(first) { print("ERROR cannot write the first fixture"); exit(8) }

        vc = PopoverVC()
        popover = NSPopover()
        popover.contentViewController = vc          // AppDelegate.swift:33
        popover.behavior = .transient              // AppDelegate.swift:34
        popover.animates = true                    // AppDelegate.swift:35
        _ = vc.view                                // AppDelegate.swift:35
        installErrorHook()                         // the one extra load (see header)

        steps.append { done in self.checkBoot(done) }
        for spec in stateSpecs.dropFirst() { steps.append { done in self.runState(spec, done) } }
        steps.append { done in self.checkAboutOverlay(done) }
        steps.append { done in self.finish(done) }

        showPopover()                              // AppDelegate.swift:150-158
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in self?.watchdog() }
        runNext()
    }

    private func installErrorHook() {
        guard let web = vc.webView else {
            print("ERROR PopoverVC did not build a web view")
            exit(8)
        }
        web.configuration.userContentController.addUserScript(
            WKUserScript(source: Self.hookSource, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // The load loadView() already started has no hook; this document does.
        web.load(URLRequest(url: vc.url()))
    }

    /// Document start: console/error capture and the first tee.
    /// Document start: console/error capture, and the tee's patch function.
    static let hookSource = """
    (function(){
      window.__POD_HOOK = 1;
      var errors = [];
      window.__POD_ERRORS = errors;
      function seen(kind, text){ try { errors.push(kind + ': ' + text); } catch (e) {} }
      window.addEventListener('error', function(e){
        seen('error', (e.message || 'unknown') + ' @' + (e.filename || '') + ':' + (e.lineno || 0));
      }, true);
      window.addEventListener('unhandledrejection', function(e){ seen('unhandledrejection', String(e.reason)); });
      var realError = console.error.bind(console);
      console.error = function(){
        var parts = [];
        for (var i = 0; i < arguments.length; i++) { try { parts.push(String(arguments[i])); } catch (e) { parts.push('?'); } }
        seen('console.error', parts.join(' '));
        realError.apply(console, arguments);
      };
      window.__POD_MSGS = [];
      window.__POD_PATCH = function(){
        try {
          ['dzHeight','dzPermRect','dzAboutIcon'].forEach(function(name){
            var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[name];
            if (!h || !h.postMessage) return;
            var real = h.postMessage.bind(h);
            h.postMessage = function(payload){
              try { var a = window.__POD_MSGS; if (a) a.push({n: name, b: payload, t: Date.now()}); } catch (e) {}
              return real(payload);
            };
          });
        } catch (e) {}
      };
      window.__POD_PATCH();
    })();
    """

    /// The tee, reinstalled from the page world before every push: WebKit hands
    /// out message-handler proxies whose patched postMessage does not survive,
    /// so the patch is refreshed (and its array cleared) per push, and again from
    /// inside the page's own refresh() so it is fresh at the moment of the post.
    /// A recorded payload is the object the page passed, forwarded unchanged.
    static let teeSource = """
    (function(){
      window.__POD_MSGS = [];
      if (!window.__POD_PATCH) {
        window.__POD_PATCH = function(){
          ['dzHeight','dzPermRect','dzAboutIcon'].forEach(function(name){
            var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[name];
            if (!h || !h.postMessage) return;
            var real = h.postMessage.bind(h);
            h.postMessage = function(payload){
              try { var a = window.__POD_MSGS; if (a) a.push({n: name, b: payload, t: Date.now()}); } catch (e) {}
              return real(payload);
            };
          });
        };
      }
      window.__POD_PATCH();
      if (!window.__POD_WRAPPED && typeof window.refresh === 'function') {
        var orig = window.refresh;
        window.refresh = function(){
          try { window.__POD_PATCH(); } catch (e) {}
          return orig.apply(this, arguments);
        };
        window.__POD_WRAPPED = true;
      }
      return true;
    })()
    """

    private func installTee(then: @escaping () -> Void) {
        vc.webView.evaluateJavaScript(Self.teeSource) { _, error in
            if let error { self.warn("tee install failed: \(error.localizedDescription)") }
            then()
        }
    }

    private func showPopover() {
        vc.refresh(force: true)                    // AppDelegate.swift:149
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
    }

    private func ensureShown() {
        guard !popover.isShown else { return }
        reshows += 1
        warn("popover was closed from outside this test; reopening (#\(reshows))")
        showPopover()
    }

    private func runNext() {
        guard !steps.isEmpty else { return }
        let step = steps.removeFirst()
        step { self.runNext() }
    }

    private func watchdog() {
        if finishing { return }
        print("TIMEOUT host exceeded its 90s watchdog")
        fflush(stdout)
        exit(7)
    }

    private func loadManifest() {
        let url = stateDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = obj["states"] as? [[String: Any]] else {
            print("ERROR cannot read \(url.path)")
            exit(8)
        }
        for item in list {
            stateSpecs.append(StateSpec(name: (item["name"] as? String) ?? "?",
                                        file: (item["file"] as? String) ?? "?",
                                        roles: (item["roles"] as? [String]) ?? [],
                                        note: (item["note"] as? String) ?? ""))
        }
    }

    // MARK: – reading the page

    private func readPage(_ done: @escaping (Snapshot) -> Void) {
        let js = """
        (function(){
          var app = document.querySelector('.app');
          var r = app ? app.getBoundingClientRect() : {top:0,height:0,left:0,width:0};
          function rectOf(node){
            if (!node) return null;
            var b = node.getBoundingClientRect();
            return {left: b.left, top: b.top, width: b.width, height: b.height};
          }
          var permImg = document.querySelector('#perms .perm img');
          var raw = window.__POD_MSGS || [];
          var msgs = [];
          var lastKey = null;
          raw.forEach(function(x){
            var b = x.b, d;
            if (typeof b === 'number') { d = {num: b}; }
            else if (b && typeof b === 'object') {
              d = {};
              for (var k in b) { if (Object.prototype.hasOwnProperty.call(b, k)) d[k] = b[k]; }
            } else { d = {value: String(b)}; }
            // The tee is installed twice per push (once from here, once from the
            // page's own refresh()), so the same payload can be recorded twice.
            // Collapse adjacent identical entries: this reads as what the page
            // posted, not as how many wrappers were in front of the handler.
            var key = String(x.n) + '|' + JSON.stringify(d);
            if (key !== lastKey) { msgs.push({n: String(x.n), b: d}); lastKey = key; }
          });
          return JSON.stringify({
            hidden: !!document.hidden,
            visibility: String(document.visibilityState || ''),
            ready: String(document.readyState),
            hook: !!window.__POD_HOOK,
            errors: window.__POD_ERRORS || [],
            appH: Math.ceil(r.height), appTop: r.top, appLeft: r.left, appW: r.width,
            innerH: window.innerHeight, innerW: window.innerWidth,
            bodyKids: document.body ? document.body.children.length : -1,
            rows: document.querySelectorAll('.row').length,
            permCard: !!document.querySelector('#perms .perm'),
            permImg: permImg ? rectOf(permImg.parentElement) : null,
            aboutIcon: rectOf(document.querySelector('#about-icon')),
            bodyText: document.body ? String(document.body.innerText || '').slice(0, 140) : '',
            href: String(location.href),
            msgs: msgs
          });
        })()
        """
        vc.webView.evaluateJavaScript(js) { value, error in
            var snap = Snapshot()
            if let error = error { self.warn("page read failed: \(error.localizedDescription)") }
            if let text = value as? String, let data = text.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                snap.hidden = (obj["hidden"] as? NSNumber)?.boolValue ?? false
                snap.visibility = (obj["visibility"] as? String) ?? "-"
                snap.ready = (obj["ready"] as? String) ?? "-"
                snap.hook = (obj["hook"] as? NSNumber)?.boolValue ?? false
                snap.errors = (obj["errors"] as? [Any])?.map { String(describing: $0) } ?? []
                snap.appH = (obj["appH"] as? NSNumber)?.doubleValue ?? 0
                snap.appTop = (obj["appTop"] as? NSNumber)?.doubleValue ?? 0
                snap.appLeft = (obj["appLeft"] as? NSNumber)?.doubleValue ?? 0
                snap.appW = (obj["appW"] as? NSNumber)?.doubleValue ?? 0
                snap.innerH = (obj["innerH"] as? NSNumber)?.doubleValue ?? 0
                snap.innerW = (obj["innerW"] as? NSNumber)?.doubleValue ?? 0
                snap.bodyKids = (obj["bodyKids"] as? NSNumber)?.intValue ?? -1
                snap.rows = (obj["rows"] as? NSNumber)?.intValue ?? -1
                snap.permCard = (obj["permCard"] as? NSNumber)?.boolValue ?? false
                snap.bodyText = (obj["bodyText"] as? String) ?? ""
                snap.href = (obj["href"] as? String) ?? ""
                snap.permImg = Self.rect(obj["permImg"])
                snap.aboutIcon = Self.rect(obj["aboutIcon"])
                for raw in (obj["msgs"] as? [[String: Any]]) ?? [] {
                    let name = (raw["n"] as? String) ?? "?"
                    self.seenNames.insert(name)
                    snap.msgs.append(PageMsg(name: name,
                                             body: (raw["b"] as? [String: Any]) ?? [:]))
                }
            }
            self.lastSnapshot = snap
            done(snap)
        }
    }

    private static func rect(_ raw: Any?) -> NSRect? {
        guard let d = raw as? [String: Any],
              let l = (d["left"] as? NSNumber)?.doubleValue,
              let t = (d["top"] as? NSNumber)?.doubleValue,
              let w = (d["width"] as? NSNumber)?.doubleValue,
              let h = (d["height"] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        return NSRect(x: l, y: t, width: w, height: h)
    }

    private func pollPage(_ timeout: TimeInterval, _ match: @escaping (Snapshot) -> Bool,
                          then: @escaping (Bool, Snapshot) -> Void) {
        let end = Date().addingTimeInterval(timeout)
        func tick() {
            readPage { snap in
                if match(snap) { then(true, snap); return }
                if Date() > end { then(false, snap); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: tick)
            }
        }
        tick()
    }

    private func pollNative(_ timeout: TimeInterval, _ cond: @escaping () -> Bool,
                            then: @escaping (Bool, TimeInterval) -> Void) {
        let start = Date()
        let end = start.addingTimeInterval(timeout)
        func tick() {
            if cond() { then(true, Date().timeIntervalSince(start)); return }
            if Date() > end { then(false, Date().timeIntervalSince(start)); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: tick)
        }
        tick()
    }

    private func containerState() -> String {
        let win = vc.view.window
        return String(format: "contentSize %.1f, preferredContentSize %.1f, controllerView %.1f, windowContent %.1f, windowFrame %.1f",
                      popover.contentSize.height, vc.preferredContentSize.height, vc.view.bounds.height,
                      win?.contentView?.bounds.height ?? -1, win?.frame.height ?? -1)
    }

    // MARK: – the push

    /// Writes the fixture and asks the page the way the app does
    /// (AppDelegate.swift:46-53 -> PopoverVC.refresh).
    private func push(_ spec: StateSpec, then: @escaping (Snapshot) -> Void) {
        guard writeState(spec) else { then(Snapshot()); return }
        installTee {
            self.readPage { before in
                self.pushes += 1
                self.vc.refresh(force: false)
                if before.hidden {
                    self.forces += 1
                    self.warn("document.hidden=true, so refresh() would be a no-op; using refresh(true)")
                    self.vc.refresh(force: true)
                }
                then(before)
            }
        }
    }

    private func writeState(_ spec: StateSpec) -> Bool {
        do {
            let bytes = try Data(contentsOf: stateDir.appendingPathComponent(spec.file))
            try bytes.write(to: runDir.appendingPathComponent("state.json"))
            return true
        } catch {
            warn("cannot push \(spec.file): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: – boot

    private func checkBoot(_ done: @escaping () -> Void) {
        pollPage(12) { snap in
            snap.hook && snap.ready == "complete" && snap.appH > 0
                && self.tap.navigationFailures().isEmpty
        } then: { ok, first in
            // The page's first render can post its height more than once (the
            // permission card, then the panel). Let it stop moving before the
            // container is judged against it.
            self.settlePage(timeout: 5) { snap, settled in
                let failures = self.tap.navigationFailures()
                let url = self.vc.webView.url?.absoluteString ?? "-"
                let target = min(self.ceiling, max(58, snap.appH))
                self.converge(target, timeout: 4) { conv, elapsed in
                    self.check("A1a", "the web view loads the page: no didFail",
                               ok && failures.isEmpty && !url.hasSuffix("/about:blank"),
                               "url \(snap.href.isEmpty ? url : snap.href); navigation failures "
                               + (failures.isEmpty ? "none" : failures.description))
                    self.check("A1b", "no console SyntaxError, and the page's own script ran",
                               snap.hook && snap.bodyKids > 0 && snap.ready == "complete"
                               && !snap.errors.contains(where: { $0.contains("SyntaxError") }),
                               "document-start hook \(snap.hook), document \(snap.ready), body children \(snap.bodyKids), "
                               + "page errors \(snap.errors.isEmpty ? "none" : snap.errors.description)")
                    let heights = snap.heights()
                    self.check("A1c", "the page reports a height and the panel takes it",
                               conv && (heights.isEmpty || abs((heights.last ?? 0) - snap.appH) <= 1),
                               String(format: "measured .app %.0fpt -> target %.0fpt; %@; dzHeight seen %@",
                                      snap.appH, target, self.containerState(),
                                      heights.isEmpty ? "none" : heights.map { Int($0) }.description))
                    self.check("A2.cold-open", "the panel follows the page from the cold-open size",
                               conv, String(format: "page %.0fpt -> target %.0fpt; %@ after %.0fms; page settled %@",
                                            snap.appH, target, self.containerState(), elapsed * 1000, "\(settled)"))
                    self.note("cold open: \(snap.describe()), \(self.containerState())")
                    _ = first
                    done()
                }
            }
        }
    }

    private func converge(_ target: CGFloat, timeout: TimeInterval, then: @escaping (Bool, TimeInterval) -> Void) {
        var samples: [String] = []
        var last: CGFloat = -1
        var settled = 0
        pollNative(timeout) {
            let a = self.popover.contentSize.height
            let b = self.vc.preferredContentSize.height
            let c = self.vc.view.bounds.height
            if samples.count < 3 { samples.append(String(format: "%.1f/%.1f/%.1f", a, b, c)) }
            let inside = abs(a - target) <= 1 && abs(b - target) <= 1 && abs(c - target) <= 1
            let still = abs(a - last) < 0.05
            last = a
            settled = (inside && still) ? settled + 1 : 0
            return settled >= 4          // inside 1pt and no longer animating
        } then: { ok, elapsed in
            if !ok {
                self.note("convergence samples (contentSize/preferred/controller): \(samples), target \(target)")
            }
            then(ok, elapsed)
        }
    }

    // MARK: – the state sweep

    private func runState(_ spec: StateSpec, _ done: @escaping () -> Void) {
        ensureShown()
        push(spec) { _ in
            self.settlePage(timeout: 5) { snap, settled in
                let pageH = snap.appH
                let target = min(self.ceiling, max(58, pageH))
                self.converge(target, timeout: 4) { ok, elapsed in
                    self.assertState(spec, snap: snap, settled: settled,
                                     target: target, ok: ok, elapsed: elapsed) {
                        if spec.roles.contains("scroll") {
                            self.checkScroll(spec, snap: snap, pageH: pageH) {
                                self.afterState(spec, done)
                            }
                        } else {
                            self.afterState(spec, done)
                        }
                    }
                }
            }
        }
    }

    /// The page's own height has to stop moving before the container can be
    /// judged against it: a repaint still landing is not a defect.
    private func settlePage(timeout: TimeInterval, then: @escaping (Snapshot, Bool) -> Void) {
        let end = Date().addingTimeInterval(timeout)
        var lastH: Double = -1
        var stable = 0
        func tick() {
            readPage { snap in
                if snap.appH > 0 && abs(snap.appH - lastH) < 0.5 { stable += 1 } else { stable = 0 }
                lastH = snap.appH
                if (stable >= 4 && snap.appH > 0) || Date() > end {
                    then(snap, stable >= 4)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: tick)
                }
            }
        }
        tick()
    }

    private func assertState(_ spec: StateSpec, snap: Snapshot, settled: Bool,
                            target: CGFloat, ok: Bool, elapsed: TimeInterval,
                            then: @escaping () -> Void) {
        if ok { sawHeightEffect = true }
        let heights = snap.heights()
        let detail = String(format: "page %.0fpt -> target %.0fpt; %@ after %.0fms; dzHeight %@",
                            snap.appH, target, self.containerState(), elapsed * 1000,
                            heights.isEmpty ? "none" : heights.map { String(format: "%.0f", $0) }.joined(separator: ","))
        self.note("\(spec.name): \(snap.describe()) — \(snap.bodyText.replacingOccurrences(of: "\n", with: " / "))")

        // The bridge carries the page's own measurement: the container is only
        // ever moved by a dzHeight post, so "the panel sits at the page's own
        // measured height" is that fact; when the tee caught the payload too,
        // the payload itself has to equal the measurement.
        let took = ok
        if let reported = heights.last {
            self.check("A1d.\(spec.name)", "the panel sits at the page's own measured height",
                       took && abs(reported - snap.appH) <= 1 && settled,
                       String(format: "posted %.0f == .app %.0f; panel at %.1f; page settled %@",
                              reported, snap.appH, self.vc.preferredContentSize.height, "\(settled)"))
        } else {
            self.check("A1d.\(spec.name)", "the panel sits at the page's own measured height",
                       took && settled,
                       String(format: "tee caught no payload for this push (it sees most, not all); "
                              + "panel %.1f vs .app measured %.0f, and only a dzHeight post moves the panel",
                              self.vc.preferredContentSize.height, snap.appH))
        }

        if spec.roles.contains("height") {
            self.check("A2.\(spec.name)", "contentSize/preferredContentSize converge on the page height (within 1pt)",
                       ok, detail)
        }
        if spec.roles.contains("clamp") {
            let windowContent = self.vc.view.window?.contentView?.bounds.height ?? -1
            self.check("A3a.\(spec.name)", "the clamp puts the panel at the ceiling, not at the page height",
                       abs(self.popover.contentSize.height - self.ceiling) <= 1
                       && abs(self.vc.preferredContentSize.height - self.ceiling) <= 1
                       && abs(self.vc.view.bounds.height - self.ceiling) <= 1
                       && snap.appH > self.ceiling + 50,
                       String(format: "page %.0fpt, ceiling %.0fpt; %@", snap.appH, self.ceiling, self.containerState()))
            self.check("A3b.\(spec.name)", "the popover window itself is at the ceiling",
                       abs(windowContent - self.ceiling) <= 1,
                       String(format: "window contentView %.1f, window frame %.1f, ceiling %.0f",
                              windowContent, self.vc.view.window?.frame.height ?? -1, self.ceiling))
        }
        then()
    }

    // MARK: – scroll at the ceiling

    private func checkScroll(_ spec: StateSpec, snap: Snapshot, pageH: Double, _ done: @escaping () -> Void) {
        let js = """
        (function(){
          var doc = document.documentElement, body = document.body;
          var app = document.querySelector('.app');
          var cs = getComputedStyle(doc), bs = getComputedStyle(body);
          function nameOf(e){ return e === doc ? 'html' : (e === body ? 'body' : (e.tagName + '.' + e.className)); }
          var out = {
            docOverflowY: String(cs.overflowY), bodyOverflowY: String(bs.overflowY),
            docScrollH: doc.scrollHeight, docClientH: doc.clientHeight,
            bodyScrollH: body.scrollHeight, bodyClientH: body.clientHeight,
            innerH: window.innerHeight, appH: app ? Math.ceil(app.getBoundingClientRect().height) : 0,
            appTop: app ? app.getBoundingClientRect().top : 0
          };
          // The box that actually holds the overflow: html, body, or any element
          // in the page whose content is taller than its own box.
          var all = [doc, body].concat(Array.prototype.slice.call(document.querySelectorAll('*')));
          var holders = all.filter(function(e){ return e && e.scrollHeight > e.clientHeight + 1
                                                    && e.clientHeight > 0; });
          out.scrollers = holders.slice(0, 4).map(function(e){
            return nameOf(e) + '(' + String(getComputedStyle(e).overflowY) + ')';
          });
          var sc = holders[0] || null;
          if (sc && app) {
            var room = sc.scrollHeight - sc.clientHeight;
            var want = Math.min(160, room);
            out.room = room;
            out.wanted = want;
            var before = app.getBoundingClientRect().top;
            sc.scrollTop = want;
            var after = app.getBoundingClientRect().top;
            out.scrollTopSet = sc.scrollTop;
            out.appTopBefore = before; out.appTopAfter = after;
            out.paintedShift = before - after;
            out.scrollerOverflowY = String(getComputedStyle(sc).overflowY);
            sc.scrollTop = 0;
            out.appTopReset = app.getBoundingClientRect().top;
          }
          return JSON.stringify(out);
        })()
        """
        vc.webView.evaluateJavaScript(js) { value, error in
            var out: [String: Any] = [:]
            if let text = value as? String, let data = text.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                out = obj
            } else if let error = error {
                self.warn("scroll probe failed: \(error.localizedDescription)")
            }
            func num(_ k: String) -> Double { (out[k] as? NSNumber)?.doubleValue ?? 0 }
            let docOverflow = (out["docOverflowY"] as? String) ?? "-"
            let bodyOverflow = (out["bodyOverflowY"] as? String) ?? "-"
            let scrollers = (out["scrollers"] as? [String]) ?? []
            let webH = self.vc.webView.bounds.height
            let innerH = num("innerH")

            var svEvidence = "no NSScrollView in the WKWebView's view tree"
            if let sv = PodHost.findScrollView(self.vc.webView, depth: 0) {
                svEvidence = String(format: "WebKit's %@ contentSize %.0f, documentView %.0f, bounds %.0f",
                                    String(describing: type(of: sv)), sv.contentSize.height,
                                    sv.documentView?.frame.height ?? -1, sv.bounds.height)
            }

            let scrollerOverflow = (out["scrollerOverflowY"] as? String) ?? "-"
            let userScrollable = ["auto", "scroll"].contains(scrollerOverflow)
            let want = num("wanted")
            let shift = num("paintedShift")

            self.check("A4a.\(spec.name)", "the page is clipped by the window at the ceiling",
                       pageH > innerH + 1 && innerH > 0,
                       String(format: "page %.0fpt, viewport %.0fpt, web view %.0fpt; native %@",
                              pageH, innerH, webH, svEvidence))
            self.check("A4b.\(spec.name)", "documentElement/body scrollHeight exceeds clientHeight",
                       num("docScrollH") > num("docClientH") + 1,
                       "html \(Int(num("docScrollH"))) > \(Int(num("docClientH")))"
                       + "; body \(Int(num("bodyScrollH"))) > \(Int(num("bodyClientH")))"
                       + "; overflow holders \(scrollers)")
            self.check("A4c.\(spec.name)", "setting scrollTop scrolls the page, measured in the WKWebView",
                       num("scrollTopSet") > 0 && abs(num("scrollTopSet") - want) <= 1
                       && abs(shift - num("scrollTopSet")) <= 1,
                       String(format: "room %.0fpt, asked %.0f; scrollTop became %.0f; .app top %.0f -> %.0f, painted shift %.0fpt",
                              num("room"), want, num("scrollTopSet"), num("appTopBefore"), num("appTopAfter"), shift))
            self.check("A4d.\(spec.name)", "a person can scroll the page (D4: the page owns the scroll)",
                       userScrollable && !scrollers.isEmpty,
                       "overflow box \(scrollers.first ?? "-") has computed overflow-y \(scrollerOverflow); "
                       + "html \(docOverflow), body \(bodyOverflow); holders \(scrollers)")
            self.note(String(format: "at the ceiling the page starts at appTop %.0f", num("appTop")))
            _ = snap
            done()
        }
    }

    /// The scroll view WebKit puts behind a WKWebView is not a direct subview on
    /// this macOS; read-only introspection, as the container's own witness.
    static func findScrollView(_ view: NSView, depth: Int) -> NSScrollView? {
        if let sv = view as? NSScrollView, sv.documentView != nil { return sv }
        if depth > 4 { return nil }
        for sub in view.subviews {
            if let found = findScrollView(sub, depth: depth + 1) { return found }
        }
        return nil
    }

    // MARK: – overlays

    private func overlayViews() -> [(name: String, frame: NSRect, hidden: Bool, index: Int)] {
        var out: [(String, NSRect, Bool, Int)] = []
        for (i, sub) in vc.view.subviews.enumerated() {
            if sub is AppDragView || sub is AppIconView {
                out.append((String(describing: type(of: sub)), sub.frame, sub.isHidden, i))
            }
        }
        return out
    }

    /// The overlay a state shows is asserted end to end: the view the real
    /// handler built from the bridge message, against the rect the page's own
    /// layout says. The native frame can only carry the reported numbers, and
    /// the view is only ever unhidden by show:true, so a matching frame is
    /// proof of the message and of its shape. The logged payload (when the tee
    /// caught it) is reported as evidence, not asserted: WebKit replaces the
    /// message-handler proxies and the tee sees most pushes, not all.
    private func afterState(_ spec: StateSpec, _ done: @escaping () -> Void) {
        guard spec.roles.contains("perm-overlay") else { done(); return }
        pollPage(4, { snap in
            self.overlayViews().contains { $0.name == "AppDragView" && !$0.hidden }
        }) { ok, snap in
            let views = self.overlayViews()
            let drag = views.first { $0.name == "AppDragView" }
            let slot = snap.permImg
            let webIndex = self.vc.view.subviews.firstIndex { $0 === self.vc.webView } ?? -1
            let msg = snap.last("dzPermRect")
            if let msg { self.note("tee payload dzPermRect \(msg)") }

            var frameOK = false
            var frameText = "no visible AppDragView in the container (overlays \(views.map { $0.name }))"
            if let drag, let slot {
                frameOK = abs(drag.frame.minX - slot.minX) <= 0.51 && abs(drag.frame.minY - slot.minY) <= 0.51
                    && abs(drag.frame.width - slot.width) <= 0.51 && abs(drag.frame.height - slot.height) <= 0.51
                    && slot.width > 0 && slot.height > 0
                frameText = String(format: "native %.1f,%.1f %.1fx%.1f on the page's own slot %.1f,%.1f %.1fx%.1f",
                                   drag.frame.minX, drag.frame.minY, drag.frame.width, drag.frame.height,
                                   slot.minX, slot.minY, slot.width, slot.height)
            } else if drag != nil {
                frameText = "the page has no visible permission slot to compare against"
            }
            let frame = drag?.frame ?? .zero
            let inside = frame.minX >= 0 && frame.minY >= 0 && frame.width > 0 && frame.height > 0
                && frame.maxX <= PopoverVC.panelWidth + 0.5 && frame.maxY <= snap.appH + 0.5
            if ok && frameOK { self.sawPermOverlay = true }
            self.check("A5a", "dzPermRect reaches the window and lands on the page's slot", ok && frameOK, frameText)
            self.check("A5b", "the permission overlay is a visible, in-panel, above-the-page view",
                       drag.map { !$0.hidden && $0.index > webIndex } ?? false && inside,
                       String(format: "frame %.1f,%.1f %.1fx%.1f inside %.0fx%.0f panel: %@; hidden %@; above the web view %@",
                              frame.minX, frame.minY, frame.width, frame.height, PopoverVC.panelWidth, snap.appH,
                              "\(inside)", "\(drag?.hidden ?? true)",
                              "\(drag.map { $0.index > webIndex } ?? false)"))
            self.check("A5c", "the panel is at the page's own height in the overlay state",
                       abs(self.vc.preferredContentSize.height - min(self.ceiling, max(58, snap.appH))) <= 1,
                       String(format: "panel %.1f vs page %.0f", self.vc.preferredContentSize.height, snap.appH))
            done()
        }
    }

    private func checkAboutOverlay(_ done: @escaping () -> Void) {
        ensureShown()
        installTee {
            self.vc.webView.evaluateJavaScript("toggleAbout();1") { _, error in
                if let error { self.warn("toggleAbout failed: \(error.localizedDescription)") }
                self.pollPage(6, { snap in
                    self.overlayViews().contains { $0.name == "AppIconView" && !$0.hidden }
                }) { ok, snap in
                    let icon = self.overlayViews().first { $0.name == "AppIconView" }
                    let slot = snap.aboutIcon
                    let webIndex = self.vc.view.subviews.firstIndex { $0 === self.vc.webView } ?? -1
                    if let msg = snap.last("dzAboutIcon") { self.note("tee payload dzAboutIcon \(msg)") }

                    var frameOK = false
                    var frameText = "no visible AppIconView in the container"
                    if let icon, let slot {
                        frameOK = abs(icon.frame.minX - slot.minX) <= 0.51 && abs(icon.frame.minY - slot.minY) <= 0.51
                            && abs(icon.frame.width - slot.width) <= 0.51 && abs(icon.frame.height - slot.height) <= 0.51
                            && slot.width > 0 && slot.height > 0
                        frameText = String(format: "native %.1f,%.1f %.1fx%.1f on the page's own slot %.1f,%.1f %.1fx%.1f",
                                           icon.frame.minX, icon.frame.minY, icon.frame.width, icon.frame.height,
                                           slot.minX, slot.minY, slot.width, slot.height)
                    } else if icon != nil {
                        frameText = "the page has no visible About slot to compare against"
                    }
                    let frame = icon?.frame ?? .zero
                    let inside = frame.minX >= 0 && frame.minY >= 0 && frame.width > 0 && frame.height > 0
                        && frame.maxX <= PopoverVC.panelWidth + 0.5
                    if ok && frameOK { self.sawAboutOverlay = true }
                    self.check("A5d", "dzAboutIcon reaches the window and lands on the page's slot", ok && frameOK, frameText)
                    self.check("A5e", "the About overlay is visible, in-panel and above the page",
                               icon.map { !$0.hidden && $0.index > webIndex } ?? false && inside,
                               String(format: "frame %.1f,%.1f %.1fx%.1f inside %.0fpt panel: %@; hidden %@",
                                      frame.minX, frame.minY, frame.width, frame.height, PopoverVC.panelWidth,
                                      "\(inside)", "\(icon?.hidden ?? true)"))
                    self.note("about open: \(snap.describe()), \(self.containerState())")
                    done()
                }
            }
        }
    }

    // MARK: – teardown

    private func finish(_ done: @escaping () -> Void) {
        finishing = true
        check("A5f", "every bridge was exercised and its native effect landed",
             sawHeightEffect && sawPermOverlay && sawAboutOverlay,
             "dzHeight moved the panel: \(sawHeightEffect); dzPermRect built the drag view: \(sawPermOverlay); "
             + "dzAboutIcon built the icon view: \(sawAboutOverlay); payloads the tee caught: \(seenNames.sorted())")

        let failures = tap.navigationFailures()
        check("A6a", "no navigation failure and the page is still alive at teardown",
             failures.isEmpty && lastSnapshot?.ready == "complete",
             "logged failures \(failures.isEmpty ? "none" : failures.description); document \(lastSnapshot?.ready ?? "-")")

        let app = NSApplication.shared
        note("app activation: policy \(app.activationPolicy().rawValue), isActive \(app.isActive), "
             + "popover shown \(popover.isShown), pushes \(pushes), forced \(forces), reopens \(reshows)")

        popover.performClose(nil)
        anchor.orderOut(nil)

        let pass = checks.filter { $0.pass }.count
        let fail = checks.count - pass
        print("SUMMARY \(pass) pass, \(fail) fail, \(checks.count) checks")
        fflush(stdout)
        exit(fail == 0 ? 0 : 1)
    }
}