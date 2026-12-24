import ApplicationServices
import CoreGraphics

// MARK: – AX (positional walk, scoped per lease)
struct AXNode { var idx: Int; var role: String; var title: String; var pos: CGPoint?; var size: CGSize?; var actions: [String]; var ref: AXUIElement }

/// One AX reading and what it was scoped to, so press can refuse a node that
/// belongs to another window or app than the lease it is acting under.
struct AXTreeSnapshot {
    let nodes: [AXNode]
    let truncated: Bool
    let timedOut: Bool
    let pid: Int32
    let wid: UInt32?
}

final class AXIndexStore {
    static let shared = AXIndexStore()
    private let lock = NSLock()
    private var bySession: [String: AXTreeSnapshot] = [:]
    private var globalEpoch: UInt64 = 0
    private var sessionEpochs: [String: UInt64] = [:]
    private var inflight: [String: Int] = [:]

    private func finishBuildLocked(_ sessionID: String) {
        let remaining = (inflight[sessionID] ?? 1) - 1
        if remaining > 0 {
            inflight[sessionID] = remaining
        } else {
            inflight.removeValue(forKey: sessionID)
            sessionEpochs.removeValue(forKey: sessionID)
        }
    }

    func build(sessionID: String, pid: Int32, wid: UInt32?, maxDepth: Int, limit: Int,
               deadline: Date? = nil) -> Bool {
        lock.lock()
        let buildGlobal = globalEpoch
        let buildSession = sessionEpochs[sessionID] ?? 0
        inflight[sessionID, default: 0] += 1
        lock.unlock()
        var nodes: [AXNode] = []
        var truncated = false
        var timedOut = false
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2.0)
        let scopedWid: UInt32? = (wid ?? 0) == 0 ? nil : wid
        let root: AXUIElement
        if let wid = scopedWid {
            guard let window = axWindowElement(pid: pid, wid: wid) else {
                // A failed build must not leave the previous reading usable by
                // press after the window has gone away.
                lock.lock()
                sessionEpochs[sessionID] = (sessionEpochs[sessionID] ?? 0) &+ 1
                bySession.removeValue(forKey: sessionID)
                finishBuildLocked(sessionID)
                lock.unlock()
                return false
            }
            root = window
        } else {
            root = app
        }
        axWalk(root, depth: 0, maxDepth: max(1, min(maxDepth, 64)), limit: max(1, min(limit, 20_000)),
               deadline: deadline, nodes: &nodes, truncated: &truncated, timedOut: &timedOut)
        lock.lock()
        let current = globalEpoch == buildGlobal
            && (sessionEpochs[sessionID] ?? 0) == buildSession
            && SessionStore.shared.find(id: sessionID) != nil
        if current {
            bySession[sessionID] = AXTreeSnapshot(nodes: nodes, truncated: truncated, timedOut: timedOut,
                                                  pid: pid, wid: scopedWid)
        }
        finishBuildLocked(sessionID)
        lock.unlock()
        return current
    }

    func nodes(sessionID: String) -> (nodes: [AXNode], truncated: Bool, timedOut: Bool)? {
        lock.lock(); defer { lock.unlock() }
        guard let tree = bySession[sessionID] else { return nil }
        if SessionStore.shared.find(id: sessionID) == nil {
            bySession.removeValue(forKey: sessionID)
            return nil
        }
        return (tree.nodes, tree.truncated, tree.timedOut)
    }

    func snapshot(sessionID: String) -> AXTreeSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let tree = bySession[sessionID] else { return nil }
        if SessionStore.shared.find(id: sessionID) == nil {
            bySession.removeValue(forKey: sessionID)
            return nil
        }
        return tree
    }

    func remove(sessionID: String) {
        lock.lock()
        if inflight[sessionID] != nil {
            sessionEpochs[sessionID] = (sessionEpochs[sessionID] ?? 0) &+ 1
        } else {
            sessionEpochs.removeValue(forKey: sessionID)
        }
        bySession.removeValue(forKey: sessionID)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        globalEpoch &+= 1
        sessionEpochs.removeAll()
        bySession.removeAll()
        lock.unlock()
    }
}

// MARK: – AX window lookup
func axElementWindowId(_ el: AXUIElement) -> UInt32? {
    if let fn = Sky.shared.AXGetWindowFn {
        var wid: CGWindowID = 0
        if fn(el, &wid) == 0, wid != 0 { return UInt32(wid) }
    }
    var pv: AnyObject?, sv: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
          let pv = pv, let sv = sv,
          CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    guard AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
    for w in windowList(onscreenOnly: false) {
        guard let b = w["bounds"] as? [String: Any],
              let x = b["X"] as? Double, let y = b["Y"] as? Double,
              let W = b["Width"] as? Double, let H = b["Height"] as? Double,
              abs(x - Double(p.x)) < 2, abs(y - Double(p.y)) < 2,
              abs(W - Double(s.width)) < 2, abs(H - Double(s.height)) < 2,
              let n = w["wid"] as? Int else { continue }
        return UInt32(n)
    }
    return nil
}

func axWindowElement(pid: Int32, wid: UInt32) -> AXUIElement? {
    guard wid != 0, AXIsProcessTrusted() else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 1.5)
    var windows: AnyObject?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
          let arr = windows as? [AXUIElement] else { return nil }
    for w in arr where axElementWindowId(w) == wid { return w }
    return nil
}

private func axWalk(_ el: AXUIElement, depth: Int, maxDepth: Int, limit: Int,
                    deadline: Date?, nodes: inout [AXNode], truncated: inout Bool,
                    timedOut: inout Bool) {
    if timedOut { return }
    if let deadline = deadline, Date() > deadline { timedOut = true; return }
    if depth > maxDepth { return }
    if nodes.count >= limit { truncated = true; return }
    var role: AnyObject?
    AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
    var title: AnyObject?
    for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] as [CFString] {
        var v: AnyObject?
        if AXUIElementCopyAttributeValue(el, attr, &v) == .success,
           let s = v as? String, !s.isEmpty {
            title = s as AnyObject
            break
        }
    }
    var pos: CGPoint?; var size: CGSize?
    var v: AnyObject?
    if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &v) == .success,
       let av = v, CFGetTypeID(av) == AXValueGetTypeID() {
        var p = CGPoint.zero
        if AXValueGetValue(av as! AXValue, .cgPoint, &p) { pos = p }
    }
    v = nil
    if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success,
       let av = v, CFGetTypeID(av) == AXValueGetTypeID() {
        var s = CGSize.zero
        if AXValueGetValue(av as! AXValue, .cgSize, &s) { size = s }
    }
    var acts: [String] = []
    var al: CFArray?
    if AXUIElementCopyActionNames(el, &al) == .success, let a = al as? [String] { acts = a }
    if !acts.isEmpty || pos != nil {
        nodes.append(AXNode(idx: nodes.count, role: (role as? String) ?? "?", title: (title as? String) ?? "",
                            pos: pos, size: size, actions: acts, ref: el))
    }
    var kids: AnyObject?
    if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success,
       let arr = kids as? [AXUIElement] {
        for k in arr {
            axWalk(k, depth: depth + 1, maxDepth: maxDepth, limit: limit, deadline: deadline,
                   nodes: &nodes, truncated: &truncated, timedOut: &timedOut)
            if timedOut { return }
        }
    } else if AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &kids) == .success,
              let arr = kids as? [AXUIElement] {
        for k in arr {
            axWalk(k, depth: depth + 1, maxDepth: maxDepth, limit: limit, deadline: deadline,
                   nodes: &nodes, truncated: &truncated, timedOut: &timedOut)
            if timedOut { return }
        }
    }
}

/// The element under a screen point, so a click can say what it landed on.
///
/// A menu row lives in a window of its own and a posted click there dismisses
/// the menu without failing, so the point is the only honest report of what
/// happened.
func axElementAt(screen: CGPoint) -> (role: String, title: String)? {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.5)
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(screen.x), Float(screen.y), &element) == .success,
          let element else { return nil }
    var role: AnyObject?
    AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
    var title = ""
    for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] as [CFString] {
        var value: AnyObject?
        if AXUIElementCopyAttributeValue(element, attr, &value) == .success,
           let text = value as? String, !text.isEmpty {
            title = text
            break
        }
    }
    return ((role as? String) ?? "?", title)
}

/// One node as data, for a consumer that would otherwise parse the text dump.
func axNodeJSON(_ n: AXNode) -> [String: Any] {
    var out: [String: Any] = ["index": n.idx, "role": n.role]
    if !n.title.isEmpty { out["title"] = String(n.title.prefix(120)) }
    if let p = n.pos { out["x"] = Double(p.x); out["y"] = Double(p.y) }
    if let s = n.size { out["width"] = Double(s.width); out["height"] = Double(s.height) }
    if !n.actions.isEmpty { out["actions"] = n.actions }
    return out
}

func axDump(sessionID: String, pid: Int32, wid: UInt32?, maxDepth: Int, limit: Int,
            deadline: Date? = nil) -> (text: String, timedOut: Bool)? {
    guard AXIndexStore.shared.build(sessionID: sessionID, pid: pid, wid: wid, maxDepth: maxDepth,
                                    limit: limit, deadline: deadline) else {
        return nil
    }
    guard let (nodes, truncated, timedOut) = AXIndexStore.shared.nodes(sessionID: sessionID) else {
        return ("", false)
    }
    var lines: [String] = []
    for n in nodes {
        var s = "[\(n.idx)] \(n.role)"
        if !n.title.isEmpty { s += " \"\(n.title.prefix(80))\"" }
        if let p = n.pos { s += String(format: " at %.0f,%.0f", p.x, p.y) }
        if let z = n.size { s += String(format: " size %.0fx%.0f", z.width, z.height) }
        if !n.actions.isEmpty { s += " actions=" + n.actions.joined(separator: ",") }
        lines.append(s)
    }
    if truncated { lines.append("(truncated at \(limit) nodes – raise maxNodes)") }
    return (lines.joined(separator: "\n"), timedOut)
}
