import Foundation

enum NetworkAddress {
    /// Resolves a host name or numeric IPv4 address. dz talks over the tailnet,
    /// whose MagicDNS names are as valid as its 100.x addresses.
    static func ipv4(_ host: String) -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        var numeric = in_addr()
        if inet_pton(AF_INET, trimmed, &numeric) == 1 { return trimmed }

        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICSERV
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(trimmed, "47901", &hints, &result)
        guard status == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        guard first.pointee.ai_family == AF_INET, let raw = first.pointee.ai_addr else { return nil }

        let socketAddress = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var address = socketAddress.sin_addr
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: text)
    }

    /// RFC1918, link-local and loopback are the networks on which nearby Macs
    /// usually have Universal Clipboard/Handoff active. Tailnet 100.64/10 is
    /// deliberately NOT local here: that is dz's remote-use case where its own
    /// clipboard sync should stay on. This is a policy predicate, not a
    /// security boundary.
    static func isLocalNetworkIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let n = parts.compactMap { UInt8($0) }
        guard n.count == 4 else { return false }
        if n[0] == 10 || n[0] == 127 { return true }
        if n[0] == 172, (16...31).contains(Int(n[1])) { return true }
        if n[0] == 192, n[1] == 168 { return true }
        if n[0] == 169, n[1] == 254 { return true }
        return false
    }
}
