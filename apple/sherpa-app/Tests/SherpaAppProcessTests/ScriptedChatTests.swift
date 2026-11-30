import Foundation
import Testing

// Whole turns of a chat through the app's server and its chat session (contract §7.11), with the
// DEBUG test host and the fake core. With `chat` in its script the fake core reads
// `sherpa.chat.v1` on a chat channel and answers as the script says, so a turn here ends with its
// answer, which the built core can only do with a provider (§13.3).

private let stateA = "c3RhdGUtQQ=="
private let stateB = "c3RhdGUtQg=="
private let stateC = "c3RhdGUtQw=="

private func say(_ message: String) -> String { #"{"say":\#(message)}"# }

private func state(_ value: String) -> String { say(#"{"type":"state","state":"\#(value)"}"#) }

private func tool(_ status: String) -> String {
    say(#"{"type":"tool","call_id":1,"name":"reminder_delete","status":"\#(status)"}"#)
}

private let done = say(#"{"type":"done","reason":"stop","input_tokens":120,"output_tokens":30,"resend":false}"#)

/// The first turn answers and ends. The second calls a tool that asks the person, and its end
/// depends on the answer. The third writes and then waits, for the person to stop it.
private let script = """
    {"version":"0.9.0","chat":{"models":["model-a","model-b"],"turns":[
      [\(state(stateA)),{"answer":"안녕하세요. **Sherpa** 입니다.","chunk":4},\(state(stateB)),\(done)],
      [\(state(stateB)),\(tool("started")),
       {"confirm":{"title":"Delete a reminder"},
        "approved":[\(tool("succeeded")),\(state(stateC)),{"answer":"지웠습니다."},\(state(stateC)),\(done)],
        "declined":[\(tool("declined")),\(state(stateC)),{"answer":"지우지 않았습니다."},\(state(stateC)),\(done)]}],
      [\(state(stateC)),{"answer":"쓰는 중"},{"wait_ms":60000},\(done)]
    ]}}
    """

@Suite struct ScriptedChatTests {
    @Test func runsWholeTurnsOfAChatThroughTheServerAndTheSession() async throws {
        let rig = try Rig(core: script)
        defer { rig.tearDown() }
        // MCP is off for the whole test: a chat's confirmation is asked all the same (§9).
        let host = try await rig.startHost(["--chats", rig.root + "/chats", "--confirm", "approved"], mcp: false)
        try #require(await host.waitForError("[app:core:hello] status=ready"))

        func shows(_ chat: Int, _ fields: String) async -> Bool {
            await host.waitForError("[testhost:session:change] chat=\(chat) \(fields)")
        }

        // A turn that ends with its answer: the person's text and the answer are kept, nothing
        // is left to send again, and the chat's file is written.
        try host.send("session new https://models.example/v1 model-a")
        try #require(await host.waitForError("[testhost:session:new] chat=1 kept=0 last=none turn=none"))
        try host.send("session send 1 안녕")
        #expect(
            await shows(1, "kept=2 last=answer turn=none connected=true resend=false stop=none notice=none saved=true"))
        #expect(rig.coreLog.contains { $0.hasPrefix("chat 1 type=turn") })
        #expect(!host.errorLines(containing: "[app:history:save] bytes=").isEmpty)

        // A turn whose tool asks the person: the window's answer decides how the call ends, and the
        // line of the call is kept between the person's text and the answer.
        try host.send("session send 1 지워 줘")
        #expect(await rig.waitForCoreLog { $0.contains("confirmation 1 approved") })
        #expect(await shows(1, "kept=5 last=answer turn=none connected=true resend=false"))

        // A turn the person stops: what the model wrote so far is dropped with a mark, and the
        // conversation can be sent again.
        try host.send("session send 1 계속")
        #expect(await shows(1, "kept=6 last=person turn=running"))
        try host.send("session cancel 1")
        #expect(await shows(1, "kept=7 last=done_aborted turn=none connected=true resend=true"))

        // Closed and read again from its file, the chat continues on a new channel.
        try host.send("session close 1")
        try host.send("session reopen 1")
        try #require(await host.waitForError("[testhost:session:reopen] chat=2 kept=7 last=done_aborted turn=none"))
        try host.send("session connect 2")
        #expect(await host.waitForError("[app:chat:resume] channel=2 success resend=false"))
        #expect(host.errorLines(containing: "[app:chat:protocol]").isEmpty)
        // Nothing of the chat is in the app's log.
        #expect(!host.errorText.contains("안녕"))
        #expect(!host.errorText.contains("Sherpa** 입니다"))
    }
}
