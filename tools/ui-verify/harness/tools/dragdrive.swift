// dragdrive - one slow drag of one Settings slider in a real WKWebView.
//
// Why this exists: the panel's sliders are dragged with a button held, and the
// thing that can kill that drag is the page rebuilding the row under the
// pointer. WebDriver cannot hold a button between moves (its click is atomic),
// and a synthetic DOM event never enters WebKit's own slider code. So this host
// loads the real page and delivers real NSEvents through the window's responder
// chain - the same path a trackpad takes - and reads the page after every move.
//
// Driven by a job JSON written by drag.py:
//   url, out, width, height, row, steps, settleMs, preTab,
//   settleRefresh, triggerAt, triggerJs, applyAfter, dragDy,
//   resizeAt, resizeHeight
//
// One JSON object on stdout (and at out): the press point, the row it found,
// one sample per move, the after-release samples, and the page's errors.

import Cocoa
import WebKit

final class Runner: NSObject, WKNavigationDelegate {
    let job: [String: Any]
    var web: WKWebView!
    var window: NSWindow!
    var samples: [[String: Any]] = []
    var notes: [String: Any] = [:]
    let steps: Int
    let settle: Double
    let rowLabel: String
    let triggerAt: Int
    let triggerJs: String
    let resizeAt: Int
    let resizeHeight: CGFloat
    let dragDy: CGFloat
    let settleRefresh: Bool
    let applyAfter: Bool
    let winW: CGFloat
    var winH: CGFloat
    var startX: CGFloat = 0
    var endX: CGFloat = 0
    var pressY: CGFloat = 0
    var finished = false

    init(_ job: [String: Any]) {
        self.job = job
        self.steps = (job["steps"] as? Int) ?? 40
        self.settle = ((job["settleMs"] as? Double) ?? 25) / 1000.0
        self.rowLabel = (job["row"] as? String) ?? "Audio rate"
        self.triggerAt = (job["triggerAt"] as? Int) ?? -1
        self.triggerJs = (job["triggerJs"] as? String) ?? ""
        self.resizeAt = (job["resizeAt"] as? Int) ?? -1
        self.resizeHeight = CGFloat((job["resizeHeight"] as? Double) ?? 0)
        self.dragDy = CGFloat((job["dragDy"] as? Double) ?? 0)
        self.settleRefresh = (job["settleRefresh"] as? Bool) ?? false
        self.applyAfter = (job["applyAfter"] as? Bool) ?? false
        self.winW = CGFloat((job["width"] as? Double) ?? 380)
        self.winH = CGFloat((job["height"] as? Double) ?? 620)
        super.init()
    }

    // MARK: - host

    func start() {
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: winW, height: winH), configuration: conf)
        web.navigationDelegate = self
        window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: winW, height: winH),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.backgroundColor = .white
        window.isOpaque = true
        window.orderFrontRegardless()
        if let u = URL(string: (job["url"] as? String) ?? "") {
            web.load(URLRequest(url: u))
        } else {
            fail("no url")
        }
    }

    func fail(_ why: String) { finish(extra: ["error": why]) }

    func js(_ body: String, _ done: @escaping (Any?) -> Void) {
        web.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let v): done(v)
            case .failure(let e): done(["__error": String(describing: e)])
            }
        }
    }

    func json(_ v: Any?) -> String {
        guard let v else { return "null" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        let wrapped: [String: Any] = ["v": v]
        if JSONSerialization.isValidJSONObject(wrapped),
           let d = try? JSONSerialization.data(withJSONObject: wrapped, options: [.sortedKeys]) {
            return String(data: d, encoding: .utf8) ?? "null"
        }
        return String(describing: v)
    }

    func poll(_ body: String, _ tries: Int, _ done: @escaping (Bool) -> Void) {
        js(body) { v in
            let truthy = (v as? Bool) ?? ((v as? NSNumber)?.boolValue ?? false)
            if truthy || tries <= 0 { done(truthy); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.poll(body, tries - 1, done) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        poll("return document.readyState === \"complete\" && !!document.querySelector(\".app\") && document.querySelectorAll(\".tabs [data-tab]\").length === 3", 200) { ok in
            if !ok { self.fail("page did not boot"); return }
            self.switchTab()
        }
    }

    // MARK: - the page

    func switchTab() {
        let pre = (job["preTab"] as? String) ?? "settings"
        js("return (() => { switchTab(\"" + pre + "\"); return document.querySelectorAll(\".tabs [data-tab]\").length; })()") { _ in
            self.poll("return document.querySelectorAll(\"#panel-settings .field\").length >= 2 && !!document.querySelector(\"#panel-settings .field input[type=range]\")", 100) { ok in
                if !ok { self.fail("settings rows did not render"); return }
                self.settleBeforeDrag()
            }
        }
    }

    /// The page after a tab switch, before any input.
    ///
    /// The state of interest is lastSig: the signature the panel was last
    /// painted from. If it still names the tab that was just replaced, the very
    /// next refresh() rebuilds the panel for no reason at all.
    func settleBeforeDrag() {
        let body = """
        return JSON.stringify({
          tab: tab,
          lastSig: (typeof lastSig === "string") ? lastSig : null,
          sig: (typeof state !== "undefined" && state) ? signature(state) : null,
          current: (typeof state !== "undefined" && state) ? (signature(state) === lastSig) : null,
          boxCount: document.querySelectorAll("#panel-settings .field").length,
          draft: JSON.stringify(draft.settings),
          errors: (window.__DZREK ? window.__DZREK.errors : [])
        })
        """
        js(body) { v in
            self.notes["beforeDrag"] = self.json(v)
            self.install()
        }
    }

    /// Wrap the three functions the diagnosis is about, after the panel exists.
    func install() {
        let instr = """
        return (() => {
          const r0 = document.querySelector("#panel-settings .field input[type=range]");
          window.__dragStats = {renders:0, refreshes:0, heights:0, rendersWhileHeld:0, refreshWhileHeld:0};
          window.__lastMove = null; window.__lastMoveTag = "none"; window.__capture = "none";
          document.addEventListener("pointermove", e => {
            window.__lastMove = e.target;
            window.__lastMoveTag = e.target && e.target.tagName ? (e.target.tagName + (e.target.id ? "#"+e.target.id : "." + (e.target.className ? String(e.target.className).split(" ")[0] : "?"))) : "document";
          }, true);
          document.addEventListener("pointerdown", e => {
            const t = e.target;
            if (t && t.tagName === "INPUT" && t.type === "range" && t.hasPointerCapture) window.__capture = t.hasPointerCapture(e.pointerId) ? "range:"+e.pointerId : "no-capture";
          }, true);
          const S = window.__dragStats;
          const R = window.render;
          window.render = function(s){ S.renders++; if (window.__dragRange && document.contains(window.__dragRange)) S.rendersWhileHeld++; return R.apply(this, arguments); };
          const F = window.refresh;
          window.refresh = async function(){ S.refreshes++; if (window.__dragRange && document.contains(window.__dragRange)) S.refreshWhileHeld++; return F.apply(this, arguments); };
          const H = window.postHeight;
          window.postHeight = function(){ S.heights++; return H.apply(this, arguments); };
          return 1;
        })()
        """
        js(instr) { _ in self.afterInstall() }
    }

    /// The page catching up with the state it already has, with nobody's hand on
    /// the panel: it must paint nothing. If it does, lastSig was stale and a drag
    /// starting now would have been rebuilt under the pointer.
    func afterInstall() {
        if !settleRefresh {
            self.measureRow()
            return
        }
        self.js("return refresh(false).then(() => 1)") { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.take("settle-refresh") { self.measureRow() }
            }
        }
    }

    /// The row's own rect and the value the row is on: the press is put on the
    /// thumb, not on the track, by mapping the value through the track's usable
    /// width.
    func measureRow() {
        let body = """
        return (() => {
          const f = Array.from(document.querySelectorAll("#panel-settings .field")).find(x => (x.querySelector(".label")||{textContent:""}).textContent === \(quote(rowLabel)));
          if (!f) return null;
          const r = f.querySelector("input[type=range]");
          if (!r) return null;
          const b = r.getBoundingClientRect();
          const n = f.querySelector("input[type=number]");
          const word = f.querySelector("div.value");
          window.__dragRange = r;
          return JSON.stringify({x:b.x, y:b.y, w:b.width, h:b.height, label:(f.querySelector(".label")||{}).textContent,
            min:r.min, max:r.max, step:r.step, value:r.value,
            box: n ? (n.hidden ? (word?word.textContent:null) : n.value) : (word?word.textContent:null)});
        })()
        """
        js(body) { v in
            guard let s = v as? String, let d = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else {
                self.fail("row not found: " + self.rowLabel); return
            }
            self.notes["row"] = d
            let x = CGFloat((d["x"] as? Double) ?? 0)
            let y = CGFloat((d["y"] as? Double) ?? 0)
            let w = CGFloat((d["w"] as? Double) ?? 160)
            let h = CGFloat((d["h"] as? Double) ?? 18)
            let minV = Double((d["min"] as? String) ?? "0") ?? 0
            let maxV = Double((d["max"] as? String) ?? "100") ?? 100
            let curV = Double((d["value"] as? String) ?? "0") ?? 0
            let vf = maxV > minV ? (curV - minV) / (maxV - minV) : 0
            // The thumb is a circle at the end of a track that stops half a
            // thumb short at each end; press its centre, not the track's.
            let thumb: CGFloat = 14
            let usable = max(1, w - thumb)
            // Exactly on the value the row is on: that is where the thumb is.
            let pressFrac = min(max(vf, 0.0), 1.0)
            self.startX = x + thumb / 2 + CGFloat(pressFrac) * usable
            let towards = vf > 0.5 ? 0.02 : 0.97
            self.endX = x + thumb / 2 + CGFloat(towards) * usable
            self.pressY = y + h / 2
            self.notes["valueFrac"] = vf
            self.notes["press"] = ["x": Double(self.startX), "y": Double(self.pressY),
                                   "endX": Double(self.endX), "rowX": Double(x), "rowW": Double(w),
                                   "towardsFrac": towards]
            self.pressAndGo()
        }
    }

    // MARK: - the drag

    func ev(_ type: NSEvent.EventType, _ cssX: CGFloat, _ cssY: CGFloat) -> NSEvent {
        let p = NSPoint(x: cssX, y: winH - cssY)
        return NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    func pressAndGo() {
        window.sendEvent(ev(.leftMouseDown, startX, pressY))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            self.take("press") { self.move(1) }
        }
    }

    func move(_ n: Int) {
        if n > steps {
            window.sendEvent(ev(.leftMouseUp, endX, pressY + dragDy))
            take("release") {
                // The release is what ends the hold; a deferred render is
                // requested synchronously by the page's pointerup handler, so
                // reading again a moment later says whether the panel caught up
                // without losing the value the person let go on.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    self.take("settled") {
                        if self.applyAfter { self.clickApply() } else { self.after() }
                    }
                }
            }
            return
        }
        let f = CGFloat(n) / CGFloat(steps)
        let x = startX + (endX - startX) * f
        window.sendEvent(ev(.leftMouseDragged, x, pressY + dragDy))
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
            if n == self.resizeAt && self.resizeHeight > 0 {
                // Candidate: the container resizes under the pointer mid-drag.
                self.winH = self.resizeHeight
                self.window.setContentSize(NSSize(width: self.winW, height: self.winH))
                self.web.frame = NSRect(x: 0, y: 0, width: self.winW, height: self.winH)
            }
            let trigger = (n == self.triggerAt)
            self.take("move-" + String(format: "%02d", n)) {
                if trigger && !self.triggerJs.isEmpty {
                    self.js(self.triggerJs) { v in
                        self.notes["triggerResult"] = self.json(v)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.move(n + 1) }
                    }
                } else {
                    self.move(n + 1)
                }
            }
        }
    }

    // MARK: - reading

    func sampleJs() -> String {
        return """
        return (() => {
          const r = window.__dragRange;
          const f = r ? r.closest(".field") : null;
          const n = f ? f.querySelector("input[type=number]") : null;
          // The number input and the zero stop's word both carry class "value",
          // so the word has to be asked for by its tag as well: the Auto stop
          // must read "Auto", not the hidden input's empty value.
          const word = f ? f.querySelector("div.value") : null;
          const b = r ? r.getBoundingClientRect() : {x:0,y:0,width:0,height:0};
          const S = window.__dragStats || {renders:0,refreshes:0,heights:0,rendersWhileHeld:0,refreshWhileHeld:0};
          const label = \(json(quote(rowLabel)));
          const live = Array.from(document.querySelectorAll("#panel-settings .field")).find(x => (x.querySelector(".label")||{textContent:""}).textContent === label);
          const lr = live ? live.querySelector("input[type=range]") : null;
          return JSON.stringify({
            t: Math.round(performance.now()*10)/10,
            value: r ? r.value : null,
            box: n ? (n.hidden ? (word ? word.textContent : null) : n.value) : (word ? word.textContent : null),
            same: !!(r && document.contains(r)),
            liveValue: lr ? lr.value : null,
            boxShown: n ? (n.hidden ? "word" : "number") : "paint",
            liveIsPressed: !!(lr && lr === r),
            active: document.activeElement ? document.activeElement.tagName : null,
            activeIsRange: document.activeElement === r,
            activePseudo: !!(r && r.matches(":active")),
            pointerOnRange: window.__lastMove === r,
            pointerCapture: window.__capture || "none",
            moveTarget: window.__lastMoveTag || "none",
            appH: Math.ceil(document.querySelector(".app").getBoundingClientRect().height),
            innerH: window.innerHeight,
            rectX: Math.round(b.x*10)/10,
            rectW: Math.round(b.width*10)/10,
            draft: JSON.stringify(draft.settings),
            renders: S.renders,
            refreshes: S.refreshes,
            heights: S.heights,
            rendersWhileHeld: S.rendersWhileHeld,
            held: (typeof sliderHeld !== "undefined") ? !!sliderHeld : null,
            deferred: (typeof deferredRender !== "undefined") ? !!deferredRender : null,
            sigFresh: (typeof state !== "undefined" && state) ? (signature(state) === lastSig) : null
          });
        })()
        """
    }

    func take(_ tag: String, _ done: @escaping () -> Void) {
        js(sampleJs()) { v in
            let s = (v as? String) ?? ""
            if let d = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] {
                var e = d
                e["tag"] = tag
                self.samples.append(e)
            } else {
                self.samples.append(["tag": tag, "error": s])
            }
            done()
        }
    }

    // MARK: - Apply

    func clickApply() {
        js("return (() => { const b = document.getElementById(\"apply-settings\"); if (!b) return null; const r = b.getBoundingClientRect(); return JSON.stringify({x:r.x,y:r.y,w:r.width,h:r.height,label:b.textContent,disabled:!!b.disabled}); })()") { v in
            guard let s = v as? String, let d = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else {
                self.notes["apply"] = "no button"; self.after(); return
            }
            self.notes["apply"] = d
            let x = CGFloat((d["x"] as? Double) ?? 0) + CGFloat((d["w"] as? Double) ?? 0) / 2
            let y = CGFloat((d["y"] as? Double) ?? 0) + CGFloat((d["h"] as? Double) ?? 0) / 2
            self.window.sendEvent(self.ev(.leftMouseDown, x, y))
            self.window.sendEvent(self.ev(.leftMouseUp, x, y))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                self.take("apply-click") { self.after() }
            }
        }
    }

    func after() {
        let body = """
        return JSON.stringify({
          draft: draft.settings,
          rendered: !!(window.__dragRange && document.contains(window.__dragRange)),
          errors: (window.__DZREK ? window.__DZREK.errors : []),
          unhandled: (window.__DZREK ? window.__DZREK.unhandled : [])
        })
        """
        js(body) { v in
            self.notes["after"] = self.json(v)
            self.finish(extra: [:])
        }
    }

    func quote(_ s: String) -> String {
        let d = try! JSONSerialization.data(withJSONObject: [s])
        let t = String(data: d, encoding: .utf8)!
        return String(t.dropFirst().dropLast())
    }

    func finish(extra: [String: Any]) {
        if finished { return }
        finished = true
        var out = notes
        for (k, v) in extra { out[k] = v }
        out["samples"] = samples
        out["job"] = job
        let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .prettyPrinted])
        let path = (job["out"] as? String) ?? "/tmp/drag.json"
        try! data.write(to: URL(fileURLWithPath: path))
        print(String(data: data, encoding: .utf8)!)
        exit(0)
    }
}

let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let raw = try! Data(contentsOf: URL(fileURLWithPath: path))
let job = (try! JSONSerialization.jsonObject(with: raw)) as! [String: Any]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let runner = Runner(job)
DispatchQueue.main.async { runner.start() }
app.run()