
// wk2x - render one dz panel state in a real WKWebView at 2x.
//
// Why this exists: WebDriver cannot set devicePixelRatio, and this Mac has no
// Retina display, so the only way to rasterise the panel at two device pixels
// per CSS pixel is to ask WebKit itself. A WKWebView with pageZoom = 2 in a
// 760 pt view lays the page out at 380 CSS px (the popover's own width,
// dz/MenuUI.swift:159) and gives window.devicePixelRatio == 2 and one device
// pixel per half CSS pixel - which is what a 2x panel does.
//
// Driven by a job file:  wk2x /path/job.json   -> one JSON object on stdout.
// It is the same engine the panel ships in, it adds no CSS, and it takes its
// page from the harness's own fixture server, so the document is identical to
// the one the 1x run photographs.
import Cocoa
import WebKit

struct Step { let js: String; let waitMs: Double; let key: String }

final class Runner: NSObject, WKNavigationDelegate {
    let job: [String: Any]
    var web: WKWebView!
    var window: NSWindow!
    var steps: [Step] = []
    var results: [[String: Any]] = []
    var index = 0
    var finished = false
    var failures: [String] = []
    var cssWidth: Double = 380
    var zoom: Double = 2
    var fixedCssHeight: Double = 0
    var bootJs: String = ""
    var collectJs: String = ""
    var timedJs: String = ""
    var outPng: String = ""
    var snapConfig: WKSnapshotConfiguration?

    init(job: [String: Any]) {
        self.job = job
        self.cssWidth = (job["cssWidth"] as? Double) ?? 380
        self.zoom = (job["zoom"] as? Double) ?? 2
        self.fixedCssHeight = (job["cssHeight"] as? Double) ?? 0
        self.bootJs = (job["waitBootJs"] as? String) ?? "return 1"
        self.collectJs = (job["collectJs"] as? String) ?? "return '{}'"
        self.timedJs = (job["timedJs"] as? String) ?? "return '{}'"
        self.outPng = (job["outPng"] as? String) ?? "/tmp/wk2x.png"
        if let raw = job["steps"] as? [[String: Any]] {
            for s in raw {
                steps.append(Step(js: (s["js"] as? String) ?? "return 1",
                                  waitMs: (s["waitMs"] as? Double) ?? 0,
                                  key: (s["key"] as? String) ?? ""))
            }
        }
        super.init()
    }

    func start(url: String) {
        let w = cssWidth * zoom
        let h = (fixedCssHeight > 0 ? fixedCssHeight : cssWidth) * zoom
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: w, height: h), configuration: conf)
        web.navigationDelegate = self
        web.pageZoom = zoom
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 28.0/255, green: 28.0/255, blue: 28.0/255, alpha: 1)
        window.isOpaque = true
        window.setFrameOrigin(NSPoint(x: (job["winX"] as? Double) ?? -20000,
                                      y: (job["winY"] as? Double) ?? -20000))
        window.alphaValue = CGFloat((job["winAlpha"] as? Double) ?? 1.0)
        window.orderFrontRegardless()
        if let u = URL(string: url) {
            web.load(URLRequest(url: u))
        } else {
            fail("bad url")
        }
    }

    func fail(_ why: String) {
        if finished { return }
        finished = true
        print("{\"ok\": false, \"error\": \(quote(why))}")
        exit(0)
    }

    func quote(_ s: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [s], options: [])
        let text = String(data: data, encoding: .utf8)!
        return String(text.dropFirst().dropLast())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        waitBoot(attempt: 0)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail("navigation failed: \(error)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail("provisional navigation failed: \(error)")
    }

    // evaluateJavaScript boxes a JS boolean as a number or a string depending on
    // the bridge, so the wait cannot assume a Swift Bool.
    static func truthy(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String { return s == "true" || s == "1" }
        return false
    }

    // callAsyncJavaScript, not evaluateJavaScript: every snippet here is written
    // the way the Safari driver wants it - a function body with an explicit
    // return - and one of them (the freeze) returns a promise. This runs the body
    // as an async function and awaits what it returns, so the same text works.
    func eval(_ js: String, _ done: @escaping (Any?) -> Void) {
        web.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                done(value)
            case .failure(let error):
                self.failures.append(String(describing: error))
                done(nil)
            }
        }
    }

    var bootTrace: [String] = []

    func waitBoot(attempt: Int) {
        if attempt > 300 {
            let trace = bootTrace.suffix(6).joined(separator: " | ")
            fail("page never booted (no dzHeight postMessage); last seen: \(trace)")
        }
        eval(bootJs) { value in
            if attempt % 20 == 0 || attempt < 3 {
                self.bootTrace.append("#\(attempt) " + String(describing: value))
            }
            let ok = Runner.truthy(value)
            if ok { self.afterBoot() }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.waitBoot(attempt: attempt + 1) } }
        }
    }

    func afterBoot() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.runStep() }
    }

    func sizeToContent(_ cssHeight: Double) {
        let w = cssWidth * zoom
        let h = cssHeight * zoom
        web.frame = NSRect(x: 0, y: 0, width: w, height: h)
        window.setContentSize(NSSize(width: w, height: h))
    }

    func runStep() {
        if index >= steps.count { return finish() }
        let step = steps[index]
        index += 1
        eval(step.js) { value in
            var record: [String: Any] = ["step": self.index, "js": step.js, "key": step.key]
            if let v = value { record["result"] = String(describing: v) }
            self.results.append(record)
            let next = { self.runStep() }
            if step.waitMs > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + step.waitMs / 1000.0, execute: next)
            } else {
                DispatchQueue.main.async(execute: next)
            }
        }
    }

    func finish() {
        // Size the window to the page the way the 1x harness does, unless the
        // job pinned a height (the window-clamped case, where the window is
        // shorter than the page on purpose).
        let sizeJs = "const a=document.querySelector('.app'); return a ? Math.ceil(a.getBoundingClientRect().height) : 0"
        eval(sizeJs) { value in
            let content = (value as? NSNumber)?.doubleValue ?? 0
            let target = self.fixedCssHeight > 0 ? self.fixedCssHeight : content
            self.sizeToContent(target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.eval(self.collectJs) { c in
                    let collect = (c as? String) ?? ""
                    self.eval(self.timedJs) { t in
                        let timed = (t as? String) ?? ""
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            self.snapshot(content: content, cssHeight: target, collect: collect, timed: timed)
                        }
                    }
                }
            }
        }
    }

    func snapshot(content: Double, cssHeight: Double, collect: String, timed: String) {
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = NSNumber(value: cssWidth * zoom)
        web.takeSnapshot(with: cfg) { image, error in
            guard let image = image, let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                self.fail("snapshot failed: \(String(describing: error))")
                return
            }
            do {
                try png.write(to: URL(fileURLWithPath: self.outPng))
            } catch {
                self.fail("cannot write \(self.outPng): \(error)")
                return
            }
            let payload: [String: Any] = [
                "ok": true,
                "dpr": self.web.deviceScaleFactorProbe(),
                "cssWidth": self.cssWidth,
                "zoom": self.zoom,
                "cssHeight": cssHeight,
                "contentHeight": content,
                "pngWidth": rep.pixelsWide,
                "pngHeight": rep.pixelsHigh,
                "collect": collect,
                "timed": timed,
                "steps": self.results,
                "failures": self.failures
            ]
            let data = try! JSONSerialization.data(withJSONObject: payload, options: [])
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write("\n".data(using: .utf8)!)
            self.finished = true
            exit(0)
        }
    }
}

extension WKWebView {
    // The page's own number is what matters; this is the view's, for the record.
    func deviceScaleFactorProbe() -> Double {
        return Double(window?.backingScaleFactor ?? 0)
    }
}

let args = CommandLine.arguments
guard args.count > 1, let data = FileManager.default.contents(atPath: args[1]),
      let job = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
    print("{\"ok\": false, \"error\": \"usage: wk2x <job.json>\"}")
    exit(2)
}
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let runner = Runner(job: job)
runner.start(url: (job["url"] as? String) ?? "about:blank")
DispatchQueue.main.asyncAfter(deadline: .now() + 40) {
    print("{\"ok\": false, \"error\": \"timed out\"}")
    exit(5)
}
app.run()
