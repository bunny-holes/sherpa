import Foundation
import SherpaAppConnection
import SherpaAppServer

/// A chat channel as a session uses it: `ChatChannel` in the app, a stand-in in the tests.
public protocol ChatLine: AnyObject, Sendable {
    /// Sends one `sherpa.chat.v1` message.
    func send(_ message: Data) -> ChatSendOutcome
    /// Closes the channel. What the core wrote before it read the close still reaches the receiver.
    func close()
}

extension ChatChannel: ChatLine {}

/// What a chat session works with: the server's chat channels, the provider keys and the saved
/// chats.
public struct ChatSessionServices: Sendable {
    public typealias Open = @Sendable (any ChatChannelReceiver) -> Result<any ChatLine, ChatOpenFailure>

    /// Opens a chat channel for a receiver: `AppServer.openChat` in the app.
    public var open: Open
    public var keys: APIKeyStore
    public var history: ChatHistoryStore
    public var log: SherpaLogger
    public var now: @Sendable () -> Date

    public init(
        open: @escaping Open, keys: APIKeyStore, history: ChatHistoryStore, log: SherpaLogger,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.open = open
        self.keys = keys
        self.history = history
        self.log = log
        self.now = now
    }
}

/// Why a message of the person did not go to the core.
public enum ChatSendProblem: Equatable, Sendable {
    /// The provider takes no request without a key and none is stored. A saved chat of that
    /// provider can be read until a key is entered again (ADR-0012 "지우기").
    case noKey
    /// The keychain did not give the key: it is locked, or it failed.
    case keychain(SecretStoreError)
    /// The text is empty or over 64 KiB.
    case text
    /// No model is chosen yet.
    case noModel
    /// No channel could be opened: no core is ready, or the app is ending.
    case noChannel(ChatOpenFailure)
    /// The channel ended before the message went.
    case channelEnded
    /// The saved chat could not be read again before it continued.
    case record(ChatHistoryFailure)
    /// The state is larger than the `resume` of one frame carries.
    case stateTooLarge
    /// The conversation ends with the model's answer, so there is nothing to send again.
    case nothingToResend
    /// The chat takes no turn any more; `stop` says why.
    case stopped

    var logFields: String {
        switch self {
        case .noKey: "reason=no_key"
        case let .keychain(error): "stage=key \(error.logFields)"
        case .text: "reason=text"
        case .noModel: "reason=no_model"
        case .noChannel(.coreNotReady): "reason=core_not_ready"
        case .noChannel(.shuttingDown): "reason=shutting_down"
        case .channelEnded: "reason=channel_ended"
        case let .record(.key(error)): "stage=record_key \(error.logFields)"
        case let .record(failure): "stage=record \(failure.logFields)"
        case .stateTooLarge: "reason=state_too_large"
        case .nothingToResend: "reason=nothing_to_resend"
        case .stopped: "reason=stopped"
        }
    }
}

/// What the chat's last request came to when that was not an answer. The screen says it in the
/// person's words.
public enum ChatNotice: Equatable, Sendable {
    /// The core's `error` to a turn, or to the `resume` of a saved chat.
    case failed(ChatFailure)
    case notSent(ChatSendProblem)
    /// The channel ended under a turn or a `resume`: the core ended or closed it, or the app
    /// is ending.
    case channelEnded(ChatChannelEnd)
    /// The core wrote what this build does not read, or could not read what the app sent. The app
    /// closed the channel; the chat goes on from its last state on a new one.
    case defect
}

/// Why the chat takes no further turn.
public enum ChatSessionStop: Equatable, Sendable {
    /// The conversation reached its limit (contract §7.11 "대화 한도"). A new chat is the way on.
    case full
    /// The core did not take the saved state, so the chat can be read and not continued
    /// (ADR-0012 "이어 쓰기").
    case stateRefused(ChatErrorCode)
    /// The person closed the chat.
    case closed
}

/// The provider's models, as far as the chat has asked for them.
public enum ChatModelList: Equatable, Sendable {
    case notAsked
    case asking
    case listed([ChatModel], truncated: Bool)
    case failed(ChatFailure)
    case notSent(ChatSendProblem)
}

/// The turn that runs, as the screen draws it below the conversation that is kept.
public struct ChatLiveTurn: Equatable, Sendable {
    /// The person's text until the core's first state of the turn keeps it. Nil after that, and
    /// in a turn that sends the conversation again.
    public var text: String?
    /// What the model wrote and called since the last state, in the order it came.
    public var items: [ChatTranscript.Item]
    /// The person asked to stop the turn and the core has not ended it yet.
    public var isStopping: Bool
}

/// What the screen draws of one chat, as of one moment.
public struct ChatSnapshot: Equatable, Sendable {
    public var id: ChatRecordID
    public var address: ChatAddress
    public var model: ChatModel?
    /// Whether the model can still be chosen: no turn of the chat has started (contract §7.11
    /// "글 차례").
    public var modelIsOpen: Bool
    /// The conversation that is kept: what the core's last state holds, as the screen shows it,
    /// and a mark where the last turn ended otherwise than with its answer.
    public var transcript: ChatTranscript
    public var turn: ChatLiveTurn?
    /// Whether the core holds the conversation on an open channel. When it does not, the next
    /// message opens one, and `canResend` is what the last channel said.
    public var isConnected: Bool
    /// Whether a turn without a new text is taken now: "again" after a turn that failed or was
    /// stopped, "continue" after the step limit (contract §7.11 "다시 보내기").
    public var canResend: Bool
    public var stop: ChatSessionStop?
    public var notice: ChatNotice?
    /// The last turn that ended with a `done`: its reason and its tokens.
    public var lastDone: ChatDone?
    public var models: ChatModelList
    /// Why the record on disk is behind the conversation shown. The chat goes on, and the next
    /// state writes again (ADR-0012 "위치와 쓰기").
    public var saveFailure: ChatHistoryFailure?
    /// A text the chat did not take, for the field it was typed in. `takeReturnedText` clears it.
    public var returnedText: String?
    /// How many times this session has written the chat's record. The list of the saved chats is
    /// worth reading again when it grows.
    public var writes: Int

    /// The last `done`, when the conversation ends with its turn. After a turn that failed or was
    /// cut off there is none: the tokens of the turn before are not this one's.
    public var closingDone: ChatDone? {
        switch transcript.items.last {
        case .ending(.failed), .ending(.interrupted): nil
        default: lastDone
        }
    }

    /// Whether the conversation's last mark already says the notice. A turn that failed after a
    /// state kept its text leaves both, and the screen says it once: in the conversation, where a
    /// saved chat shows it again.
    public var noticeIsInTranscript: Bool {
        guard case let .failed(failure)? = notice,
            case let .ending(.failed(code, status))? = transcript.items.last
        else { return false }
        return failure.code == code && failure.status == status
    }
}

/// One chat of the person, from its first text or from a saved chat, over as many channels as it
/// takes: when its channel has ended, the next message opens another and gives the core the last
/// state back (contract §7.8, §7.11 "이어 쓰기").
///
/// The session is its channels' receiver. The server calls it on the thread that reads the core,
/// and on that thread it writes every state into the chat's record before it returns: the work
/// request that follows a state runs only once that state is kept (§7.11 "대화 상태"). The screen
/// is not called from there with anything to do. It is told that something changed, and reads a
/// snapshot when it gets to it, so the session never waits for the main thread.
///
/// The server holds a channel's receiver until its core ends, and that receiver holds the session:
/// a state that crosses the close of a chat still finds the session that keeps it (§7.3). So a
/// closed session lets go of the conversation once nothing of it can be written any more.
public final class ChatSession: @unchecked Sendable {
    /// The most the session holds for the screen, in UTF-8 bytes of text and a fixed share for
    /// each item. A message that would pass it is refused, and the channel then ends as
    /// `slow_consumer` (contract §7.7). A conversation of the core stays far below it; the bound is
    /// for a core that does not stop writing.
    public static let maximumHeldBytes = 16 * 1_024 * 1_024
    static let itemBytes = 64

    public let id: ChatRecordID
    public let address: ChatAddress
    private let services: ChatSessionServices
    /// Where the session reads keys and sends: never on the main thread, which the keychain may
    /// keep waiting, and never on the thread that reads the core.
    private let queue: DispatchQueue

    /// Held over every change that may write the record, until the record is written. So the
    /// file never goes back to an earlier state. The main thread never takes it.
    private let saving = NSLock()
    /// Guards every field below. Held for no file and for no call that may wait.
    private let lock = NSLock()

    private var model: ChatModel?
    private var transcript: ChatTranscript
    private var keptBytes: Int
    /// The last state the core gave, which a new channel resumes from.
    private var state: ChatState?
    private var lastTurn: Int64
    private var writer: ChatRecordWriter?
    /// The chat came from its file, which may have changed since: a state of its last channel
    /// may have been written after this session read it. It is read again before it continues.
    private var stale: Bool
    /// What is kept differs from the file.
    private var unsaved = false
    private var saveFailure: ChatHistoryFailure?
    private var writes = 0
    /// Another session continues the chat, or the chat was deleted: this one writes no more.
    private var orphaned = false

    private var turn: Turn?
    /// The turn the end of its channel cut, while the core may still have written of it, and that
    /// channel. Weak, as `link` is.
    private var cut: Turn?
    private weak var cutLink: Link?
    private var turns = 0

    /// The channel the chat is on, or was on last. Weak: the server holds it, and it holds this.
    private weak var link: Link?
    private var line: (any ChatLine)?
    private var resuming = false

    private var canResend = false
    private var stop: ChatSessionStop?
    private var closed = false
    /// Closed, and nothing of the chat can be written any more.
    private var released = false
    private var notice: ChatNotice?
    private var lastDone: ChatDone?
    private var returnedText: String?
    private var models = ChatModelList.notAsked
    private var observer: (@Sendable () -> Void)?

    /// A new chat with one provider. The model may be chosen until the first turn has started.
    public init(address: ChatAddress, model: ChatModel?, services: ChatSessionServices, queue: DispatchQueue? = nil) {
        id = ChatRecordID()
        self.address = address
        self.model = model
        self.services = services
        self.queue = queue ?? DispatchQueue(label: "dev.xiyo.sherpa.chat-session", qos: .userInitiated)
        transcript = ChatTranscript()
        keptBytes = 0
        lastTurn = ChatHistoryStore.timestamp(services.now())
        stale = false
    }

    /// A saved chat, as read from its file. It opens no channel until the person continues it.
    public init(record: ChatRecord, services: ChatSessionServices, queue: DispatchQueue? = nil) {
        id = record.id
        address = record.address
        model = record.model
        self.services = services
        self.queue = queue ?? DispatchQueue(label: "dev.xiyo.sherpa.chat-session", qos: .userInitiated)
        transcript = record.transcript
        keptBytes = record.transcript.items.reduce(0) { $0 + Self.bytes(of: $1) }
        state = record.state
        lastTurn = record.lastTurn
        stale = true
        stop = Self.stop(after: record.transcript)
    }

    /// A chat that reached its limit says so with the mark of its last turn, and the state that
    /// came with it takes no turn on any channel (contract §7.11 "대화 한도").
    private static func stop(after transcript: ChatTranscript) -> ChatSessionStop? {
        if case .ending(.failed(.conversationLimit, _))? = transcript.items.last { return .full }
        return nil
    }

    static func bytes(of item: ChatTranscript.Item) -> Int {
        switch item {
        case let .person(text), let .answer(text): itemBytes + text.utf8.count
        case let .tool(line): itemBytes + (line.name?.utf8.count ?? 0) + (line.code?.utf8.count ?? 0)
        case .ending: itemBytes
        }
    }

    // MARK: what the screen reads

    public var snapshot: ChatSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ChatSnapshot(
            id: id, address: address, model: model, modelIsOpen: state == nil && turn == nil && !closed,
            transcript: transcript,
            turn: turn.map { ChatLiveTurn(text: $0.text, items: $0.items, isStopping: $0.stopping) },
            isConnected: line != nil && !resuming && (link?.carries == true || state == nil),
            canResend: canResend && turn == nil && stop == nil && !closed,
            stop: closed ? .closed : stop, notice: notice, lastDone: lastDone, models: models,
            saveFailure: saveFailure, returnedText: returnedText, writes: writes)
    }

    /// Sets who is told that the snapshot changed. It is called on whichever thread made the
    /// change, with no lock held, and is given nothing: it reads `snapshot` when it gets to it.
    public func observe(_ observer: (@Sendable () -> Void)?) {
        lock.lock()
        self.observer = observer
        lock.unlock()
    }

    /// The text the chat did not take, once.
    public func takeReturnedText() -> String? {
        lock.lock()
        defer { lock.unlock() }
        defer { returnedText = nil }
        return returnedText
    }

    // MARK: what the person does

    /// Chooses the model. False once a turn of the chat has started: the first turn fixes it.
    @discardableResult
    public func choose(_ model: ChatModel) -> Bool {
        lock.lock()
        guard state == nil, turn == nil, !closed else {
            lock.unlock()
            return false
        }
        self.model = model
        lock.unlock()
        notify()
        return true
    }

    /// Starts a turn with the person's text. False when the chat takes none now: a turn runs, or
    /// the chat has stopped. A text that then does not go comes back as `returnedText`.
    @discardableResult
    public func send(_ text: String) -> Bool {
        begin(text: text)
    }

    /// Sends the conversation again as it is: "again", or "continue". False when `canResend` is.
    @discardableResult
    public func resend() -> Bool {
        begin(text: nil)
    }

    private func begin(text: String?) -> Bool {
        lock.lock()
        guard turn == nil, stop == nil, !closed, text != nil || canResend else {
            lock.unlock()
            return false
        }
        turns += 1
        turn = Turn(serial: turns, text: text)
        notice = nil
        lock.unlock()
        notify()
        queue.async { self.launch() }
        return true
    }

    /// Stops the turn that runs. A turn the core does not have yet is taken back here.
    public func cancel() {
        lock.lock()
        guard let turn, !turn.stopping else {
            lock.unlock()
            return
        }
        if turn.stage == .sent {
            self.turn?.stopping = true
            lock.unlock()
            notify()
            queue.async { self.sendCancel(turn.serial) }
        } else {
            returnedText = turn.text
            self.turn = nil
            lock.unlock()
            notify()
        }
    }

    /// Asks the provider for its models, on the chat's channel or on a new one.
    public func listModels() {
        lock.lock()
        guard models != .asking, !closed else {
            lock.unlock()
            return
        }
        models = .asking
        lock.unlock()
        notify()
        queue.async { self.askForModels() }
    }

    /// Gives the core the saved conversation now, without a turn: the answer says whether it can
    /// be sent again as it is.
    public func connect() {
        queue.async {
            self.lock.lock()
            let wanted = self.turn == nil && self.stop == nil && !self.closed
            self.lock.unlock()
            guard wanted else { return }
            var problem = self.takeRecord() ?? self.openLine()
            if problem == nil {
                self.lock.lock()
                if case let .failed(found) = self.pass(nil) { problem = found }
                self.lock.unlock()
            }
            if let problem { self.report(problem) } else { self.notify() }
        }
    }

    /// The person closes the chat: its channel closes, and a turn that runs is cut there. The
    /// session tells no one any more, and takes nothing more.
    public func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        observer = nil
        lock.unlock()
        queue.async { self.shut() }
    }

    // MARK: sending, on the queue

    private struct Turn {
        enum Stage { case preparing, awaitingResume, sent }

        let serial: Int
        /// The person's text until a state keeps it. Nil in a turn that sends the conversation again.
        var text: String?
        let again: Bool
        var stage = Stage.preparing
        var stopping = false
        /// A turn that sends the conversation again has taken the place of the end it tries again.
        var replacedEnding = false
        /// The transcript ends with the mark that this turn was cut.
        var markedCut = false
        /// What came since the last state, in its order.
        var items: [ChatTranscript.Item] = []
        var bytes = 0
        /// Where the line of each call is: in `items`, or in the transcript once a state kept it.
        var liveCalls: [Int: Int] = [:]
        var keptCalls: [Int: Int] = [:]
        /// The states the turn has brought.
        var states = 0
        /// Where a state put the person's text in the transcript.
        var textAt: Int?
        /// The chat could not hold something the model wrote in the turn. What it holds of the
        /// turn stops there, so that nothing is missing from the middle of it.
        var overflowed = false

        init(serial: Int, text: String?) {
            self.serial = serial
            self.text = text
            again = text == nil
        }
    }

    /// What the chat's channel did with a turn, or with the wish to go on.
    private enum Passage {
        /// The channel has the conversation, and the turn when there was one.
        case sent
        /// The `resume` is with the core. Its answer goes on from here.
        case waiting
        case failed(ChatSendProblem)
    }

    /// Reads the key, writes the turn's message, finds the chat a channel and sends the turn
    /// there, after the saved conversation when the channel does not have it. It gives up at each
    /// step when the turn is no longer the one it began with.
    private func launch() {
        lock.lock()
        guard let turn, turn.stage == .preparing, stop == nil, !closed else {
            lock.unlock()
            return
        }
        let model = self.model
        lock.unlock()
        guard let model else { return refuse(turn.serial, .noModel) }
        let key: APIKey?
        do {
            key = try services.keys.key(for: address.keySlot)
        } catch {
            return refuse(turn.serial, .keychain(error))
        }
        let request: ChatRequest
        do {
            request = try ChatRequest.turn(at: address, key: key, model: model, text: turn.text)
        } catch {
            return refuse(turn.serial, error == .missingKey ? .noKey : .text)
        }
        if let problem = takeRecord() ?? openLine() { return refuse(turn.serial, problem) }
        // Sent under the lock, so that the core's first word about the turn finds it sent. The
        // server calls the receiver with none of its locks held, so this waits for no one.
        lock.lock()
        guard self.turn?.serial == turn.serial, self.turn?.stage == .preparing else {
            lock.unlock()
            return
        }
        switch pass(request) {
        case .sent:
            self.turn?.stage = .sent
            lastTurn = ChatHistoryStore.timestamp(services.now())
            lock.unlock()
            notify()
        case .waiting:
            self.turn?.stage = .awaitingResume
            lock.unlock()
        case let .failed(problem):
            lock.unlock()
            refuse(turn.serial, problem)
        }
    }

    /// Makes this session the writer of the chat's record before the chat goes on. From here a
    /// state that reaches an earlier session of the chat late is not written (§7.3), and a chat
    /// the person deletes stays deleted whatever the core still writes of it. A chat read from
    /// its file is read again first: a state of its last channel may have been written since.
    private func takeRecord() -> ChatSendProblem? {
        lock.lock()
        let stale = self.stale
        let taken = writer != nil
        lock.unlock()
        guard stale else {
            if !taken {
                let writer = services.history.writer(of: id)
                lock.lock()
                self.writer = writer
                lock.unlock()
            }
            return nil
        }
        let record: ChatRecord
        let writer: ChatRecordWriter
        do {
            (record, writer) = try services.history.reopened(id)
        } catch {
            return .record(error)
        }
        lock.lock()
        transcript = record.transcript
        keptBytes = record.transcript.items.reduce(0) { $0 + Self.bytes(of: $1) }
        state = record.state
        lastTurn = record.lastTurn
        model = record.model
        self.writer = writer
        self.stale = false
        stop = Self.stop(after: record.transcript)
        let stopped = stop != nil
        lock.unlock()
        notify()
        return stopped ? .stopped : nil
    }

    /// The chat's open channel, or a new one. Nil when there is one.
    private func openLine() -> ChatSendProblem? {
        lock.lock()
        let open = line != nil
        lock.unlock()
        if open { return nil }
        let link = Link(session: self)
        switch services.open(link) {
        case let .failure(failure): return .noChannel(failure)
        case let .success(opened):
            lock.lock()
            // The core may close a fifth chat as soon as it opens.
            guard !link.ended, !closed else {
                lock.unlock()
                opened.close()
                return .channelEnded
            }
            self.link = link
            line = opened
            lock.unlock()
            return nil
        }
    }

    /// Under the lock: gives the open channel what the chat needs of it next. A channel that does
    /// not have the saved conversation gets it first, and a turn waits for the answer. With
    /// either, the conversation goes on on this channel, so what the channel of a cut turn still
    /// says is dropped from here (§7.3).
    private func pass(_ request: ChatRequest?) -> Passage {
        guard let line, let link, !link.ended else { return .failed(.channelEnded) }
        if link.carries || state == nil {
            guard let request else { return .sent }
            guard line.send(request.message) == .sent else { return .failed(.channelEnded) }
            link.carries = true
            dropCut()
            return .sent
        }
        if !resuming {
            guard let state, let resume = try? ChatRequest.resume(state) else { return .failed(.stateTooLarge) }
            guard line.send(resume.message) == .sent else { return .failed(.channelEnded) }
            resuming = true
            dropCut()
        }
        return .waiting
    }

    /// A turn that did not go: its text comes back, and the screen hears why.
    private func refuse(_ serial: Int, _ problem: ChatSendProblem) {
        lock.lock()
        guard let turn, turn.serial == serial, turn.stage != .sent else {
            lock.unlock()
            return
        }
        returnedText = turn.text
        self.turn = nil
        notice = .notSent(problem)
        lock.unlock()
        services.log.warn("app:chat:send", "failure type=turn \(problem.logFields)")
        notify()
    }

    private func report(_ problem: ChatSendProblem) {
        lock.lock()
        notice = .notSent(problem)
        lock.unlock()
        services.log.warn("app:chat:send", "failure type=resume \(problem.logFields)")
        notify()
    }

    private func sendCancel(_ serial: Int) {
        lock.lock()
        let line = turn?.serial == serial && turn?.stage == .sent ? self.line : nil
        lock.unlock()
        _ = line?.send(ChatRequest.cancel.message)
    }

    private func askForModels() {
        var problem: ChatSendProblem?
        do {
            let key = try services.keys.key(for: address.keySlot)
            let request = try ChatRequest.listModels(at: address, key: key)
            problem = sendOnAnyChannel(request)
        } catch let error as SecretStoreError {
            problem = .keychain(error)
        } catch {
            problem = .noKey
        }
        guard let problem else { return }
        lock.lock()
        if models == .asking { models = .notSent(problem) }
        lock.unlock()
        services.log.warn("app:chat:send", "failure type=list_models \(problem.logFields)")
        notify()
    }

    /// Sends a message that needs no conversation, on the chat's channel or on a new one. A new
    /// one does not have a saved conversation until a turn gives it back.
    private func sendOnAnyChannel(_ request: ChatRequest) -> ChatSendProblem? {
        if let problem = openLine() { return problem }
        lock.lock()
        let line = self.line
        lock.unlock()
        guard let line else { return .channelEnded }
        return line.send(request.message) == .sent ? nil : .channelEnded
    }

    private func shut() {
        lock.lock()
        let line = self.line
        lock.unlock()
        // With no lock held: the server calls the receiver while it closes. Once this returns,
        // what the core still wrote comes as what crossed the close.
        line?.close()
        change {
            self.line = nil
            link?.ended = true
            let record = detached(nil, late: true)
            // A turn that was cut may still bring a state. Without one, nothing more is written.
            if cut == nil { release() } else { state = nil }
            return Effects(record: record, silent: true)
        }
    }

    /// Lets go of what a closed chat no longer needs. The server may hold this session until its
    /// core ends.
    private func release() {
        released = true
        transcript = ChatTranscript()
        keptBytes = 0
        state = nil
        writer = nil
        turn = nil
        dropCut()
    }

    // MARK: one change at a time

    private struct Effects {
        /// To write, before anything else happens.
        var record: ChatRecord?
        /// To close, with no lock held.
        var close: (any ChatLine)?
        /// The turn that waited for the `resume` goes on.
        var relaunch = false
        var silent = false
    }

    /// One change of what is kept: `body` runs under the lock, and what it asks for is done once
    /// the lock is released: the record is written, a channel closed, the screen told. Changes
    /// run one at a time until their record is written.
    private func change(_ body: () -> Effects) {
        saving.lock()
        lock.lock()
        let effects = body()
        let observer = effects.silent ? nil : self.observer
        lock.unlock()
        if let record = effects.record { write(record) }
        saving.unlock()
        effects.close?.close()
        if effects.relaunch { queue.async { self.launch() } }
        observer?()
    }

    private func notify() {
        lock.lock()
        let observer = self.observer
        lock.unlock()
        observer?()
    }

    /// Under the lock: the record of what is kept, when it differs from the file and can be
    /// written. A chat has a record once it has a state.
    private func recordToWrite() -> ChatRecord? {
        guard unsaved, !orphaned, let state, let model else { return nil }
        return ChatRecord(
            id: id, lastTurn: lastTurn, address: address, model: model, transcript: transcript, state: state)
    }

    /// Writes the record, with `saving` held and the lock not. A failure leaves the chat going: the
    /// next state writes again (ADR-0012 "위치와 쓰기").
    private func write(_ record: ChatRecord) {
        lock.lock()
        let writer = self.writer
        lock.unlock()
        guard let writer else { return }
        var failure: ChatHistoryFailure?
        var written = false
        do {
            written = try services.history.save(record, as: writer)
        } catch {
            failure = error
        }
        lock.lock()
        if written {
            unsaved = false
            saveFailure = nil
            writes += 1
        } else if let failure {
            saveFailure = failure
        } else {
            orphaned = true
        }
        lock.unlock()
    }

    private func append(_ item: ChatTranscript.Item) {
        transcript.items.append(item)
        keptBytes += Self.bytes(of: item)
        unsaved = true
    }

    private func removeLastKept() {
        guard let last = transcript.items.popLast() else { return }
        keptBytes -= Self.bytes(of: last)
        unsaved = true
    }

    /// A state keeps what the turn has brought so far: the person's text, and what the model
    /// wrote and called since the state before.
    private func keep(_ turn: inout Turn) {
        replaceEnding(for: &turn)
        if let text = turn.text {
            turn.textAt = transcript.items.count
            append(.person(text))
            turn.text = nil
        }
        let base = transcript.items.count
        turn.items.forEach(append)
        for (call, index) in turn.liveCalls { turn.keptCalls[call] = base + index }
        turn.liveCalls = [:]
        turn.items = []
        turn.bytes = 0
    }

    /// A turn that sends the conversation again takes the place of the end it tries again, once:
    /// "again" after a failure leaves one mark for the last attempt and none when it succeeds.
    private func replaceEnding(for turn: inout Turn) {
        guard turn.again, !turn.replacedEnding else { return }
        turn.replacedEnding = true
        if case .ending? = transcript.items.last { removeLastKept() }
    }

    /// The channel under the chat is gone, by its own end or by the app's close. A turn the core
    /// had is cut: the transcript says so, and the record is written. `late` says whether the core
    /// may still have written of that turn before it knew (§7.3). Returns the record to write.
    private func detached(_ notice: ChatNotice?, late: Bool) -> ChatRecord? {
        let wasResuming = resuming
        resuming = false
        if models == .asking { models = .notSent(.channelEnded) }
        guard var turn else {
            if wasResuming, let notice { self.notice = notice }
            return nil
        }
        switch turn.stage {
        case .preparing:
            // The queue is at work on it, and finds the channel gone.
            return nil
        case .awaitingResume:
            returnedText = turn.text
            self.turn = nil
            if let notice { self.notice = notice }
            return nil
        case .sent:
            self.turn = nil
            if let text = turn.text {
                // No state kept it. It goes back to the person, and stays with the cut turn in
                // case a state that crossed the end holds it.
                returnedText = text
            } else {
                replaceEnding(for: &turn)
                append(.ending(.interrupted))
                turn.markedCut = true
            }
            // What the model wrote since the last state is in no state, so it is not kept.
            if !late {
                turn.items = []
                turn.bytes = 0
            }
            cut = late ? turn : nil
            cutLink = late ? link : nil
            canResend = false
            if let notice { self.notice = notice }
            return recordToWrite()
        }
    }

    // MARK: what the core wrote

    /// One channel of the chat, as the server's receiver. The server holds it, and it holds the
    /// session.
    fileprivate final class Link: ChatChannelReceiver, @unchecked Sendable {
        let session: ChatSession
        // Guarded by the session's lock.
        /// The channel ended on its own, or the app closed it.
        var ended = false
        /// The core's chat on this channel has this chat's conversation: a turn began it here, or
        /// the core took its state back.
        var carries = false

        init(session: ChatSession) {
            self.session = session
        }

        func received(_ message: Data, on channel: UInt64) -> Bool {
            session.received(message, from: self, on: channel)
        }

        func receivedAfterClose(_ message: Data, on channel: UInt64) {
            _ = session.received(message, from: self, on: channel)
        }

        func ended(_ end: ChatChannelEnd, on channel: UInt64) {
            session.ended(end, from: self, on: channel)
        }
    }

    private func received(_ message: Data, from link: Link, on channel: UInt64) -> Bool {
        guard let event = ChatEvent(message: message) else {
            // The app and the core ship in one bundle, so this is a defect of one of them. The
            // chat cannot know what it missed: it goes on from its last state on a new channel.
            services.log.error("app:chat:protocol", "channel=\(channel) reason=unreadable bytes=\(message.count)")
            abandon(link)
            return true
        }
        var taken = true
        change {
            // A closed chat that has let go of its conversation keeps nothing.
            guard !released else { return Effects(silent: true) }
            guard link === self.link, !link.ended else {
                // What crossed the end of the channel a turn was cut on is the chat's until the
                // conversation goes on elsewhere (§7.3). Any other channel the chat has left says
                // nothing to it.
                if link === cutLink, let cut { return late(event, for: cut, on: channel) }
                return Effects(silent: true)
            }
            switch event {
            case let .models(list, truncated):
                guard models == .asking else { return unexpected("models", on: channel) }
                models = .listed(list, truncated: truncated)
            case let .resumed(resend):
                guard resuming else { return unexpected("resumed", on: channel) }
                return resumed(resend: resend, on: channel)
            case let .delta(text):
                guard var turn, turn.stage == .sent else { return unexpected("delta", on: channel) }
                if !add(text, to: &turn) {
                    taken = false
                    turn.overflowed = true
                }
                self.turn = turn
            case let .tool(update):
                guard var turn, turn.stage == .sent else { return unexpected("tool", on: channel) }
                if !note(update, in: &turn) {
                    taken = false
                    turn.overflowed = true
                }
                self.turn = turn
            case let .state(state):
                // The core's chat on a channel that has not taken the saved conversation is an
                // empty one: its state is not this chat's.
                guard link.carries else { return unexpected("state", on: channel) }
                // Whatever else the chat was doing, the core's last state is the one to go on from.
                if var turn, turn.stage == .sent {
                    turn.states += 1
                    keep(&turn)
                    self.turn = turn
                } else {
                    services.log.warn("app:chat:protocol", "channel=\(channel) reason=unexpected type=state")
                }
                self.state = state
                unsaved = true
                return Effects(record: recordToWrite())
            case let .done(done):
                guard let turn, turn.stage == .sent else { return unexpected("done", on: channel) }
                return ended(turn, with: done.reason == .stop ? nil : .done(done.reason), resend: done.resend) {
                    lastDone = done
                    notice = nil
                }
            case let .failed(failure):
                return failed(failure, on: channel)
            }
            guard taken else {
                // The server ends the channel as a slow consumer (§7.7), and says so next.
                services.log.error("app:chat:hold", "channel=\(channel) held_bytes=\(heldBytes)")
                return Effects(silent: true)
            }
            return Effects()
        }
        return taken
    }

    private var heldBytes: Int { keptBytes + (turn?.bytes ?? 0) + (cut?.bytes ?? 0) }

    private func holds(_ more: Int) -> Bool { heldBytes + more <= Self.maximumHeldBytes }

    /// Adds a piece of the answer to what the turn holds. False when the chat would then hold
    /// more than it may, and nothing is added.
    private func add(_ text: String, to turn: inout Turn) -> Bool {
        guard !text.isEmpty else { return true }
        if case let .answer(before)? = turn.items.last {
            guard holds(text.utf8.count) else { return false }
            turn.items[turn.items.count - 1] = .answer(before + text)
            turn.bytes += text.utf8.count
        } else {
            let piece = ChatTranscript.Item.answer(text)
            guard holds(Self.bytes(of: piece)) else { return false }
            turn.items.append(piece)
            turn.bytes += Self.bytes(of: piece)
        }
        return true
    }

    /// A call started, or ended: its line is where its start put it, live or kept. False when the
    /// chat would then hold more than it may, and nothing is changed.
    private func note(_ update: ChatToolUpdate, in turn: inout Turn) -> Bool {
        let line = ChatTranscript.Item.tool(ChatToolLine(name: update.name, status: update.status, code: update.code))
        if let index = turn.liveCalls[update.call] {
            let more = Self.bytes(of: line) - Self.bytes(of: turn.items[index])
            guard holds(more) else { return false }
            turn.items[index] = line
            turn.bytes += more
        } else if let index = turn.keptCalls[update.call] {
            let more = Self.bytes(of: line) - Self.bytes(of: transcript.items[index])
            guard holds(more) else { return false }
            transcript.items[index] = line
            keptBytes += more
            unsaved = true
        } else {
            guard holds(Self.bytes(of: line)) else { return false }
            turn.liveCalls[update.call] = turn.items.count
            turn.items.append(line)
            turn.bytes += Self.bytes(of: line)
        }
        return true
    }

    /// A chat that is full when a turn begins refuses the turn with one state, and that state
    /// does not hold the person's text (§7.11 "대화 한도"). The text is then no part of the
    /// conversation: it goes back to the person, as that of any turn refused before it began.
    private func takeBackUnheldText(of turn: Turn) {
        guard turn.states == 1, turn.items.isEmpty, let index = turn.textAt, index == transcript.items.count - 1,
            case let .person(text) = transcript.items[index]
        else { return }
        removeLastKept()
        returnedText = text
    }

    /// The turn ended with the core's last word about it. What the model wrote since the last
    /// state is in no state, so it goes: the kept conversation ends where the state does, and a
    /// mark says how the turn ended (ADR-0012 "상태를 넘기는 때").
    private func ended(
        _ turn: Turn, with ending: ChatTurnEnding?, resend: Bool, also: () -> Void
    ) -> Effects {
        var turn = turn
        self.turn = nil
        if let text = turn.text {
            // No state kept the text: the core refused the turn, or kept nothing of it.
            returnedText = text
        } else {
            replaceEnding(for: &turn)
            if let ending { append(.ending(ending)) }
        }
        canResend = resend
        also()
        return Effects(record: recordToWrite())
    }

    private func failed(_ failure: ChatFailure, on channel: UInt64) -> Effects {
        switch failure.inReplyTo {
        case .listModels:
            guard models == .asking else { return unexpected("error", on: channel) }
            models = .failed(failure)
            return Effects()
        case .resume:
            guard resuming else { return unexpected("error", on: channel) }
            // The channel is an empty chat now (§7.11 "이어 쓰기"). A turn on it would begin another
            // conversation under this chat's name, so the channel closes and the chat is read only.
            services.log.warn("app:chat:resume", "channel=\(channel) failure code=\(failure.code.rawValue)")
            resuming = false
            stop = .stateRefused(failure.code)
            notice = .failed(failure)
            if let turn, turn.stage == .awaitingResume {
                returnedText = turn.text
                self.turn = nil
            }
            let line = self.line
            self.line = nil
            link?.ended = true
            return Effects(close: line)
        case .turn:
            guard let turn, turn.stage == .sent else { return unexpected("error", on: channel) }
            if failure.code == .conversationLimit { takeBackUnheldText(of: turn) }
            return ended(turn, with: .failed(failure.code, status: failure.status), resend: failure.resend ?? false) {
                notice = .failed(failure)
                if failure.code == .conversationLimit { stop = .full }
            }
        case .cancel, nil:
            // The core could not read what the app sent, so the chat cannot tell which of its
            // messages is unanswered.
            services.log.error("app:chat:protocol", "channel=\(channel) reason=unanswerable")
            let line = self.line
            self.line = nil
            link?.ended = true
            return Effects(record: detached(.defect, late: true), close: line)
        }
    }

    private func resumed(resend: Bool, on channel: UInt64) -> Effects {
        services.log.info("app:chat:resume", "channel=\(channel) success resend=\(resend)")
        resuming = false
        link?.carries = true
        canResend = resend
        guard let turn, turn.stage == .awaitingResume else { return Effects() }
        if turn.again, !resend {
            self.turn = nil
            notice = .notSent(.nothingToResend)
            return Effects()
        }
        self.turn?.stage = .preparing
        return Effects(relaunch: true)
    }

    /// What crossed the end of the channel a turn was cut on (§7.3). A state among it is the
    /// chat's: it is kept with what the turn brought before it. The core's last word about the
    /// turn means that nothing more of it follows.
    private func late(_ event: ChatEvent, for turn: Turn, on channel: UInt64) -> Effects {
        var turn = turn
        switch event {
        case let .delta(text):
            if !turn.overflowed, !add(text, to: &turn) { turn.overflowed = true }
            cut = turn
        case let .tool(update):
            if !turn.overflowed, !note(update, in: &turn) { turn.overflowed = true }
            cut = turn
        case let .state(state):
            guard !orphaned else {
                services.log.info("app:chat:late-state", "channel=\(channel) status=dropped")
                finishCut()
                break
            }
            // The text went back to the person when the turn was cut. This state holds it, so it
            // is the conversation's now, unless the person has taken it already.
            if let text = turn.text, returnedText == text { returnedText = nil }
            // The mark that the turn was cut stays the last thing the transcript says.
            if turn.markedCut { removeLastKept() }
            turn.states += 1
            keep(&turn)
            append(.ending(.interrupted))
            turn.markedCut = true
            cut = turn
            services.log.info("app:chat:late-state", "channel=\(channel) status=kept")
            guard let model else { break }
            let record = ChatRecord(
                id: id, lastTurn: lastTurn, address: address, model: model, transcript: transcript, state: state)
            // A closed chat resumes nowhere, so it does not hold the state: the file does.
            if !closed { self.state = state }
            return Effects(record: record, silent: closed)
        case .done:
            finishCut()
        case let .failed(failure) where failure.inReplyTo == .turn:
            finishCut()
        default:
            break
        }
        return Effects(silent: closed)
    }

    /// Nothing more of the cut turn is taken: the core said its last word about it, the
    /// conversation went on elsewhere, or the record is another's.
    private func dropCut() {
        cut = nil
        cutLink = nil
    }

    private func finishCut() {
        dropCut()
        if closed { release() }
    }

    private func unexpected(_ type: String, on channel: UInt64) -> Effects {
        services.log.warn("app:chat:protocol", "channel=\(channel) reason=unexpected type=\(type)")
        return Effects(silent: true)
    }

    /// Closes a channel whose core wrote what the chat cannot read.
    private func abandon(_ link: Link) {
        change {
            guard self.link === link, !link.ended else { return Effects(silent: true) }
            link.ended = true
            let line = self.line
            self.line = nil
            return Effects(record: detached(.defect, late: true), close: line)
        }
    }

    private func ended(_ end: ChatChannelEnd, from link: Link, on channel: UInt64) {
        change {
            // Before the session took the channel as its own, too: the core may close a fifth chat
            // as soon as it opens.
            link.ended = true
            guard self.link === link else { return Effects(silent: true) }
            line = nil
            // The server keeps the channels it ended itself, for what crossed their end. A core
            // that ended or closed the channel writes no more on it.
            let late = end == .slowConsumer || end == .shuttingDown
            return Effects(record: detached(.channelEnded(end), late: late))
        }
    }
}
