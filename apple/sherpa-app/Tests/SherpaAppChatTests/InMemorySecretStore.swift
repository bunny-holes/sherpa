import Foundation

@testable import SherpaAppChat

/// A secret store in memory. While `failure` is set every call throws it, as a locked keychain
/// or one this build cannot use does.
final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SecretName: Data] = [:]
    private var failing: SecretStoreError?

    var failure: SecretStoreError? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return failing
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            failing = newValue
        }
    }

    var names: Set<SecretName> {
        lock.lock()
        defer { lock.unlock() }
        return Set(items.keys)
    }

    func read(_ name: SecretName) throws(SecretStoreError) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let failing { throw failing }
        return items[name]
    }

    func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let failing { throw failing }
        guard items[name] == nil else { return false }
        items[name] = value
        return true
    }

    func write(_ value: Data, as name: SecretName) throws(SecretStoreError) {
        lock.lock()
        defer { lock.unlock() }
        if let failing { throw failing }
        items[name] = value
    }

    func delete(_ name: SecretName) throws(SecretStoreError) {
        lock.lock()
        defer { lock.unlock() }
        if let failing { throw failing }
        items[name] = nil
    }

    func accounts(of service: String) throws(SecretStoreError) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let failing { throw failing }
        return items.keys.filter { $0.service == service }.map(\.account)
    }
}

/// A store in which another caller adds its secret between this caller's read and its add.
final class RacedSecretStore: SecretStore, @unchecked Sendable {
    private let inner = InMemorySecretStore()
    private let winner: Data

    init(winner: Data) {
        self.winner = winner
    }

    func read(_ name: SecretName) throws(SecretStoreError) -> Data? { try inner.read(name) }

    func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool {
        _ = try inner.add(winner, as: name)
        return try inner.add(value, as: name)
    }

    func write(_ value: Data, as name: SecretName) throws(SecretStoreError) { try inner.write(value, as: name) }
    func delete(_ name: SecretName) throws(SecretStoreError) { try inner.delete(name) }
    func accounts(of service: String) throws(SecretStoreError) -> [String] { try inner.accounts(of: service) }
}
