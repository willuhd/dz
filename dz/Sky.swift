import ApplicationServices
import CoreGraphics
import Darwin

// MARK: – SkyLight private SPI
final class Sky {
    static let shared = Sky()
    var SLEventPostToPid: (@convention(c) (Int32, CGEvent) -> Int32)?
    var CGEventSetWindowLocationFn: (@convention(c) (CGEvent, CGPoint) -> Int32)?
    var AXGetWindowFn: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32)?
    /// The window server activation record and the lookups that name a
    /// window's process. Private, and the only way to mark a window as the one
    /// receiving input without moving the user's focus to it.
    var SLPSPostEventRecordTo: (@convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32)?
    var getProcessForPID: (@convention(c) (Int32, UnsafeMutableRawPointer) -> Int32)?
    var mainConnectionID: (@convention(c) () -> UInt32)?
    var getWindowOwner: (@convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32)?
    var getConnectionPSN: (@convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32)?

    private struct PSN { var high: UInt32 = 0; var low: UInt32 = 0 }
    private let activationLock = NSLock()
    private var lastActivation: [String: Date] = [:]
    private var deactivationTimer: DispatchSourceTimer?

    init() {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let h = dlopen(path, RTLD_NOW) else { return }
        SLEventPostToPid = unsafeBitCast(dlsym(h, "SLEventPostToPid"), to: ((@convention(c) (Int32, CGEvent) -> Int32)?.self))
        var p = dlsym(h, "CGEventSetWindowLocation")
        if p == nil, let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW) {
            p = dlsym(cg, "CGEventSetWindowLocation")
        }
        if let p = p {
            CGEventSetWindowLocationFn = unsafeBitCast(p, to: ((@convention(c) (CGEvent, CGPoint) -> Int32)?.self))
        }
        if let as2 = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW) {
            if let q = dlsym(as2, "_AXUIElementGetWindow") {
                AXGetWindowFn = unsafeBitCast(q, to: ((@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32)?.self))
            }
            if let g = dlsym(as2, "GetProcessForPID") {
                getProcessForPID = unsafeBitCast(g, to: ((@convention(c) (Int32, UnsafeMutableRawPointer) -> Int32)?.self))
            }
        }
        SLPSPostEventRecordTo = unsafeBitCast(dlsym(h, "SLPSPostEventRecordTo"),
                                              to: ((@convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32)?.self))
        mainConnectionID = unsafeBitCast(dlsym(h, "CGSMainConnectionID"), to: ((@convention(c) () -> UInt32)?.self))
        getWindowOwner = unsafeBitCast(dlsym(h, "SLSGetWindowOwner"),
                                       to: ((@convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32)?.self))
        getConnectionPSN = unsafeBitCast(dlsym(h, "SLSGetConnectionPSN"),
                                         to: ((@convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32)?.self))
    }

    /// The process serial number that owns a window.
    ///
    /// A window is activated through its owner's connection, not through the
    /// pid: the same app can hold several connections and only one of them is
    /// the one this window answers to.
    private func psn(forWindow wid: UInt32, pid: Int32) -> [UInt8]? {
        var psn = [UInt8](repeating: 0, count: 8)
        if let connection = mainConnectionID, let owner = getWindowOwner, let getPSN = getConnectionPSN {
            var ownerConnection: UInt32 = 0
            if owner(connection(), wid, &ownerConnection) == 0, ownerConnection != 0 {
                let ok = psn.withUnsafeMutableBytes { getPSN(ownerConnection, $0.baseAddress!) }
                if ok == 0 { return psn }
            }
        }
        guard let getPSN = getProcessForPID else { return nil }
        let ok = psn.withUnsafeMutableBytes { getPSN(pid, $0.baseAddress!) }
        return ok == 0 ? psn : nil
    }

    /// Posts the activation record, which marks a window as the one receiving
    /// input without bringing it forward.
    ///
    /// Activation is two halves in the window server. This is the first: the
    /// app believes it is active, its accessibility reports frontmost, and a
    /// view that refuses a click for an inactive app now accepts it. The
    /// second half - raising the window and dragging Spaces after it - is
    /// `SLPSSetFrontProcessWithOptions`, which is deliberately never called.
    @discardableResult
    func setActive(_ active: Bool, pid: Int32, wid: UInt32) -> Bool {
        guard let post = SLPSPostEventRecordTo, wid != 0, let target = psn(forWindow: wid, pid: pid) else {
            return false
        }
        var record = [UInt8](repeating: 0, count: 0xf8)
        record[0x04] = 0xf8
        record[0x08] = 0x0d
        record[0x3c] = UInt8(truncatingIfNeeded: wid)
        record[0x3d] = UInt8(truncatingIfNeeded: wid >> 8)
        record[0x3e] = UInt8(truncatingIfNeeded: wid >> 16)
        record[0x3f] = UInt8(truncatingIfNeeded: wid >> 24)
        record[0x8a] = active ? 0x01 : 0x02
        // Only the target is touched. Sending the deactivation record to the
        // current front process as well makes the user's key window resign,
        // and reactivating it does not give the key back: their typing is then
        // dropped until they click the window themselves.
        let result = target.withUnsafeBytes { post(UnsafeMutableRawPointer(mutating: $0.baseAddress!), &record) }
        return result == 0
    }

    /// Holds the activated state for the burst of events that follows.
    ///
    /// An app left believing it is active keeps reporting itself frontmost, so
    /// the state is released once the events stop. A sequence of clicks and
    /// keys inside a couple of seconds shares one activation.
    @discardableResult
    func beginBackgroundInput(pid: Int32, wid: UInt32) -> Bool {
        let key = "\(pid):\(wid)"
        activationLock.lock()
        defer { activationLock.unlock() }
        let now = Date()
        let stale = now.timeIntervalSince(lastActivation[key] ?? .distantPast) > 1
        if !stale {
            lastActivation[key] = now
            startDeactivationTimer()
            return true
        }
        // Only cache the activation once the window server accepted it; a
        // failed post must be retried by the next call instead of looking
        // active for the next second.
        guard setActive(true, pid: pid, wid: wid) else { return false }
        lastActivation[key] = Date()
        startDeactivationTimer()
        return true
    }

    private func startDeactivationTimer() {
        guard deactivationTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dz.sky.activation"))
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.deactivateIdle() }
        timer.resume()
        deactivationTimer = timer
    }

    private func deactivateIdle() {
        activationLock.lock()
        defer { activationLock.unlock() }
        let now = Date()
        let stale = lastActivation.filter { now.timeIntervalSince($0.value) > 1.5 }.map(\.key)
        var toDeactivate: [(pid: Int32, wid: UInt32)] = []
        for key in stale {
            // Re-check under the lock: a concurrent beginBackgroundInput may
            // have refreshed the key since the stale list was built.
            guard let stamp = lastActivation[key], now.timeIntervalSince(stamp) > 1.5 else { continue }
            lastActivation.removeValue(forKey: key)
            let parts = key.split(separator: ":")
            guard parts.count == 2, let pid = Int32(parts[0]), let wid = UInt32(parts[1]) else { continue }
            toDeactivate.append((pid, wid))
        }
        if lastActivation.isEmpty {
            deactivationTimer?.cancel()
            deactivationTimer = nil
        }
        // Post while holding the lock so a reactivation cannot slip between
        // the staleness check and the deactivation record.
        for target in toDeactivate {
            _ = setActive(false, pid: target.pid, wid: target.wid)
        }
    }
}

