import Foundation
import Testing

@testable import SherpaAppChat

/// The app's defaults under a name no run has used, removed when the test ends.
struct ScratchDefaults {
    let suite = "dev.xiyo.sherpa.tests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    func remove() { defaults.removePersistentDomain(forName: suite) }
}

struct ChatPreferencesTests {
    @Test func holdsNothingUntilThePersonChooses() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let preferences = ChatPreferences(defaults: scratch.defaults)
        #expect(preferences.provider == nil)
        #expect(preferences.baseURL == nil)
        for provider in ChatProvider.allCases { #expect(preferences.model(for: provider) == nil) }
        #expect(!preferences.hasConsent(for: .anthropic))
        // 30 days until the person chooses another period (ADR-0012 "보관 기한").
        #expect(preferences.retention == .thirtyDays)
    }

    @Test func keepsTheProviderTheServerAndAModelForEachProvider() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let preferences = ChatPreferences(defaults: scratch.defaults)
        preferences.provider = .openAICompatible
        preferences.baseURL = "https://models.example/v1"
        preferences.setModel(ChatModel("claude-sonnet-5-5"), for: .anthropic)
        preferences.setModel(ChatModel("local-model"), for: .openAICompatible)

        // Another run of the app reads what this one wrote, under the names the contract gives (§3).
        let later = ChatPreferences(defaults: scratch.defaults)
        #expect(later.provider == .openAICompatible)
        #expect(later.baseURL == "https://models.example/v1")
        #expect(later.model(for: .anthropic) == ChatModel("claude-sonnet-5-5"))
        #expect(later.model(for: .openAICompatible) == ChatModel("local-model"))
        #expect(later.model(for: .openai) == nil)
        #expect(scratch.defaults.string(forKey: "chatProvider") == "openai-compatible")
        #expect(scratch.defaults.string(forKey: "chatBaseURL") == "https://models.example/v1")
        #expect(
            scratch.defaults.dictionary(forKey: "chatModels") as? [String: String] == [
                "anthropic": "claude-sonnet-5-5", "openai-compatible": "local-model",
            ])

        later.setModel(nil, for: .openAICompatible)
        later.baseURL = nil
        #expect(preferences.model(for: .openAICompatible) == nil)
        #expect(preferences.model(for: .anthropic) == ChatModel("claude-sonnet-5-5"))
        #expect(preferences.baseURL == nil)
    }

    @Test func readsAProviderOrAModelThisBuildDoesNotKnowAsNone() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        scratch.defaults.set("mistral", forKey: "chatProvider")
        scratch.defaults.set(["anthropic": "", "openai": 7], forKey: "chatModels")
        let preferences = ChatPreferences(defaults: scratch.defaults)
        #expect(preferences.provider == nil)
        #expect(preferences.model(for: .anthropic) == nil)
        #expect(preferences.model(for: .openai) == nil)
    }

    @Test func keepsTheConsentOfEachProviderAndOfEachOrigin() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let preferences = ChatPreferences(defaults: scratch.defaults)
        let one = try #require(ChatAddress(openAICompatible: "https://One.example/v1"))
        let samePlace = try #require(ChatAddress(openAICompatible: "https://one.example:443/other"))
        let otherPort = try #require(ChatAddress(openAICompatible: "https://one.example:8443/v1"))
        let two = try #require(ChatAddress(openAICompatible: "https://two.example/v1"))

        preferences.giveConsent(for: .anthropic)
        preferences.giveConsent(for: one)
        preferences.giveConsent(for: one)
        #expect(preferences.hasConsent(for: .anthropic))
        #expect(!preferences.hasConsent(for: .openai))
        #expect(!preferences.hasConsent(for: .google))
        // The origin is what was agreed to, not the path under it (ADR-0012 "개인정보").
        #expect(preferences.hasConsent(for: one))
        #expect(preferences.hasConsent(for: samePlace))
        #expect(!preferences.hasConsent(for: otherPort))
        #expect(!preferences.hasConsent(for: two))
        #expect(
            scratch.defaults.stringArray(forKey: "chatConsents") == [
                "anthropic", "openai-compatible https://one.example",
            ])
    }

    @Test func keepsTheRetentionPeriodAndReadsAnUnknownOneAsTheStandard() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let preferences = ChatPreferences(defaults: scratch.defaults)
        for retention in ChatRetention.allCases {
            preferences.retention = retention
            #expect(ChatPreferences(defaults: scratch.defaults).retention == retention)
            #expect(scratch.defaults.integer(forKey: "chatRetentionDays") == retention.rawValue)
        }
        scratch.defaults.set(3, forKey: "chatRetentionDays")
        #expect(preferences.retention == .thirtyDays)
        scratch.defaults.set("soon", forKey: "chatRetentionDays")
        #expect(preferences.retention == .thirtyDays)
    }
}
