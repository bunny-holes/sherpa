import Foundation

/// The name of one secret: the service and the account of a generic password item (ADR-0012 "키").
public struct SecretName: Hashable, Sendable {
    public let service: String
    public let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }
}

/// Why a secret store could not answer.
public enum SecretStoreError: Error, Equatable, Sendable {
    /// The keychain is locked (`errSecInteractionNotAllowed`, -25308).
    case locked
    /// This build cannot use the data protection keychain (`errSecMissingEntitlement`, -34018):
    /// it carries no provisioning profile for the App ID (ADR-0012 "프로필이 없을 때").
    case unavailable
    /// The stored value is not one this app writes.
    case malformed
    /// Any other status of the keychain.
    case failed(OSStatus)

    /// For a log line: the reason, and the status behind `failed`. Never a secret or its name.
    public var logFields: String {
        switch self {
        case .locked: "reason=locked"
        case .unavailable: "reason=missing_entitlement"
        case .malformed: "reason=malformed"
        case let .failed(status): "reason=keychain os_status=\(status)"
        }
    }
}

/// Where the app keeps the provider API keys and the key of the saved chats. The app's store is
/// the data protection keychain (`KeychainSecretStore`); the tests keep theirs in memory. There
/// is no other store to fall back to (ADR-0012 "프로필이 없을 때").
///
/// A call may wait for the keychain, so none belongs on the main thread.
public protocol SecretStore: Sendable {
    /// The secret, or nil when the store works and holds none under that name. A store that
    /// cannot be used throws instead: its "nothing there" would read as a deleted secret.
    func read(_ name: SecretName) throws(SecretStoreError) -> Data?
    /// Adds the secret. False when one is already there; that one stays as it was.
    func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool
    /// Replaces the secret, or adds it when there is none.
    func write(_ value: Data, as name: SecretName) throws(SecretStoreError)
    /// Deletes the secret. Deleting one that is not there succeeds.
    func delete(_ name: SecretName) throws(SecretStoreError)
    /// The accounts that hold a secret under the service, in no order.
    func accounts(of service: String) throws(SecretStoreError) -> [String]
}
