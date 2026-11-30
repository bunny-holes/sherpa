import Foundation
import Security

/// The data protection keychain (ADR-0012 "키"): generic password items that open only while this
/// Mac is unlocked, never leave it, and belong to the App ID's keychain group, which only
/// Sherpa.app is in. No item is synchronizable and none names an access group.
///
/// A build without the App ID's provisioning profile cannot use this keychain, and the calls do
/// not say so alike. Measured 2026-11-30 on macOS 27.3 (docs/testing/live-evidence.md): adding,
/// updating and deleting failed with `errSecMissingEntitlement`, while a query answered
/// `errSecItemNotFound` as a working keychain does for a missing item. So a query that finds
/// nothing is believed only once a delete of an item no one writes has shown the keychain works.
public struct KeychainSecretStore: SecretStore {
    public init() {}

    public func read(_ name: SecretName) throws(SecretStoreError) -> Data? {
        var query = Self.item(name)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        switch status {
        case errSecSuccess:
            guard let value = found as? Data else { throw .malformed }
            return value
        case errSecItemNotFound:
            try Self.requireUsable()
            return nil
        default:
            throw SecretStoreError(status: status)
        }
    }

    public func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool {
        var attributes = Self.item(name)
        attributes[kSecValueData] = value
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        switch status {
        case errSecSuccess: return true
        case errSecDuplicateItem: return false
        default: throw SecretStoreError(status: status)
        }
    }

    public func write(_ value: Data, as name: SecretName) throws(SecretStoreError) {
        // Twice at most: an item added between the update and the add is updated on the second pass.
        for _ in 0..<2 {
            let status = SecItemUpdate(Self.item(name) as CFDictionary, [kSecValueData: value] as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw SecretStoreError(status: status) }
            if try add(value, as: name) { return }
        }
        throw .failed(errSecDuplicateItem)
    }

    public func delete(_ name: SecretName) throws(SecretStoreError) {
        let status = SecItemDelete(Self.item(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError(status: status) }
    }

    public func accounts(of service: String) throws(SecretStoreError) -> [String] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        switch status {
        case errSecSuccess:
            guard let items = found as? [[String: Any]] else { throw .malformed }
            return items.compactMap { $0[kSecAttrAccount as String] as? String }
        case errSecItemNotFound:
            try Self.requireUsable()
            return []
        default:
            throw SecretStoreError(status: status)
        }
    }

    private static func item(_ name: SecretName) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: name.service,
            kSecAttrAccount: name.account,
        ]
    }

    /// An item the app never writes. Deleting it changes nothing and tells whether this build may
    /// change the keychain at all.
    private static let probe = SecretName(service: "sherpa.chat.availability", account: "probe")
    private static let usability = Usability()

    /// Throws `unavailable` in a build that cannot use the data protection keychain. The answer
    /// is a property of the running code's signature, so it is asked once; a locked keychain or
    /// another failure is not an answer and is asked again.
    private static func requireUsable() throws(SecretStoreError) {
        if let known = usability.known {
            if known { return }
            throw .unavailable
        }
        let status = SecItemDelete(item(probe) as CFDictionary)
        switch status {
        case errSecSuccess, errSecItemNotFound:
            usability.known = true
        case errSecMissingEntitlement:
            usability.known = false
            throw .unavailable
        default:
            throw SecretStoreError(status: status)
        }
    }
}

private final class Usability: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    var known: Bool? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

extension SecretStoreError {
    init(status: OSStatus) {
        switch status {
        case errSecInteractionNotAllowed: self = .locked
        case errSecMissingEntitlement: self = .unavailable
        default: self = .failed(status)
        }
    }
}
