import Foundation
import SherpaAppConnection
import SherpaAppServer
import Testing

@testable import SherpaAppChat

// MARK: the server's side, as a test plays it

/// One chat channel. It keeps what the session sent, and the test hands the session what the core
/// would write as the app's server does: one message at a time, on the caller's thread, as what
/// crossed the end once the channel ended on the app's side, and not at all once the core ended it.
private final class FakeLine: ChatLine, @unchecked Sendable {
    let number: UInt64
    private let receiver: any ChatChannelReceiver
    private let lock = NSLock()
    private var messages: [Data] = []
    private var closedByApp = false
    private var end: ChatChannelEnd?

    init(number: UInt64, receiver: any ChatChannelReceiver) {
        self.number = number
        self.receiver = receiver
    }

    var sent: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages.map { String(decoding: $0, as: UTF8.self) }
    }

    var isClosedByApp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closedByApp
    }

    func send(_ message: Data) -> ChatSendOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard !closedByApp, end == nil else { return .closed }
        messages.append(message)
        return .sent
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if end == nil { closedByApp = true }
    }

    /// What the core writes on the channel. False when the session refused it.
    @discardableResult
    func core(_ message: String) -> Bool {
        lock.lock()
        let crossed = closedByApp || end == .slowConsumer || end == .shuttingDown
        let gone = end != nil && !crossed
        lock.unlock()
        // The server keeps no entry of a channel the core ended.
        if gone { return true }
        if crossed {
            receiver.receivedAfterClose(Data(message.utf8), on: number)
            return true
        }
        if receiver.received(Data(message.utf8), on: number) { return true }
        lock.lock()
        let closedMeanwhile = closedByApp
        if !closedMeanwhile { end = .slowConsumer }
        lock.unlock()
        if !closedMeanwhile { receiver.ended(.slowConsumer, on: number) }
        return false
    }

    /// The channel ends and the app did not close it.
    func ends(_ end: ChatChannelEnd) {
        lock.lock()
        guard !closedByApp, self.end == nil else {
            lock.unlock()
            return
        }
        self.end = end
        lock.unlock()
        receiver.ended(end, on: number)
    }
}

private final class FakeWire: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [FakeLine] = []
    private var refusal: ChatOpenFailure?
    private var endAtOpen: ChatChannelEnd?

    var lines: [FakeLine] {
        lock.lock()
        defer { lock.unlock() }
        return opened
    }

    /// No channel opens while this is set.
    func refuse(_ failure: ChatOpenFailure?) {
        lock.lock()
        defer { lock.unlock() }
        refusal = failure
    }

    /// Every channel ends this way before the session has it, as a fifth chat does (§7.11).
    func endEachAtOpen(_ end: ChatChannelEnd?) {
        lock.lock()
        defer { lock.unlock() }
        endAtOpen = end
    }

    func open(_ receiver: any ChatChannelReceiver) -> Result<any ChatLine, ChatOpenFailure> {
        lock.lock()
        if let refusal {
            lock.unlock()
            return .failure(refusal)
        }
        let line = FakeLine(number: UInt64(opened.count + 1), receiver: receiver)
        opened.append(line)
        let end = endAtOpen
        lock.unlock()
        if let end { line.ends(end) }
        return .success(line)
    }
}

// MARK: what the core writes

private let stateA = "c3RhdGUtQQ=="
private let stateB = "c3RhdGUtQg=="
private let stateC = "c3RhdGUtQw=="
private let stateD = "c3RhdGUtRA=="

private func state(_ value: String) -> String { #"{"type":"state","state":""# + value + #""}"# }

private func json(_ text: String) -> String { String(decoding: try! JSONEncoder().encode(text), as: UTF8.self) }

private func delta(_ text: String) -> String { #"{"type":"delta","text":"# + json(text) + "}" }

private func tool(_ call: Int, _ name: String, _ status: String, code: String? = nil) -> String {
    #"{"type":"tool","call_id":\#(call),"name":"\#(name)","status":"\#(status)","code":"#
        + (code.map(json) ?? "null") + #","operation_id":null}"#
}

private func done(_ reason: String, resend: Bool, input: Int? = nil, output: Int? = nil) -> String {
    #"{"type":"done","reason":"\#(reason)","input_tokens":\#(input.map(String.init) ?? "null"),"#
        + #""output_tokens":\#(output.map(String.init) ?? "null"),"resend":\#(resend)}"#
}

private func failure(_ answered: String?, _ code: String, resend: Bool? = nil, status: Int? = nil) -> String {
    #"{"type":"error","in_reply_to":\#(answered.map(json) ?? "null"),"code":"\#(code)","retryable":false,"#
        + #""status":\#(status.map(String.init) ?? "null")"# + (resend.map { #","resend":\#($0)"# } ?? "") + "}"
}

private func resumed(resend: Bool) -> String { #"{"type":"resumed","resend":\#(resend)}"# }

private func resume(_ value: String) -> String { #"{"type":"resume","state":""# + value + #""}"# }

// MARK: what a test stands a session on

private let key = "sk-ant-test-0123456789"
private let model = ChatModel("claude-sonnet-5-5")!

private func turn(_ text: String?, model id: String = model.id) -> String {
    #"{"type":"turn","provider":"anthropic","api_key":"\#(key)","model":"\#(id)""#
        + (text.map { #","text":"# + json($0) } ?? "") + "}"
}

/// A folder for the saved chats, a keychain for the history key and one for the provider keys, the
/// server's side, and the queue the sessions send on.
private final class Rig: Sendable {
    let history: History
    let store: ChatHistoryStore
    let providerKeys = InMemorySecretStore()
    let wire = FakeWire()
    let queue = DispatchQueue(label: "chat-session-tests")

    init(withKey: Bool = true) throws {
        history = try History()
        store = history.store()
        if withKey { try APIKeyStore(store: providerKeys).save(APIKey(key)!, for: .anthropic) }
    }

    deinit { history.remove() }

    /// Puts a link where the folder of the saved chats is. The store writes through none.
    func blockFolder() throws {
        try FileManager.default.moveItem(atPath: history.folder, toPath: history.folder + ".aside")
        try FileManager.default.createSymbolicLink(
            atPath: history.folder, withDestinationPath: history.folder + ".aside")
    }

    func unblockFolder() throws {
        try FileManager.default.removeItem(atPath: history.folder)
        try FileManager.default.moveItem(atPath: history.folder + ".aside", toPath: history.folder)
    }

    var services: ChatSessionServices {
        ChatSessionServices(
            open: { [wire] in wire.open($0) }, keys: APIKeyStore(store: providerKeys), history: store,
            log: history.lines.logger, now: { [clock = history.clock] in clock.now })
    }

    func session(address: ChatAddress = .anthropic, model chosen: ChatModel? = model) -> ChatSession {
        ChatSession(address: address, model: chosen, services: services, queue: queue)
    }

    func session(_ record: ChatRecord) -> ChatSession {
        ChatSession(record: record, services: services, queue: queue)
    }

    /// Waits for what the sessions have put on their queue.
    func settle() { queue.sync {} }

    /// The chat's file, as another run of the app reads it.
    func saved(_ id: ChatRecordID) throws -> ChatRecord { try history.store().record(id) }

    /// A session that has sent its first text, and the channel it went on.
    func started(_ text: String = "안녕") -> (session: ChatSession, line: FakeLine) {
        let session = session()
        _ = session.send(text)
        settle()
        return (session, wire.lines[wire.lines.count - 1])
    }

    var lines: [String] { history.lines.all }
}

private func line(_ name: String?, _ status: ChatToolStatus, code: String? = nil) -> ChatTranscript.Item {
    .tool(ChatToolLine(name: name, status: status, code: code))
}

struct ChatSessionTests {
    // MARK: a turn

    @Test func sendsATurnWithTheStoredKeyAndKeepsWhatEachStateBrings() throws {
        let rig = try Rig()
        let session = rig.session()
        #expect(session.snapshot.modelIsOpen)
        #expect(session.send("안녕"))
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent == [turn("안녕")])
        var shown = session.snapshot
        #expect(shown.turn == ChatLiveTurn(text: "안녕", items: [], isStopping: false))
        #expect(shown.transcript.items.isEmpty)
        #expect(shown.isConnected)
        #expect(!shown.modelIsOpen)
        // No chat is saved before the core has given a state.
        #expect(rig.history.names.isEmpty)

        // The state is in the file when the call that handed it over returns.
        #expect(line.core(state(stateA)))
        var saved = try rig.saved(session.id)
        #expect(saved.transcript.items == [.person("안녕")])
        #expect(saved.state == ChatState(base64: Data(stateA.utf8)))
        #expect(saved.address == .anthropic)
        #expect(saved.model == model)
        #expect(saved.lastTurn == rig.history.now)
        shown = session.snapshot
        #expect(shown.transcript.items == [.person("안녕")])
        #expect(shown.turn == ChatLiveTurn(text: nil, items: [], isStopping: false))

        // The answer is drawn as it comes and written when a state holds it.
        #expect(line.core(delta("안녕하세요. ")))
        #expect(line.core(delta("무엇을 도와드릴까요?")))
        #expect(session.snapshot.turn?.items == [.answer("안녕하세요. 무엇을 도와드릴까요?")])
        #expect(try rig.saved(session.id).transcript.items == [.person("안녕")])
        #expect(line.core(state(stateB)))
        saved = try rig.saved(session.id)
        #expect(saved.transcript.items == [.person("안녕"), .answer("안녕하세요. 무엇을 도와드릴까요?")])
        #expect(saved.state == ChatState(base64: Data(stateB.utf8)))

        #expect(line.core(done("stop", resend: false, input: 812, output: 14)))
        shown = session.snapshot
        #expect(shown.turn == nil)
        #expect(shown.lastDone == ChatDone(reason: .stop, inputTokens: 812, outputTokens: 14, resend: false))
        #expect(!shown.canResend)
        #expect(shown.notice == nil)
        #expect(shown.saveFailure == nil)
        #expect(shown.transcript == saved.transcript)
        #expect(try rig.saved(session.id) == saved)

        // The next turn goes on the same channel, and the model is fixed.
        #expect(!session.choose(ChatModel("claude-opus-5-5")!))
        #expect(session.send("고마워"))
        rig.settle()
        #expect(rig.wire.lines.count == 1)
        #expect(line.sent == [turn("안녕"), turn("고마워")])
    }

    @Test func drawsOneLineACallAndKeepsItsEndWhereAStateKeptItsStart() throws {
        let rig = try Rig()
        let (session, line) = rig.started("내일 점심 약속 지워줘")
        line.core(state(stateA))
        line.core(delta("찾아볼게요."))
        line.core(tool(1, "event_list", "started"))
        #expect(session.snapshot.turn?.items == [.answer("찾아볼게요."), SherpaAppChatTests.line("event_list", .started)])
        line.core(tool(1, "event_list", "succeeded"))
        #expect(
            session.snapshot.turn?.items == [.answer("찾아볼게요."), SherpaAppChatTests.line("event_list", .succeeded)])
        line.core(state(stateB))

        // The state a change commits with comes between the start of its call and its end.
        line.core(tool(2, "event_delete", "started"))
        line.core(state(stateC))
        let committed: [ChatTranscript.Item] = [
            .person("내일 점심 약속 지워줘"), .answer("찾아볼게요."), SherpaAppChatTests.line("event_list", .succeeded),
            SherpaAppChatTests.line("event_delete", .started),
        ]
        #expect(try rig.saved(session.id).transcript.items == committed)
        line.core(tool(2, "event_delete", "declined", code: "confirmation.declined"))
        var ended = committed
        ended[3] = SherpaAppChatTests.line("event_delete", .declined, code: "confirmation.declined")
        #expect(session.snapshot.transcript.items == ended)
        #expect(session.snapshot.turn?.items == [])
        line.core(state(stateD))
        #expect(try rig.saved(session.id).transcript.items == ended)
        line.core(delta("지우지 않았어요."))
        line.core(state(stateA))
        line.core(done("stop", resend: false))
        #expect(try rig.saved(session.id).transcript.items == ended + [.answer("지우지 않았어요.")])
        #expect(session.snapshot.transcript.items == ended + [.answer("지우지 않았어요.")])
    }

    @Test func writesTheEndOfAKeptCallWhenTheTurnEndsWithoutAnotherState() throws {
        let rig = try Rig()
        let (session, line) = rig.started("일정 넣어 줘")
        line.core(state(stateA))
        line.core(tool(1, "event_create", "started"))
        line.core(state(stateB))
        line.core(tool(1, "event_create", "uncertain", code: "planner.timeout"))
        // A call no start announced still gets its line.
        line.core(tool(7, "event_list", "failed", code: "chat.not_run"))
        line.core(failure("turn", "internal", resend: false))
        let expected: [ChatTranscript.Item] = [
            .person("일정 넣어 줘"), SherpaAppChatTests.line("event_create", .uncertain, code: "planner.timeout"),
            .ending(.failed(.internal, status: nil)),
        ]
        #expect(session.snapshot.transcript.items == expected)
        #expect(try rig.saved(session.id).transcript.items == expected)
        #expect(try rig.saved(session.id).state == ChatState(base64: Data(stateB.utf8)))
    }

    @Test func dropsWhatNoStateHoldsWhenTheTurnEndsAndMarksHowItEnded() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(delta("부분만 쓴 "))
        line.core(tool(1, "event_list", "started"))
        session.cancel()
        rig.settle()
        #expect(line.sent.last == #"{"type":"cancel"}"#)
        #expect(session.snapshot.turn?.isStopping == true)
        // A second cancel sends nothing.
        session.cancel()
        rig.settle()
        #expect(line.sent.count == 2)
        line.core(done("aborted", resend: true))

        let shown = session.snapshot
        #expect(shown.turn == nil)
        #expect(shown.transcript.items == [.person("안녕"), .ending(.done(.aborted))])
        #expect(shown.canResend)
        #expect(shown.lastDone == ChatDone(reason: .aborted, resend: true))
        let saved = try rig.saved(session.id)
        #expect(saved.transcript == shown.transcript)
        #expect(saved.state == ChatState(base64: Data(stateA.utf8)))
    }

    @Test func givesBackATextTheCoreRefusedBeforeItStarted() throws {
        let rig = try Rig()
        let (session, line) = rig.started("보내지 못할 글")
        line.core(failure("turn", "egress_denied", resend: false))
        var shown = session.snapshot
        #expect(shown.turn == nil)
        #expect(shown.transcript.items.isEmpty)
        #expect(shown.returnedText == "보내지 못할 글")
        #expect(
            shown.notice
                == .failed(ChatFailure(inReplyTo: .turn, code: .egressDenied, retryable: false, resend: false)))
        #expect(!shown.canResend)
        #expect(shown.stop == nil)
        // A refused turn fixes nothing, and saves nothing.
        #expect(shown.modelIsOpen)
        #expect(rig.history.names.isEmpty)

        #expect(session.takeReturnedText() == "보내지 못할 글")
        #expect(session.takeReturnedText() == nil)
        shown = session.snapshot
        #expect(shown.returnedText == nil)
        // The notice goes when the person sends again.
        #expect(session.send("다시 쓴 글"))
        #expect(session.snapshot.notice == nil)
    }

    @Test func sendsTheConversationAgainInPlaceOfTheEndItTriesAgain() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        #expect(!session.resend())
        line.core(state(stateA))
        line.core(failure("turn", "provider_rate_limited", resend: true, status: 429))
        #expect(
            session.snapshot.transcript.items == [.person("안녕"), .ending(.failed(.providerRateLimited, status: 429))])
        #expect(session.snapshot.canResend)

        // Again, and it fails again: one mark, for the last attempt.
        #expect(session.resend())
        rig.settle()
        #expect(line.sent == [turn("안녕"), turn(nil)])
        #expect(session.snapshot.turn == ChatLiveTurn(text: nil, items: [], isStopping: false))
        #expect(!session.snapshot.canResend)
        line.core(delta("답하다가"))
        line.core(failure("turn", "network", resend: true))
        #expect(session.snapshot.transcript.items == [.person("안녕"), .ending(.failed(.network, status: nil))])
        #expect(try rig.saved(session.id).transcript == session.snapshot.transcript)

        // Again, and it answers: no mark is left.
        #expect(session.resend())
        rig.settle()
        line.core(delta("안녕하세요."))
        line.core(state(stateB))
        #expect(session.snapshot.transcript.items == [.person("안녕"), .answer("안녕하세요.")])
        line.core(done("stop", resend: false))
        #expect(try rig.saved(session.id).transcript.items == [.person("안녕"), .answer("안녕하세요.")])
        #expect(!session.snapshot.canResend)
        #expect(!session.resend())

        // A new text after a failed turn leaves that turn's mark where it was.
        _ = session.send("하나 더")
        rig.settle()
        line.core(state(stateC))
        line.core(failure("turn", "timeout", resend: true))
        _ = session.send("또 하나")
        rig.settle()
        line.core(state(stateD))
        #expect(
            session.snapshot.transcript.items == [
                .person("안녕"), .answer("안녕하세요."), .person("하나 더"), .ending(.failed(.timeout, status: nil)),
                .person("또 하나"),
            ])
    }

    @Test func givesBackTheTextAFullChatRefusedAndTakesNoMore() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(delta("안녕하세요."))
        line.core(state(stateB))
        line.core(done("stop", resend: false))

        // A chat that is full when the turn begins answers with one state, which does not hold
        // the text, and the error (§7.11 "대화 한도").
        #expect(session.send("마지막 글"))
        rig.settle()
        line.core(state(stateC))
        line.core(failure("turn", "conversation_limit", resend: false))
        let shown = session.snapshot
        #expect(shown.stop == .full)
        #expect(shown.returnedText == "마지막 글")
        #expect(
            shown.transcript.items == [
                .person("안녕"), .answer("안녕하세요."), .ending(.failed(.conversationLimit, status: nil)),
            ])
        #expect(!shown.canResend)
        let saved = try rig.saved(session.id)
        #expect(saved.transcript == shown.transcript)
        #expect(saved.state == ChatState(base64: Data(stateC.utf8)))
        #expect(!session.send("더"))
        #expect(!session.resend())
        rig.settle()
        #expect(line.sent.count == 2)

        // The saved chat says so too, before any channel is opened for it.
        let reopened = rig.session(saved)
        #expect(reopened.snapshot.stop == .full)
        #expect(!reopened.send("더"))
        rig.settle()
        #expect(rig.wire.lines.count == 1)
    }

    @Test func keepsTheTextOfATurnThatFilledTheChat() throws {
        let rig = try Rig()
        let (session, line) = rig.started("채팅을 채운 글")
        // The turn began, so its first state holds the text. The state that says the chat is full
        // follows the answer that was cut.
        line.core(state(stateA))
        line.core(delta("끊긴 답"))
        line.core(state(stateB))
        line.core(failure("turn", "conversation_limit", resend: false))
        let shown = session.snapshot
        #expect(shown.stop == .full)
        #expect(shown.returnedText == nil)
        #expect(
            shown.transcript.items == [
                .person("채팅을 채운 글"), .answer("끊긴 답"), .ending(.failed(.conversationLimit, status: nil)),
            ])
        #expect(try rig.saved(session.id).transcript == shown.transcript)

        // A chat that has no state yet and is refused for its size: nothing of it is kept.
        let (empty, other) = rig.started("너무 큰 첫 글")
        other.core(failure("turn", "conversation_limit", resend: false))
        #expect(empty.snapshot.stop == .full)
        #expect(empty.snapshot.returnedText == "너무 큰 첫 글")
        #expect(empty.snapshot.transcript.items.isEmpty)
    }

    // MARK: what keeps a message from going

    @Test func takesBackATurnBeforeItIsSent() throws {
        let rig = try Rig()
        let session = rig.session()
        rig.queue.suspend()
        #expect(session.send("보내기 전에 거둔 글"))
        #expect(session.snapshot.turn?.text == "보내기 전에 거둔 글")
        session.cancel()
        rig.queue.resume()
        rig.settle()
        #expect(session.snapshot.turn == nil)
        #expect(session.snapshot.returnedText == "보내기 전에 거둔 글")
        #expect(rig.wire.lines.isEmpty)
        // The next one goes as the first would have.
        #expect(session.send("다음 글"))
        rig.settle()
        #expect(rig.wire.lines.first?.sent == [turn("다음 글")])
    }

    @Test func sendsNothingWithoutTheKeyAProviderNeeds() throws {
        let rig = try Rig(withKey: false)
        let session = rig.session()
        #expect(session.send("안녕"))
        rig.settle()
        var shown = session.snapshot
        #expect(shown.notice == .notSent(.noKey))
        #expect(shown.returnedText == "안녕")
        #expect(shown.turn == nil)
        // No channel is opened for a message that cannot go.
        #expect(rig.wire.lines.isEmpty)

        rig.providerKeys.failure = .locked
        #expect(session.send("안녕"))
        rig.settle()
        shown = session.snapshot
        #expect(shown.notice == .notSent(.keychain(.locked)))
        #expect(rig.wire.lines.isEmpty)
        session.listModels()
        rig.settle()
        #expect(session.snapshot.models == .notSent(.keychain(.locked)))
        rig.providerKeys.failure = nil
        session.listModels()
        rig.settle()
        #expect(session.snapshot.models == .notSent(.noKey))
        #expect(rig.wire.lines.isEmpty)

        // An OpenAI-compatible server may take none.
        let address = try #require(ChatAddress(openAICompatible: "https://models.example/v1/"))
        let other = rig.session(address: address, model: ChatModel("m-1")!)
        #expect(other.send("hi"))
        rig.settle()
        #expect(
            rig.wire.lines.first?.sent == [
                #"{"type":"turn","provider":"openai-compatible","base_url":"https://models.example/v1","#
                    + #""model":"m-1","text":"hi"}"#
            ])
    }

    @Test func sendsNothingWithoutAModelOrWithATextTheCoreWouldRefuse() throws {
        let rig = try Rig()
        let session = rig.session(model: nil)
        #expect(session.send("안녕"))
        rig.settle()
        #expect(session.snapshot.notice == .notSent(.noModel))
        #expect(session.takeReturnedText() == "안녕")

        #expect(session.choose(model))
        #expect(session.send(""))
        rig.settle()
        #expect(session.snapshot.notice == .notSent(.text))
        let long = String(repeating: "가", count: ChatRequest.maximumTextBytes / 3 + 1)
        #expect(session.send(long))
        rig.settle()
        #expect(session.snapshot.notice == .notSent(.text))
        #expect(session.takeReturnedText() == long)
        #expect(rig.wire.lines.isEmpty)
        #expect(rig.lines.filter { $0.contains("[app:chat:send]") }.count == 3)
        #expect(rig.lines.contains("warn [app:chat:send] failure type=turn reason=no_model"))
        #expect(rig.lines.contains("warn [app:chat:send] failure type=turn reason=text"))
    }

    @Test func saysSoWhenNoChannelOpens() throws {
        let rig = try Rig()
        rig.wire.refuse(.coreNotReady)
        let session = rig.session()
        #expect(session.send("안녕"))
        rig.settle()
        #expect(session.snapshot.notice == .notSent(.noChannel(.coreNotReady)))
        #expect(session.snapshot.returnedText == "안녕")
        #expect(!session.snapshot.isConnected)
        session.listModels()
        rig.settle()
        #expect(session.snapshot.models == .notSent(.noChannel(.coreNotReady)))

        // The core closes a fifth chat as soon as it opens.
        rig.wire.refuse(nil)
        rig.wire.endEachAtOpen(.closedByCore(reason: "chat_limit"))
        #expect(session.send("안녕"))
        rig.settle()
        #expect(session.snapshot.notice == .notSent(.channelEnded))
        #expect(session.snapshot.turn == nil)
        #expect(rig.wire.lines.count == 1)
        #expect(rig.wire.lines[0].sent.isEmpty)

        // The next message opens another.
        rig.wire.endEachAtOpen(nil)
        #expect(session.send("안녕"))
        rig.settle()
        #expect(rig.wire.lines.count == 2)
        #expect(rig.wire.lines[1].sent == [turn("안녕")])
    }

    // MARK: the channel ends

    @Test func marksATurnTheCoreEndedUnderAndResumesOnANewChannel() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(delta("답하다가"))
        line.ends(.coreEnded)
        var shown = session.snapshot
        #expect(shown.turn == nil)
        #expect(shown.transcript.items == [.person("안녕"), .ending(.interrupted)])
        #expect(shown.notice == .channelEnded(.coreEnded))
        #expect(!shown.isConnected)
        #expect(!shown.canResend)
        #expect(try rig.saved(session.id).transcript == shown.transcript)
        #expect(try rig.saved(session.id).state == ChatState(base64: Data(stateA.utf8)))

        // The next text opens a channel, gives the state back, and goes once the core has it.
        #expect(session.send("이어서"))
        rig.settle()
        #expect(rig.wire.lines.count == 2)
        let next = rig.wire.lines[1]
        #expect(next.sent == [resume(stateA)])
        #expect(!session.snapshot.isConnected)
        #expect(session.snapshot.turn?.text == "이어서")
        next.core(resumed(resend: true))
        rig.settle()
        #expect(next.sent == [resume(stateA), turn("이어서")])
        #expect(session.snapshot.isConnected)
        next.core(state(stateB))
        next.core(done("stop", resend: false))
        shown = session.snapshot
        #expect(shown.transcript.items == [.person("안녕"), .ending(.interrupted), .person("이어서")])
        #expect(shown.notice == nil)
        #expect(rig.lines.contains("info [app:chat:resume] channel=2 success resend=true"))
    }

    @Test func givesBackATextWhoseTurnTheCoreEndedUnderBeforeAnyState() throws {
        let rig = try Rig()
        let (session, line) = rig.started("아직 아무 답도 없는 글")
        line.ends(.closedByCore(reason: "chat_limit"))
        let shown = session.snapshot
        #expect(shown.turn == nil)
        #expect(shown.returnedText == "아직 아무 답도 없는 글")
        #expect(shown.transcript.items.isEmpty)
        #expect(shown.notice == .channelEnded(.closedByCore(reason: "chat_limit")))
        #expect(rig.history.names.isEmpty)

        // A channel that ends under no turn is no news: the next message opens another.
        let (idle, other) = rig.started()
        other.core(state(stateA))
        other.core(done("stop", resend: false))
        other.ends(.coreEnded)
        #expect(idle.snapshot.notice == nil)
        #expect(idle.snapshot.transcript.items == [.person("안녕")])
        #expect(!idle.snapshot.isConnected)
    }

    @Test func readsASavedChatAgainBeforeItContinuesIt() throws {
        let rig = try Rig()
        let old = sampleRecord(
            transcript: ChatTranscript(items: [.person("어제 한 말"), .answer("어제 한 답")]), state: stateA)
        try rig.store.save(old)
        let session = rig.session(old)
        var shown = session.snapshot
        #expect(shown.id == old.id)
        #expect(shown.transcript == old.transcript)
        #expect(shown.model == old.model)
        #expect(!shown.modelIsOpen)
        #expect(!shown.isConnected)
        #expect(!shown.canResend)
        // Reading a chat opens no channel.
        rig.settle()
        #expect(rig.wire.lines.isEmpty)

        // The file changed since the session read it: a state of its last channel came late.
        var newer = old
        newer.transcript.items.append(.ending(.interrupted))
        newer.state = try #require(ChatState(base64: Data(stateB.utf8)))
        try rig.store.save(newer)

        session.connect()
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent == [resume(stateB)])
        #expect(session.snapshot.transcript == newer.transcript)
        line.core(resumed(resend: true))
        shown = session.snapshot
        #expect(shown.isConnected)
        #expect(shown.canResend)
        // Connecting again asks nothing.
        session.connect()
        rig.settle()
        #expect(line.sent.count == 1)
        // The file is as it was: continuing a chat is no turn.
        #expect(try rig.saved(old.id) == newer)

        #expect(session.resend())
        rig.settle()
        #expect(line.sent == [resume(stateB), turn(nil)])
        line.core(delta("이어서 답합니다."))
        line.core(state(stateC))
        line.core(done("stop", resend: false))
        #expect(
            try rig.saved(old.id).transcript.items == [.person("어제 한 말"), .answer("어제 한 답"), .answer("이어서 답합니다.")])
    }

    @Test func leavesASavedChatReadOnlyWhenTheCoreDoesNotTakeItsState() throws {
        let rig = try Rig()
        let record = sampleRecord(state: stateA)
        try rig.store.save(record)
        let session = rig.session(record)
        #expect(session.send("이어서"))
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent == [resume(stateA)])
        line.core(failure("resume", "chat_state_invalid"))
        rig.settle()
        let shown = session.snapshot
        #expect(shown.stop == .stateRefused(.chatStateInvalid))
        #expect(shown.returnedText == "이어서")
        #expect(shown.turn == nil)
        #expect(
            shown.notice == .failed(ChatFailure(inReplyTo: .resume, code: .chatStateInvalid, retryable: false)))
        // The channel is an empty chat now, so it is closed, and nothing more goes anywhere.
        #expect(line.isClosedByApp)
        #expect(line.sent.count == 1)
        #expect(!session.send("이어서"))
        rig.settle()
        #expect(rig.wire.lines.count == 1)
        #expect(try rig.saved(record.id) == record)
        #expect(rig.lines.contains("warn [app:chat:resume] channel=1 failure code=chat_state_invalid"))
    }

    @Test func sendsNothingAgainWhenTheResumedConversationEndsWithAnAnswer() throws {
        let rig = try Rig()
        let record = sampleRecord(state: stateA)
        try rig.store.save(record)
        let session = rig.session(record)
        session.connect()
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        line.core(resumed(resend: false))
        #expect(!session.snapshot.canResend)
        #expect(!session.resend())

        // What a channel said before it ended may not hold on the next one.
        let (other, first) = rig.started()
        first.core(state(stateB))
        first.core(done("length", resend: true))
        first.ends(.coreEnded)
        #expect(other.snapshot.canResend)
        #expect(other.resend())
        rig.settle()
        let second = rig.wire.lines[2]
        #expect(second.sent == [resume(stateB)])
        second.core(resumed(resend: false))
        rig.settle()
        #expect(second.sent.count == 1)
        #expect(other.snapshot.notice == .notSent(.nothingToResend))
        #expect(other.snapshot.turn == nil)
        #expect(!other.snapshot.canResend)
    }

    @Test func takesBackATurnThatWaitsForTheResume() throws {
        let rig = try Rig()
        let record = sampleRecord(state: stateA)
        try rig.store.save(record)
        let session = rig.session(record)
        #expect(session.send("기다리는 글"))
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent == [resume(stateA)])
        // A second text is not taken while the first waits.
        #expect(!session.send("둘째 글"))
        session.cancel()
        #expect(session.snapshot.turn == nil)
        #expect(session.snapshot.returnedText == "기다리는 글")
        line.core(resumed(resend: true))
        rig.settle()
        #expect(line.sent.count == 1)
        #expect(session.snapshot.canResend)

        // The channel ends while a turn waits for the resume.
        #expect(session.send("다시 기다리는 글"))
        rig.settle()
        #expect(line.sent == [resume(stateA), turn("다시 기다리는 글")])
        line.core(state(stateB))
        line.core(done("stop", resend: false))
        line.ends(.coreEnded)
        _ = session.takeReturnedText()
        #expect(session.send("셋째 글"))
        rig.settle()
        let next = rig.wire.lines[1]
        #expect(next.sent == [resume(stateB)])
        next.ends(.coreEnded)
        #expect(session.snapshot.turn == nil)
        #expect(session.snapshot.returnedText == "셋째 글")
        #expect(session.snapshot.notice == .channelEnded(.coreEnded))
    }

    // MARK: what crosses the close of a chat

    @Test func keepsAStateThatCrossedTheCloseOfItsChat() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(delta("닫기 전에 쓴 "))
        session.close()
        rig.settle()
        #expect(line.isClosedByApp)
        #expect(session.snapshot.stop == .closed)
        var saved = try rig.saved(session.id)
        #expect(saved.transcript.items == [.person("안녕"), .ending(.interrupted)])
        #expect(saved.state == ChatState(base64: Data(stateA.utf8)))

        // What the core wrote before it read the close: the rest of the step, and its state.
        line.core(delta("답"))
        line.core(tool(1, "event_delete", "started"))
        line.core(state(stateB))
        saved = try rig.saved(session.id)
        #expect(
            saved.transcript.items == [
                .person("안녕"), .answer("닫기 전에 쓴 답"), SherpaAppChatTests.line("event_delete", .started),
                .ending(.interrupted),
            ])
        #expect(saved.state == ChatState(base64: Data(stateB.utf8)))
        line.core(tool(1, "event_delete", "succeeded"))
        line.core(state(stateC))
        saved = try rig.saved(session.id)
        #expect(
            saved.transcript.items == [
                .person("안녕"), .answer("닫기 전에 쓴 답"), SherpaAppChatTests.line("event_delete", .succeeded),
                .ending(.interrupted),
            ])
        #expect(saved.state == ChatState(base64: Data(stateC.utf8)))
        #expect(rig.lines.filter { $0 == "info [app:chat:late-state] channel=1 status=kept" }.count == 2)

        // The core's last word about the turn: nothing more of the chat is written.
        line.core(done("stop", resend: false))
        line.core(state(stateD))
        #expect(try rig.saved(session.id) == saved)
    }

    @Test func keepsTheFirstStateOfAChatThatWasClosedBeforeItCame() throws {
        let rig = try Rig()
        let (session, line) = rig.started("보내자마자 닫은 글")
        session.close()
        rig.settle()
        #expect(rig.history.names.isEmpty)
        line.core(state(stateA))
        line.core(delta("답"))
        line.core(state(stateB))
        let saved = try rig.saved(session.id)
        #expect(saved.transcript.items == [.person("보내자마자 닫은 글"), .answer("답"), .ending(.interrupted)])
        #expect(saved.state == ChatState(base64: Data(stateB.utf8)))
    }

    @Test func dropsALateStateOnceAnotherSessionContinuesTheChat() throws {
        let rig = try Rig()
        let (first, line) = rig.started()
        line.core(state(stateA))
        first.close()
        rig.settle()

        // Read before the late state, continued after it: the one who continues reads the file
        // again, so it continues from that state.
        let copy = try rig.saved(first.id)
        line.core(delta("늦게 온 답"))
        line.core(state(stateB))
        let second = rig.session(copy)
        #expect(second.send("이어서"))
        rig.settle()
        let next = rig.wire.lines[1]
        #expect(next.sent == [resume(stateB)])
        #expect(second.snapshot.transcript.items == [.person("안녕"), .answer("늦게 온 답"), .ending(.interrupted)])

        // From there the chat is the second session's: what the first channel still says is not
        // written over what the second continues from.
        let before = try rig.saved(first.id)
        line.core(delta(" 더 늦게 온 답"))
        line.core(state(stateC))
        #expect(try rig.saved(first.id) == before)
        #expect(rig.lines.contains("info [app:history:save] status=skipped reason=not_writer"))
        // And once it knows, it asks no more.
        line.core(state(stateD))
        #expect(rig.lines.filter { $0 == "info [app:history:save] status=skipped reason=not_writer" }.count == 1)
        #expect(rig.lines.contains("info [app:chat:late-state] channel=1 status=dropped"))

        next.core(resumed(resend: true))
        rig.settle()
        next.core(state(stateD))
        #expect(try rig.saved(first.id).state == ChatState(base64: Data(stateD.utf8)))
        #expect(
            try rig.saved(first.id).transcript.items == [
                .person("안녕"), .answer("늦게 온 답"), .ending(.interrupted), .person("이어서"),
            ])
    }

    @Test func bringsNoDeletedChatBack() throws {
        let rig = try Rig()
        let (one, line) = rig.started()
        line.core(state(stateA))
        one.close()
        rig.settle()
        try rig.store.delete(one.id)
        line.core(state(stateB))
        #expect(rig.history.names.isEmpty)

        // Deleted while it is open: the chat goes on, unsaved.
        let (open, other) = rig.started()
        other.core(state(stateA))
        try rig.store.delete(open.id)
        other.core(delta("답"))
        other.core(state(stateB))
        other.core(done("stop", resend: false))
        #expect(rig.history.names.isEmpty)
        #expect(open.snapshot.transcript.items == [.person("안녕"), .answer("답")])

        // Every chat deleted: the same, and no key is made for a chat that is gone.
        let (last, third) = rig.started()
        third.core(state(stateA))
        try rig.store.deleteAll()
        third.core(state(stateB))
        last.close()
        rig.settle()
        #expect(rig.history.names.isEmpty)
        #expect(rig.history.secrets.names.isEmpty)

        // A chat that was closed before its first state came was never saved. Deleting every chat
        // deletes it too.
        let (unsaved, fourth) = rig.started()
        unsaved.close()
        rig.settle()
        try rig.store.deleteAll()
        fourth.core(state(stateA))
        #expect(rig.history.names.isEmpty)
        #expect(rig.history.secrets.names.isEmpty)
    }

    @Test func closesAnIdleChatAndKeepsNothingOfItInMemory() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(done("stop", resend: false))
        let saved = try rig.saved(session.id)
        nonisolated(unsafe) var told = 0
        session.observe { told += 1 }
        session.close()
        rig.settle()
        #expect(line.isClosedByApp)
        #expect(session.snapshot.stop == .closed)
        #expect(session.snapshot.transcript.items.isEmpty)
        #expect(told == 0)
        #expect(!session.send("더"))
        session.listModels()
        session.connect()
        session.close()
        rig.settle()
        #expect(line.sent.count == 1)
        // Whatever still comes changes no file.
        line.core(state(stateB))
        line.core(delta("답"))
        #expect(try rig.saved(session.id) == saved)
    }

    @Test func keepsWhatCrossedTheEndUntilTheConversationGoesOnElsewhere() throws {
        let rig = try Rig()
        let session = rig.session()
        _ = session.send("첫 글")
        rig.settle()
        let line = rig.wire.lines[0]
        // The core wrote what the chat cannot read before any state: the text goes back.
        line.core("{")
        #expect(session.snapshot.returnedText == "첫 글")
        #expect(session.snapshot.notice == .defect)
        #expect(session.snapshot.transcript.items.isEmpty)

        // A channel opened for the models is not where the conversation goes on, so the state
        // of the cut turn is still the chat's.
        session.listModels()
        rig.settle()
        #expect(rig.wire.lines.count == 2)
        line.core(state(stateA))
        let shown = session.snapshot
        #expect(shown.transcript.items == [.person("첫 글"), .ending(.interrupted)])
        // That state holds the text, so the text is not handed back any more.
        #expect(shown.returnedText == nil)
        #expect(try rig.saved(session.id).state == ChatState(base64: Data(stateA.utf8)))
        // The channel of the models does not have the conversation: it gets it before a turn.
        #expect(!shown.isConnected)
        #expect(session.send("둘째 글"))
        rig.settle()
        let next = rig.wire.lines[1]
        #expect(next.sent.count == 2)
        #expect(next.sent[1] == resume(stateA))
        // From that resume on, the first channel says nothing to the chat.
        line.core(state(stateB))
        #expect(try rig.saved(session.id).state == ChatState(base64: Data(stateA.utf8)))
        #expect(session.snapshot.transcript.items == [.person("첫 글"), .ending(.interrupted)])
    }

    @Test func leavesTheTextWithThePersonWhoTookItBackBeforeItsStateCame() throws {
        let rig = try Rig()
        let (session, line) = rig.started("되돌려 받은 글")
        line.core("{")
        #expect(session.takeReturnedText() == "되돌려 받은 글")
        line.core(state(stateA))
        // The conversation holds it, and the person has it: nothing is taken out of their hands.
        #expect(session.snapshot.transcript.items == [.person("되돌려 받은 글"), .ending(.interrupted)])
        #expect(session.snapshot.returnedText == nil)

        // A new text on a new channel of a chat that has no state begins the conversation there.
        let (other, first) = rig.started("첫 시도")
        first.core("{")
        _ = other.takeReturnedText()
        #expect(other.send("둘째 시도"))
        rig.settle()
        let second = rig.wire.lines[2]
        #expect(second.sent == [turn("둘째 시도")])
        first.core(state(stateB))
        second.core(state(stateC))
        #expect(other.snapshot.transcript.items == [.person("둘째 시도")])
        #expect(try rig.saved(other.id).state == ChatState(base64: Data(stateC.utf8)))
    }

    // MARK: a core that does not keep to the contract

    @Test func takesNoStateFromAChannelThatDoesNotHaveTheConversation() throws {
        let rig = try Rig()
        let record = sampleRecord(state: stateA)
        try rig.store.save(record)
        let session = rig.session(record)
        session.listModels()
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        // The core's chat on this channel is an empty one until it takes the saved state.
        #expect(line.core(state(stateB)))
        #expect(try rig.saved(record.id) == record)
        #expect(rig.lines.contains("warn [app:chat:protocol] channel=1 reason=unexpected type=state"))
        session.connect()
        rig.settle()
        #expect(line.sent.last == resume(stateA))
        // Nor while the core reads the state it was given.
        line.core(state(stateB))
        #expect(try rig.saved(record.id) == record)
        line.core(resumed(resend: false))
        #expect(session.snapshot.isConnected)
        #expect(session.snapshot.transcript == record.transcript)
    }

    @Test func closesTheChannelOfAMessageItCannotRead() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(delta("답하다가"))
        #expect(line.core(#"{"type":"delta","text":7}"#))
        #expect(line.isClosedByApp)
        var shown = session.snapshot
        #expect(shown.notice == .defect)
        #expect(shown.turn == nil)
        #expect(shown.transcript.items == [.person("안녕"), .ending(.interrupted)])
        #expect(rig.lines.contains("error [app:chat:protocol] channel=1 reason=unreadable bytes=25"))
        #expect(try rig.saved(session.id).transcript == shown.transcript)

        // A state that crossed that close is the chat's still, and the next channel resumes from it.
        line.core(state(stateB))
        shown = session.snapshot
        #expect(shown.transcript.items == [.person("안녕"), .answer("답하다가"), .ending(.interrupted)])
        #expect(session.send("이어서"))
        rig.settle()
        let next = rig.wire.lines[1]
        #expect(next.sent == [resume(stateB)])
        // From there the first channel says nothing to the chat.
        line.core(state(stateC))
        #expect(try rig.saved(session.id).state == ChatState(base64: Data(stateB.utf8)))
        next.core(resumed(resend: true))
        rig.settle()
        #expect(next.sent == [resume(stateB), turn("이어서")])

        // An error that answers nothing the chat can name ends the channel the same way.
        next.core(state(stateC))
        #expect(next.core(failure(nil, "invalid_message")))
        #expect(next.isClosedByApp)
        #expect(session.snapshot.notice == .defect)
        #expect(session.snapshot.transcript.items.last == .ending(.interrupted))
        #expect(rig.lines.contains("error [app:chat:protocol] channel=2 reason=unanswerable"))
    }

    @Test func passesOverAMessageThatAnswersNothingItAsked() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        line.core(done("stop", resend: false))
        let before = session.snapshot
        for stray in [
            delta("아무도 묻지 않은 답"), tool(1, "event_list", "started"), done("stop", resend: true),
            failure("turn", "busy", resend: false), failure("list_models", "busy"), failure("resume", "internal"),
            resumed(resend: true), #"{"type":"models","models":["m"],"truncated":false}"#,
        ] {
            #expect(line.core(stray))
        }
        #expect(session.snapshot == before)
        #expect(!line.isClosedByApp)
        #expect(
            rig.lines.filter { $0.hasPrefix("warn [app:chat:protocol] channel=1 reason=unexpected type=") }.count == 8)

        // A state is the chat's whenever it comes.
        line.core(state(stateB))
        #expect(try rig.saved(session.id).state == ChatState(base64: Data(stateB.utf8)))
        #expect(rig.lines.contains("warn [app:chat:protocol] channel=1 reason=unexpected type=state"))
    }

    @Test func refusesWhatWouldPassTheMostItHoldsForTheScreen() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        // What the chat holds is counted in the bytes of each text and a fixed share an item.
        let room = ChatSession.maximumHeldBytes - ChatSession.bytes(of: .person("안녕")) - ChatSession.itemBytes
        let piece = delta(String(repeating: "a", count: 4_000_000))
        for _ in 0..<4 { #expect(line.core(piece)) }
        // To the byte: what fills the room is held, and one byte more is not.
        #expect(line.core(delta(String(repeating: "b", count: room - 16_000_000))))
        #expect(!line.core(delta("c")))
        var shown = session.snapshot
        #expect(shown.turn == nil)
        #expect(shown.notice == .channelEnded(.slowConsumer))
        #expect(shown.transcript.items == [.person("안녕"), .ending(.interrupted)])
        #expect(rig.lines.contains("error [app:chat:hold] channel=1 held_bytes=\(ChatSession.maximumHeldBytes)"))

        // The state that follows is the chat's all the same. A conversation of that size is more
        // than a record holds: the chat says that it is not saved, and the file is as the last
        // state that fit left it.
        line.core(state(stateB))
        shown = session.snapshot
        #expect(shown.transcript.items.count == 3)
        #expect(shown.transcript.items.last == .ending(.interrupted))
        #expect(shown.saveFailure == .record(.tooLarge))
        let saved = try rig.saved(session.id)
        #expect(saved.state == ChatState(base64: Data(stateA.utf8)))
        #expect(saved.transcript.items == [.person("안녕"), .ending(.interrupted)])
    }

    @Test func holdsNothingOfATurnPastThePieceItRefused() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        line.core(state(stateA))
        let room = ChatSession.maximumHeldBytes - ChatSession.bytes(of: .person("안녕")) - ChatSession.itemBytes
        let piece = delta(String(repeating: "a", count: 4_000_000))
        for _ in 0..<4 { #expect(line.core(piece)) }
        // Two hundred bytes of room are left when a piece of one more comes.
        #expect(line.core(delta(String(repeating: "b", count: room - 16_000_200))))
        #expect(!line.core(delta(String(repeating: "c", count: 201))))
        #expect(rig.lines.contains("error [app:chat:hold] channel=1 held_bytes=\(ChatSession.maximumHeldBytes - 200)"))
        // What the core still wrote of the turn would fit, and is not held: nothing is missing
        // from the middle of what the chat keeps.
        line.core(delta("d"))
        line.core(tool(1, "event_list", "started"))
        line.core(state(stateB))
        let items = session.snapshot.transcript.items
        #expect(items.count == 3)
        guard case let .answer(kept)? = items.dropFirst().first else {
            Issue.record("no answer was kept")
            return
        }
        #expect(kept.utf8.count == room - 200)
        #expect(kept.hasSuffix("b"))

        // A line of a call counts its name and its code, and the end of a call the difference.
        let (other, second) = rig.started()
        second.core(state(stateA))
        for _ in 0..<4 { #expect(second.core(piece)) }
        let name = String(repeating: "n", count: 100)
        let left = room - 16_000_000 - ChatSession.itemBytes - name.utf8.count
        #expect(second.core(delta(String(repeating: "b", count: left - 4))))
        #expect(second.core(tool(1, name, "started")))
        #expect(second.core(tool(1, name, "failed", code: "four")))
        #expect(!second.core(tool(2, "m", "started")))
        #expect(other.snapshot.notice == .channelEnded(.slowConsumer))
    }

    // MARK: the record

    @Test func goesOnWhenTheRecordCannotBeWrittenAndWritesWithTheNextState() throws {
        let rig = try Rig()
        // The keychain is locked: the key of the saved chats can be neither read nor made.
        rig.history.secrets.failure = .locked
        let (session, line) = rig.started()
        #expect(line.core(state(stateA)))
        var shown = session.snapshot
        #expect(shown.saveFailure == .key(.locked))
        #expect(shown.transcript.items == [.person("안녕")])
        #expect(rig.history.names.isEmpty)
        line.core(delta("답"))

        rig.history.secrets.failure = nil
        line.core(state(stateB))
        shown = session.snapshot
        #expect(shown.saveFailure == nil)
        #expect(try rig.saved(session.id).transcript.items == [.person("안녕"), .answer("답")])
        line.core(done("stop", resend: false))

        // The end of a turn writes what an earlier state could not.
        try rig.blockFolder()
        let other = rig.session()
        _ = other.send("둘째 채팅")
        rig.settle()
        let second = rig.wire.lines[1]
        second.core(state(stateC))
        #expect(other.snapshot.saveFailure == .folder(.link))
        try rig.unblockFolder()
        second.core(done("stop", resend: false))
        #expect(other.snapshot.saveFailure == nil)
        #expect(try rig.saved(other.id).state == ChatState(base64: Data(stateC.utf8)))

        // A channel that ends under an unsaved chat leaves it resumable from memory.
        try rig.blockFolder()
        let third = rig.session()
        _ = third.send("셋째 채팅")
        rig.settle()
        let line3 = rig.wire.lines[2]
        line3.core(state(stateD))
        line3.ends(.coreEnded)
        #expect(third.snapshot.saveFailure == .folder(.link))
        _ = third.send("이어서")
        rig.settle()
        #expect(rig.wire.lines[3].sent == [resume(stateD)])
        try rig.unblockFolder()
    }

    @Test func countsARecordsTimeFromTheTurnThatWasSentLast() throws {
        let rig = try Rig()
        let (session, line) = rig.started()
        let first = rig.history.now
        rig.history.clock.now += 90
        line.core(state(stateA))
        line.core(done("stop", resend: false))
        #expect(try rig.saved(session.id).lastTurn == first)

        rig.history.clock.now += 3_600
        _ = session.send("한 시간 뒤")
        rig.settle()
        line.core(state(stateB))
        #expect(try rig.saved(session.id).lastTurn == first + 3_690_000)
        line.core(done("stop", resend: false))
        session.close()
        rig.settle()

        // Reading a saved chat, and giving its state back, is no turn.
        rig.history.clock.now += 86_400
        let again = rig.session(try rig.saved(session.id))
        again.connect()
        rig.settle()
        rig.wire.lines[1].core(resumed(resend: false))
        again.close()
        rig.settle()
        #expect(try rig.saved(session.id).lastTurn == first + 3_690_000)
    }

    // MARK: the models, and the model

    @Test func asksForTheModelsOnTheChatsChannel() throws {
        let rig = try Rig()
        let session = rig.session(model: nil)
        #expect(session.snapshot.models == .notAsked)
        session.listModels()
        #expect(session.snapshot.models == .asking)
        // A second question waits for the answer to the first.
        session.listModels()
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        let question = #"{"type":"list_models","provider":"anthropic","api_key":"\#(key)"}"#
        #expect(line.sent == [question])
        line.core(#"{"type":"models","models":["claude-opus-5-5","claude-sonnet-5-5"],"truncated":false}"#)
        #expect(
            session.snapshot.models
                == .listed([ChatModel("claude-opus-5-5")!, ChatModel("claude-sonnet-5-5")!], truncated: false))

        session.listModels()
        rig.settle()
        #expect(line.sent == [question, question])
        line.core(failure("list_models", "provider_auth", status: 401))
        #expect(
            session.snapshot.models
                == .failed(ChatFailure(inReplyTo: .listModels, code: .providerAuth, retryable: false, status: 401)))

        // The first turn goes on the same channel with the model chosen.
        #expect(session.choose(ChatModel("claude-opus-5-5")!))
        #expect(session.send("안녕"))
        rig.settle()
        #expect(rig.wire.lines.count == 1)
        #expect(line.sent.last == turn("안녕", model: "claude-opus-5-5"))

        // The answer is lost with its channel.
        session.listModels()
        rig.settle()
        line.ends(.coreEnded)
        #expect(session.snapshot.models == .notSent(.channelEnded))
    }

    @Test func givesAChannelOpenedForTheModelsItsSavedStateBeforeATurn() throws {
        let rig = try Rig()
        let record = sampleRecord(state: stateA)
        try rig.store.save(record)
        let session = rig.session(record)
        session.listModels()
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent.count == 1)
        #expect(!session.snapshot.isConnected)
        #expect(session.send("이어서"))
        rig.settle()
        #expect(line.sent.count == 2)
        #expect(line.sent[1] == resume(stateA))
        line.core(resumed(resend: false))
        rig.settle()
        #expect(line.sent.count == 3)
        #expect(line.sent[2] == turn("이어서"))
        #expect(rig.wire.lines.count == 1)
    }

    // MARK: who is told, and what is logged

    @Test func tellsTheObserverOfEachChangeAndOfNothingAfterTheClose() throws {
        let rig = try Rig()
        let told = Counter()
        let session = rig.session()
        session.observe { told.add() }
        _ = session.send("안녕")
        rig.settle()
        // Once for the turn, once when it went.
        #expect(told.value == 2)
        let line = try #require(rig.wire.lines.first)
        line.core(state(stateA))
        line.core(delta("답"))
        line.core(state(stateB))
        line.core(done("stop", resend: false))
        #expect(told.value == 6)
        // A message that changes nothing tells no one.
        line.core(delta("아무도 묻지 않은 답"))
        #expect(told.value == 6)
        session.observe(nil)
        _ = session.send("둘째")
        rig.settle()
        #expect(told.value == 6)
    }

    @Test func writesWhyAMessageDidNotGoAsLogFields() {
        #expect(ChatSendProblem.noKey.logFields == "reason=no_key")
        #expect(ChatSendProblem.keychain(.locked).logFields == "stage=key reason=locked")
        #expect(ChatSendProblem.keychain(.failed(-50)).logFields == "stage=key reason=keychain os_status=-50")
        #expect(ChatSendProblem.text.logFields == "reason=text")
        #expect(ChatSendProblem.noModel.logFields == "reason=no_model")
        #expect(ChatSendProblem.noChannel(.coreNotReady).logFields == "reason=core_not_ready")
        #expect(ChatSendProblem.noChannel(.shuttingDown).logFields == "reason=shutting_down")
        #expect(ChatSendProblem.channelEnded.logFields == "reason=channel_ended")
        #expect(ChatSendProblem.record(.notFound).logFields == "stage=record reason=not_found")
        #expect(
            ChatSendProblem.record(.io(.open, errno: EACCES)).logFields == "stage=record reason=io step=open errno=13")
        #expect(ChatSendProblem.record(.key(.locked)).logFields == "stage=record_key reason=locked")
        #expect(ChatSendProblem.stateTooLarge.logFields == "reason=state_too_large")
        #expect(ChatSendProblem.nothingToResend.logFields == "reason=nothing_to_resend")
        #expect(ChatSendProblem.stopped.logFields == "reason=stopped")
    }

    @Test func saysWhyASavedChatDidNotContinue() throws {
        let rig = try Rig()
        // The file is gone by the time the person continues the chat they are reading.
        let gone = rig.session(sampleRecord(state: stateA))
        #expect(gone.send("이어서"))
        rig.settle()
        #expect(gone.snapshot.notice == .notSent(.record(.notFound)))
        #expect(gone.snapshot.returnedText == "이어서")
        gone.connect()
        rig.settle()
        #expect(rig.wire.lines.isEmpty)
        #expect(
            rig.lines.filter { $0.contains("[app:chat:send]") } == [
                "warn [app:chat:send] failure type=turn stage=record reason=not_found",
                "warn [app:chat:send] failure type=resume stage=record reason=not_found",
            ])

        // The keychain is locked when the provider's models are asked for.
        rig.providerKeys.failure = .locked
        let session = rig.session()
        session.listModels()
        rig.settle()
        #expect(rig.lines.last == "warn [app:chat:send] failure type=list_models stage=key reason=locked")
    }

    @Test func logsNothingOfTheConversationTheKeyOrTheChat() throws {
        let rig = try Rig()
        let (session, line) = rig.started("로그에 나오면 안 되는 글")
        line.core(state(stateA))
        line.core(delta("로그에 나오면 안 되는 답"))
        line.core(tool(1, "event_list", "started"))
        line.core(tool(1, "event_list", "succeeded"))
        line.core(state(stateB))
        line.core(failure("turn", "provider_auth", resend: true, status: 401))
        _ = session.resend()
        rig.settle()
        line.core("읽을 수 없는 것")
        line.core(state(stateC))
        session.close()
        rig.settle()
        let other = rig.session(try rig.saved(session.id))
        _ = other.send("이어서 쓴 글")
        rig.settle()
        rig.wire.lines[1].core(failure("resume", "chat_state_invalid"))
        rig.settle()

        let lines = rig.lines
        #expect(
            lines.filter { !$0.contains("[app:history:") } == [
                "error [app:chat:protocol] channel=1 reason=unreadable bytes=\("읽을 수 없는 것".utf8.count)",
                "info [app:chat:late-state] channel=1 status=kept",
                "warn [app:chat:resume] channel=2 failure code=chat_state_invalid",
            ])
        #expect(lines.contains { $0.contains("[app:history:save]") })
        let forbidden = [
            "로그에", "이어서", key, stateA, stateB, stateC, session.id.uuid.uuidString,
            session.id.uuid.uuidString.lowercased(), rig.history.root, "claude-sonnet",
        ]
        for line in lines {
            for word in forbidden { #expect(!line.contains(word), "\(line)") }
        }
    }

    // MARK: more than one thread

    @Test func keepsEveryStateInOrderWhileTheScreenReadsAndThePersonActs() throws {
        let rig = try Rig()
        let session = rig.session()
        let reading = DispatchQueue(label: "chat-session-tests.reader", attributes: .concurrent)
        let stop = Counter()
        for _ in 0..<2 {
            reading.async {
                while stop.value == 0 {
                    let shown = session.snapshot
                    _ = shown.transcript.items.count
                    _ = session.takeReturnedText()
                }
            }
        }
        var expected: [ChatTranscript.Item] = []
        for round in 0..<40 {
            #expect(session.send("글 \(round)"))
            rig.settle()
            let line = rig.wire.lines[0]
            let value = Data("state-\(round)".utf8).base64EncodedString()
            line.core(state(value))
            line.core(delta("답 \(round)"))
            if round % 4 == 0 { session.cancel() }
            line.core(state(value))
            line.core(done("stop", resend: false))
            rig.settle()
            expected += [.person("글 \(round)"), .answer("답 \(round)")]
            let saved = try rig.saved(session.id)
            #expect(saved.transcript.items == expected)
            #expect(saved.state == ChatState(base64: Data(value.utf8)))
        }
        stop.add()
        reading.sync(flags: .barrier) {}
        #expect(session.snapshot.transcript.items == expected)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func add() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }
}
