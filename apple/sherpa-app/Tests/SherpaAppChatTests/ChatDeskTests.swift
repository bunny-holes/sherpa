import Foundation
import SherpaAppConnection
import SherpaAppServer
import Testing

@testable import SherpaAppChat

// MARK: what the core writes

private let stateA = "c3RhdGUtQQ=="
private let stateB = "c3RhdGUtQg=="
private let day: Int64 = 24 * 60 * 60 * 1_000

private func json(_ text: String) -> String { String(decoding: try! JSONEncoder().encode(text), as: UTF8.self) }

private func state(_ value: String) -> String { #"{"type":"state","state":""# + value + #""}"# }

private func delta(_ text: String) -> String { #"{"type":"delta","text":"# + json(text) + "}" }

private func done(_ reason: String, resend: Bool) -> String {
    #"{"type":"done","reason":"\#(reason)","input_tokens":null,"output_tokens":null,"resend":\#(resend)}"#
}

private func resumed(resend: Bool) -> String { #"{"type":"resumed","resend":\#(resend)}"# }

private func resume(_ value: String) -> String { #"{"type":"resume","state":""# + value + #""}"# }

// MARK: what a test stands a desk on

private let key = "sk-ant-test-0123456789"
private let model = ChatModel("claude-sonnet-5-5")!
private let localModel = ChatModel("local-model")!
private let historyKey = SecretName(service: "sherpa.chat-history", account: "key")

private func turn(_ text: String?) -> String {
    #"{"type":"turn","provider":"anthropic","api_key":"\#(key)","model":"\#(model.id)""#
        + (text.map { #","text":"# + json($0) } ?? "") + "}"
}

private func server(_ baseURL: String) throws -> ChatAddress { try #require(ChatAddress(openAICompatible: baseURL)) }

/// How often the desk told the screen that something changed.
private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var counted = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return counted
    }

    func add() {
        lock.lock()
        defer { lock.unlock() }
        counted += 1
    }
}

/// A folder for the saved chats, one keychain in memory for the history key and the provider
/// keys, the app's defaults under a name no run has used, the server's side, and the desk's queue.
private final class Rig: @unchecked Sendable {
    let history: History
    let store: ChatHistoryStore
    let scratch: ScratchDefaults
    let preferences: ChatPreferences
    let wire = FakeWire()
    let queue = DispatchQueue(label: "chat-desk-tests")
    let changes = Changes()

    init() throws {
        history = try History()
        store = history.store()
        scratch = try ScratchDefaults()
        preferences = ChatPreferences(defaults: scratch.defaults)
    }

    deinit {
        scratch.remove()
        history.remove()
    }

    var secrets: InMemorySecretStore { history.secrets }
    var lines: [String] { history.lines.all }

    func desk() -> ChatDesk {
        let services = ChatDeskServices(
            open: { [wire] in wire.open($0) }, secrets: secrets, history: store, preferences: preferences,
            log: history.lines.logger, now: { [clock = history.clock] in clock.now })
        let desk = ChatDesk(services: services, queue: queue)
        desk.observe { [changes] in changes.add() }
        return desk
    }

    /// A desk that has started with Anthropic chosen, its key stored, a model chosen and the
    /// consent given.
    func ready() throws -> ChatDesk {
        try APIKeyStore(store: secrets).save(#require(APIKey(key)), for: .anthropic)
        preferences.provider = .anthropic
        preferences.setModel(model, for: .anthropic)
        preferences.giveConsent(for: .anthropic)
        let desk = desk()
        desk.start()
        settle()
        return desk
    }

    /// Waits for what the desk and its chat have put on the queue, and for what that put there.
    func settle() {
        for _ in 0..<6 { queue.sync {} }
    }

    /// One turn of the open chat that ends with its answer, and the channel it ran on.
    func chatted(_ desk: ChatDesk, _ text: String = "안녕") throws -> (id: ChatRecordID, line: FakeLine) {
        #expect(desk.send(text) == .sent)
        settle()
        let line = try #require(wire.lines.last)
        line.core(state(stateA))
        line.core(delta("안녕하세요."))
        line.core(state(stateB))
        line.core(done("stop", resend: false))
        settle()
        return (try #require(desk.snapshot.chat).id, line)
    }

    func later(days: Int) {
        history.clock.now = history.clock.now.addingTimeInterval(Double(days) * 86_400)
    }
}

struct ChatDeskTests {
    // MARK: whether the chat can be used (ADR-0012 "프로필이 없을 때")

    @Test func isUnavailableWhereTheKeychainCannotBeUsed() throws {
        let rig = try Rig()
        rig.secrets.failure = .unavailable
        rig.preferences.provider = .anthropic
        let desk = rig.desk()
        #expect(desk.snapshot.availability == .checking)
        desk.start()
        rig.settle()
        #expect(desk.snapshot.availability == .unavailable)
        #expect(rig.lines.contains("warn [app:chat:keychain] failure reason=missing_entitlement"))

        // The key goes nowhere else.
        #expect(desk.saveKey(key, for: .anthropic))
        rig.settle()
        #expect(desk.snapshot.notice == .keyNotSaved(.unavailable))
        #expect(desk.snapshot.keys[.anthropic] == .unreadable(.unavailable))
        #expect(rig.secrets.names.isEmpty)
        #expect(rig.scratch.defaults.dictionaryRepresentation().values.allSatisfy { "\($0)" != key })

        // Asked again, it says the same once.
        desk.refresh()
        rig.settle()
        #expect(desk.snapshot.availability == .unavailable)
        #expect(rig.lines.filter { $0.contains("[app:chat:keychain]") }.count == 1)
    }

    @Test func waitsForAKeychainThatDidNotAnswer() throws {
        let rig = try Rig()
        rig.secrets.failure = .locked
        let desk = rig.desk()
        desk.start()
        rig.settle()
        #expect(desk.snapshot.availability == .keychain(.locked))
        #expect(rig.lines.contains("warn [app:chat:keychain] failure reason=locked"))

        rig.secrets.failure = .failed(-25_293)
        desk.refresh()
        rig.settle()
        #expect(desk.snapshot.availability == .keychain(.failed(-25_293)))
        #expect(rig.lines.contains("warn [app:chat:keychain] failure reason=keychain os_status=-25293"))

        rig.secrets.failure = nil
        desk.refresh()
        rig.settle()
        #expect(desk.snapshot.availability == .ready)
        #expect(rig.lines.contains("info [app:chat:keychain] success"))
    }

    @Test func isReadyWhenTheKeychainAnswersWhateverItHolds() throws {
        let rig = try Rig()
        // A history key that is none is the history store's to refuse.
        try rig.secrets.write(Data([1, 2, 3]), as: historyKey)
        let desk = rig.desk()
        desk.start()
        rig.settle()
        #expect(desk.snapshot.availability == .ready)
    }

    // MARK: starting

    @Test func clearsWhatAnEarlierRunLeftDeletesTheExpiredChatsAndListsTheRest() throws {
        let rig = try Rig()
        let recent = sampleRecord(
            lastTurn: rig.history.now - 2 * day, transcript: ChatTranscript(items: [.person("새 것"), .answer("네")]))
        let older = sampleRecord(lastTurn: rig.history.now - 20 * day)
        let expired = sampleRecord(lastTurn: rig.history.now - 31 * day)
        for record in [older, expired, recent] { try rig.store.save(record) }
        try rig.history.put(Data("half".utf8), as: recent.id.fileName + ".tmp")

        let desk = rig.desk()
        desk.start()
        rig.settle()
        let shown = desk.snapshot
        #expect(shown.availability == .ready)
        #expect(shown.entries.map(\.id) == [recent.id, older.id])
        #expect(
            shown.entries.first
                == .chat(
                    recent.id, lastTurn: recent.lastTurn,
                    ChatRecordSummary(title: "새 것", address: .anthropic, model: model)))
        #expect(shown.listFailure == nil)
        #expect(rig.history.names == [recent.id.fileName, older.id.fileName].sorted())
        #expect(shown.retention == .thirtyDays)
        // Sherpa chooses no provider for the person, so no chat is open yet.
        #expect(shown.provider == nil)
        #expect(shown.chat == nil)
        #expect(rig.changes.count > 0)
        #expect(rig.wire.lines.isEmpty)
    }

    // MARK: the provider and its model (ADR-0012 "비용과 모델 선택")

    @Test func opensANewChatForTheChosenProviderAndReplacesOneNobodyUsed() throws {
        let rig = try Rig()
        let desk = rig.desk()
        desk.start()
        rig.settle()
        #expect(desk.snapshot.chat == nil)
        #expect(desk.send("안녕") == .refused)

        desk.choose(.anthropic)
        rig.settle()
        var shown = desk.snapshot
        let first = try #require(shown.chat)
        #expect(shown.provider == .anthropic)
        #expect(shown.address == .anthropic)
        #expect(first.address == .anthropic)
        #expect(first.model == nil)
        #expect(first.modelIsOpen)
        #expect(shown.keys[.anthropic] == .missing)

        // The model is kept for the provider, and the chat nobody has used takes it.
        desk.choose(model)
        shown = desk.snapshot
        #expect(shown.model == model)
        #expect(shown.chat?.model == model)
        #expect(shown.chat?.id == first.id)
        #expect(rig.preferences.model(for: .anthropic) == model)

        // Another provider: the unused chat gives way to one that goes there, with no model yet.
        desk.choose(.openai)
        rig.settle()
        shown = desk.snapshot
        #expect(shown.chat?.address == .openai)
        #expect(shown.chat?.id != first.id)
        #expect(shown.chat?.model == nil)
        #expect(shown.model == nil)

        // Back: the model chosen for the first provider comes with it.
        desk.choose(.anthropic)
        let back = try #require(desk.snapshot.chat)
        #expect(back.address == .anthropic)
        #expect(back.model == model)
        desk.choose(.anthropic)
        #expect(desk.snapshot.chat?.id == back.id)
        #expect(rig.wire.lines.isEmpty)
    }

    @Test func keepsAChatThatHasBegunWhenTheProviderChanges() throws {
        let rig = try Rig()
        let desk = try rig.ready()
        let (id, line) = try rig.chatted(desk)

        desk.choose(.openai)
        desk.choose(try #require(ChatModel("gpt-5.5")))
        rig.settle()
        var shown = desk.snapshot
        #expect(shown.provider == .openai)
        #expect(shown.model == ChatModel("gpt-5.5"))
        // The first turn fixed where the chat goes and its model (contract §7.11 "글 차례").
        #expect(shown.chat?.id == id)
        #expect(shown.chat?.address == .anthropic)
        #expect(shown.chat?.model == model)
        #expect(!line.isClosedByApp)

        // One chat is open at a time: a new one closes the channel of the one before (§7.11).
        desk.newChat()
        rig.settle()
        shown = desk.snapshot
        #expect(shown.chat?.id != id)
        #expect(shown.chat?.address == .openai)
        #expect(shown.chat?.model == ChatModel("gpt-5.5"))
        #expect(line.isClosedByApp)
    }

    // MARK: consent (ADR-0012 "개인정보")

    @Test func asksOnceForEachProviderAndEachOriginBeforeAConversationGoesThere() throws {
        let rig = try Rig()
        try APIKeyStore(store: rig.secrets).save(#require(APIKey(key)), for: .anthropic)
        rig.preferences.provider = .anthropic
        rig.preferences.setModel(model, for: .anthropic)
        let desk = rig.desk()
        desk.start()
        rig.settle()

        #expect(desk.send("안녕") == .needsConsent(.anthropic))
        #expect(desk.resend() == .needsConsent(.anthropic))
        rig.settle()
        #expect(rig.wire.lines.isEmpty)
        #expect(desk.snapshot.chat?.turn == nil)

        desk.giveConsent(for: .anthropic)
        #expect(desk.send("안녕") == .sent)
        rig.settle()
        #expect(rig.wire.lines.map(\.sent) == [[turn("안녕")]])

        // An OpenAI-compatible server is agreed to by its origin.
        let one = try server("https://one.example/v1")
        #expect(desk.setBaseURL("https://one.example/v1"))
        desk.choose(.openAICompatible)
        desk.choose(localModel)
        desk.newChat()
        rig.settle()
        #expect(desk.send("안녕") == .needsConsent(one))
        desk.giveConsent(for: one)
        #expect(desk.send("안녕") == .sent)
        rig.settle()
        #expect(
            rig.wire.lines.last?.sent == [
                #"{"type":"turn","provider":"openai-compatible","base_url":"https://one.example/v1","#
                    + #""model":"local-model","text":"안녕"}"#
            ])

        // Another origin is asked about again.
        desk.newChat()
        #expect(desk.setBaseURL("https://two.example/v1"))
        desk.choose(localModel)
        rig.settle()
        #expect(desk.send("안녕") == .needsConsent(try server("https://two.example/v1")))
        rig.settle()
        #expect(rig.wire.lines.count == 2)
    }

    // MARK: keys (ADR-0012 "바꾸기와 지우기")

    @Test func storesAndRemovesAKeyAndShowsOnlyWhetherThereIsOne() throws {
        let rig = try Rig()
        rig.preferences.provider = .anthropic
        let desk = rig.desk()
        desk.start()
        rig.settle()
        #expect(desk.snapshot.keys == [.anthropic: .missing, .openai: .missing, .google: .missing])
        #expect(desk.snapshot.readOnly == .noKey)

        // No key: nothing is stored.
        #expect(!desk.saveKey("", for: .anthropic))
        #expect(!desk.saveKey("two words", for: .anthropic))
        // A server that has no base URL has no place for a key.
        #expect(!desk.saveKey(key, for: .openAICompatible))
        rig.settle()
        #expect(rig.secrets.names.isEmpty)

        #expect(desk.saveKey("  \(key)\n", for: .anthropic))
        rig.settle()
        var shown = desk.snapshot
        #expect(shown.keys == [.anthropic: .saved, .openai: .missing, .google: .missing])
        #expect(shown.readOnly == nil)
        #expect(try APIKeyStore(store: rig.secrets).key(for: .anthropic)?.text == key)
        var dumped = ""
        dump(shown, to: &dumped)
        #expect(!dumped.contains(key))
        #expect(!"\(shown)".contains(key))
        #expect(!String(reflecting: shown).contains(key))

        // Without its key a provider's chat is read and takes no turn (ADR-0012 "지우기").
        desk.removeKey(for: .anthropic)
        rig.settle()
        shown = desk.snapshot
        #expect(shown.keys[.anthropic] == .missing)
        #expect(shown.readOnly == .noKey)
        #expect(rig.secrets.names.isEmpty)
        #expect(!rig.lines.contains { $0.contains(key) })
    }

    @Test func saysWhenTheKeychainDidNotTakeAKey() throws {
        let rig = try Rig()
        rig.preferences.provider = .anthropic
        let desk = rig.desk()
        desk.start()
        rig.settle()

        rig.secrets.failure = .locked
        #expect(desk.saveKey(key, for: .anthropic))
        rig.settle()
        var shown = desk.snapshot
        #expect(shown.notice == .keyNotSaved(.locked))
        #expect(shown.keys[.anthropic] == .unreadable(.locked))
        // Whether there is a key is not known, so the chat is not said to have none.
        #expect(shown.readOnly == nil)
        #expect(rig.lines.contains("warn [app:chat:key] failure op=save reason=locked"))
        desk.dismissNotice()
        #expect(desk.snapshot.notice == nil)

        rig.secrets.failure = .failed(-25_293)
        desk.removeKey(for: .anthropic)
        rig.settle()
        shown = desk.snapshot
        #expect(shown.notice == .keyNotRemoved(.failed(-25_293)))
        #expect(rig.lines.contains("warn [app:chat:key] failure op=remove reason=keychain os_status=-25293"))
        #expect(!rig.lines.contains { $0.contains(key) })

        // What the person does next takes the notice away.
        rig.secrets.failure = nil
        #expect(desk.saveKey(key, for: .anthropic))
        #expect(desk.snapshot.notice == nil)
        rig.settle()
        #expect(desk.snapshot.keys[.anthropic] == .saved)
    }

    // MARK: the OpenAI-compatible server (ADR-0012 "OpenAI 호환의 base URL")

    @Test func movesTheServerAndForgetsTheKeyOfTheOneItLeft() throws {
        let rig = try Rig()
        rig.preferences.provider = .openAICompatible
        let desk = rig.desk()
        desk.start()
        rig.settle()
        #expect(desk.snapshot.address == nil)
        #expect(desk.snapshot.chat == nil)
        #expect(desk.snapshot.keys[.openAICompatible] == nil)

        // What the app cannot read as a base URL changes nothing.
        for refused in ["http://plain.example/v1", "models.example", "https://user@one.example", "https://"] {
            #expect(!desk.setBaseURL(refused))
        }
        #expect(rig.preferences.baseURL == nil)

        #expect(desk.setBaseURL(" https://One.example/v1/ "))
        rig.settle()
        var shown = desk.snapshot
        #expect(shown.baseURL == "https://One.example/v1")
        #expect(shown.address == (try server("https://One.example/v1")))
        #expect(shown.chat?.address == shown.address)
        #expect(shown.keys[.openAICompatible] == .missing)
        // Such a server may take no key.
        #expect(shown.readOnly == nil)

        #expect(desk.saveKey("sk-one", for: .openAICompatible))
        desk.choose(localModel)
        rig.settle()
        #expect(desk.snapshot.keys[.openAICompatible] == .saved)
        #expect(
            rig.secrets.names == [SecretName(service: "sherpa.chat.openai-compatible", account: "https://one.example")])

        // Another path under the same origin keeps the key and the model.
        #expect(desk.setBaseURL("https://one.example/v2"))
        rig.settle()
        shown = desk.snapshot
        #expect(shown.baseURL == "https://one.example/v2")
        #expect(shown.keys[.openAICompatible] == .saved)
        #expect(shown.model == localModel)
        #expect(shown.chat?.address.baseURL == "https://one.example/v2")
        #expect(shown.chat?.model == localModel)

        // Another origin: the old key is deleted, and the key and the model are asked for again.
        #expect(desk.setBaseURL("https://two.example:8443/v1"))
        rig.settle()
        shown = desk.snapshot
        #expect(rig.secrets.names.isEmpty)
        #expect(shown.keys[.openAICompatible] == .missing)
        #expect(shown.model == nil)
        #expect(shown.chat?.address.baseURL == "https://two.example:8443/v1")
        #expect(shown.chat?.model == nil)

        // No server: its key goes with it.
        #expect(desk.saveKey("sk-two", for: .openAICompatible))
        rig.settle()
        #expect(rig.secrets.names.count == 1)
        #expect(desk.setBaseURL(""))
        rig.settle()
        shown = desk.snapshot
        #expect(shown.baseURL == "")
        #expect(shown.address == nil)
        #expect(shown.chat == nil)
        #expect(shown.keys[.openAICompatible] == nil)
        #expect(rig.secrets.names.isEmpty)

        // The server and the model are the person's words, and no log line holds them (contract §12).
        #expect(!rig.lines.contains { $0.contains("example") || $0.contains("sk-") || $0.contains("local-model") })
        #expect(rig.wire.lines.isEmpty)
    }

    @Test func onlyReadsAChatOfAServerTheSettingsLeft() throws {
        let rig = try Rig()
        let one = try server("https://one.example/v1")
        let old = sampleRecord(
            lastTurn: rig.history.now, address: one,
            transcript: ChatTranscript(items: [.person("안녕"), .ending(.interrupted)]))
        try rig.store.save(old)
        rig.preferences.provider = .openAICompatible
        rig.preferences.baseURL = "https://two.example/v1"
        rig.preferences.setModel(localModel, for: .openAICompatible)
        rig.preferences.giveConsent(for: one)
        let desk = rig.desk()
        desk.start()
        rig.settle()

        desk.open(old.id)
        rig.settle()
        var shown = desk.snapshot
        #expect(shown.chat?.id == old.id)
        #expect(shown.chat?.address == one)
        #expect(shown.chat?.transcript == old.transcript)
        #expect(shown.readOnly == .movedOrigin)
        // The server took no key, so only the desk stands between the chat and that server.
        #expect(desk.send("이어서") == .refused)
        #expect(desk.resend() == .refused)
        desk.continueChat()
        desk.listModels()
        rig.settle()
        #expect(rig.wire.lines.isEmpty)

        // The settings name its server again, and the chat can go on.
        #expect(desk.setBaseURL("https://one.example/v1"))
        rig.settle()
        shown = desk.snapshot
        #expect(shown.chat?.id == old.id)
        #expect(shown.readOnly == nil)
        #expect(rig.wire.lines.map(\.sent) == [[resume(sampleState)]])
    }

    @Test func stopsAChatThatHasBegunWhenItsServerLeavesTheSettings() throws {
        let rig = try Rig()
        let one = try server("https://one.example/v1")
        rig.preferences.provider = .openAICompatible
        rig.preferences.baseURL = one.baseURL
        rig.preferences.setModel(localModel, for: .openAICompatible)
        rig.preferences.giveConsent(for: one)
        let desk = rig.desk()
        desk.start()
        rig.settle()
        #expect(desk.send("안녕") == .sent)
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        line.core(state(stateA))
        rig.settle()
        let id = try #require(desk.snapshot.chat).id

        #expect(desk.setBaseURL("https://two.example/v1"))
        rig.settle()
        let shown = desk.snapshot
        #expect(line.isClosedByApp)
        #expect(shown.chat?.id == id)
        #expect(shown.readOnly == .movedOrigin)
        // The turn that ran was cut where its channel closed.
        #expect(shown.chat?.transcript.items == [.person("안녕"), .ending(.interrupted)])
        #expect(shown.chat?.turn == nil)
        #expect(desk.send("또") == .refused)

        desk.newChat()
        #expect(desk.snapshot.chat?.address.baseURL == "https://two.example/v1")
        #expect(desk.snapshot.readOnly == nil)
        #expect(rig.wire.lines.count == 1)
    }

    // MARK: saving, listing and opening again (ADR-0012 "이어 쓰기")

    @Test func listsAChatOnceItIsSavedAndOpensItAgain() throws {
        let rig = try Rig()
        let desk = try rig.ready()
        #expect(desk.snapshot.entries.isEmpty)
        #expect(desk.send("내일 일정 알려 줘") == .sent)
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent == [turn("내일 일정 알려 줘")])
        let id = try #require(desk.snapshot.chat).id
        #expect(desk.snapshot.entries.isEmpty)

        // The chat is in the list from its first state.
        line.core(state(stateA))
        rig.settle()
        let summary = ChatRecordSummary(title: "내일 일정 알려 줘", address: .anthropic, model: model)
        #expect(desk.snapshot.entries == [.chat(id, lastTurn: rig.history.now, summary)])
        var told = rig.changes.count
        line.core(delta("내일은 비어 있습니다."))
        #expect(rig.changes.count > told)
        line.core(state(stateB))
        told = rig.changes.count
        line.core(done("stop", resend: false))
        rig.settle()
        #expect(rig.changes.count > told)
        let kept = try #require(desk.snapshot.chat).transcript
        #expect(kept.items == [.person("내일 일정 알려 줘"), .answer("내일은 비어 있습니다.")])

        // A new chat closes the channel. The saved one opens again without one.
        desk.newChat()
        rig.settle()
        #expect(line.isClosedByApp)
        #expect(desk.snapshot.chat?.transcript.items.isEmpty == true)
        desk.open(id)
        rig.settle()
        let shown = desk.snapshot
        #expect(shown.chat?.id == id)
        #expect(shown.chat?.transcript == kept)
        #expect(shown.chat?.modelIsOpen == false)
        #expect(shown.readOnly == nil)
        #expect(shown.notice == nil)
        desk.open(id)
        rig.settle()
        #expect(rig.wire.lines.count == 1)

        // The next text goes on a new channel, after the state the chat was saved with.
        #expect(desk.send("모레는?") == .sent)
        rig.settle()
        #expect(rig.wire.lines.count == 2)
        let second = try #require(rig.wire.lines.last)
        #expect(second.sent == [resume(stateB)])
        second.core(resumed(resend: false))
        rig.settle()
        #expect(second.sent == [resume(stateB), turn("모레는?")])
    }

    @Test func asksWhetherTheLastTurnCanBeSentAgainWhenItDidNotEndWithItsAnswer() throws {
        let rig = try Rig()
        let cut = sampleRecord(
            lastTurn: rig.history.now, transcript: ChatTranscript(items: [.person("안녕"), .ending(.interrupted)]),
            state: stateA)
        try rig.store.save(cut)
        let desk = try rig.ready()

        desk.open(cut.id)
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        #expect(line.sent == [resume(stateA)])
        #expect(desk.snapshot.chat?.canResend == false)
        line.core(resumed(resend: true))
        rig.settle()
        #expect(desk.snapshot.chat?.canResend == true)
        #expect(desk.resend() == .sent)
        rig.settle()
        #expect(line.sent == [resume(stateA), turn(nil)])
    }

    @Test func keepsWhatThePersonDidLastWhenASavedChatIsReadLate() throws {
        let rig = try Rig()
        let saved = sampleRecord(lastTurn: rig.history.now)
        try rig.store.save(saved)
        let desk = try rig.ready()

        rig.queue.suspend()
        desk.open(saved.id)
        desk.newChat()
        let fresh = try #require(desk.snapshot.chat).id
        rig.queue.resume()
        rig.settle()
        #expect(desk.snapshot.chat?.id == fresh)
        #expect(fresh != saved.id)
        #expect(desk.snapshot.notice == nil)
    }

    @Test func saysWhenASavedChatCannotBeOpened() throws {
        let rig = try Rig()
        try rig.store.save(sampleRecord(lastTurn: rig.history.now - day))
        let desk = try rig.ready()
        let open = try #require(desk.snapshot.chat).id
        let broken = ChatRecordID()
        try rig.history.putGarbage(as: broken, age: 0)
        desk.refresh()
        rig.settle()
        #expect(desk.snapshot.entries.count == 2)
        #expect(desk.snapshot.entries.contains { if case .unreadable(broken, _) = $0 { true } else { false } })

        desk.open(broken)
        rig.settle()
        var shown = desk.snapshot
        guard case .chatNotOpened(.record)? = shown.notice else {
            Issue.record("\(String(describing: shown.notice))")
            return
        }
        #expect(shown.chat?.id == open)

        // It stays in the list until the person deletes it (ADR-0012 "위치와 쓰기").
        desk.delete(broken)
        rig.settle()
        shown = desk.snapshot
        #expect(shown.notice == nil)
        #expect(shown.entries.count == 1)
        #expect(shown.chat?.id == open)
    }

    // MARK: deleting (ADR-0012 "지우기")

    @Test func closesTheOpenChatBeforeItDeletesIt() throws {
        let rig = try Rig()
        let other = sampleRecord(lastTurn: rig.history.now - 1_000)
        try rig.store.save(other)
        let desk = try rig.ready()
        #expect(desk.send("안녕") == .sent)
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        line.core(state(stateA))
        rig.settle()
        let id = try #require(desk.snapshot.chat).id
        #expect(desk.snapshot.entries.map(\.id) == [id, other.id])

        desk.delete(id)
        rig.settle()
        let shown = desk.snapshot
        #expect(line.isClosedByApp)
        #expect(shown.entries.map(\.id) == [other.id])
        #expect(rig.history.names == [other.id.fileName])
        #expect(shown.chat?.id != id)
        #expect(shown.chat?.transcript.items.isEmpty == true)
        #expect(shown.notice == nil)
        // What the core still wrote of it does not bring its file back (contract §7.3).
        line.core(state(stateB))
        rig.settle()
        #expect(rig.history.names == [other.id.fileName])

        // A chat that is not the open one: the open one stays.
        let open = try #require(desk.snapshot.chat).id
        desk.delete(other.id)
        rig.settle()
        #expect(desk.snapshot.entries.isEmpty)
        #expect(rig.history.names.isEmpty)
        #expect(desk.snapshot.chat?.id == open)
    }

    @Test func deletesEveryChatWithTheKeyThatOpensThem() throws {
        let rig = try Rig()
        try rig.store.save(sampleRecord(lastTurn: rig.history.now - day))
        let desk = try rig.ready()
        let (id, line) = try rig.chatted(desk)
        #expect(desk.snapshot.entries.count == 2)
        #expect(rig.secrets.names.contains(historyKey))

        desk.deleteAll()
        rig.settle()
        let shown = desk.snapshot
        #expect(line.isClosedByApp)
        #expect(rig.history.names.isEmpty)
        #expect(!rig.secrets.names.contains(historyKey))
        #expect(shown.entries.isEmpty)
        #expect(shown.notice == nil)
        // The provider's key is another matter, and a new chat is ready.
        #expect(shown.keys[.anthropic] == .saved)
        #expect(shown.chat != nil)
        #expect(shown.chat?.id != id)
        #expect(shown.chat?.transcript.items.isEmpty == true)

        // The chat that follows is saved under a new key.
        let next = try rig.chatted(desk, "다시")
        #expect(desk.snapshot.entries.map(\.id) == [next.id])
        #expect(rig.secrets.names.contains(historyKey))
        #expect(try rig.history.store().record(next.id).transcript.items == [.person("다시"), .answer("안녕하세요.")])
    }

    @Test func deletesNoChatWhenTheirKeyCannotBeDeleted() throws {
        let rig = try Rig()
        let saved = sampleRecord(lastTurn: rig.history.now - day)
        try rig.store.save(saved)
        let desk = try rig.ready()

        rig.secrets.failure = .locked
        desk.deleteAll()
        rig.settle()
        let shown = desk.snapshot
        #expect(shown.notice == .chatsNotDeleted(.key(.locked)))
        #expect(rig.history.names == [saved.id.fileName])
        #expect(shown.entries.map(\.id) == [saved.id])
        #expect(shown.chat != nil)
    }

    @Test func saysWhenAChatCouldNotBeDeleted() throws {
        let rig = try Rig()
        let saved = sampleRecord(lastTurn: rig.history.now - day)
        try rig.store.save(saved)
        let desk = try rig.ready()
        // A link where the folder of the saved chats is: the store touches nothing through one.
        try FileManager.default.moveItem(atPath: rig.history.folder, toPath: rig.history.folder + ".aside")
        try FileManager.default.createSymbolicLink(
            atPath: rig.history.folder, withDestinationPath: rig.history.folder + ".aside")

        desk.delete(saved.id)
        rig.settle()
        let shown = desk.snapshot
        #expect(shown.notice == .chatNotDeleted(.folder(.link)))
        #expect(shown.listFailure == .folder(.link))
        // The list the screen had stays until the folder can be read again.
        #expect(shown.entries.map(\.id) == [saved.id])
    }

    // MARK: how long they stay (ADR-0012 "보관 기한")

    @Test func asksBeforeAShorterPeriodDeletesChats() throws {
        let rig = try Rig()
        let recent = sampleRecord(lastTurn: rig.history.now - 2 * day)
        let old = sampleRecord(lastTurn: rig.history.now - 10 * day)
        try rig.store.save(recent)
        try rig.store.save(old)
        let desk = try rig.ready()
        #expect(desk.snapshot.retention == .thirtyDays)

        desk.changeRetention(to: .sevenDays)
        rig.settle()
        var shown = desk.snapshot
        #expect(shown.pendingRetention == ChatRetentionChange(retention: .sevenDays, expired: 1))
        #expect(shown.retention == .thirtyDays)
        #expect(rig.history.names.count == 2)

        // The person says no: nothing changes, and there is nothing left to confirm.
        desk.cancelRetention()
        #expect(desk.snapshot.pendingRetention == nil)
        desk.confirmRetention()
        rig.settle()
        #expect(desk.snapshot.retention == .thirtyDays)
        #expect(rig.history.names.count == 2)

        desk.changeRetention(to: .sevenDays)
        rig.settle()
        desk.confirmRetention()
        rig.settle()
        shown = desk.snapshot
        #expect(shown.pendingRetention == nil)
        #expect(shown.retention == .sevenDays)
        #expect(rig.preferences.retention == .sevenDays)
        #expect(shown.entries.map(\.id) == [recent.id])
        #expect(rig.history.names == [recent.id.fileName])

        // A longer period, and a shorter one that deletes nothing, need no question.
        desk.changeRetention(to: .ninetyDays)
        rig.settle()
        #expect(desk.snapshot.retention == .ninetyDays)
        #expect(desk.snapshot.pendingRetention == nil)
        desk.changeRetention(to: .sevenDays)
        rig.settle()
        #expect(desk.snapshot.retention == .sevenDays)
        #expect(desk.snapshot.pendingRetention == nil)
        #expect(rig.history.names == [recent.id.fileName])
    }

    @Test func closesASavedChatOnTheScreenWhenItsPeriodEnds() throws {
        let rig = try Rig()
        let old = sampleRecord(
            lastTurn: rig.history.now - 2 * day, transcript: ChatTranscript(items: [.person("안녕"), .answer("네")]))
        try rig.store.save(old)
        let desk = try rig.ready()
        desk.open(old.id)
        rig.settle()
        #expect(desk.snapshot.chat?.id == old.id)

        desk.changeRetention(to: .oneDay)
        rig.settle()
        #expect(desk.snapshot.pendingRetention?.expired == 1)
        #expect(desk.snapshot.chat?.id == old.id)
        desk.confirmRetention()
        rig.settle()
        let shown = desk.snapshot
        #expect(rig.history.names.isEmpty)
        #expect(shown.entries.isEmpty)
        #expect(shown.chat != nil)
        #expect(shown.chat?.id != old.id)
        #expect(shown.chat?.transcript.items.isEmpty == true)
    }

    @Test func deletesTheExpiredChatsWhenAskedAndLeavesAChatWhoseTurnRuns() throws {
        let rig = try Rig()
        let desk = try rig.ready()
        let (id, line) = try rig.chatted(desk)
        #expect(desk.send("하나 더") == .sent)
        rig.settle()
        line.core(state(stateA))
        rig.settle()

        // The period of its file ends while its turn runs: the file goes, the chat stays.
        rig.later(days: 31)
        desk.prune()
        rig.settle()
        #expect(rig.history.names.isEmpty)
        #expect(desk.snapshot.entries.isEmpty)
        #expect(desk.snapshot.chat?.id == id)
        #expect(!line.isClosedByApp)
        // Its next state writes the file again.
        line.core(state(stateB))
        rig.settle()
        #expect(rig.history.names == [id.fileName])
        #expect(desk.snapshot.entries.map(\.id) == [id])
        line.core(done("stop", resend: false))
        rig.settle()

        // With no turn running, the chat on the screen goes with its file.
        rig.later(days: 31)
        desk.prune()
        rig.settle()
        #expect(rig.history.names.isEmpty)
        #expect(desk.snapshot.chat != nil)
        #expect(desk.snapshot.chat?.id != id)
        #expect(line.isClosedByApp)
    }

    // MARK: ending

    @Test func closesTheOpenChatAndWritesWhatItKeptWhenTheAppEnds() throws {
        let rig = try Rig()
        let desk = try rig.ready()
        #expect(desk.send("안녕") == .sent)
        rig.settle()
        let line = try #require(rig.wire.lines.first)
        line.core(state(stateA))
        let id = try #require(desk.snapshot.chat).id

        // It returns once the channel is closed and the cut turn is written: the app ends next.
        desk.shutdown()
        #expect(line.isClosedByApp)
        #expect(try rig.history.store().record(id).transcript.items == [.person("안녕"), .ending(.interrupted)])
        #expect(desk.snapshot.chat == nil)
    }

    // MARK: what the person can do

    @Test func saysWhatThePersonCanDoInTheOpenChat() {
        var shot = ChatDeskSnapshot(
            availability: .ready, provider: .anthropic, baseURL: "", address: .anthropic, keys: [:], model: nil,
            retention: .standard, pendingRetention: nil, entries: [], listFailure: nil, chat: nil, readOnly: nil,
            notice: nil)
        #expect(shot.composer == .noChat)

        var chat = ChatSnapshot(
            id: ChatRecordID(), address: .anthropic, model: nil, modelIsOpen: true, transcript: ChatTranscript(),
            turn: nil, isConnected: false, canResend: false, stop: nil, notice: nil, lastDone: nil, models: .notAsked,
            saveFailure: nil, returnedText: nil, writes: 0)
        shot.chat = chat
        #expect(shot.composer == .ready(resend: nil))

        // A turn without a new text is "again" after a failure and "continue" after the step limit.
        chat.canResend = true
        chat.transcript.items = [.person("안녕"), .ending(.failed(.network, status: nil))]
        shot.chat = chat
        #expect(shot.composer == .ready(resend: .again))
        chat.transcript.items = [.person("안녕"), .answer("…"), .ending(.done(.stepLimit))]
        shot.chat = chat
        #expect(shot.composer == .ready(resend: .continue))

        // A chat that takes no turn says why, and offers none again.
        chat.stop = .full
        shot.chat = chat
        #expect(shot.composer == .stopped(.full))
        shot.readOnly = .noKey
        #expect(shot.composer == .readOnly(.noKey))

        // A turn that runs can be stopped whatever else is true of the chat.
        chat.turn = ChatLiveTurn(text: nil, items: [], isStopping: false)
        shot.chat = chat
        #expect(shot.composer == .running(stopping: false))
        chat.turn?.isStopping = true
        shot.chat = chat
        #expect(shot.composer == .running(stopping: true))
    }

    @Test func saysAFailedTurnOnceAndCountsNoTokensForIt() {
        var chat = ChatSnapshot(
            id: ChatRecordID(), address: .anthropic, model: nil, modelIsOpen: false, transcript: ChatTranscript(),
            turn: nil, isConnected: true, canResend: true, stop: nil, notice: nil,
            lastDone: ChatDone(reason: .stop, inputTokens: 12, outputTokens: 9, resend: false), models: .notAsked,
            saveFailure: nil, returnedText: nil, writes: 1)
        let rejected = ChatFailure(inReplyTo: .turn, code: .providerAuth, retryable: false, status: 401, resend: true)

        // A turn that ended with its answer: its tokens are the conversation's last.
        chat.transcript.items = [.person("안녕"), .answer("네.")]
        #expect(chat.closingDone == chat.lastDone)
        #expect(!chat.noticeIsInTranscript)

        // The core refused a turn before a state kept its text. Only the notice says so, and the
        // conversation still ends with the turn before.
        chat.notice = .failed(rejected)
        #expect(!chat.noticeIsInTranscript)
        #expect(chat.closingDone == chat.lastDone)

        // A state kept the text, so the conversation carries a mark that says the same. The screen
        // says it once, and the tokens of the turn before are not this turn's.
        chat.transcript.items += [.person("다시"), .ending(.failed(.providerAuth, status: 401))]
        #expect(chat.noticeIsInTranscript)
        #expect(chat.closingDone == nil)

        // Another failure than the mark's is said beside it.
        chat.notice = .failed(ChatFailure(inReplyTo: .turn, code: .providerAuth, retryable: false, status: 403))
        #expect(!chat.noticeIsInTranscript)
        chat.notice = .failed(ChatFailure(inReplyTo: .turn, code: .network, retryable: true, resend: true))
        #expect(!chat.noticeIsInTranscript)
        chat.notice = .notSent(.noKey)
        #expect(!chat.noticeIsInTranscript)

        // A saved chat that is opened again has the mark and no notice.
        chat.notice = nil
        #expect(!chat.noticeIsInTranscript)
        #expect(chat.closingDone == nil)

        // A turn its channel ended under counts no tokens either. One the person stopped is a
        // `done`.
        chat.transcript.items = [.person("안녕"), .ending(.interrupted)]
        #expect(chat.closingDone == nil)
        chat.transcript.items = [.person("안녕"), .ending(.done(.aborted))]
        #expect(chat.closingDone == chat.lastDone)
    }

    @Test func saysWhetherAnAIIsConnected() throws {
        var shot = ChatDeskSnapshot(
            availability: .ready, provider: nil, baseURL: "", address: nil, keys: [:], model: nil,
            retention: .standard, pendingRetention: nil, entries: [], listFailure: nil, chat: nil, readOnly: nil,
            notice: nil)
        // No provider is chosen.
        #expect(!shot.isConnected)

        // A provider whose origin Sherpa fixes needs its key.
        shot.provider = .anthropic
        shot.address = .anthropic
        shot.keys = [.anthropic: .missing]
        #expect(!shot.isConnected)
        shot.keys = [.anthropic: .unreadable(.locked)]
        #expect(!shot.isConnected)
        shot.keys = [.anthropic: .saved]
        #expect(shot.isConnected)

        // A server of the person's own may need none.
        shot.provider = .openAICompatible
        shot.address = try #require(ChatAddress(openAICompatible: "https://models.example/v1"))
        shot.keys = [.openAICompatible: .missing]
        #expect(shot.isConnected)

        // A build that cannot keep a key connects nothing.
        shot.availability = .unavailable
        #expect(!shot.isConnected)
    }
}
