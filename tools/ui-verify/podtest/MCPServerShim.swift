// MCPServerShim.swift - the only non-dz code in the host, and it is three
// declarations wide: dz/MenuUI.swift asks the server for its port (the URL the
// page is loaded from) and for the UI token it injects into the page. In the
// pod test the fixture server is both, so these two values are all that is
// needed. Everything else PopoverVC touches is compiled from dz/ unmodified.
import Foundation

final class MCPServer {
    static let shared = MCPServer()

    /// Overridden from the run environment: the fixture server binds port 0.
    let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["DZ_POD_PORT"] ?? "0") ?? 0
    let uiToken: String = ProcessInfo.processInfo.environment["DZ_POD_TOKEN"] ?? "podtest"
}
