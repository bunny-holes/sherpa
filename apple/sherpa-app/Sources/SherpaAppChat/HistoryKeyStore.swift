import CryptoKit
import Foundation
import Security

/// The one key that seals the saved chats (ADR-0012 "암호화와 키"): 256 random bits, made when the
/// first chat is saved and kept as the raw bytes of a generic password, service
/// `sherpa.chat-history`, account `key`.
public struct HistoryKeyStore: Sendable {
    static let name = SecretName(service: "sherpa.chat-history", account: "key")
    static let keyBytes = 32

    private let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    /// The key, or nil when the store works and holds none. Only that nil means the saved chats
    /// can no longer be opened: a locked keychain, a build that cannot use the keychain and any
    /// other failure throw, and nothing is deleted on them (ADR-0012 "지우기").
    public func existing() throws(SecretStoreError) -> SymmetricKey? {
        guard let stored = try store.read(Self.name) else { return nil }
        guard stored.count == Self.keyBytes else { throw .malformed }
        return SymmetricKey(data: stored)
    }

    /// The key, made now when there is none. Two callers that find none end with the same key:
    /// the one added first.
    public func existingOrNew() throws(SecretStoreError) -> SymmetricKey {
        if let key = try existing() { return key }
        let key = SymmetricKey(size: .bits256)
        if try store.add(key.withUnsafeBytes { Data($0) }, as: Self.name) { return key }
        guard let winner = try existing() else { throw .failed(errSecItemNotFound) }
        return winner
    }

    /// Deletes the key. "Delete every chat" does this before it deletes the files, so that a
    /// file it does not reach can no longer be opened (ADR-0012 "지우기").
    public func delete() throws(SecretStoreError) {
        try store.delete(Self.name)
    }
}
