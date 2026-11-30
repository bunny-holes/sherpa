import Foundation

/// A provider API key as `sherpa.chat.v1` takes it (contract §7.11): 1 to 512 bytes, each `!` to
/// `~`. It holds no space and no line break, so it cannot break a header.
public struct APIKey: Equatable, Sendable {
    public static let maximumBytes = 512

    /// The key itself. It goes into the `api_key` of one chat message and nowhere else: not into
    /// a log, a file, an environment variable or an argument (ADR-0012 "코어로 넘기기").
    public let text: String

    public init?(_ text: String) {
        let bytes = text.utf8
        guard (1...Self.maximumBytes).contains(bytes.count), bytes.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            return nil
        }
        self.text = text
    }
}

// Printing, interpolating or dumping a key shows no part of it.
extension APIKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "APIKey(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Which API key: one for each provider whose origin Sherpa fixes, and one for the origin of an
/// OpenAI-compatible server.
public enum APIKeySlot: Hashable, Sendable {
    case anthropic
    case openai
    case google
    case openAICompatible(ProviderOrigin)

    public var provider: ChatProvider {
        switch self {
        case .anthropic: .anthropic
        case .openai: .openai
        case .google: .google
        case .openAICompatible: .openAICompatible
        }
    }

    /// Service `sherpa.chat.<provider>`; account `api-key`, or the origin for an OpenAI-compatible
    /// server (ADR-0012 "저장").
    var name: SecretName {
        let account =
            switch self {
            case .anthropic, .openai, .google: "api-key"
            case let .openAICompatible(origin): origin.value
            }
        return SecretName(service: Self.service(of: provider), account: account)
    }

    static func service(of provider: ChatProvider) -> String { "sherpa.chat.\(provider.rawValue)" }
}

/// The provider API keys in a secret store (ADR-0012 "키"). The screen shows only whether a key
/// is stored, never the key.
public struct APIKeyStore: Sendable {
    private let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    /// The key, or nil when none is stored. A locked keychain throws and deletes nothing, and the
    /// turn that asked ends without a key (ADR-0012 "바꾸기와 지우기").
    public func key(for slot: APIKeySlot) throws(SecretStoreError) -> APIKey? {
        guard let stored = try store.read(slot.name) else { return nil }
        guard let key = String(data: stored, encoding: .utf8).flatMap(APIKey.init) else { throw .malformed }
        return key
    }

    /// Stores the key in place of the one there. For an OpenAI-compatible server the keys of
    /// every other origin are then deleted: the person's base URL has one origin at a time.
    public func save(_ key: APIKey, for slot: APIKeySlot) throws(SecretStoreError) {
        try store.write(Data(key.text.utf8), as: slot.name)
        if case let .openAICompatible(origin) = slot { try removeOpenAICompatibleKeys(except: origin) }
    }

    public func remove(for slot: APIKeySlot) throws(SecretStoreError) {
        try store.delete(slot.name)
    }

    /// Deletes the OpenAI-compatible keys of every origin but this one, or of every origin. The
    /// app calls it when the person's base URL moves to another origin, before it asks for the
    /// new server's key (ADR-0012 "바꾸기와 지우기").
    public func removeOpenAICompatibleKeys(except origin: ProviderOrigin?) throws(SecretStoreError) {
        let service = APIKeySlot.service(of: .openAICompatible)
        for account in try store.accounts(of: service) where account != origin?.value {
            try store.delete(SecretName(service: service, account: account))
        }
    }
}
