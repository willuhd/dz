import Foundation

/// Whether key capture is actually running.
///
/// When it is not, keys still reach the host through the view, but everything
/// the local system handles on its own, such as Command-Space and the Fn
/// modifier, never arrives. The UI says which of the two it is instead of
/// leaving it to guesswork.
final class InputTapStatus {
    static let shared = InputTapStatus()
    private let lock = NSLock()
    private var _installed = false
    private var _reason: String?

    var installed: Bool {
        lock.lock(); defer { lock.unlock() }
        return _installed
    }
    var reason: String? {
        lock.lock(); defer { lock.unlock() }
        return _reason
    }

    func update(installed: Bool, reason: String?) {
        lock.lock()
        _installed = installed
        _reason = reason
        lock.unlock()
    }

    var json: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Any] = ["installed": _installed]
        if let _reason { out["reason"] = _reason }
        return out
    }
}
