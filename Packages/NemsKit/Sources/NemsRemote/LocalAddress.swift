import Darwin
import Foundation

/// An address as typed on the phone, or shown in the Mac's settings: "192.168.1.24",
/// "macbook-pro.local", "100.101.4.7:51234", "[fe80::1%en0]:47820". No port means the
/// default one. Any host goes: a VPN's address isn't a private one.
public struct LocalAddress: Equatable, Sendable {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16 = PairingInvitation.defaultPort) {
        self.host = host
        self.port = port
    }

    public init?(_ typed: String) {
        var text = Substring(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        var portText: Substring?
        let mustBeIPv6: Bool
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portText = rest.dropFirst()
            }
            text = text[text.index(after: text.startIndex)..<close]
            mustBeIPv6 = true
        } else {
            let colons = text.filter { $0 == ":" }.count
            if colons == 1, let colon = text.firstIndex(of: ":") {
                portText = text[text.index(after: colon)...]
                text = text[..<colon]
            }
            mustBeIPv6 = colons > 1
        }

        var port = PairingInvitation.defaultPort
        if let portText {
            guard !portText.isEmpty, portText.allSatisfy({ "0123456789".contains($0) }),
                  let number = UInt16(portText), number > 0 else { return nil }
            port = number
        }
        var host = String(text)
        if mustBeIPv6 {
            guard Self.isIPv6(host) else { return nil }
        } else {
            if host.hasSuffix(".") { host.removeLast() }
            guard Self.isName(host) else { return nil }
        }
        self.init(host: host, port: port)
    }

    /// As shown and copied: the port only when it isn't the default.
    public var text: String {
        guard port != PairingInvitation.defaultPort else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    private static func isIPv6(_ host: String) -> Bool {
        let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
        }
        var address = in6_addr()
        return inet_pton(AF_INET6, String(parts[0]), &address) == 1
    }

    /// A host name or an IPv4 address: no scheme, path, user or spaces.
    private static func isName(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "0123456789".contains($0) } }) {
            // Only digits and dots: a whole IPv4 address, not half of one.
            return labels.count == 4 && labels.allSatisfy { UInt8($0) != nil }
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }
}
