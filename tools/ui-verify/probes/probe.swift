
import Cocoa
import WebKit

// ui-probes: a staged WKWebView host.
//
// Loads one page over the fixture server, then runs a list of JS stages in the
// page's own world. After every stage it prints the stage's return value and
// every dzHeight / dzPermRect / dzAboutIcon message the real bridge delivered
// since the previous stage - so a probe can assert on native state at a chosen
// instant instead of guessing from a timeline. Nothing here writes to the page.
//
// usage: probe <port> <width> <height> <stages.json>
//        stages.json = [{"js": "...", "waitMs": 0}, ...]

final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let web: WKWebView
    let port: Int
    let stages: [[String: Any]]
    var log: [[String: Any]] = []
    var printed = 0
    var index = 0
    var t0 = Date()
    var didFinishOnce = false

    init(port: Int, width: CGFloat, height: CGFloat, stages: [[String: Any]]) {
        self.port = port
        self.stages = stages
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: cfg)
        super.init()
        for name in ["dzHeight", "dzPermRect", "dzAboutIcon"] {
            web.configuration.userContentController.add(self, name: name)
        }
        // Probe-side bookkeeping only: capture page errors, add no nodes, no styles.
        let js = """
        (function(){ window.__PROBE_ERRORS = [];
          window.addEventListener('error', function(e){
            window.__PROBE_ERRORS.push(String(e.message) + ' @' + String(e.lineno)); });
          window.addEventListener('unhandledrejection', function(e){
            window.__PROBE_ERRORS.push('rejection: ' + String(e.reason)); });
        })();
        """
        web.configuration.userContentController.addUserScript(
            WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web.navigationDelegate = self
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = web
        win.setFrameOrigin(NSPoint(x: 80, y: 120))
        win.orderFrontRegardless()
        self.window = win
    }
    var window: NSWindow!

    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        let t = Int(Date().timeIntervalSince(t0) * 1000)
        log.append(["n": m.name, "b": jsonSafe(m.body), "t": t])
    }

    func start() {
        t0 = Date()
        web.load(URLRequest(url: URL(string: "http://127.0.0.1:" + String(port) + "/")!))
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        if didFinishOnce { return }
        didFinishOnce = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { self.next() }
    }

    func next() {
        if index >= stages.count {
            emit("DONE", "")
            NSApp.terminate(nil)
            return
        }
        let stage = stages[index]
        let js = (stage["js"] as? String) ?? "return null"
        let waitMs = (stage["waitMs"] as? Int) ?? 0
        web.callAsyncJavaScript(js, in: nil, in: .page) { result in
            var text = "null"
            switch result {
            case .success(let v):
                if let s = v as? String { text = s }
                else if v == nil { text = "null" }
                else if let d = try? JSONSerialization.data(withJSONObject: v as Any, options: [.fragmentsAllowed, .sortedKeys]), let s = String(data: d, encoding: .utf8) { text = s }
                else { text = String(describing: v) }
            case .failure(let e):
                text = "THREW " + String(describing: e).replacingOccurrences(of: "\n", with: " ")
            }
            self.emit("STAGE" + String(self.index), text)
            let stageTag = String(self.index)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(waitMs) / 1000.0) {
                self.flushLog(stageTag)
                self.index += 1
                self.next()
            }
        }
    }

    func flushLog(_ tag: String) {
        let slice = Array(log[printed...])
        printed = log.count
        let data = (try? JSONSerialization.data(withJSONObject: slice, options: [.sortedKeys])) ?? Data()
        emit("LOG" + tag, String(data: data, encoding: .utf8) ?? "[]")
    }

    func emit(_ tag: String, _ body: String) {
        print(tag + "\t" + (body.isEmpty ? "-" : body))
        fflush(stdout)
    }
}

func jsonSafe(_ v: Any) -> Any {
    if let d = v as? [String: Any] {
        var o: [String: Any] = [:]
        for (k, x) in d { o[k] = jsonSafe(x) }
        return o
    }
    if let a = v as? [Any] { return a.map { jsonSafe($0) } }
    if let n = v as? NSNumber { return n }
    if v is NSNull { return "null" }
    return String(describing: v)
}

let args = CommandLine.arguments
func arg(_ i: Int, _ fallback: String) -> String { args.count > i ? args[i] : fallback }
let port = Int(arg(1, "8811")) ?? 8811
let width = CGFloat(Double(arg(2, "380")) ?? 380)
let height = CGFloat(Double(arg(3, "700")) ?? 700)
let stagesPath = arg(4, "")
let stagesData = (try? Data(contentsOf: URL(fileURLWithPath: stagesPath))) ?? Data()
let stages = (try? JSONSerialization.jsonObject(with: stagesData)) as? [[String: Any]] ?? []
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let probe = Probe(port: port, width: width, height: height, stages: stages)
probe.start()
// Hard stop: a stage that never settles must not hang the gate.
DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
    print("TIMEOUT\t-"); fflush(stdout); NSApp.terminate(nil)
}
app.run()
