#if DEBUG
import Foundation

/// Secrets in memory, for a DEBUG build that must not touch the keychain: the test host, and
/// Sherpa.app when its test variable asks for it (contract §13.2). Nothing it holds outlives the
/// process, and a release build does not have it: the app keeps keys in the data protection
/// keychain and nowhere else (ADR-0012 "프로필이 없을 때").
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SecretName: Data] = [:]

    public init() {}

    public func read(_ name: SecretName) throws(SecretStoreError) -> Data? {
        lock.withLock { items[name] }
    }

    public func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool {
        lock.withLock {
            guard items[name] == nil else { return false }
            items[name] = value
            return true
        }
    }

    public func write(_ value: Data, as name: SecretName) throws(SecretStoreError) {
        lock.withLock { items[name] = value }
    }

    public func delete(_ name: SecretName) throws(SecretStoreError) {
        lock.withLock { items[name] = nil }
    }

    public func accounts(of service: String) throws(SecretStoreError) -> [String] {
        lock.withLock { items.keys.filter { $0.service == service }.map(\.account) }
    }
}
#endif
