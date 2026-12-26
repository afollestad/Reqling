import Foundation

/// Matches request hosts for client certificate selection: `api.example.com`, `*.example.com` (any depth of
/// subdomain, not the bare domain), or an IPv6 address, optionally with `:port` (`[::1]:8443`). Matching ignores case.
public struct HostPattern: Hashable, Sendable {
    /// An IPv6 address has no brackets here.
    public let host: String
    public let port: Int?
    public let isWildcard: Bool
    /// The whole pattern, when it's an IPv6 address that also reads as one with a port, as `::1:8443` does without
    /// brackets. It matches as either, since nothing says which was meant.
    private let wholeAddress: String?

    public init?(_ pattern: String) {
        let text = pattern.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.contains("/"), let (name, port) = Self.split(text) else {
            return nil
        }
        isWildcard = name.hasPrefix("*.")
        host = isWildcard ? String(name.dropFirst(2)) : name
        self.port = port
        wholeAddress = port != nil && Self.isIPv6(text) ? text : nil
        guard !host.isEmpty, !host.contains("*"), !host.contains("["), !host.contains(":") || Self.isIPv6(host) else {
            return nil
        }
    }

    public func matches(host candidate: String, port candidatePort: Int?) -> Bool {
        let candidate = Self.withoutBrackets(candidate.lowercased())
        if candidate == wholeAddress {
            return true
        }
        guard port == nil || port == candidatePort else {
            return false
        }
        return isWildcard ? candidate.hasSuffix(".\(host)") : candidate == host
    }

    /// Higher wins when several patterns match: an exact host beats a wildcard, a longer suffix beats a shorter one,
    /// and a port-specific pattern beats a portless one.
    public var specificity: Int {
        (isWildcard ? 0 : 10_000) + host.split(separator: ".").count * 10 + (port == nil ? 0 : 1)
    }

    /// The host and the port after it, or `nil` for a port that isn't one.
    private static func split(_ text: String) -> (name: String, port: Int?)? {
        let name = withoutBrackets(text)
        guard name == text, let colon = text.lastIndex(of: ":") else {
            return (name, nil)
        }
        if let port = Int(text[text.index(after: colon)...]), (1...65535).contains(port) {
            let host = withoutBrackets(String(text[..<colon]))
            if !host.contains(":") || isIPv6(host) {
                return (host, port)
            }
        }
        return isIPv6(text) ? (text, nil) : nil
    }

    private static func withoutBrackets(_ text: String) -> String {
        text.hasPrefix("[") && text.hasSuffix("]") && isIPv6(text.dropFirst().dropLast()) ? String(text.dropFirst().dropLast()) : text
    }

    private static func isIPv6(_ text: some StringProtocol) -> Bool {
        var address = in6_addr()
        // Without the zone, which only the Mac that has it can read.
        return inet_pton(AF_INET6, String(text.prefix { $0 != "%" }), &address) == 1
    }
}
