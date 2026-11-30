import CryptoKit
import Foundation
import Security
import Testing

@testable import SherpaAppChat

// MARK: the store's port

@Test func addsOnceWritesOverAndDeletesWhatIsNotThere() throws {
    let store = InMemorySecretStore()
    let name = SecretName(service: "service", account: "account")
    #expect(try store.read(name) == nil)
    #expect(try store.add(Data("first".utf8), as: name))
    #expect(try !store.add(Data("second".utf8), as: name))
    #expect(try store.read(name) == Data("first".utf8))
    try store.write(Data("third".utf8), as: name)
    #expect(try store.read(name) == Data("third".utf8))
    #expect(try store.accounts(of: "service") == ["account"])
    #expect(try store.accounts(of: "other").isEmpty)
    try store.delete(name)
    try store.delete(name)
    #expect(try store.read(name) == nil)
}

@Test func namesTheKeychainStatusesTheAppTellsApart() {
    #expect(SecretStoreError(status: errSecInteractionNotAllowed) == .locked)
    #expect(SecretStoreError(status: -25308) == .locked)
    #expect(SecretStoreError(status: errSecMissingEntitlement) == .unavailable)
    #expect(SecretStoreError(status: -34018) == .unavailable)
    #expect(SecretStoreError(status: errSecAuthFailed) == .failed(errSecAuthFailed))
    #expect(SecretStoreError.locked.logFields == "reason=locked")
    #expect(SecretStoreError.unavailable.logFields == "reason=missing_entitlement")
    #expect(SecretStoreError.malformed.logFields == "reason=malformed")
    #expect(SecretStoreError.failed(-50).logFields == "reason=keychain os_status=-50")
}

// MARK: the keychain itself

/// The test runner carries no provisioning profile, so the data protection keychain refuses it,
/// and a query still answers "not found" (measured 2026-11-30). The store must say unavailable
/// on every call, the read included. A runner that does carry a profile gets the whole round
/// trip instead, under a name of its own that it deletes.
@Test func theKeychainSaysItIsUnavailableInsteadOfSayingASecretIsMissing() throws {
    let store = KeychainSecretStore()
    let name = SecretName(service: "sherpa.chat.test.\(UUID().uuidString)", account: "probe")
    let first: Data?
    do {
        first = try store.read(name)
    } catch SecretStoreError.unavailable {
        #expect(throws: SecretStoreError.unavailable) { try store.read(name) }
        #expect(throws: SecretStoreError.unavailable) { try store.accounts(of: name.service) }
        #expect(throws: SecretStoreError.unavailable) { try store.add(Data("a".utf8), as: name) }
        #expect(throws: SecretStoreError.unavailable) { try store.write(Data("a".utf8), as: name) }
        #expect(throws: SecretStoreError.unavailable) { try store.delete(name) }
        return
    }
    defer { try? store.delete(name) }
    #expect(first == nil)
    #expect(try store.add(Data("a".utf8), as: name))
    #expect(try !store.add(Data("b".utf8), as: name))
    try store.write(Data("c".utf8), as: name)
    #expect(try store.read(name) == Data("c".utf8))
    #expect(try store.accounts(of: name.service) == ["probe"])
    try store.delete(name)
    #expect(try store.read(name) == nil)
}

// MARK: API keys (contract §7.11, ADR-0012 "키")

@Test func takesAKeyOfOneTo512PrintableASCIIBytes() {
    #expect(APIKey("!")?.text == "!")
    #expect(APIKey("sk-ant-api03_AbC~")?.text == "sk-ant-api03_AbC~")
    #expect(APIKey(String(repeating: "~", count: 512)) != nil)
    #expect(APIKey(String(repeating: "k", count: 513)) == nil)
    for refused in ["", "sk key", " sk", "sk ", "sk\nkey", "sk\r\n", "sk\tkey", "sk-키", "sk\u{7f}", "sk\u{0}"] {
        #expect(APIKey(refused) == nil, "\(Array(refused.utf8))")
    }
}

@Test func showsNoPartOfAKeyWhenPrinted() throws {
    let key = try #require(APIKey("sk-ant-secret-0123456789"))
    var dumped = ""
    dump(key, to: &dumped)
    let shown = ["\(key)", String(describing: key), String(reflecting: key), dumped, "\([key])", "\(Optional(key))"]
    for text in shown {
        #expect(!text.contains("secret"), "\(text)")
        #expect(text.contains("redacted"), "\(text)")
    }
}

@Test func filesEachKeyUnderItsProviderAndAnOpenAICompatibleOneUnderItsOrigin() throws {
    let store = InMemorySecretStore()
    let keys = APIKeyStore(store: store)
    let origin = try #require(ProviderOrigin(baseURL: "https://models.example:8443/v1"))
    try keys.save(#require(APIKey("sk-a")), for: .anthropic)
    try keys.save(#require(APIKey("sk-o")), for: .openai)
    try keys.save(#require(APIKey("sk-g")), for: .google)
    try keys.save(#require(APIKey("sk-c")), for: .openAICompatible(origin))
    #expect(
        store.names == [
            SecretName(service: "sherpa.chat.anthropic", account: "api-key"),
            SecretName(service: "sherpa.chat.openai", account: "api-key"),
            SecretName(service: "sherpa.chat.google", account: "api-key"),
            SecretName(service: "sherpa.chat.openai-compatible", account: "https://models.example:8443"),
        ])
    #expect(try keys.key(for: .anthropic)?.text == "sk-a")
    #expect(try keys.key(for: .openai)?.text == "sk-o")
    #expect(try keys.key(for: .google)?.text == "sk-g")
    #expect(try keys.key(for: .openAICompatible(origin))?.text == "sk-c")
    #expect(ChatProvider.allCases.map(\.rawValue) == ["anthropic", "openai", "google", "openai-compatible"])
}

@Test func replacesAKeyAndRemovesIt() throws {
    let store = InMemorySecretStore()
    let keys = APIKeyStore(store: store)
    #expect(try keys.key(for: .openai) == nil)
    try keys.save(#require(APIKey("sk-old")), for: .openai)
    try keys.save(#require(APIKey("sk-new")), for: .openai)
    #expect(try keys.key(for: .openai)?.text == "sk-new")
    try keys.remove(for: .openai)
    try keys.remove(for: .openai)
    #expect(try keys.key(for: .openai) == nil)
    #expect(store.names.isEmpty)
}

@Test func keepsTheKeyOfOneOpenAICompatibleOriginOnly() throws {
    let store = InMemorySecretStore()
    let keys = APIKeyStore(store: store)
    let first = try #require(ProviderOrigin(baseURL: "https://one.example/v1"))
    let second = try #require(ProviderOrigin(baseURL: "https://two.example/v1"))
    try keys.save(#require(APIKey("sk-a")), for: .anthropic)
    try keys.save(#require(APIKey("sk-1")), for: .openAICompatible(first))
    // The same origin under another path keeps its key.
    try keys.removeOpenAICompatibleKeys(except: #require(ProviderOrigin(baseURL: "https://ONE.example:443/other")))
    #expect(try keys.key(for: .openAICompatible(first))?.text == "sk-1")
    try keys.save(#require(APIKey("sk-2")), for: .openAICompatible(second))
    #expect(try keys.key(for: .openAICompatible(first)) == nil)
    #expect(try keys.key(for: .openAICompatible(second))?.text == "sk-2")
    try keys.removeOpenAICompatibleKeys(except: nil)
    #expect(try keys.key(for: .openAICompatible(second)) == nil)
    #expect(try keys.key(for: .anthropic)?.text == "sk-a")
}

@Test(arguments: [SecretStoreError.locked, .unavailable, .failed(-50)])
func aKeychainThatCannotAnswerLosesNoAPIKey(failure: SecretStoreError) throws {
    let store = InMemorySecretStore()
    let keys = APIKeyStore(store: store)
    let origin = try #require(ProviderOrigin(baseURL: "https://one.example/v1"))
    try keys.save(#require(APIKey("sk-1")), for: .openAICompatible(origin))
    store.failure = failure
    #expect(throws: failure) { try keys.key(for: .openAICompatible(origin)) }
    #expect(throws: failure) { try keys.save(#require(APIKey("sk-2")), for: .openAICompatible(origin)) }
    #expect(throws: failure) { try keys.remove(for: .openAICompatible(origin)) }
    #expect(throws: failure) { try keys.removeOpenAICompatibleKeys(except: nil) }
    store.failure = nil
    #expect(try keys.key(for: .openAICompatible(origin))?.text == "sk-1")
}

@Test func aStoredValueThatIsNoKeyIsMalformedAndStays() throws {
    let store = InMemorySecretStore()
    let name = SecretName(service: "sherpa.chat.google", account: "api-key")
    for stored in [Data([0xff, 0xfe]), Data("two words".utf8), Data()] {
        try store.write(stored, as: name)
        #expect(throws: SecretStoreError.malformed) { try APIKeyStore(store: store).key(for: .google) }
        #expect(try store.read(name) == stored)
    }
}

// MARK: the origin of an OpenAI-compatible base URL (ADR-0012 "키")

@Test(arguments: [
    ("https://models.example/v1", "https://models.example"),
    ("https://models.example", "https://models.example"),
    ("https://models.example/", "https://models.example"),
    ("HTTPS://Models.Example:443/v1/", "https://models.example"),
    ("https://models.example:8443/v1", "https://models.example:8443"),
    ("https://models.example:08443", "https://models.example:8443"),
    ("https://models.example:0443/v1", "https://models.example"),
    ("https://127.0.0.1:8080/v1", "https://127.0.0.1:8080"),
    ("https://localhost/v1", "https://localhost"),
    ("https://my_host.internal-1/v1", "https://my_host.internal-1"),
    ("https://[::1]:8443/v1", "https://[::1]:8443"),
    ("https://[2001:DB8::1]/v1", "https://[2001:db8::1]"),
    ("https://[::ffff:192.0.2.1]", "https://[::ffff:192.0.2.1]"),
    // The path is the core's to judge; it refuses this query (contract §7.11).
    ("https://models.example/v1?x=1", "https://models.example"),
])
func readsTheOriginOfABaseURL(baseURL: String, origin: String) {
    #expect(ProviderOrigin(baseURL: baseURL)?.value == origin)
}

@Test(arguments: [
    "", "https://", "https:///v1", "http://models.example/v1", "https:/models.example", "https:models.example",
    "models.example/v1", "ftp://models.example", "https://user@models.example/v1",
    "https://user:pass@models.example/v1", "https://user:8443@models.example/v1",
    "https://models.example\\@evil.example/v1", "https://models.example\\v1", "https://mod%65ls.example/v1",
    "https://모델.example/v1", "https://models.example /v1", " https://models.example", "https://models.example\t/v1",
    "https://models.example/v1\n", "https://models.example:/v1", "https://models.example:port/v1",
    "https://models.example:65536", "https://models.example:123456", "https://models.example:-1",
    "https://models.example:8443:1", "https://[::1", "https://[]/v1", "https://[::1]8443", "https://[::g]/v1",
    "https://[::1]:x", "https://models.example?x", "https://models.example#x",
])
func doesNotReadABaseURLItCannotFileUnderOneOrigin(baseURL: String) {
    #expect(ProviderOrigin(baseURL: baseURL) == nil)
}

@Test func readsABaseURLUpToTheMessageLimit() {
    let prefix = "https://models.example/"
    let longest = prefix + String(repeating: "a", count: ProviderOrigin.maximumBaseURLBytes - prefix.utf8.count)
    #expect(longest.utf8.count == 2_048)
    #expect(ProviderOrigin(baseURL: longest)?.value == "https://models.example")
    #expect(ProviderOrigin(baseURL: longest + "a") == nil)
}

// MARK: the key of the saved chats (ADR-0012 "암호화와 키", "지우기")

@Test func makesTheHistoryKeyOnceAndReadsItBack() throws {
    let store = InMemorySecretStore()
    let history = HistoryKeyStore(store: store)
    #expect(try history.existing() == nil)
    let made = try history.existingOrNew()
    #expect(made.bitCount == 256)
    #expect(try history.existingOrNew() == made)
    #expect(try history.existing() == made)
    #expect(store.names == [SecretName(service: "sherpa.chat-history", account: "key")])
    try history.delete()
    try history.delete()
    #expect(try history.existing() == nil)
    #expect(try history.existingOrNew() != made)
}

@Test func twoCallersThatFindNoHistoryKeyEndWithTheOneAddedFirst() throws {
    let winner = SymmetricKey(size: .bits256)
    let store = RacedSecretStore(winner: winner.withUnsafeBytes { Data($0) })
    #expect(try HistoryKeyStore(store: store).existingOrNew() == winner)
}

@Test func aHistoryKeyOfAnotherLengthIsMalformedAndStays() throws {
    let store = InMemorySecretStore()
    let history = HistoryKeyStore(store: store)
    try store.write(Data(repeating: 1, count: 16), as: HistoryKeyStore.name)
    #expect(throws: SecretStoreError.malformed) { try history.existing() }
    #expect(throws: SecretStoreError.malformed) { try history.existingOrNew() }
    #expect(try store.read(HistoryKeyStore.name) == Data(repeating: 1, count: 16))
}

/// Only a working store that holds no key says the saved chats are lost (ADR-0012 "지우기").
@Test(arguments: [SecretStoreError.locked, .unavailable, .failed(-50)])
func aKeychainThatCannotAnswerIsNotAMissingHistoryKey(failure: SecretStoreError) throws {
    let store = InMemorySecretStore()
    let history = HistoryKeyStore(store: store)
    let key = try history.existingOrNew()
    store.failure = failure
    #expect(throws: failure) { try history.existing() }
    #expect(throws: failure) { try history.existingOrNew() }
    #expect(throws: failure) { try history.delete() }
    store.failure = nil
    #expect(try history.existing() == key)
}
