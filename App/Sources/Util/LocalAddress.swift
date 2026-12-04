import Foundation

/// Plan H1. The app no longer allows arbitrary plain-HTTP loads (`NSAllowsArbitraryLoads` is gone); only
/// `NSAllowsLocalNetworking` is set. App Transport Security then lets plain HTTP through to:
///   - IP addresses (192.168.1.20): ATS does not apply to them at all on iOS 10 and later;
///   - `.local` names (studio-pc.local) and unqualified names (studio-pc): exempted by `NSAllowsLocalNetworking`.
/// Any other dotted name (studio-pc.lan, pc.fritz.box, pc.home.arpa) would now be refused. Scanvas Studio is found
/// by Bonjour, which gives its IP addresses, so that path is unaffected; but a typed address could be such a name,
/// so it is looked up first and the transfer then goes to the IP address it resolves to.
///
/// Foundation only, so it is tested on its own (Tests/LocalAddress/main.swift).
enum LocalAddress {
    /// An IPv4 or IPv6 address written as numbers (no name lookup needed).
    static func isIPLiteral(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !h.isEmpty else { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, h, &v4) == 1 { return true }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, h, &v6) == 1
    }

    /// A name ATS lets through under `NSAllowsLocalNetworking`: ends in `.local` (or `.local.`), or has no dot.
    static func isLocalName(_ host: String) -> Bool {
        let h = host.lowercased()
        guard !h.isEmpty else { return false }
        if h.hasSuffix(".local") || h.hasSuffix(".local.") { return true }
        return !h.contains(".")
    }

    /// True when a plain-HTTP request to this host passes ATS as it is now configured.
    static func passesATS(_ host: String) -> Bool {
        isIPLiteral(host) || isLocalName(host)
    }

    /// The host to connect to: unchanged when ATS allows it, otherwise the first IPv4 address the name resolves
    /// to, or nil when it does not resolve. Blocks while the name is looked up: call it off the main thread.
    static func connectableHost(_ host: String) -> String? {
        if passesATS(host) { return host }
        return resolve(host)
    }

    /// Looks a name up with getaddrinfo and returns its first IPv4 address. Only IPv4: Scanvas Studio listens on
    /// 0.0.0.0 (IPv4) and advertises IPv4 addresses.
    static func resolve(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if info.pointee.ai_family == AF_INET, let text = numericHost(info.pointee) { return text }
            cursor = info.pointee.ai_next
        }
        return nil
    }

    private static func numericHost(_ info: addrinfo) -> String? {
        guard let addr = info.ai_addr else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = getnameinfo(addr, info.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
        guard result == 0 else { return nil }
        return String(cString: buffer)
    }
}
