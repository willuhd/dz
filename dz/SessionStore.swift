import Cocoa
import Darwin

// MARK: – session store (in-memory only: leases + cursors)

/// 8 lowercase hex characters. Not cryptographic: short enough to read in a
/// menubar row and to type as an acquisitionId.
func shortID() -> String { String(UUID().uuidString.prefix(8).lowercased()) }

enum LeaseScope: String {
    case app
    case window
    case foreground
}

enum CoordSpace: String {
    case image
    case norm1000
    case screen
}

struct Session {
    var id: String
    /// The value the agent has to present. Same format as the id, generated
    /// once per lease so the menubar can show it and the user can read it back.
    var token: String
    var pid: Int32
    var agent: String?
    var appName: String
    var bid: String
    var scope: LeaseScope
    var wid: UInt32?
    var coordSpace: CoordSpace
    var windowTitle: String?
}

final class SessionStore {
    static let shared = SessionStore()
    private var lock = NSLock()
    private var byId: [String: Session] = [:]
    /// token -> lease id, so a presented token resolves without scanning.
    private var byToken: [String: String] = [:]
    private var cursors: [String: (Double, Double)] = [:]  // "session:wid" + "last:session"
    /// Last time a call touched this pid, kept after the lease is gone so the
    /// menubar can still say how long ago the app was used.
    private var lastTouch: [Int32: Date] = [:]

    enum LeaseError: Error {
        case held(Session)
        case invalidId(reason: String)
        case badRequest(String)
        case foregroundActive
    }

    private func sessionInfo(pid: Int32, wid: UInt32?) -> (name: String, bid: String, title: String?) {
        let name = pid == 0 ? "This Mac" : appNameForPid(pid)
        let bid = pid == 0 ? "?" : (NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid })?.bundleIdentifier ?? "?")
        return (name, bid, wid.flatMap { windowTitle(wid: $0) })
    }

    private func newSession(pid: Int32, scope: LeaseScope, wid: UInt32?, coordSpace: CoordSpace,
                            agent: String?, info: (name: String, bid: String, title: String?)) -> Session {
        Session(id: shortID(), token: shortID(), pid: pid, agent: agent, appName: info.name, bid: info.bid,
                scope: scope, wid: wid, coordSpace: coordSpace, windowTitle: info.title)
    }

    func acquire(pid: Int32, scope: LeaseScope, wid: UInt32?, coordSpace: CoordSpace, agent: String?) -> Result<Session, LeaseError> {
        let info = sessionInfo(pid: pid, wid: scope == .app ? nil : wid)
        lock.lock(); defer { lock.unlock() }
        // The foreground grant is a global hard preemption. acquireForeground
        // installs it under this same lock, so checking here is atomic with
        // the revoke-and-grant commit in ForegroundCoordinator.approve.
        if byId.values.contains(where: { $0.scope == .foreground }) {
            return .failure(.foregroundActive)
        }
        let existing = byId.values.filter { $0.pid == pid }
        switch scope {
        case .app:
            if let held = existing.first { return .failure(.held(held)) }
        case .window:
            guard let wid = wid, wid != 0 else { return .failure(.badRequest("window scope needs a wid")) }
            if let held = existing.first(where: { $0.scope == .app || $0.scope == .foreground }) {
                return .failure(.held(held))
            }
            if let held = existing.first(where: { $0.scope == .window && $0.wid == wid }) {
                return .failure(.held(held))
            }
        case .foreground:
            return .failure(.badRequest("foreground grants are created through request_foreground"))
        }
        let s = newSession(pid: pid, scope: scope, wid: (scope == .app ? nil : wid),
                           coordSpace: coordSpace, agent: agent, info: info)
        byId[s.id] = s
        byToken[s.token.lowercased()] = s.id
        return .success(s)
    }

    /// Foreground is a global, hard preemption: every existing background
    /// lease is revoked before the foreground session is created. The caller
    /// must have user approval and the global input lock already held.
    func acquireForeground(coordSpace: CoordSpace, agent: String?) -> Session {
        let info = sessionInfo(pid: 0, wid: nil)
        lock.lock(); defer { lock.unlock() }
        byId.removeAll()
        byToken.removeAll()
        cursors.removeAll()
        let s = newSession(pid: 0, scope: .foreground, wid: nil, coordSpace: coordSpace,
                           agent: agent, info: info)
        byId[s.id] = s
        byToken[s.token.lowercased()] = s.id
        return s
    }

    private func pidAlive(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
    private func currentBid(_ pid: Int32) -> String? {
        NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid })?.bundleIdentifier
    }

    func validate(id: String) -> Result<Session, LeaseError> {
        lock.lock()
        guard let s = lookupLocked(id) else {
            lock.unlock()
            return .failure(.invalidId(reason: "no active lease with this acquisitionId or token"))
        }
        if s.scope == .foreground { lock.unlock(); return .success(s) }
        if !pidAlive(s.pid) {
            forgetLocked(s)
            lock.unlock()
            dropSessionCaches(s.id)
            return .failure(.invalidId(reason: "the target app exited; acquire again"))
        }
        lock.unlock()
        // Asking the workspace which app owns a pid walks every running
        // application, which is not work to do while holding the lease lock: the
        // state endpoint and every tool call need it.
        if s.bid != "?" {
            // A nil bundle id means the pid was reused by a non-GUI process;
            // that is a different owner just as much as another app's id.
            let now = currentBid(s.pid)
            if now != s.bid {
                lock.lock()
                forgetLocked(s)
                lock.unlock()
                dropSessionCaches(s.id)
                return .failure(.invalidId(reason: "the pid now belongs to a different app; acquire again"))
            }
        }
        return .success(s)
    }

    func release(id: String) -> Result<Void, LeaseError> {
        lock.lock()
        guard let s = lookupLocked(id) else {
            lock.unlock()
            return .failure(.invalidId(reason: "no active lease with this acquisitionId or token"))
        }
        forgetLocked(s)
        lock.unlock()
        dropSessionCaches(s.id)
        return .success(())
    }

    func remove(id: String) {
        lock.lock()
        let s = lookupLocked(id)
        if let s { forgetLocked(s) }
        lock.unlock()
        if let s { dropSessionCaches(s.id) }
    }

    /// UI action. With a wid, free that window lease; without one, free every
    /// lease belonging to the pid (the app row's "Free all").
    func free(pid: Int32, wid: UInt32? = nil) {
        lock.lock()
        let victims: [Session]
        if let wid = wid {
            victims = byId.values.filter { $0.pid == pid && $0.wid == wid }
        } else {
            victims = byId.values.filter { $0.pid == pid }
        }
        for s in victims { forgetLocked(s) }
        lock.unlock()
        for s in victims { dropSessionCaches(s.id) }
    }


    func sessions() -> [Session] {
        lock.lock()
        let all = Array(byId.values)
        lock.unlock()
        var live: [Session] = []
        var forgotten: [String] = []
        for s in all {
            if s.scope == .foreground {
                live.append(s)
                continue
            }
            var dead = !pidAlive(s.pid)
            if !dead, s.bid != "?" { dead = currentBid(s.pid) != s.bid }
            if dead {
                lock.lock()
                if let current = byId[s.id], current.token == s.token { forgetLocked(s) }
                lock.unlock()
                forgotten.append(s.id)
                continue
            }
            live.append(s)
        }
        for id in forgotten { dropSessionCaches(id) }
        return live.sorted {
            if $0.appName != $1.appName { return $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
            if $0.scope != $1.scope { return $0.scope == .app && $1.scope != .app }
            return ($0.wid ?? 0) < ($1.wid ?? 0)
        }
    }

    func find(id: String) -> Session? {
        lock.lock(); defer { lock.unlock() }
        return lookupLocked(id)
    }

    /// A presented value is either the lease id or the token shown for it in
    /// the menubar. Both name one lease and nothing else.
    private func lookupLocked(_ presented: String) -> Session? {
        let v = presented.lowercased()
        if let s = byId[v] { return s }
        if let id = byToken[v] { return byId[id] }
        return nil
    }

    private func forgetLocked(_ s: Session) {
        byId.removeValue(forKey: s.id)
        byToken.removeValue(forKey: s.token.lowercased())
        removeCursorsLocked(sessionID: s.id)
    }

    /// Every call that reaches the whole Mac from a grant lands here, so the
    /// menubar can say when a pid was last used even after its lease is gone.
    func noteActivity(pid: Int32) {
        guard pid != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        lastTouch[pid] = Date()
    }

    func lastActivity(pid: Int32) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return lastTouch[pid]
    }


    func saveCursor(sessionID: String, wid: UInt32, x: Double, y: Double) {
        lock.lock(); defer { lock.unlock() }
        cursors["\(sessionID):\(wid)"] = (x, y)
        cursors["last:\(sessionID)"] = (x, y)
    }

    func lastCursor(sessionID: String, wid: UInt32? = nil) -> (Double, Double)? {
        lock.lock(); defer { lock.unlock() }
        if let wid = wid, let c = cursors["\(sessionID):\(wid)"] { return c }
        return cursors["last:\(sessionID)"]
    }

    private func removeCursorsLocked(sessionID: String) {
        let keys = cursors.keys.filter { $0.hasPrefix("\(sessionID):") || $0 == "last:\(sessionID)" }
        for key in keys { cursors.removeValue(forKey: key) }
    }
}
