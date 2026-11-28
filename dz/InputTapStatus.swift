import Foundation

/// Whether key and gesture capture is actually running.
///
/// When it is not, keys still reach the host through the view, but everything
/// the local system handles on its own, such as Command-Space, the Fn modifier
/// and a three finger swipe, never arrives. The UI says which of the two it is
/// instead of leaving it to guesswork.
final class InputTapStatus {
    static let shared = InputTapStatus()
    private(set) var installed = false
    private(set) var reason: String?

    func update(installed: Bool, reason: String?) {
        self.installed = installed
        self.reason = reason
    }

    var json: [String: Any] {
        var out: [String: Any] = ["installed": installed]
        if let reason { out["reason"] = reason }
        return out
    }
}
