import Foundation
import SherpaAppChat

#if DEBUG
/// A DEBUG build that keeps nothing where the person's Sherpa keeps it (contract §13.2). With
/// `SHERPA_TEST_STATE_FOLDER` set to a folder, the API keys and the key of the saved chats live
/// in this process's memory, the saved chats go into `chats` of that folder, and the app's
/// settings go into a defaults domain of their own that starts empty each time. Such a run
/// leaves the person's keychain, saved chats and settings as they were. A release build does
/// not read the variable.
@MainActor
struct TestState {
    static let variable = "SHERPA_TEST_STATE_FOLDER"
    static let defaultsDomain = "dev.xiyo.sherpa.test-state"
    static let current = TestState(environment: ProcessInfo.processInfo.environment)

    let chatsFolder: String
    let defaults: UserDefaults
    let secrets: any SecretStore

    init?(environment: [String: String]) {
        guard let folder = environment[Self.variable], folder.hasPrefix("/"),
            let defaults = UserDefaults(suiteName: Self.defaultsDomain)
        else { return nil }
        defaults.removePersistentDomain(forName: Self.defaultsDomain)
        chatsFolder = folder + "/chats"
        self.defaults = defaults
        secrets = MemorySecretStore()
    }
}
#endif

/// Where the app keeps the person's settings: the MCP switch, whether the first window was
/// shown, and the chat settings (contract §3).
@MainActor
enum AppSettings {
    static let defaults: UserDefaults = {
        #if DEBUG
        if let test = TestState.current { return test.defaults }
        #endif
        return .standard
    }()

    /// AppKit keeps a window's frame in the standard defaults, so a test run keeps none.
    static var keepsWindowFrames: Bool {
        #if DEBUG
        if TestState.current != nil { return false }
        #endif
        return true
    }
}
