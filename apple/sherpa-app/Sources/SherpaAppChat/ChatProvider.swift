import Foundation

/// The four chat providers (ADR-0012 결정 2). The raw value is the `provider` a `turn` and a
/// `list_models` of `sherpa.chat.v1` carry (contract §7.11).
public enum ChatProvider: String, CaseIterable, Sendable {
    case anthropic
    case openai
    case google
    case openAICompatible = "openai-compatible"
}

/// The `https` origin of an OpenAI-compatible server's base URL: scheme, host, and the port when
/// it is not 443. The server's API key is kept under it, so that the key goes to no server of
/// another origin (ADR-0012 "키").
///
/// The core decides what a base URL is with the WHATWG parser (`allowedOrigin` in
/// `core/src/chat/egress.ts`). The app reads a narrower set: `https://`, then a host of ASCII
/// letters, digits, `.`, `-` and `_` or an IPv6 address in brackets, then an optional port. It
/// lowers the host's ASCII letters and changes nothing else, so two base URLs with one origin
/// here have one origin in the core too. The other way round does not hold, and need not: a
/// base URL the core reads as the same server under another spelling only asks for its key again.
/// What the app cannot read (userinfo, a percent sign or a non-ASCII letter in the host, a
/// backslash) it does not send.
public struct ProviderOrigin: Hashable, Sendable {
    /// The longest `base_url` a chat message takes (contract §7.11).
    public static let maximumBaseURLBytes = 2_048

    public let value: String

    public init?(baseURL: String) {
        let bytes = Array(baseURL.utf8)
        let scheme = Array("https://".utf8)
        guard bytes.count <= Self.maximumBaseURLBytes, bytes.count > scheme.count,
            // No space, control character or non-ASCII byte anywhere (contract §7.11).
            bytes.allSatisfy({ (0x21...0x7e).contains($0) }),
            bytes.prefix(scheme.count).map(Self.lowered) == scheme
        else { return nil }
        let rest = bytes.dropFirst(scheme.count)
        let authority = Array(rest.prefix { $0 != UInt8(ascii: "/") })
        guard let (host, port) = Self.split(authority) else { return nil }
        let name = String(decoding: host.map(Self.lowered), as: UTF8.self)
        value = port == 443 ? "https://\(name)" : "https://\(name):\(port)"
    }

    /// The host as written and the port, 443 when none is written.
    private static func split(_ authority: [UInt8]) -> (host: [UInt8], port: Int)? {
        let host: [UInt8]
        let afterHost: ArraySlice<UInt8>
        if authority.first == UInt8(ascii: "[") {
            guard let close = authority.firstIndex(of: UInt8(ascii: "]")) else { return nil }
            let address = authority[1..<close]
            guard !address.isEmpty, address.allSatisfy(isAddressByte) else { return nil }
            host = Array(authority[...close])
            afterHost = authority[(close + 1)...]
        } else {
            let end = authority.firstIndex(of: UInt8(ascii: ":")) ?? authority.endIndex
            host = Array(authority[..<end])
            guard !host.isEmpty, host.allSatisfy(isHostByte) else { return nil }
            afterHost = authority[end...]
        }
        guard !afterHost.isEmpty else { return (host, 443) }
        let digits = afterHost.dropFirst()
        guard afterHost.first == UInt8(ascii: ":"), (1...5).contains(digits.count), digits.allSatisfy(isDigit),
            let port = Int(String(decoding: digits, as: UTF8.self)), port <= 65_535
        else { return nil }
        return (host, port)
    }

    private static func lowered(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 0x20 : byte
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(lowered(byte))
    }

    private static func isAddressByte(_ byte: UInt8) -> Bool {
        isHexDigit(byte) || byte == UInt8(ascii: ":") || byte == UInt8(ascii: ".")
    }

    private static func isHostByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lowered(byte))
            || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
    }
}
