import Darwin
import Foundation
import SherpaAppConnection
import SherpaWorkerProtocol

// A stand-in for `sherpa-core app serve` that speaks the frames of contract §7 and §14,
// driven by MCP-shaped test messages from the relay and by the test messages of a chat channel
// (`handleChat`). With `chat` in its script a chat channel reads `sherpa.chat.v1` instead and
// answers each message as the script says (`handleScriptedChat`). It receives only the environment
// the app passes (§7.1), so it reads its script from $TMPDIR/fake-core.json and appends what
// it saw to $TMPDIR/fake-core.log for the test to read. Test program; never shipped.

let environment = ProcessInfo.processInfo.environment
let directory = environment["TMPDIR"] ?? "/nonexistent"
let logURL = URL(fileURLWithPath: directory).appendingPathComponent("fake-core.log")
let outputLock = NSLock()
let state = DispatchQueue(label: "fake-core.state")

func record(_ line: String) {
    outputLock.lock()
    defer { outputLock.unlock() }
    let data = Data((line + "\n").utf8)
    if let handle = FileHandle(forWritingAtPath: logURL.path) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        FileManager.default.createFile(atPath: logURL.path, contents: data)
    }
}

func emit(_ text: String) {
    outputLock.lock()
    defer { outputLock.unlock() }
    _ = Array((text + "\n").utf8).withUnsafeBytes { FileDescriptorIO.writeAll(STDOUT_FILENO, $0) }
}

func emit(channel: UInt64, type: String, json: String? = nil) {
    emit(json.map { "\(channel)\t\(type)\t\($0)" } ?? "\(channel)\t\(type)")
}

func encode(_ value: JSONValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: (try? encoder.encode(value)) ?? Data("null".utf8), as: UTF8.self)
}

let script: JSONObject =
    (try? JSONDecoder().decode(
        JSONObject.self,
        from: Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent("fake-core.json"))
    )) ?? [:]
let version = script["version"]?.string ?? "0.0.0"
let mode = script["mode"]?.string ?? "normal"

/// The signals this process inherited as ignored, and its blocked mask (contract §7.1).
func inheritedSignals() -> String {
    let watched: [(Int32, String)] = [(SIGHUP, "HUP"), (SIGINT, "INT"), (SIGPIPE, "PIPE"), (SIGTERM, "TERM")]
    let ignored = watched.filter { number, _ in
        var action = sigaction()
        sigaction(number, nil, &action)
        return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == 1  // SIG_IGN
    }.map(\.1)
    var mask = sigset_t()
    sigprocmask(SIG_BLOCK, nil, &mask)
    return
        "ignored=\(ignored.isEmpty ? "none" : ignored.joined(separator: ",")) blocked=\(mask == 0 ? "none" : String(mask))"
}

record(
    "spawn pid=\(getpid()) args=\(CommandLine.arguments.dropFirst().joined(separator: ",")) "
        + "env=\(environment.keys.sorted().joined(separator: ",")) path=\(environment["PATH"] ?? "") \(inheritedSignals())"
)

if mode == "exit-at-start" {
    exit(Int32(script["code"]?.integer ?? 3))
}

// Touched only on the `state` queue.
nonisolated(unsafe) var helloAnswered = false
nonisolated(unsafe) var openChannels: Set<UInt64> = []
nonisolated(unsafe) var chatChannels: Set<UInt64> = []
/// What a chat channel still writes when the app closes it, as frames that crossed the close:
/// `data` bodies, then a `close` of its own when the test names its reason.
nonisolated(unsafe) var afterClose: [UInt64: (messages: [JSONValue], close: String?)] = [:]
nonisolated(unsafe) var nextRequest: UInt64 = 1
nonisolated(unsafe) var waitingResponses: [UInt64: (channel: UInt64, id: JSONValue)] = [:]
nonisolated(unsafe) var waitingConfirmations: [UInt64: (channel: UInt64, id: JSONValue)] = [:]
/// The scripted chat: how many turns have begun, the turn that runs on each channel, and the
/// confirmation such a turn waits for, with the step that asked and the steps after it.
nonisolated(unsafe) var chatTurns = 0
nonisolated(unsafe) var chatRunCount = 0
nonisolated(unsafe) var chatRuns: [UInt64: Int] = [:]
nonisolated(unsafe) var chatConfirmations: [UInt64: (channel: UInt64, run: Int, step: JSONObject, rest: [JSONValue])] =
    [:]

func result(_ channel: UInt64, _ id: JSONValue, _ value: JSONValue) {
    emit(channel: channel, type: "data", json: encode(["jsonrpc": "2.0", "id": id, "result": value]))
}

func handleMessage(_ channel: UInt64, _ body: Data) {
    guard let message = try? JSONDecoder().decode(JSONObject.self, from: body) else {
        record("data \(channel) not-json")
        emit(
            channel: channel, type: "data",
            json: #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#)
        return
    }
    let id = message["id"] ?? .null
    let params = message["params"]?.object ?? [:]
    let method = message["method"]?.string ?? ""
    record("data \(channel) method=\(method) bytes=\(body.count)")
    switch method {
    case "echo":
        result(channel, id, ["channel": .integer(Int64(channel)), "pid": .integer(Int64(getpid()))])
    case "worker":
        askWorker(channel, id: id, worker: params["worker"] ?? "planner", request: params["request"] ?? [:])
    case "confirm":
        askConfirmation(channel, id: id, params: params, client: "fake")
    case "flood":
        let frames = params["frames"]?.integer ?? 1
        let bytes = params["bytes"]?.integer ?? 1_024
        let filler = String(repeating: "x", count: bytes)
        for index in 0..<frames {
            emit(
                channel: channel, type: "data",
                json: #"{"jsonrpc":"2.0","method":"flood","params":{"index":\#(index),"fill":"\#(filler)"}}"#)
        }
        record("flood \(channel) done")
    case "close":
        openChannels.remove(channel)
        emit(channel: channel, type: "close", json: #"{"reason":"server_closed"}"#)
    case "exit":
        record("exit \(params["code"]?.integer ?? 1)")
        exit(Int32(params["code"]?.integer ?? 1))
    case "violate":
        emit("1\tDATA\t{}")
    case "fatal":
        emit(channel: 0, type: "fatal", json: #"{"code":"mux.frame_invalid"}"#)
        exit(65)
    default:
        emit(
            channel: channel, type: "data",
            json: encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]))
    }
}

/// A work request on channel 0 (contract §8). Its answer goes to `channel` as the result of `id`.
func askWorker(_ channel: UInt64, id: JSONValue, worker: JSONValue, request: JSONValue) {
    let requestID = nextRequest
    nextRequest += 1
    waitingResponses[requestID] = (channel, id)
    emit(
        channel: 0, type: "request",
        json: #"{"id":\#(requestID),"worker":\#(encode(worker)),"request":\#(encode(request))}"#)
}

/// A confirmation request on channel 0 for a call of `channel` (contract §9). `client` is what
/// the core passes on: an MCP client's own word, or `sherpa-chat` for a chat.
func askConfirmation(_ channel: UInt64, id: JSONValue, params: JSONObject, client: String) {
    let requestID = sendConfirmation(channel, params: params, client: client)
    waitingConfirmations[requestID] = (channel, id)
    if let after = params["withdraw_after_ms"]?.integer {
        state.asyncAfter(deadline: .now() + .milliseconds(after)) {
            guard let waiting = waitingConfirmations.removeValue(forKey: requestID) else { return }
            emit(channel: 0, type: "withdraw", json: #"{"id":\#(requestID)}"#)
            record("withdraw \(requestID)")
            result(waiting.channel, waiting.id, ["decision": "withdrawn"])
        }
    }
}

/// Writes the `confirm` frame and returns its id. Who waits for the answer is the caller's to keep.
func sendConfirmation(_ channel: UInt64, params: JSONObject, client: String) -> UInt64 {
    let requestID = nextRequest
    nextRequest += 1
    let lines = params["lines"] ?? [["label": "Reminder", "value": "test"]]
    let title = params["title"] ?? "Delete a reminder"
    // The channel of the call; `channel` names another or no number at all, as a core that got it
    // wrong.
    let asking = params["channel"] ?? .integer(Int64(channel))
    let frame =
        #"{"id":\#(requestID),"tool":"reminder_delete","operation_id":"op-test","channel":\#(encode(asking)),"client":{"name":\#(encode(.string(client))),"version":"0"},"title":\#(encode(title)),"lines":\#(encode(lines)),"timeout_ms":30000}"#
    // `delay_ms`: the request goes out later, as one whose preview read was slow.
    if let delay = params["delay_ms"]?.integer {
        state.asyncAfter(deadline: .now() + .milliseconds(delay)) {
            record("confirm \(requestID) sent")
            emit(channel: 0, type: "confirm", json: frame)
        }
    } else {
        emit(channel: 0, type: "confirm", json: frame)
    }
    return requestID
}

/// The test messages of a chat channel. They are not `sherpa.chat.v1`: the app's server passes
/// a chat's bodies on unread, so a test says what the core should write.
func handleChat(_ channel: UInt64, _ body: Data) {
    guard let message = try? JSONDecoder().decode(JSONObject.self, from: body), let type = message["type"]?.string
    else {
        record("chat \(channel) not-json bytes=\(body.count)")
        return
    }
    record("chat \(channel) type=\(type) bytes=\(body.count)")
    if let chat = script["chat"]?.object {
        handleScriptedChat(channel, chat, type)
        return
    }
    switch type {
    case "echo":
        emit(
            channel: channel, type: "data",
            json: encode(["type": "echo", "channel": .integer(Int64(channel)), "pid": .integer(Int64(getpid()))]))
    case "say":
        // Each of `messages` as one `data`, then the work request of `then_worker`, back to back.
        for said in message["messages"]?.array ?? [] {
            emit(channel: channel, type: "data", json: encode(said))
        }
        if let request = message["then_worker"] {
            askWorker(channel, id: .null, worker: "planner", request: request)
        }
    case "after_close":
        afterClose[channel] = (message["messages"]?.array ?? [], message["then_close"]?.string)
    case "confirm":
        askConfirmation(channel, id: .null, params: message, client: "sherpa-chat")
    case "close":
        chatChannels.remove(channel)
        emit(channel: channel, type: "close", json: encode(["reason": message["reason"] ?? "server_closed"]))
    case "exit":
        record("exit \(message["code"]?.integer ?? 1)")
        exit(Int32(message["code"]?.integer ?? 1))
    default:
        emit(
            channel: channel, type: "data",
            json: #"{"type":"error","in_reply_to":null,"code":"invalid_message","retryable":false,"status":null}"#)
    }
}

/// A chat channel that speaks `sherpa.chat.v1` as the script's `chat` says, so that the app's chat
/// session and its window run whole turns with no provider:
///
/// - `list_models` is answered with `models`, and `resume` with `resumed` and `resend`.
/// - Each `turn` runs the next list of `turns`, the last one again once they are used up. A step is
///   `{"say": <message>}`, `{"wait_ms": N}`, `{"answer": <text>, "chunk": N, "every_ms": N}` (the
///   text as `delta` messages of N characters), or `{"confirm": {…}, "approved": [steps],
///   "declined": [steps], "unavailable": [steps]}`, which asks for a confirmation of that chat's call
///   (contract §9) and goes on with the steps of the answer it gets.
/// - `cancel` ends the turn that runs with `done` `aborted` and takes its confirmation back.
func handleScriptedChat(_ channel: UInt64, _ chat: JSONObject, _ type: String) {
    func say(_ message: JSONValue) { emit(channel: channel, type: "data", json: encode(message)) }
    switch type {
    case "list_models":
        say(["type": "models", "models": chat["models"] ?? [], "truncated": false])
    case "resume":
        say(["type": "resumed", "resend": chat["resend"] ?? false])
    case "turn":
        let turns = chat["turns"]?.array ?? []
        guard !turns.isEmpty, chatRuns[channel] == nil else {
            say([
                "type": "error", "in_reply_to": "turn", "code": turns.isEmpty ? "internal" : "busy",
                "retryable": false, "status": .null, "resend": false,
            ])
            return
        }
        let steps = turns[min(chatTurns, turns.count - 1)].array ?? []
        chatTurns += 1
        chatRunCount += 1
        chatRuns[channel] = chatRunCount
        runChatSteps(steps, on: channel, as: chatRunCount)
    case "cancel":
        guard chatRuns.removeValue(forKey: channel) != nil else { return }
        withdrawChatConfirmations(of: channel)
        say(["type": "done", "reason": "aborted", "input_tokens": .null, "output_tokens": .null, "resend": true])
    default:
        say(["type": "error", "in_reply_to": .null, "code": "invalid_message", "retryable": false, "status": .null])
    }
}

/// Runs the steps of a scripted turn until one waits, and no further once the turn is no longer
/// the one that runs on its channel.
func runChatSteps(_ steps: [JSONValue], on channel: UInt64, as run: Int) {
    var steps = steps[...]
    while chatRuns[channel] == run, let step = steps.popFirst()?.object {
        if let message = step["say"] {
            emit(channel: channel, type: "data", json: encode(message))
        } else if let wait = step["wait_ms"]?.integer {
            let rest = Array(steps)
            state.asyncAfter(deadline: .now() + .milliseconds(wait)) { runChatSteps(rest, on: channel, as: run) }
            return
        } else if let text = step["answer"]?.string {
            let size = max(1, step["chunk"]?.integer ?? 24)
            let pause = step["every_ms"]?.integer ?? 0
            var pieces: [JSONValue] = []
            var left = Substring(text)
            while !left.isEmpty {
                pieces.append(["say": ["type": "delta", "text": .string(String(left.prefix(size)))]])
                left = left.dropFirst(size)
                if pause > 0, !left.isEmpty { pieces.append(["wait_ms": .integer(Int64(pause))]) }
            }
            steps = (pieces + steps)[...]
        } else if let confirm = step["confirm"]?.object {
            let requestID = sendConfirmation(channel, params: confirm, client: "sherpa-chat")
            chatConfirmations[requestID] = (channel, run, step, Array(steps))
            return
        }
    }
    if chatRuns[channel] == run, steps.isEmpty { chatRuns[channel] = nil }
}

/// Takes back the confirmations a channel's turn waits for, as the core does when that turn is
/// cancelled or its channel closes (contract §9).
func withdrawChatConfirmations(of channel: UInt64) {
    for (requestID, waiting) in chatConfirmations where waiting.channel == channel {
        chatConfirmations[requestID] = nil
        emit(channel: 0, type: "withdraw", json: #"{"id":\#(requestID)}"#)
        record("withdraw \(requestID)")
    }
}

func violation(_ code: String) -> Never {
    record("violation \(code)")
    emit(channel: 0, type: "fatal", json: #"{"code":"\#(code)"}"#)
    exit(65)
}

func handle(_ frame: MuxFrame) {
    guard helloAnswered || (frame.channel == 0 && frame.type == "hello") else { violation("mux.unexpected_frame") }
    let body = frame.body.flatMap { try? JSONDecoder().decode(JSONObject.self, from: $0) }
    switch (frame.channel, frame.type) {
    case (0, "hello"):
        guard !helloAnswered else { violation("mux.unexpected_frame") }
        guard body?["mux"] == .integer(MuxFrame.muxVersion) else { violation("mux.version_unsupported") }
        helloAnswered = true
        let workers = body?["workers"]?.array?.compactMap(\.string).joined(separator: ",") ?? ""
        record("app-hello mux=\(MuxFrame.muxVersion) version=\(body?["version"]?.string ?? "") workers=\(workers)")
    case (0, "response"):
        guard let body, case let .integer(id)? = body["id"] else { violation("mux.frame_invalid") }
        let kind = body["response"] != nil ? "response" : "report"
        record("response \(id) \(kind)")
        if let waiting = waitingResponses.removeValue(forKey: UInt64(id)) {
            result(waiting.channel, waiting.id, [kind: body[kind] ?? .null])
        }
    case (0, "confirmation"):
        guard let body, case let .integer(id)? = body["id"], let decision = body["decision"]?.string else {
            violation("mux.frame_invalid")
        }
        if let waiting = waitingConfirmations.removeValue(forKey: UInt64(id)) {
            record("confirmation \(id) \(decision)")
            result(waiting.channel, waiting.id, ["decision": .string(decision)])
        } else if let waiting = chatConfirmations.removeValue(forKey: UInt64(id)) {
            record("confirmation \(id) \(decision)")
            runChatSteps((waiting.step[decision]?.array ?? []) + waiting.rest, on: waiting.channel, as: waiting.run)
        } else {
            record("confirmation-late \(id) \(decision)")
        }
    case (let channel, "open"):
        // {"kind":"<word>"} since Mux 2 (contract §7.3). As the core, this fake serves `mcp` and
        // `chat` (§7.11), as many chats as `chat_limit` in the script says (four without it), and
        // closes any other kind.
        guard let body, Set(body.keys) == ["kind"], case let .string(kind)? = body["kind"], isKindWord(kind) else {
            violation("mux.frame_invalid")
        }
        guard !openChannels.contains(channel), !chatChannels.contains(channel) else {
            violation("mux.unexpected_frame")
        }
        switch kind {
        case MuxChannelKind.mcp.rawValue:
            openChannels.insert(channel)
        case MuxChannelKind.chat.rawValue:
            guard chatChannels.count < script["chat_limit"]?.integer ?? 4 else {
                record("open \(channel) kind=\(kind) refused")
                emit(channel: channel, type: "close", json: #"{"reason":"chat_limit"}"#)
                return
            }
            chatChannels.insert(channel)
        default:
            record("open \(channel) kind=\(kind) refused")
            emit(channel: channel, type: "close", json: #"{"reason":"unsupported_kind"}"#)
            return
        }
        record("open \(channel) kind=\(kind)")
    case (let channel, "data"):
        guard let data = frame.body, openChannels.contains(channel) || chatChannels.contains(channel) else {
            record("data \(channel) dropped")
            return
        }
        if chatChannels.contains(channel) {
            handleChat(channel, data)
        } else {
            handleMessage(channel, data)
        }
    case (let channel, "close"):
        openChannels.remove(channel)
        chatChannels.remove(channel)
        if chatRuns.removeValue(forKey: channel) != nil { withdrawChatConfirmations(of: channel) }
        record("close \(channel) reason=\(body?["reason"]?.string ?? "none")")
        // What the core had written before it read the close (contract §7.3).
        if let late = afterClose.removeValue(forKey: channel) {
            for message in late.messages { emit(channel: channel, type: "data", json: encode(message)) }
            if let reason = late.close {
                emit(channel: channel, type: "close", json: encode(["reason": .string(reason)]))
            }
        }
    default:
        violation("mux.unexpected_frame")
    }
}

/// A channel kind: a word of the frame type grammar (contract §7.2, §7.3).
func isKindWord(_ kind: String) -> Bool {
    (1...16).contains(kind.utf8.count) && kind.utf8.allSatisfy { (0x61...0x7a).contains($0) || $0 == 0x2d }
}

/// `bad-version`: another version. `mux` in the script: this version under that mux, as a core built
/// before the app's mux.
func sendHello() {
    let announced = mode == "bad-version" ? "9.9.9" : version
    let mux = script["mux"]?.integer.map(Int64.init) ?? MuxFrame.muxVersion
    emit(channel: 0, type: "hello", json: #"{"mux":\#(mux),"version":"\#(announced)"}"#)
}

switch mode {
case "no-hello":
    break
case "hello-delay":
    let delay = script["delay_ms"]?.integer ?? 1_000
    state.asyncAfter(deadline: .now() + .milliseconds(delay)) { sendHello() }
default:
    state.sync { sendHello() }
}

Thread.detachNewThread {
    var reader = MuxFrameReader(direction: .appToCore)
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while true {
        let result = buffer.withUnsafeMutableBytes { FileDescriptorIO.read(STDIN_FILENO, into: $0) }
        guard case let .bytes(count) = result else { break }
        do throws(MuxViolation) {
            let frames = try reader.consume(Data(buffer[0..<count]))
            state.sync { frames.forEach(handle) }
        } catch {
            state.sync { violation(error.code) }
        }
    }
    state.sync {
        record("stdin-eof")
        exit(0)
    }
}
dispatchMain()
