import Foundation
import Testing

private let environment = ProcessInfo.processInfo.environment
private let coreBinary = environment["SHERPA_INTEGRATION_CORE"]

// The gate invokes this test after building the genuine core.
@Test(.enabled(if: coreBinary != nil))
func servesThreeConcurrentMCPClientsThroughTheBuiltCore() async throws {
    let binary = try #require(coreBinary)
    let version = try #require(environment["SHERPA_INTEGRATION_VERSION"])
    let rig = try Rig()
    defer { rig.tearDown() }
    let core = rig.root + "/sherpa-core"
    try FileManager.default.copyItem(atPath: binary, toPath: core)
    try #require(
        runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", Program.core.identifier, core]) == 0)
    let host = try await rig.startHost(core: core, version: version)
    let relays = try (0..<3).map { _ in try rig.startRelay() }

    let operations = try await withThrowingTaskGroup(of: String.self, returning: Set<String>.self) { clients in
        for (index, relay) in relays.enumerated() {
            clients.addTask {
                let id = index * 3 + 1
                let discover = try await request(relay, id: id, method: "server/discover")
                #expect((discover["supportedVersions"] as? [String])?.contains("2026-07-28") == true)
                let list = try await request(relay, id: id + 1, method: "tools/list")
                let tools = try #require(list["tools"] as? [[String: Any]])
                #expect(tools.contains { $0["name"] as? String == "reminder_authorization_status" })
                let call = try await request(
                    relay, id: id + 2, method: "tools/call",
                    fields: #","name":"reminder_authorization_status","arguments":{}"#)
                #expect(call["isError"] as? Bool == false)
                let content = try #require(call["structuredContent"] as? [String: Any])
                #expect(content["capability"] as? String == "reminder.authorization.status")
                #expect(content["status"] as? String == "succeeded")
                return try #require(content["operation_id"] as? String)
            }
        }
        var operations: Set<String> = []
        for try await operation in clients { operations.insert(operation) }
        return operations
    }
    #expect(operations.count == relays.count)
    #expect(await host.waitForError("core=ready sessions=3"))
    for relay in relays { try relay.closeInput() }
    for relay in relays { #expect(await relay.exitStatus() == 0) }
}

// The gate invokes this test too. No provider is asked: each answer here comes from the core
// before any request (contract §7.11).
@Test(.enabled(if: coreBinary != nil))
func servesChatChannelsThroughTheBuiltCore() async throws {
    let binary = try #require(coreBinary)
    let version = try #require(environment["SHERPA_INTEGRATION_VERSION"])
    let rig = try Rig()
    defer { rig.tearDown() }
    let core = rig.root + "/sherpa-core"
    try FileManager.default.copyItem(atPath: binary, toPath: core)
    try #require(
        runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", Program.core.identifier, core]) == 0)
    // MCP is off: a chat does not depend on the switch.
    let host = try await rig.startHost(mcp: false, core: core, version: version)
    try #require(await host.waitForError("[app:core:hello] status=ready"))

    func open(_ channel: Int) async throws {
        try host.send("chat open")
        try #require(await host.waitForError("[testhost:chat:open] channel=\(channel)"))
    }
    func answer(to message: String, on channel: Int, _ fields: String) async throws {
        try host.send("chat send \(channel) \(message)")
        #expect(await host.waitForError("[testhost:chat:received] channel=\(channel) \(fields)"))
    }

    try await open(1)
    try await answer(
        to: #"{"type":"list_models","provider":"openai-compatible","base_url":"http://127.0.0.1:9/v1"}"#, on: 1,
        "type=error in_reply_to=list_models code=egress_denied")
    try await answer(to: #"{"type":"x"}"#, on: 1, "type=error code=invalid_message")
    try await answer(
        to: #"{"type":"resume","state":"eyJmb3JtYXQi"}"#, on: 1,
        "type=error in_reply_to=resume code=chat_state_invalid")
    try await answer(
        to: #"{"type":"turn","provider":"anthropic","api_key":"k","model":"m"}"#, on: 1,
        "type=error in_reply_to=turn code=invalid_message")

    // The core serves four chats and closes a fifth (§7.11). One the app closed leaves its place.
    for channel in 2...4 { try await open(channel) }
    try await open(5)
    #expect(await host.waitForError("[testhost:chat:ended] channel=5 end=closed_by_core reason=chat_limit"))
    try host.send("chat close 1")
    try await open(6)
    try await answer(to: #"{"type":"x"}"#, on: 6, "type=error code=invalid_message")
    #expect(host.errorLines(containing: "[testhost:chat:ended] channel=6").isEmpty)
    #expect(host.errorLines(containing: "[app:core:exit]").isEmpty)
}

// The gate invokes this test too. No provider is asked: the chat's server is a loopback port
// where nothing listens, so each request ends where it starts.
@Test(.enabled(if: coreBinary != nil))
func runsAChatSessionThroughTheBuiltCore() async throws {
    let binary = try #require(coreBinary)
    let version = try #require(environment["SHERPA_INTEGRATION_VERSION"])
    let rig = try Rig()
    defer { rig.tearDown() }
    let core = rig.root + "/sherpa-core"
    try FileManager.default.copyItem(atPath: binary, toPath: core)
    try #require(
        runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", Program.core.identifier, core]) == 0)
    let host = try await rig.startHost(["--chats", rig.root + "/chats"], mcp: false, core: core, version: version)
    try #require(await host.waitForError("[app:core:hello] status=ready"))

    func shows(_ chat: Int, _ fields: String, within timeout: Duration = .seconds(10)) async -> Bool {
        await host.waitForError("[testhost:session:change] chat=\(chat) \(fields)", within: timeout)
    }

    // A new chat: the core's first state keeps the person's text, and the chat's file is
    // written, before the request goes.
    try host.send("session new https://127.0.0.1:1/v1 no-such-model")
    try #require(await host.waitForError("[testhost:session:new] chat=1 kept=0 last=none turn=none"))
    try host.send("session send 1 안녕")
    try #require(await shows(1, "kept=1 last=person turn=running connected=true"))
    #expect(!host.errorLines(containing: "[app:history:save] bytes=").isEmpty)
    // The person stops the turn while the core still tries: the conversation can be sent again.
    try host.send("session cancel 1")
    #expect(
        await shows(1, "kept=2 last=done_aborted turn=none connected=true resend=true stop=none notice=none saved=true")
    )

    // The chat is closed and read again from its file. The core takes its state back on a new
    // channel and says, as the first channel did, that the conversation can be sent again.
    try host.send("session close 1")
    try host.send("session reopen 1")
    try #require(await host.waitForError("[testhost:session:reopen] chat=2 kept=2 last=done_aborted turn=none"))
    try host.send("session connect 2")
    #expect(await host.waitForError("[app:chat:resume] channel=2 success resend=true"))
    #expect(await shows(2, "kept=2 last=done_aborted turn=none connected=true resend=true"))

    // Sent again, the turn runs in place of the end it tries again, and ends as the provider's
    // failure once the core has given up on the server.
    try host.send("session resend 2")
    try #require(await shows(2, "kept=2 last=done_aborted turn=running connected=true resend=false"))
    #expect(
        await shows(
            2, "kept=2 last=failed_network turn=none connected=true resend=true stop=none notice=failed_network",
            within: .seconds(60)))
    #expect(host.errorLines(containing: "[app:chat:protocol]").isEmpty)
    #expect(host.errorLines(containing: "[app:core:exit]").isEmpty)
    // Nothing of the chat is in the log of either program.
    #expect(!host.errorText.contains("안녕"))
}

private func request(_ relay: Child, id: Int, method: String, fields: String = "") async throws -> [String: Any] {
    let envelope =
        #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
    try relay.send(MCP.call(id, method, "{\(envelope)\(fields)}"))
    let reply = try #require(MCP.object(await relay.line()))
    #expect(reply["id"] as? Int == id)
    #expect(reply["error"] == nil)
    return try #require(reply["result"] as? [String: Any])
}
