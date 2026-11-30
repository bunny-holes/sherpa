import Foundation
import SherpaAppConnection

/// Whether the person can connect an AI at all.
public enum ChatAvailability: Equatable, Sendable {
    /// `start` has not asked the keychain yet.
    case checking
    case ready
    /// This build cannot use the data protection keychain: it carries no provisioning profile.
    /// The app keeps keys nowhere else, so the chat is unavailable (ADR-0012 "프로필이 없을 때").
    case unavailable
    /// The keychain did not answer: it is locked, or it failed. `refresh` asks again.
    case keychain(SecretStoreError)
}

/// What the screen shows of a provider's API key. It never shows the key (ADR-0012 "바꾸기와
/// 지우기").
public enum ChatKeyStatus: Equatable, Sendable {
    case saved
    case missing
    case unreadable(SecretStoreError)
}

/// Why the open chat can be read and takes no turn.
public enum ChatReadOnly: Equatable, Sendable {
    /// The chat went to an OpenAI-compatible server that is not the one in the settings any more,
    /// and that server's key went with it (ADR-0012 "이어 쓰기").
    case movedOrigin
    /// The chat's provider takes no request without a key, and none is stored (ADR-0012 "지우기").
    case noKey
}

/// A shorter retention period that waits for the person: it would delete saved chats at once
/// (ADR-0012 "보관 기한").
public struct ChatRetentionChange: Equatable, Sendable {
    public var retention: ChatRetention
    /// How many saved chats it would delete now.
    public var expired: Int
}

/// What the desk could not do.
public enum ChatDeskNotice: Equatable, Sendable {
    case keyNotSaved(SecretStoreError)
    case keyNotRemoved(SecretStoreError)
    case chatNotOpened(ChatHistoryFailure)
    case chatNotDeleted(ChatHistoryFailure)
    case chatsNotDeleted(ChatHistoryFailure)
    case retentionNotChanged(ChatHistoryFailure)
}

/// What became of a text the person sent.
public enum ChatDeskSend: Equatable, Sendable {
    case sent
    /// The person has not agreed yet that conversations go to this provider, or to this server.
    /// The screen asks, and sends again after `giveConsent` (ADR-0012 "개인정보").
    case needsConsent(ChatAddress)
    /// The chat takes no turn now.
    case refused
}

public struct ChatDeskServices: Sendable {
    /// Opens a chat channel for a receiver: `AppServer.openChat` in the app.
    public var open: ChatSessionServices.Open
    /// The store of the provider keys, which is also the one `history` keeps its key in.
    public var secrets: any SecretStore
    public var history: ChatHistoryStore
    public var preferences: ChatPreferences
    public var log: SherpaLogger
    public var now: @Sendable () -> Date

    public init(
        open: @escaping ChatSessionServices.Open, secrets: any SecretStore, history: ChatHistoryStore,
        preferences: ChatPreferences, log: SherpaLogger, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.open = open
        self.secrets = secrets
        self.history = history
        self.preferences = preferences
        self.log = log
        self.now = now
    }
}

/// What the chat window draws, as of one moment.
public struct ChatDeskSnapshot: Equatable, Sendable {
    public var availability: ChatAvailability
    /// The provider of the next new chat.
    public var provider: ChatProvider?
    /// The base URL of the OpenAI-compatible server, empty when there is none.
    public var baseURL: String
    /// Where a new chat would go. Nil until a provider is chosen, and for an OpenAI-compatible
    /// server until it has a base URL.
    public var address: ChatAddress?
    /// Each provider's key. The OpenAI-compatible server has an entry once it has a base URL.
    public var keys: [ChatProvider: ChatKeyStatus]
    /// The model chosen for `provider`.
    public var model: ChatModel?
    public var retention: ChatRetention
    public var pendingRetention: ChatRetentionChange?
    /// The saved chats, the latest turn first.
    public var entries: [ChatRecordEntry]
    public var listFailure: ChatHistoryFailure?
    /// The chat that is open: a new one, or a saved one.
    public var chat: ChatSnapshot?
    public var readOnly: ChatReadOnly?
    public var notice: ChatDeskNotice?
}

/// What a turn without a new text would be, when the chat takes one (contract §7.11 "다시 보내기").
public enum ChatResend: Equatable, Sendable {
    /// After a turn that failed or was stopped.
    case again
    /// After a turn that ended at the step limit.
    case `continue`
}

/// What the person can do in the open chat now.
public enum ChatComposer: Equatable, Sendable {
    /// No chat is open: no provider is chosen, or the OpenAI-compatible server has no base URL.
    case noChat
    /// A turn runs. The person can stop it, and `stopping` says they have.
    case running(stopping: Bool)
    case readOnly(ChatReadOnly)
    /// The chat takes no further turn.
    case stopped(ChatSessionStop)
    /// A text can be sent, and with `resend` the conversation can be sent again without one.
    case ready(resend: ChatResend?)
}

extension ChatDeskSnapshot {
    /// Whether a new chat could ask its provider: one is chosen, and it has its key, or it is a
    /// server of the person's own, which may need none.
    public var isConnected: Bool {
        guard availability == .ready, let address else { return false }
        return address.baseURL != nil || keys[address.provider] == .saved
    }

    /// A turn that runs comes first, so that the person can stop it whatever else is true of the
    /// chat.
    public var composer: ChatComposer {
        guard let chat else { return .noChat }
        if let turn = chat.turn { return .running(stopping: turn.isStopping) }
        if let readOnly { return .readOnly(readOnly) }
        if let stop = chat.stop { return .stopped(stop) }
        guard chat.canResend else { return .ready(resend: nil) }
        if case .ending(.done(.stepLimit))? = chat.transcript.items.last { return .ready(resend: .continue) }
        return .ready(resend: .again)
    }
}

/// Everything the chat window does that is not drawing: which provider and model a new chat takes,
/// the providers' keys, the one chat that is open, the saved chats, and how long they stay
/// (ADR-0012 구현 단계 5).
///
/// One chat is open at a time, and opening another closes the channel of the one before
/// (contract §7.11). The keychain and the files are used on the desk's queue, never on the main
/// thread. The screen is told that something changed and reads a snapshot when it gets to it.
public final class ChatDesk: @unchecked Sendable {
    private enum Open {
        case none
        case live(ChatSession)
        /// A saved chat that is only read. It has no session, so nothing of it can be sent.
        case reading(ChatSnapshot)

        var id: ChatRecordID? {
            switch self {
            case .none: nil
            case let .live(session): session.id
            case let .reading(chat): chat.id
            }
        }

        var session: ChatSession? {
            if case let .live(session) = self { session } else { nil }
        }
    }

    private let services: ChatDeskServices
    private let keys: APIKeyStore
    /// Where the desk and its sessions use the keychain and read the files, one thing at a time.
    private let queue: DispatchQueue
    /// Guards every field below. Held for no call that may wait, and for none into a session.
    private let lock = NSLock()

    private var availability = ChatAvailability.checking
    private var keyStatus: [ChatProvider: ChatKeyStatus] = [:]
    private var entries: [ChatRecordEntry] = []
    private var listFailure: ChatHistoryFailure?
    private var open = Open.none
    /// How many chats have been opened. It names the open chat for the work that waits on the
    /// queue: what the person did since then wins.
    private var openings = 0
    private var notice: ChatDeskNotice?
    private var pendingRetention: ChatRetentionChange?
    private var observer: (@Sendable () -> Void)?
    /// How often the open chat had written its record when the list was last asked for.
    private var listedWrites = 0

    public init(services: ChatDeskServices, queue: DispatchQueue? = nil) {
        self.services = services
        keys = APIKeyStore(store: services.secrets)
        self.queue = queue ?? DispatchQueue(label: "dev.xiyo.sherpa.chat-desk", qos: .userInitiated)
    }

    // MARK: what the screen reads

    public var snapshot: ChatDeskSnapshot {
        lock.lock()
        let open = self.open
        var shot = ChatDeskSnapshot(
            availability: availability, provider: nil, baseURL: "", address: nil, keys: keyStatus, model: nil,
            retention: .standard, pendingRetention: pendingRetention, entries: entries, listFailure: listFailure,
            chat: nil, readOnly: nil, notice: notice)
        lock.unlock()
        let preferences = services.preferences
        shot.provider = preferences.provider
        shot.baseURL = preferences.baseURL ?? ""
        shot.address = newChatAddress
        shot.model = shot.provider.flatMap { preferences.model(for: $0) }
        shot.retention = preferences.retention
        switch open {
        case .none: break
        case let .live(session):
            let chat = session.snapshot
            shot.chat = chat
            // A provider whose origin Sherpa fixes takes no request without a key.
            if chat.address.baseURL == nil, shot.keys[chat.address.provider] == .missing { shot.readOnly = .noKey }
        case let .reading(chat):
            shot.chat = chat
            shot.readOnly = .movedOrigin
        }
        return shot
    }

    /// Sets who is told that the snapshot changed, on whichever thread made the change.
    public func observe(_ observer: (@Sendable () -> Void)?) {
        lock.lock()
        self.observer = observer
        lock.unlock()
    }

    // MARK: starting and ending

    /// Asks whether the keychain can be used, clears what an earlier run left in the folder of the
    /// saved chats, deletes the chats whose retention period has ended, and lists the rest. The app
    /// calls it once, when it starts.
    public func start() {
        queue.async { [self] in
            check()
            _ = try? services.history.prepare()
            pruneAndList(reporting: false)
            readKeys()
            openNewChatIfNone()
            notify()
        }
    }

    /// Asks the keychain and the folder again: the chat window calls it when it opens, since a
    /// keychain that was locked may answer now.
    public func refresh() {
        queue.async { [self] in
            check()
            list()
            readKeys()
            notify()
        }
    }

    /// Deletes the chats whose retention period has ended. The app calls it once a day while it
    /// runs (ADR-0012 "보관 기한").
    public func prune() {
        queue.async { [self] in
            pruneAndList(reporting: false)
            notify()
        }
    }

    /// The app is ending. It returns once the open chat's channel is closed and what the chat kept
    /// is written. Not to be called on the desk's queue.
    public func shutdown() {
        replace(with: .none)
        queue.sync {}
    }

    // MARK: the provider, its key and its model

    public func choose(_ provider: ChatProvider) {
        services.preferences.provider = provider
        setupChanged(keeping: nil, movedServer: false)
    }

    /// The base URL of the OpenAI-compatible server, or an empty text for no server. False for a
    /// text the app cannot read as a base URL, and nothing changes then. When the origin is
    /// another one, the keys of the other origins are deleted and the model is asked for again
    /// (ADR-0012 "바꾸기와 지우기").
    @discardableResult
    public func setBaseURL(_ text: String) -> Bool {
        let preferences = services.preferences
        let written = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = ChatAddress(openAICompatible: written)
        guard next != nil || written.isEmpty else { return false }
        let before = preferences.baseURL.flatMap { ChatAddress(openAICompatible: $0) }
        guard next != before || next?.baseURL != preferences.baseURL else { return true }
        preferences.baseURL = next?.baseURL
        let moved = before?.keySlot != next?.keySlot
        if moved { preferences.setModel(nil, for: .openAICompatible) }
        var origin: ProviderOrigin?
        if case let .openAICompatible(kept)? = next?.keySlot { origin = kept }
        setupChanged(keeping: origin, movedServer: moved)
        return true
    }

    /// Stores the provider's key in place of the one there. False for a text that is no key
    /// (contract §7.11) and for an OpenAI-compatible server that has no base URL yet; nothing is
    /// stored then.
    @discardableResult
    public func saveKey(_ text: String, for provider: ChatProvider) -> Bool {
        guard let slot = slot(of: provider),
            let key = APIKey(text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        clearNotice()
        queue.async { [self] in
            do throws(SecretStoreError) {
                try keys.save(key, for: slot)
            } catch {
                services.log.warn("app:chat:key", "failure op=save \(error.logFields)")
                note(.keyNotSaved(error))
            }
            readKeys()
            notify()
        }
        return true
    }

    /// Deletes the provider's key. Its saved chats stay, and can be read (ADR-0012 "지우기").
    public func removeKey(for provider: ChatProvider) {
        guard let slot = slot(of: provider) else { return }
        clearNotice()
        queue.async { [self] in
            do throws(SecretStoreError) {
                try keys.remove(for: slot)
            } catch {
                services.log.warn("app:chat:key", "failure op=remove \(error.logFields)")
                note(.keyNotRemoved(error))
            }
            readKeys()
            notify()
        }
    }

    /// The model of the chosen provider: for the open chat while its first turn has not started,
    /// and for the new chats after it.
    public func choose(_ model: ChatModel) {
        guard let provider = services.preferences.provider else { return }
        services.preferences.setModel(model, for: provider)
        if let session = current.open.session, session.address.provider == provider { session.choose(model) }
        notify()
    }

    /// Asks the open chat's provider for its models.
    public func listModels() {
        current.open.session?.listModels()
    }

    public func giveConsent(for address: ChatAddress) {
        services.preferences.giveConsent(for: address)
        notify()
    }

    // MARK: the open chat

    /// Opens a new chat in place of the open one, whose channel closes.
    public func newChat() {
        clearNotice()
        openNewChat()
        notify()
    }

    /// Opens a saved chat. A chat of a server the settings left is only read. Any other opens no
    /// channel until the person writes in it, unless its last turn ended otherwise than with its
    /// answer: then the core is asked now whether that turn can be sent again.
    public func open(_ id: ChatRecordID) {
        clearNotice()
        let (open, serial) = current
        guard open.id != id else { return notify() }
        load(id, ifStill: serial)
    }

    /// Gives the core the saved conversation, so that the screen learns whether its last turn can
    /// be sent again as it is.
    public func continueChat() {
        current.open.session?.connect()
    }

    public func send(_ text: String) -> ChatDeskSend {
        begin { $0.send(text) }
    }

    public func resend() -> ChatDeskSend {
        begin { $0.resend() }
    }

    public func cancel() {
        current.open.session?.cancel()
    }

    public func takeReturnedText() -> String? {
        current.open.session?.takeReturnedText()
    }

    // MARK: the saved chats

    /// Deletes one saved chat. When it is the open one, its channel closes first
    /// (ADR-0012 "지우기").
    public func delete(_ id: ChatRecordID) {
        clearNotice()
        let (open, serial) = current
        if open.id == id { openNewChat(ifStill: serial) }
        queue.async { [self] in
            do throws(ChatHistoryFailure) {
                try services.history.delete(id)
            } catch {
                note(.chatNotDeleted(error))
            }
            list()
            notify()
        }
        notify()
    }

    /// Deletes every saved chat: the open chat's channel closes, then the history key goes, then
    /// the files (ADR-0012 "지우기").
    public func deleteAll() {
        clearNotice()
        replace(with: .none)
        queue.async { [self] in
            do throws(ChatHistoryFailure) {
                _ = try services.history.deleteAll()
            } catch {
                note(.chatsNotDeleted(error))
            }
            list()
            // After the delete: a chat that began before it would have lost its writer.
            openNewChatIfNone()
            notify()
        }
        notify()
    }

    /// Changes how long saved chats stay. A shorter period that would delete chats now waits as
    /// `pendingRetention` until the person confirms it (ADR-0012 "보관 기한").
    public func changeRetention(to retention: ChatRetention) {
        clearNotice()
        queue.async { [self] in
            if retention.rawValue < services.preferences.retention.rawValue {
                do throws(ChatHistoryFailure) {
                    let expired = try services.history.expired(under: retention)
                    if expired > 0 {
                        lock.lock()
                        pendingRetention = ChatRetentionChange(retention: retention, expired: expired)
                        lock.unlock()
                        return notify()
                    }
                } catch {
                    note(.retentionNotChanged(error))
                    return notify()
                }
            }
            apply(retention)
        }
    }

    public func confirmRetention() {
        queue.async { [self] in
            lock.lock()
            let pending = pendingRetention
            pendingRetention = nil
            lock.unlock()
            guard let pending else { return }
            apply(pending.retention)
        }
    }

    public func cancelRetention() {
        lock.lock()
        pendingRetention = nil
        lock.unlock()
        notify()
    }

    public func dismissNotice() {
        clearNotice()
        notify()
    }

    // MARK: on the queue

    private func check() {
        let found: ChatAvailability
        do throws(SecretStoreError) {
            _ = try HistoryKeyStore(store: services.secrets).existing()
            found = .ready
        } catch {
            switch error {
            case .unavailable: found = .unavailable
            // The keychain answered. What it holds is the history store's to judge.
            case .malformed: found = .ready
            case .locked, .failed: found = .keychain(error)
            }
        }
        lock.lock()
        let changed = availability != found
        availability = found
        lock.unlock()
        guard changed else { return }
        switch found {
        case .checking, .ready: services.log.info("app:chat:keychain", "success")
        case .unavailable: services.log.warn("app:chat:keychain", "failure \(SecretStoreError.unavailable.logFields)")
        case let .keychain(error): services.log.warn("app:chat:keychain", "failure \(error.logFields)")
        }
    }

    private func apply(_ retention: ChatRetention) {
        lock.lock()
        pendingRetention = nil
        lock.unlock()
        services.preferences.retention = retention
        pruneAndList(reporting: true)
        notify()
    }

    /// Deletes the chats whose retention period has ended and lists the rest. A saved chat on the
    /// screen whose file went with them is closed: what the screen shows would otherwise outlive
    /// the period the person chose. A chat whose turn runs stays, and its next state writes its
    /// file again.
    private func pruneAndList(reporting: Bool) {
        lock.lock()
        let before = entries
        lock.unlock()
        do throws(ChatHistoryFailure) {
            _ = try services.history.prune(services.preferences.retention)
        } catch {
            if reporting { note(.retentionNotChanged(error)) }
        }
        list()
        lock.lock()
        let open = self.open
        let serial = openings
        let after = listFailure == nil ? entries : nil
        lock.unlock()
        guard let after, let id = open.id, before.contains(where: { $0.id == id }),
            !after.contains(where: { $0.id == id })
        else { return }
        if let session = open.session, session.snapshot.turn != nil { return }
        openNewChat(ifStill: serial)
    }

    private func list() {
        var found: [ChatRecordEntry]?
        var failure: ChatHistoryFailure?
        do throws(ChatHistoryFailure) {
            found = try services.history.entries()
        } catch {
            failure = error
        }
        lock.lock()
        if let found { entries = found }
        listFailure = failure
        lock.unlock()
    }

    private func readKeys() {
        var found: [ChatProvider: ChatKeyStatus] = [:]
        for provider in ChatProvider.allCases {
            guard let slot = slot(of: provider) else { continue }
            do throws(SecretStoreError) {
                found[provider] = try keys.key(for: slot) == nil ? .missing : .saved
            } catch {
                found[provider] = .unreadable(error)
            }
        }
        lock.lock()
        keyStatus = found
        lock.unlock()
    }

    /// Reads a saved chat and puts it in place of the open one, when that is still the chat that
    /// was open when the person asked.
    private func load(_ id: ChatRecordID, ifStill serial: Int) {
        queue.async { [self] in
            do throws(ChatHistoryFailure) {
                let record = try services.history.record(id)
                if isMoved(record.address) {
                    replace(with: .reading(Self.shown(record)), ifStill: serial)
                } else {
                    let session = ChatSession(record: record, services: sessionServices, queue: queue)
                    let opened = replace(with: .live(session), ifStill: serial)
                    if opened, case .ending? = record.transcript.items.last { session.connect() }
                }
            } catch {
                note(.chatNotOpened(error))
                openNewChatIfNone()
            }
            notify()
        }
    }

    // MARK: the pieces

    private var current: (open: Open, serial: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (open, openings)
    }

    /// Where a new chat would go.
    private var newChatAddress: ChatAddress? {
        let preferences = services.preferences
        guard let provider = preferences.provider else { return nil }
        return ChatAddress(provider: provider, baseURL: provider == .openAICompatible ? preferences.baseURL : nil)
    }

    private func slot(of provider: ChatProvider) -> APIKeySlot? {
        let baseURL = provider == .openAICompatible ? services.preferences.baseURL : nil
        return ChatAddress(provider: provider, baseURL: baseURL)?.keySlot
    }

    /// Whether the chat went to an OpenAI-compatible server that is not the one in the settings.
    private func isMoved(_ address: ChatAddress) -> Bool {
        guard case .openAICompatible = address.keySlot else { return false }
        return slot(of: .openAICompatible) != address.keySlot
    }

    private static func shown(_ record: ChatRecord) -> ChatSnapshot {
        ChatSnapshot(
            id: record.id, address: record.address, model: record.model, modelIsOpen: false,
            transcript: record.transcript, turn: nil, isConnected: false, canResend: false, stop: nil, notice: nil,
            lastDone: nil, models: .notAsked, saveFailure: nil, returnedText: nil, writes: 0)
    }

    private var sessionServices: ChatSessionServices {
        ChatSessionServices(
            open: services.open, keys: keys, history: services.history, log: services.log, now: services.now)
    }

    private func begin(_ start: (ChatSession) -> Bool) -> ChatDeskSend {
        guard let session = current.open.session else { return .refused }
        guard services.preferences.hasConsent(for: session.address) else { return .needsConsent(session.address) }
        return start(session) ? .sent : .refused
    }

    /// The provider or the server changed. A new chat nobody has used follows it. A chat that has
    /// begun keeps the address it began with, and is only read once that is a server the settings
    /// left. `origin` is the server whose key stays when the server moved.
    private func setupChanged(keeping origin: ProviderOrigin?, movedServer: Bool) {
        let (open, serial) = current
        switch open {
        case .none:
            openNewChat(ifStill: serial)
        case let .live(session):
            let chat = session.snapshot
            if chat.modelIsOpen, chat.transcript.items.isEmpty {
                if chat.address != newChatAddress { openNewChat(ifStill: serial) }
            } else if isMoved(chat.address), replace(with: .none, ifStill: serial) {
                // Its channel closes, and what it kept is read again as a chat that is only read.
                load(chat.id, ifStill: current.serial)
            }
        case let .reading(chat):
            // The settings may name its server again.
            if !isMoved(chat.address) { load(chat.id, ifStill: serial) }
        }
        queue.async { [self] in
            if movedServer {
                do throws(SecretStoreError) {
                    try keys.removeOpenAICompatibleKeys(except: origin)
                } catch {
                    services.log.warn("app:chat:key", "failure op=remove_others \(error.logFields)")
                }
            }
            readKeys()
            notify()
        }
        notify()
    }

    private func openNewChatIfNone() {
        let (open, serial) = current
        if case .none = open { openNewChat(ifStill: serial) }
    }

    private func openNewChat(ifStill serial: Int? = nil) {
        let preferences = services.preferences
        let fresh = newChatAddress.map {
            ChatSession(
                address: $0, model: preferences.model(for: $0.provider), services: sessionServices, queue: queue)
        }
        replace(with: fresh.map(Open.live) ?? .none, ifStill: serial)
    }

    /// Puts a chat in place of the open one, whose channel closes. With a serial, only while the
    /// open chat is still the one that serial names.
    @discardableResult
    private func replace(with next: Open, ifStill serial: Int? = nil) -> Bool {
        next.session?.observe { [weak self] in self?.sessionChanged() }
        lock.lock()
        if let serial, serial != openings {
            lock.unlock()
            return false
        }
        let old = open
        open = next
        openings += 1
        listedWrites = 0
        lock.unlock()
        // Its channel closes, and it tells no one any more.
        old.session?.close()
        return true
    }

    /// The open chat changed. The list is asked for again when the chat has written its record:
    /// that is when its file, and its place in the list, may have changed.
    private func sessionChanged() {
        if let session = current.open.session {
            let writes = session.snapshot.writes
            lock.lock()
            let changed = listedWrites != writes
            listedWrites = writes
            lock.unlock()
            if changed {
                queue.async { [self] in
                    list()
                    notify()
                }
            }
        }
        notify()
    }

    private func note(_ notice: ChatDeskNotice) {
        lock.lock()
        self.notice = notice
        lock.unlock()
    }

    private func clearNotice() {
        lock.lock()
        notice = nil
        lock.unlock()
    }

    private func notify() {
        lock.lock()
        let observer = self.observer
        lock.unlock()
        observer?()
    }
}
