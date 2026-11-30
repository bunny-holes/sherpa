import AppKit
import Foundation
import Observation
import SherpaAppChat
import SherpaAppConnection
import SherpaAppServer

/// The server's chat channels, for a desk that is made before the server is. An app that could
/// not start its server has none, and a chat then says that the core is not ready.
final class ChatChannelSource: @unchecked Sendable {
    private let lock = NSLock()
    private var server: AppServer?

    func set(_ server: AppServer) {
        lock.withLock { self.server = server }
    }

    func open(_ receiver: any ChatChannelReceiver) -> Result<any ChatLine, ChatOpenFailure> {
        guard let server = lock.withLock({ self.server }) else { return .failure(.coreNotReady) }
        return server.openChat(receiver: receiver).map { $0 as any ChatLine }
    }
}

/// What the chat window draws and what the person does in it, on the main thread (ADR-0012 구현
/// 단계 5). The desk does the work on its own queue and says only that something changed; the
/// changes that come before the main thread gets to them are read as one snapshot.
@MainActor
@Observable
final class ChatScreenModel {
    /// What waits for the person's consent: where the conversation would go, and whether it was
    /// a text or the conversation sent again.
    struct Consent: Identifiable, Equatable {
        let address: ChatAddress
        let resends: Bool
        var id: String { address.destination }
    }

    /// A link the person is asked about before it opens.
    struct Link: Identifiable, Equatable {
        let url: URL
        var id: String { url.absoluteString }
    }

    private(set) var shot: ChatDeskSnapshot
    /// The text in the input field.
    var draft = ""
    private(set) var consent: Consent?
    /// A link of an answer the person clicked. It opens only once they say so (ADR-0012 "위험" 2).
    var link: Link?
    var showsSettings = false
    /// Counts the times the cursor is put into the input field.
    private(set) var focus = 0
    @ObservationIgnored let desk: ChatDesk
    @ObservationIgnored private let pending = PendingRefresh()
    @ObservationIgnored private var isShown = false

    init(desk: ChatDesk) {
        self.desk = desk
        shot = desk.snapshot
        desk.observe { [weak self, pending] in
            guard pending.raise() else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    pending.lower()
                    self?.refresh()
                }
            }
        }
    }

    /// The desk for this app: the data protection keychain, `chats/` under Application Support
    /// and the app's settings.
    static func makeDesk(channels: ChatChannelSource, log: SherpaLogger) -> ChatDesk {
        var secrets: any SecretStore = KeychainSecretStore()
        var folder = ChatHistoryStore.folder(home: (try? UserHome.directory()) ?? NSHomeDirectory())
        #if DEBUG
        if let test = TestState.current {
            secrets = test.secrets
            folder = test.chatsFolder
            log.info("app:config:test-state", "status=active")
        }
        #endif
        return ChatDesk(
            services: ChatDeskServices(
                open: { channels.open($0) }, secrets: secrets,
                history: ChatHistoryStore(folder: folder, keys: HistoryKeyStore(store: secrets), log: log),
                preferences: ChatPreferences(defaults: AppSettings.defaults), log: log))
    }

    // MARK: the window

    /// The chat window opens: a keychain that was locked may answer now.
    func windowShown() {
        isShown = true
        desk.refresh()
        focus += 1
        askForModels()
    }

    func windowClosed() {
        isShown = false
    }

    private func refresh() {
        let next = desk.snapshot
        if next != shot { shot = next }
        // A text the chat did not take goes back where it was typed.
        if next.chat?.returnedText != nil, let text = desk.takeReturnedText() {
            draft = draft.isEmpty ? text : text + "\n" + draft
            focus += 1
        }
        askForModels()
    }

    /// Asks the provider of a chat that has not begun for its models, once, and only while the
    /// window shows that chat: an app that merely runs asks no provider anything. The request
    /// carries the key and nothing of a conversation, so it comes before the consent (contract
    /// §7.11 "앱의 채팅 데스크").
    private func askForModels() {
        guard isShown, shot.availability == .ready, let chat = shot.chat, chat.modelIsOpen, chat.models == .notAsked
        else { return }
        // A provider whose origin Sherpa fixes answers nothing without a key.
        if chat.address.baseURL == nil, shot.keys[chat.address.provider] != .saved { return }
        desk.listModels()
    }

    // MARK: what the person does

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        switch desk.send(text) {
        case .sent: draft = ""
        case let .needsConsent(address): consent = Consent(address: address, resends: false)
        case .refused: break
        }
    }

    func resend() {
        if case let .needsConsent(address) = desk.resend() { consent = Consent(address: address, resends: true) }
    }

    /// The person agreed: the consent is kept, and what waited for it goes.
    func agree() {
        guard let asked = consent else { return }
        consent = nil
        desk.giveConsent(for: asked.address)
        if asked.resends { resend() } else { send() }
        focus += 1
    }

    func decline() {
        consent = nil
        focus += 1
    }

    func stop() {
        desk.cancel()
    }

    func newChat() {
        desk.newChat()
        focus += 1
    }

    func open(_ id: ChatRecordID) {
        desk.open(id)
        focus += 1
    }

    /// A click on a link of an answer. Only a link the reader kept can be asked about.
    func follow(_ url: URL) {
        if ChatMarkdown.isOpenable(url) { link = Link(url: url) }
    }

    func openLink() {
        if let link { NSWorkspace.shared.open(link.url) }
        link = nil
    }
}

/// Whether a refresh of the screen already waits on the main thread.
private final class PendingRefresh: @unchecked Sendable {
    private let lock = NSLock()
    private var waits = false

    /// True for the one who has to ask the main thread.
    func raise() -> Bool {
        lock.withLock {
            if waits { return false }
            waits = true
            return true
        }
    }

    func lower() {
        lock.withLock { waits = false }
    }
}
