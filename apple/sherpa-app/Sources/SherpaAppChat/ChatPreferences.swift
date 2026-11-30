import Foundation

/// What the chat screen keeps in the app's defaults (ADR-0012): the provider and the server the
/// person chose, the model for each, where the person agreed to send a conversation, and how long
/// saved chats stay. None of it is a secret; the keys are in the keychain.
public struct ChatPreferences: @unchecked Sendable {
    static let providerKey = "chatProvider"
    static let baseURLKey = "chatBaseURL"
    static let modelsKey = "chatModels"
    static let consentsKey = "chatConsents"
    static let retentionKey = "chatRetentionDays"

    // UserDefaults is safe to use from any thread.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The provider the person chose last. Sherpa picks none for them.
    public var provider: ChatProvider? {
        get { defaults.string(forKey: Self.providerKey).flatMap(ChatProvider.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: Self.providerKey) }
    }

    /// The base URL of the OpenAI-compatible server, without the slashes at its end (ADR-0012
    /// "OpenAI 호환의 base URL").
    public var baseURL: String? {
        get { defaults.string(forKey: Self.baseURLKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.baseURLKey) }
    }

    /// The model chosen for a provider. Sherpa builds no default in: models change and retire
    /// (ADR-0012 "비용과 모델 선택").
    public func model(for provider: ChatProvider) -> ChatModel? {
        (defaults.dictionary(forKey: Self.modelsKey)?[provider.rawValue] as? String).flatMap(ChatModel.init)
    }

    public func setModel(_ model: ChatModel?, for provider: ChatProvider) {
        var models = defaults.dictionary(forKey: Self.modelsKey) ?? [:]
        models[provider.rawValue] = model?.id
        defaults.set(models, forKey: Self.modelsKey)
    }

    /// Whether the person agreed that conversations go to this provider, or to this origin of an
    /// OpenAI-compatible server. Another origin is asked about again (ADR-0012 "개인정보").
    public func hasConsent(for address: ChatAddress) -> Bool {
        (defaults.stringArray(forKey: Self.consentsKey) ?? []).contains(Self.consentName(of: address))
    }

    public func giveConsent(for address: ChatAddress) {
        var consents = defaults.stringArray(forKey: Self.consentsKey) ?? []
        let name = Self.consentName(of: address)
        guard !consents.contains(name) else { return }
        consents.append(name)
        defaults.set(consents, forKey: Self.consentsKey)
    }

    /// How long a saved chat stays after its last turn. A value this build does not offer reads as
    /// the standard one (ADR-0012 "보관 기한").
    public var retention: ChatRetention {
        get { ChatRetention(rawValue: defaults.integer(forKey: Self.retentionKey)) ?? .standard }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.retentionKey) }
    }

    static func consentName(of address: ChatAddress) -> String {
        switch address.keySlot {
        case .anthropic, .openai, .google: address.provider.rawValue
        case let .openAICompatible(origin): "\(address.provider.rawValue) \(origin.value)"
        }
    }
}
