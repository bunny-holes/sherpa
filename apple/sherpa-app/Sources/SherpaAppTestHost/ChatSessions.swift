#if DEBUG
import Foundation
import SherpaAppChat
import SherpaAppConnection
import SherpaAppServer

/// Secrets in memory: the test host reads and writes no keychain.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SecretName: Data] = [:]

    func read(_ name: SecretName) throws(SecretStoreError) -> Data? {
        lock.withLock { items[name] }
    }

    func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool {
        lock.withLock {
            guard items[name] == nil else { return false }
            items[name] = value
            return true
        }
    }

    func write(_ value: Data, as name: SecretName) throws(SecretStoreError) {
        lock.withLock { items[name] = value }
    }

    func delete(_ name: SecretName) throws(SecretStoreError) {
        lock.withLock { items[name] = nil }
    }

    func accounts(of service: String) throws(SecretStoreError) -> [String] {
        lock.withLock { items.keys.filter { $0.service == service }.map(\.account) }
    }
}

/// The app's chat sessions, as a test drives them through the host's control lines (contract
/// §13.3). `session new <base URL> <model>` starts a chat with an OpenAI-compatible server and no key,
/// and `session reopen N` reads the file of chat N and starts a session from it. `session send N <text>`,
/// `session resend N`, `session cancel N`, `session connect N` and `session close N` do what the person does in
/// the chat's window. The saved chats are sealed files in the folder `--chats` names, under a key
/// this process keeps in memory.
///
/// Each change of a session is logged as what its snapshot shows. A test program's log: the
/// app's session logs nothing of a chat. The board is used on the thread that reads the control
/// lines and on no other.
final class SessionBoard: @unchecked Sendable {
    private let services: ChatSessionServices
    private let logger: SherpaLogger
    private var sessions: [ChatSession] = []

    init(server: AppServer, folder: String, logger: SherpaLogger) {
        let secrets = MemorySecretStore()
        services = ChatSessionServices(
            open: { server.openChat(receiver: $0).map { $0 as any ChatLine } }, keys: APIKeyStore(store: secrets),
            history: ChatHistoryStore(folder: folder, keys: HistoryKeyStore(store: secrets), log: logger), log: logger)
        self.logger = logger
    }

    /// Runs one control line. False when it is none of the board's.
    func run(_ line: String) -> Bool {
        let words = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        guard words.count >= 3, words[0] == "session" else { return false }
        if words[1] == "new" {
            guard words.count == 4, let address = ChatAddress(openAICompatible: String(words[2])),
                let model = ChatModel(String(words[3]))
            else { return false }
            add(ChatSession(address: address, model: model, services: services), as: "new")
            return true
        }
        guard let number = Int(words[2]), sessions.indices.contains(number - 1) else { return false }
        let session = sessions[number - 1]
        switch words[1] {
        case "reopen":
            guard let record = try? services.history.record(session.id) else {
                logger.warn("testhost:session:reopen", "chat=\(number) status=unreadable")
                return true
            }
            add(ChatSession(record: record, services: services), as: "reopen")
        case "send": _ = session.send(words.count == 4 ? String(words[3]) : "")
        case "resend": _ = session.resend()
        case "cancel": session.cancel()
        case "connect": session.connect()
        case "close": session.close()
        default: return false
        }
        return true
    }

    private func add(_ session: ChatSession, as action: String) {
        sessions.append(session)
        let number = sessions.count
        session.observe { [logger, weak session] in
            guard let session else { return }
            logger.info("testhost:session:change", "chat=\(number) \(Self.fields(session.snapshot))")
        }
        logger.info("testhost:session:\(action)", "chat=\(number) \(Self.fields(session.snapshot))")
    }

    /// What a test looks for in a snapshot, and nothing a person wrote or a model answered.
    static func fields(_ shown: ChatSnapshot) -> String {
        let last =
            switch shown.transcript.items.last {
            case nil: "none"
            case .person: "person"
            case .answer: "answer"
            case .tool: "tool"
            case let .ending(.done(reason)): "done_\(logToken(reason.rawValue))"
            case let .ending(.failed(code, _)): "failed_\(logToken(code.rawValue))"
            case .ending(.interrupted): "interrupted"
            }
        let turn = shown.turn.map { $0.isStopping ? "stopping" : $0.text == nil ? "running" : "waiting" } ?? "none"
        let stop =
            switch shown.stop {
            case nil: "none"
            case .full: "full"
            case .stateRefused: "state_refused"
            case .closed: "closed"
            }
        let notice =
            switch shown.notice {
            case nil: "none"
            case let .failed(failure): "failed_\(logToken(failure.code.rawValue))"
            case .notSent: "not_sent"
            case .channelEnded: "channel_ended"
            case .defect: "defect"
            }
        return "kept=\(shown.transcript.items.count) last=\(last) turn=\(turn) connected=\(shown.isConnected) "
            + "resend=\(shown.canResend) stop=\(stop) notice=\(notice) saved=\(shown.saveFailure == nil) "
            + "returned=\(shown.returnedText != nil)"
    }
}
#endif
