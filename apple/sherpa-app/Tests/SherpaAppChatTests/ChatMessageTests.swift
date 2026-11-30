import Foundation
import SherpaAppConnection
import Testing

@testable import SherpaAppChat

private let key = APIKey("sk-test-0123456789")!
private let model = ChatModel("claude-sonnet-5-5")!

private func text(_ request: ChatRequest) -> String { String(decoding: request.message, as: UTF8.self) }

private func state(_ base64: String) -> ChatState { ChatState(base64: Data(base64.utf8))! }

// MARK: where a chat's requests go (contract §7.11 "글 차례")

@Test func namesAnOpenAICompatibleServerByItsBaseURLWithoutTheSlashesAtItsEnd() throws {
    let address = try #require(ChatAddress(openAICompatible: "https://Models.Example/v1//"))
    #expect(address.provider == .openAICompatible)
    #expect(address.baseURL == "https://Models.Example/v1")
    #expect(address.keySlot == .openAICompatible(try #require(ProviderOrigin(baseURL: "https://models.example"))))
    #expect(address == ChatAddress(openAICompatible: "https://Models.Example/v1"))
    #expect(address == ChatAddress(provider: .openAICompatible, baseURL: "https://Models.Example/v1"))
    #expect(ChatAddress(openAICompatible: "https://models.example/")?.baseURL == "https://models.example")
}

@Test(arguments: ["", "/", "https://", "http://models.example/v1", "https://user@models.example", "models.example"])
func sendsNothingToABaseURLWhoseOriginItCannotRead(baseURL: String) {
    #expect(ChatAddress(openAICompatible: baseURL) == nil)
}

@Test func aProviderWhoseOriginSherpaFixesTakesNoBaseURL() {
    #expect(ChatAddress(provider: .anthropic, baseURL: nil) == .anthropic)
    #expect(ChatAddress(provider: .openai, baseURL: nil) == .openai)
    #expect(ChatAddress(provider: .google, baseURL: nil) == .google)
    #expect(ChatAddress.anthropic.keySlot == .anthropic)
    #expect(ChatAddress.openai.keySlot == .openai)
    #expect(ChatAddress.google.keySlot == .google)
    #expect(ChatAddress.google.baseURL == nil)
    for provider in [ChatProvider.anthropic, .openai, .google] {
        #expect(ChatAddress(provider: provider, baseURL: "https://models.example/v1") == nil)
    }
    #expect(ChatAddress(provider: .openAICompatible, baseURL: nil) == nil)
}

@Test func takesAModelIdOfUpTo256BytesWithoutAControlCharacter() {
    #expect(ChatModel("claude-sonnet-5-5")?.id == "claude-sonnet-5-5")
    #expect(ChatModel("모델 🙂/v1:latest") != nil)
    #expect(ChatModel(String(repeating: "m", count: 256)) != nil)
    #expect(ChatModel(String(repeating: "m", count: 257)) == nil)
    #expect(ChatModel(String(repeating: "가", count: 86)) == nil)
    for id in ["", "a\u{0}", "a\nb", "a\u{1f}", "a\u{7f}", "a\u{85}", "a\u{9f}"] {
        #expect(ChatModel(id) == nil)
    }
}

// MARK: what the app sends (contract §7.11)

@Test func asksForTheModelsOfEachKindOfProvider() throws {
    let fixed = try ChatRequest.listModels(at: .anthropic, key: key)
    #expect(fixed.kind == .listModels)
    #expect(text(fixed) == #"{"type":"list_models","provider":"anthropic","api_key":"sk-test-0123456789"}"#)
    let server = try #require(ChatAddress(openAICompatible: "https://models.example/v1"))
    #expect(
        text(try .listModels(at: server, key: key))
            == #"{"type":"list_models","provider":"openai-compatible","base_url":"https://models.example/v1","api_key":"sk-test-0123456789"}"#
    )
    // A server that needs no key gets a message without one, not one with a null.
    #expect(
        text(try .listModels(at: server, key: nil))
            == #"{"type":"list_models","provider":"openai-compatible","base_url":"https://models.example/v1"}"#
    )
}

@Test(arguments: [ChatAddress.anthropic, .openai, .google])
func sendsNoRequestWithoutAKeyToAProviderWhoseOriginSherpaFixes(address: ChatAddress) {
    #expect(throws: ChatRequestRefusal.missingKey) { try ChatRequest.listModels(at: address, key: nil) }
    #expect(throws: ChatRequestRefusal.missingKey) {
        try ChatRequest.turn(at: address, key: nil, model: model, text: "안녕")
    }
}

@Test func startsATurnWithTheTextAndSendsTheConversationAgainWithoutOne() throws {
    let turn = try ChatRequest.turn(at: .anthropic, key: key, model: model, text: "안녕")
    #expect(turn.kind == .turn)
    #expect(
        text(turn)
            == #"{"type":"turn","provider":"anthropic","api_key":"sk-test-0123456789","model":"claude-sonnet-5-5","text":"안녕"}"#
    )
    #expect(
        text(try .turn(at: .anthropic, key: key, model: model, text: nil))
            == #"{"type":"turn","provider":"anthropic","api_key":"sk-test-0123456789","model":"claude-sonnet-5-5"}"#
    )
    let server = try #require(ChatAddress(openAICompatible: "https://models.example/v1"))
    #expect(
        text(try .turn(at: server, key: nil, model: model, text: "hi"))
            == #"{"type":"turn","provider":"openai-compatible","base_url":"https://models.example/v1","model":"claude-sonnet-5-5","text":"hi"}"#
    )
}

@Test func takesATextOfOneByteTo64KiB() throws {
    #expect(throws: ChatRequestRefusal.text) { try ChatRequest.turn(at: .openai, key: key, model: model, text: "") }
    let longest = String(repeating: "가", count: 21_845) + "a"
    #expect(longest.utf8.count == 65_536)
    #expect(try ChatRequest.turn(at: .openai, key: key, model: model, text: longest).kind == .turn)
    #expect(throws: ChatRequestRefusal.text) {
        try ChatRequest.turn(at: .openai, key: key, model: model, text: longest + "a")
    }
}

/// A line feed in the body would end its frame (§7.2), and the core must read the text the person
/// wrote, quotes, backslashes and control characters included.
@Test func writesATextThatTheCoreReadsBackAndThatHoldsNoLineFeed() throws {
    let written = "첫 줄\n둘째 줄\r\n\t\"따옴표\" 와 \\역슬래시\\ \u{0}\u{1}\u{1f}\u{7f} \u{2028}\u{2029} 🙂 </script>"
    let request = try ChatRequest.turn(at: .google, key: key, model: model, text: written)
    #expect(!request.message.contains(0x0a))
    #expect(request.message.count <= MuxLimits.data)
    let object = try #require(try JSONSerialization.jsonObject(with: request.message) as? [String: Any])
    #expect(object["text"] as? String == written)
    #expect(object["model"] as? String == "claude-sonnet-5-5")
    #expect(object["api_key"] as? String == "sk-test-0123456789")
    #expect(Set(object.keys) == ["type", "provider", "api_key", "model", "text"])
}

@Test func givesAStateBackByteForByte() throws {
    let resume = try ChatRequest.resume(state("eyJmb3JtYXQiOiJzaGVycGEuY2hhdC5zdGF0ZS52MSJ9+/=="))
    #expect(resume.kind == .resume)
    #expect(text(resume) == #"{"type":"resume","state":"eyJmb3JtYXQiOiJzaGVycGEuY2hhdC5zdGF0ZS52MSJ9+/=="}"#)
}

/// The core writes no state whose resume passes one data frame (§7.11 "대화 상태"); the app sends
/// none either.
@Test func givesBackAStateUpToTheByteThatFillsOneFrame() throws {
    let frame = #"{"type":"resume","state":""}"#.utf8.count
    let largest = ChatState(base64: Data(repeating: UInt8(ascii: "A"), count: MuxLimits.data - frame))!
    #expect(try ChatRequest.resume(largest).message.count == 4 * 1_024 * 1_024)
    let over = ChatState(base64: Data(repeating: UInt8(ascii: "A"), count: MuxLimits.data - frame + 1))!
    #expect(throws: ChatRequestRefusal.stateTooLarge) { try ChatRequest.resume(over) }
}

@Test func stopsATurnWithOneFixedMessage() {
    #expect(ChatRequest.cancel.kind == .cancel)
    #expect(text(.cancel) == #"{"type":"cancel"}"#)
}

@Test func namesTheMessagesAnErrorCanAnswer() {
    #expect(ChatRequest.Kind.allCases.map(\.rawValue) == ["list_models", "resume", "turn", "cancel"])
}

/// The body of a turn holds the API key and the person's text. Neither may reach a log through a
/// print, an interpolation or a dump (ADR-0012 "코어로 넘기기").
@Test func showsNothingOfAMessageOrAStateWhenPrinted() throws {
    let request = try ChatRequest.turn(at: .anthropic, key: key, model: model, text: "비밀 약속")
    let kept = state("QUJDREVGRw==")
    var dumped = ""
    dump(request, to: &dumped)
    dump(kept, to: &dumped)
    let shown = [
        "\(request)", String(describing: request), String(reflecting: request), "\(kept)", String(reflecting: kept),
        "\([request])", "\(Optional(kept) as Any)", dumped,
    ]
    for line in shown {
        #expect(!line.contains("sk-test"))
        #expect(!line.contains("비밀"))
        #expect(!line.contains("QUJD"))
    }
    #expect("\(request)" == "ChatRequest(turn, \(request.message.count) bytes)")
    #expect("\(kept)" == "ChatState(12 bytes)")
}

@Test func keepsAStateOnlyWhenItIsBase64Text() {
    #expect(ChatState(base64: Data("QUJD+/8=".utf8))?.base64 == Data("QUJD+/8=".utf8))
    // It keeps its own bytes, counted from 0, whatever buffer they were a part of.
    let part = Data(#"{"state":"QUJD"}"#.utf8).dropFirst(10).dropLast(2)
    #expect(part.startIndex == 10)
    #expect(ChatState(base64: part)?.base64.startIndex == 0)
    #expect(ChatState(base64: part)?.base64 == Data("QUJD".utf8))
    for other in ["", "QU JD", "QUJD\n", "QUJD-_", "QUJD\"", "가"] {
        #expect(ChatState(base64: Data(other.utf8)) == nil)
    }
}

// MARK: what the core writes (contract §7.11, the lines of its "보기")

@Test(arguments: [
    (
        #"{"type":"models","models":["m-1","m-2"],"truncated":false}"#,
        ChatEvent.models([ChatModel("m-1")!, ChatModel("m-2")!], truncated: false)
    ),
    (#"{"type":"models","models":[],"truncated":true}"#, .models([], truncated: true)),
    (
        #"{"type":"error","in_reply_to":"list_models","code":"egress_denied","retryable":false,"status":null}"#,
        .failed(ChatFailure(inReplyTo: .listModels, code: .egressDenied, retryable: false))
    ),
    (
        #"{"type":"error","in_reply_to":null,"code":"invalid_message","retryable":false,"status":null}"#,
        .failed(ChatFailure(inReplyTo: nil, code: .invalidMessage, retryable: false))
    ),
    (
        #"{"type":"state","state":"eyJmb3JtYXQiOiJzaGVycGEuY2hhdC5zdGF0ZS52MSIs"}"#,
        .state(ChatState(base64: Data("eyJmb3JtYXQiOiJzaGVycGEuY2hhdC5zdGF0ZS52MSIs".utf8))!)
    ),
    (#"{"type":"delta","text":"안녕하세요. "}"#, .delta("안녕하세요. ")),
    (#"{"type":"delta","text":"a \"b\"\nc"}"#, .delta("a \"b\"\nc")),
    (
        #"{"type":"done","reason":"stop","input_tokens":812,"output_tokens":14,"resend":false}"#,
        .done(ChatDone(reason: .stop, inputTokens: 812, outputTokens: 14, resend: false))
    ),
    (
        #"{"type":"done","reason":"aborted","input_tokens":null,"output_tokens":null,"resend":true}"#,
        .done(ChatDone(reason: .aborted, resend: true))
    ),
    (
        #"{"type":"tool","call_id":1,"name":"event_list","status":"started","code":null,"operation_id":null}"#,
        .tool(ChatToolUpdate(call: 1, name: "event_list", status: .started))
    ),
    (
        #"{"type":"tool","call_id":2,"name":"event_delete","status":"declined","code":"confirmation.declined","operation_id":"op-1"}"#,
        .tool(
            ChatToolUpdate(
                call: 2, name: "event_delete", status: .declined, code: "confirmation.declined", operationID: "op-1"))
    ),
    (
        #"{"type":"tool","call_id":3,"name":null,"status":"failed","code":"chat.invalid_call","operation_id":null}"#,
        .tool(ChatToolUpdate(call: 3, name: nil, status: .failed, code: "chat.invalid_call"))
    ),
    (
        #"{"type":"error","in_reply_to":"turn","code":"invalid_message","retryable":false,"status":null,"resend":true}"#,
        .failed(ChatFailure(inReplyTo: .turn, code: .invalidMessage, retryable: false, resend: true))
    ),
    (
        #"{"type":"error","in_reply_to":"turn","code":"provider_auth","retryable":false,"status":401,"resend":true}"#,
        .failed(ChatFailure(inReplyTo: .turn, code: .providerAuth, retryable: false, status: 401, resend: true))
    ),
    (
        #"{"type":"error","in_reply_to":"turn","code":"provider_rate_limited","retryable":true,"status":429,"resend":false}"#,
        .failed(
            ChatFailure(inReplyTo: .turn, code: .providerRateLimited, retryable: true, status: 429, resend: false))
    ),
    (#"{"type":"resumed","resend":false}"#, .resumed(resend: false)),
    (
        #"{"type":"error","in_reply_to":"resume","code":"chat_state_invalid","retryable":false,"status":null}"#,
        .failed(ChatFailure(inReplyTo: .resume, code: .chatStateInvalid, retryable: false))
    ),
    (
        #"{"type":"error","in_reply_to":"cancel","code":"invalid_message","retryable":false,"status":null}"#,
        .failed(ChatFailure(inReplyTo: .cancel, code: .invalidMessage, retryable: false))
    ),
])
func readsWhatTheCoreWrites(line: String, event: ChatEvent) {
    #expect(ChatEvent(message: Data(line.utf8)) == event)
}

/// The words of the contract's tables, in its order. A word the core adds must be added here, and
/// the app cannot read a message that carries one it does not know.
@Test func knowsTheWordsOfTheContract() {
    #expect(
        ChatToolStatus.allCases.map(\.rawValue)
            == ["started", "succeeded", "failed", "partial", "uncertain", "declined", "withdrawn"])
    #expect(
        ChatDoneReason.allCases.map(\.rawValue)
            == ["stop", "length", "content-filter", "step-limit", "aborted", "other"])
    #expect(
        ChatErrorCode.allCases.map(\.rawValue) == [
            "invalid_message", "busy", "egress_denied", "network", "timeout", "provider_certificate", "provider_auth",
            "provider_rate_limited", "provider_unavailable", "provider_rejected", "provider_invalid_response",
            "conversation_limit", "chat_state_invalid", "chat_state_mismatch", "internal",
        ])
    for status in ChatToolStatus.allCases {
        let line =
            #"{"type":"tool","call_id":7,"name":"t","status":"\#(status.rawValue)","code":null,"operation_id":null}"#
        #expect(ChatEvent(message: Data(line.utf8)) == .tool(ChatToolUpdate(call: 7, name: "t", status: status)))
    }
    for reason in ChatDoneReason.allCases {
        let line = #"{"type":"done","reason":"\#(reason.rawValue)","input_tokens":1,"output_tokens":2,"resend":true}"#
        #expect(
            ChatEvent(message: Data(line.utf8))
                == .done(ChatDone(reason: reason, inputTokens: 1, outputTokens: 2, resend: true)))
    }
    for code in ChatErrorCode.allCases {
        let line =
            #"{"type":"error","in_reply_to":"turn","code":"\#(code.rawValue)","retryable":true,"status":null,"resend":false}"#
        #expect(
            ChatEvent(message: Data(line.utf8))
                == .failed(ChatFailure(inReplyTo: .turn, code: code, retryable: true, resend: false)))
    }
}

/// The app and the core ship in one bundle, so a message the app cannot read is a defect of one
/// of them. It reads none of it rather than a part.
@Test(arguments: [
    "", "not json", "[]", #""delta""#, "{}", #"{"type":"x"}"#, #"{"type":7}"#,
    // What the app sends is not what the core writes.
    #"{"type":"turn","provider":"anthropic","api_key":"k","model":"m"}"#, #"{"type":"cancel"}"#,
    #"{"type":"delta"}"#, #"{"type":"delta","text":1}"#, #"{"type":"delta","text":null}"#,
    #"{"type":"models","models":["m"]}"#, #"{"type":"models","models":"m","truncated":false}"#,
    #"{"type":"models","models":[""],"truncated":false}"#,
    #"{"type":"models","models":["a\u0000b"],"truncated":false}"#,
    #"{"type":"models","models":["m"],"truncated":0}"#,
    #"{"type":"resumed"}"#, #"{"type":"resumed","resend":1}"#, #"{"type":"resumed","resend":"false"}"#,
    #"{"type":"done","reason":"stopped","input_tokens":1,"output_tokens":1,"resend":false}"#,
    #"{"type":"done","reason":"stop","input_tokens":1,"output_tokens":1}"#,
    #"{"type":"done","reason":"stop","input_tokens":-1,"output_tokens":1,"resend":false}"#,
    #"{"type":"done","reason":"stop","input_tokens":1.5,"output_tokens":1,"resend":false}"#,
    #"{"type":"done","reason":"stop","input_tokens":"1","output_tokens":1,"resend":false}"#,
    #"{"type":"tool","call_id":0,"name":"t","status":"started","code":null,"operation_id":null}"#,
    #"{"type":"tool","call_id":"1","name":"t","status":"started","code":null,"operation_id":null}"#,
    #"{"type":"tool","name":"t","status":"started","code":null,"operation_id":null}"#,
    #"{"type":"tool","call_id":1,"name":"t","status":"running","code":null,"operation_id":null}"#,
    #"{"type":"tool","call_id":1,"name":7,"status":"started","code":null,"operation_id":null}"#,
    // Only the answer to a turn says whether the conversation can be sent again, and it always does.
    #"{"type":"error","in_reply_to":"turn","code":"busy","retryable":false,"status":null}"#,
    #"{"type":"error","in_reply_to":"list_models","code":"busy","retryable":false,"status":null,"resend":false}"#,
    #"{"type":"error","in_reply_to":null,"code":"invalid_message","retryable":false,"status":null,"resend":false}"#,
    #"{"type":"error","in_reply_to":"models","code":"busy","retryable":false,"status":null}"#,
    #"{"type":"error","in_reply_to":null,"code":"nope","retryable":false,"status":null}"#,
    #"{"type":"error","in_reply_to":null,"code":"busy","status":null}"#,
    #"{"type":"error","in_reply_to":null,"code":"busy","retryable":false,"status":"401"}"#,
    #"{"type":"state"}"#, #"{"type":"state","state":""}"#, #"{"type":"state","state":"not base64!"}"#,
    #"{"type":"state","state":"QUJD\n"}"#, #"{"type":"state","state":7}"#,
    #"{"type":"state","state":"QUJD"}{"type":"state","state":"QUJD"}"#,
])
func readsNothingOfAMessageTheCoreDoesNotWrite(line: String) {
    #expect(ChatEvent(message: Data(line.utf8)) == nil)
}

/// A state is read without a parser when it is written as the core writes it, and through the
/// parser otherwise. Both give the same state.
@Test func readsAStateTheSameWhateverWayItIsWritten() {
    let expected = ChatEvent.state(state("QUJD+/8="))
    for line in [
        #"{"type":"state","state":"QUJD+/8="}"#, #"{"state":"QUJD+/8=","type":"state"}"#,
        #"{ "type": "state", "state": "QUJD+/8=" }"#, #"{"type":"state","state":"QUJD+\/8="}"#,
        #"{"type":"state","state":"QUJD+/8=","later":true}"#, #"{"type":"state","state":"QUJD+/8="} "#,
    ] {
        #expect(ChatEvent(message: Data(line.utf8)) == expected)
    }
}

@Test func readsAStateThatFillsAFrame() throws {
    let frame = #"{"type":"state","state":""}"#.utf8.count
    let value = Data(repeating: UInt8(ascii: "A"), count: MuxLimits.data - frame)
    var message = Data(#"{"type":"state","state":""#.utf8)
    message.append(value)
    message.append(Data(#""}"#.utf8))
    #expect(message.count == MuxLimits.data)
    guard case let .state(read) = ChatEvent(message: message) else {
        Issue.record("not read as a state")
        return
    }
    #expect(read.base64 == value)
    // The core measures a state as the resume that gives it back, one byte longer (§7.11), so the
    // largest one it writes is a byte under this one, which fits a state and no resume.
    #expect(throws: ChatRequestRefusal.stateTooLarge) { try ChatRequest.resume(read) }
    #expect(try ChatRequest.resume(ChatState(base64: value.dropLast())!).message.count == MuxLimits.data)
}
