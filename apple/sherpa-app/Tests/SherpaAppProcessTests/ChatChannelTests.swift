import Darwin
import Foundation
import Testing

// The chat channels of the app's server (contract §7.11) with the DEBUG test host and the fake
// core. The host's `chat open`, `chat send N <message>`, `chat close N` and `chat refuse N`
// stand for the app's chat, and the receiver of each channel logs what it hears. The fake core
// reads test messages on a chat channel, not `sherpa.chat.v1`: the server passes a chat's
// bodies on unread.

private let echo = #"{"type":"echo"}"#

extension Child {
    /// Opens a chat once the core is ready and expects it on `channel`.
    fileprivate func openChat(expecting channel: Int) async throws {
        try #require(await waitForError("[app:core:hello] status=ready"))
        try send("chat open")
        try #require(await waitForError("[testhost:chat:open] channel=\(channel)"))
    }

    fileprivate func say(_ message: String, on channel: Int) throws {
        try send("chat send \(channel) \(message)")
    }
}

@Suite struct ChatChannelTests {
    @Test func opensAChatOnTheNextNumberOfTheCounterTheRelaysShare() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        let relay = try rig.startRelay()
        #expect(try await relay.echo()?.channel == 1)

        try await host.openChat(expecting: 2)
        #expect(await host.waitForError("[app:chat:open] channel=2 kind=chat"))
        #expect(await rig.waitForCoreLog { $0.contains("open 2 kind=chat") })
        let next = try rig.startRelay()
        #expect(try await next.echo()?.channel == 3)

        // A body each way.
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:send] channel=2 outcome=sent bytes=\(echo.utf8.count)"))
        #expect(await host.waitForError("[testhost:chat:received] channel=2 type=echo"))
        #expect(rig.coreLog.contains("chat 2 type=echo bytes=\(echo.utf8.count)"))

        // The app closes it: the core hears a close without a reason, and the relays stay.
        try host.send("chat close 2")
        #expect(await rig.waitForCoreLog { $0.contains("close 2 reason=none") })
        #expect(await host.waitForError("[app:chat:close] channel=2 by=app"))
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:send] channel=2 outcome=closed"))
        #expect(host.errorLines(containing: "[testhost:chat:ended]").isEmpty)
        #expect(try await relay.echo(2)?.channel == 1)
    }

    @Test func opensNoChatWhileNoCoreIsReady() async throws {
        let rig = try Rig(core: #"{"version":"0.9.0","mode":"no-hello"}"#)
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        try host.send("chat open")
        #expect(await host.waitForError("[testhost:chat:open] status=failed reason=core_not_ready"))
        #expect(rig.coreLog.contains { $0.hasPrefix("open ") } == false)
    }

    @Test func tellsAChatThatTheCoreClosedItsChannel() async throws {
        let rig = try Rig(core: #"{"version":"0.9.0","chat_limit":1}"#)
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        try await host.openChat(expecting: 1)
        try await host.openChat(expecting: 2)
        #expect(await host.waitForError("[testhost:chat:ended] channel=2 end=closed_by_core reason=chat_limit"))
        #expect(await host.waitForError("[app:chat:close] channel=2 by=core reason=chat_limit"))
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:send] channel=2 outcome=closed"))

        // The chat that was open goes on.
        try host.say(echo, on: 1)
        #expect(await host.waitForError("[testhost:chat:received] channel=1 type=echo"))
        #expect(host.errorLines(containing: "[testhost:chat:ended] channel=1").isEmpty)
    }

    @Test func keepsAStateBeforeItRunsTheWorkRequestThatFollows() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        // Half a second for the state to reach the disk: without the order of contract §7.11 the
        // request, which the core writes right behind the state, would start within that time.
        let host = try await rig.startHost(["--chat-state-delay", "0.5"])
        try await host.openChat(expecting: 1)
        try host.say(
            #"{"type":"say","messages":[{"type":"state","state":"QQ=="}],"then_worker":\#(plannerCapabilitiesRequest)}"#,
            on: 1)
        #expect(await host.waitForError("[app:worker:finish] id=1", within: .seconds(30)))
        let lines = host.errorText.split(separator: "\n").map(String.init)
        let kept = try #require(lines.firstIndex { $0.contains("[testhost:chat:state] channel=1 status=kept") })
        let started = try #require(lines.firstIndex { $0.contains("[app:worker:start] id=1") })
        #expect(kept < started)
        #expect(await rig.waitForCoreLog { $0.contains("response 1 response") })
    }

    @Test func handsOverWhatCrossedTheAppsCloseOfAChat() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        try await host.openChat(expecting: 1)
        // What the core had written when it read the close (contract §7.3): two bodies, and a
        // close of its own for that channel.
        let script =
            #"{"type":"after_close","messages":[{"type":"state","state":"QQ=="},{"type":"delta","text":"x"}],"#
            + #""then_close":"chat_limit"}"#
        try host.say(script, on: 1)
        #expect(await rig.waitForCoreLog { $0.contains { $0.hasPrefix("chat 1 type=after_close") } })
        try host.send("chat close 1")
        #expect(await host.waitForError("[testhost:chat:late] channel=1 type=state"))
        #expect(await host.waitForError("[testhost:chat:late] channel=1 type=delta"))

        // The core's close of a channel the app closed is dropped. The core goes on, and the
        // answer below comes after that close in what the core wrote.
        try await host.openChat(expecting: 2)
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:received] channel=2 type=echo"))
        #expect(host.errorLines(containing: "[testhost:chat:received] channel=1").isEmpty)
        #expect(host.errorLines(containing: "[testhost:chat:state]").isEmpty)
        #expect(host.errorLines(containing: "[testhost:chat:ended]").isEmpty)
        #expect(rig.coreSpawns == 1)
    }

    @Test func closesOnlyTheChatWhoseReceiverRefusesAMessage() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        let relay = try rig.startRelay()
        #expect(try await relay.echo()?.channel == 1)
        try await host.openChat(expecting: 2)
        try await host.openChat(expecting: 3)

        try host.send("chat refuse 2")
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:received] channel=2 status=refused"))
        #expect(await host.waitForError("[testhost:chat:ended] channel=2 end=slow_consumer"))
        #expect(await host.waitForError("[app:chat:close] channel=2 by=app reason=slow_consumer"))
        #expect(await rig.waitForCoreLog { $0.contains("close 2 reason=slow_consumer") })
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:send] channel=2 outcome=closed"))

        // The other chat and the relay go on with the same core.
        try host.say(echo, on: 3)
        #expect(await host.waitForError("[testhost:chat:received] channel=3 type=echo"))
        #expect(try await relay.echo(2)?.channel == 1)
        #expect(rig.coreSpawns == 1)
    }

    @Test func leavesAChatAndItsConfirmationsWhenMCPIsTurnedOff() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost(["--confirm", "ignore"])
        let relay = try rig.startRelay()
        #expect(try await relay.echo()?.channel == 1)
        try await host.openChat(expecting: 2)
        // A confirmation of the chat that the person has not answered yet.
        try host.say(#"{"type":"confirm"}"#, on: 2)
        #expect(await host.waitForError("[testhost:confirm:present] id=1 lines=1 channel=2 kind=chat"))
        #expect(await host.waitForError("[app:confirm:request] id=1 channel=2 kind=chat tool=reminder_delete"))

        try host.send("mcp off")
        #expect(await relay.exitStatus() == 75)
        // The switch closes the `mcp` channel and no window: the one shown is a chat's (§9).
        #expect(await host.waitForError("[app:mcp:switch] enabled=false sessions_closed=1 confirmations_withdrawn=0"))
        #expect(await rig.waitForCoreLog { $0.contains("close 1 reason=mcp_disabled") })
        #expect(host.errorLines(containing: "[testhost:confirm:withdraw").isEmpty)
        #expect(rig.coreLog.contains { $0.hasPrefix("close 2") } == false)

        // While MCP is off the chat still reaches the core, and its next call still gets a window.
        try host.say(echo, on: 2)
        #expect(await host.waitForError("[testhost:chat:received] channel=2 type=echo"))
        try host.say(#"{"type":"confirm"}"#, on: 2)
        #expect(await host.waitForError("[testhost:confirm:present] id=2 lines=1 channel=2 kind=chat"))
        #expect(host.errorLines(containing: "[testhost:chat:ended]").isEmpty)
    }

    @Test func answersAChatsConfirmationWhileMCPIsOff() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost(["--confirm", "approved"], mcp: false)
        try await host.openChat(expecting: 1)
        try host.say(#"{"type":"confirm"}"#, on: 1)
        #expect(await rig.waitForCoreLog { $0.contains("confirmation 1 approved") })
        #expect(await host.waitForError("[testhost:confirm:present] id=1 lines=1 channel=1 kind=chat"))
        #expect(await host.waitForError("[app:confirm:decision] id=1 decision=approved"))
    }

    @Test func answersAConfirmationOfAChatTheAppClosedUnavailable() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost(["--confirm", "approved"])
        try await host.openChat(expecting: 1)
        // The core asks only after a slow preview read, by then for a chat the app closed.
        try host.say(#"{"type":"confirm","delay_ms":1000}"#, on: 1)
        #expect(await rig.waitForCoreLog { $0.contains { $0.hasPrefix("chat 1 type=confirm") } })
        try host.send("chat close 1")
        #expect(await rig.waitForCoreLog { $0.contains("confirmation 1 unavailable") })
        #expect(
            await host.waitForError(
                "[app:confirm:request] id=1 channel=1 status=refused reason=channel_closed decision=unavailable"))
        #expect(host.errorLines(containing: "[testhost:confirm:present]").isEmpty)
    }

    @Test func endsEveryChatWithItsCoreAndCountsFromOneAgain() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        try await host.openChat(expecting: 1)
        try await host.openChat(expecting: 2)
        // One the app closed before the core ended: it hears of no end.
        try host.send("chat close 2")
        #expect(await rig.waitForCoreLog { $0.contains("close 2 reason=none") })

        try host.say(#"{"type":"exit","code":3}"#, on: 1)
        #expect(await host.waitForError("[testhost:chat:ended] channel=1 end=core_ended"))
        #expect(await host.waitForError("[app:core:exit] pid="))
        #expect(
            host.errorLines(containing: "[app:core:exit]").first?.contains("exit=3 sessions_closed=0 chats_closed=1")
                == true)
        #expect(host.errorLines(containing: "[testhost:chat:ended] channel=2").isEmpty)

        // The core that follows counts its channels from 1 again (§7.8).
        let ready = await poll(.seconds(10)) {
            host.errorLines(containing: "[app:core:hello] status=ready").count == 2 ? true : nil
        }
        #expect(ready == true)
        try host.send("chat open")
        let reopened = await poll(.seconds(10)) {
            host.errorLines(containing: "[testhost:chat:open] channel=1").count == 2 ? true : nil
        }
        #expect(reopened == true)
        try host.say(echo, on: 1)
        #expect(await host.waitForError("[testhost:chat:received] channel=1 type=echo"))
        #expect(rig.coreSpawns == 2)
    }

    @Test func endsTheChatsWhenTheAppEnds() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        try await host.openChat(expecting: 1)
        host.signal(SIGTERM)
        #expect(await host.exitStatus() == 0)
        #expect(host.errorText.contains("[testhost:chat:ended] channel=1 end=shutting_down"))
        #expect(host.errorText.contains("[app:server:shutdown] status=start outstanding_requests=0 chats_closed=1"))
        // The core heard the close before its input ended.
        let log = rig.coreLog
        let closed = try #require(log.firstIndex(of: "close 1 reason=none"))
        let ended = try #require(log.firstIndex(of: "stdin-eof"))
        #expect(closed < ended)
    }

    @Test func sendsOnlyWhatADataFrameCarries() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let host = try await rig.startHost()
        try await host.openChat(expecting: 1)
        try host.send("chat send 1 ")
        #expect(await host.waitForError("[testhost:chat:send] channel=1 outcome=invalid bytes=0"))

        // 4 MiB is the largest `data` body (§7.4); one byte more would end the core as a violation.
        let limit = 4 * 1_024 * 1_024
        try host.write(Data("chat send 1 ".utf8) + Data(repeating: 0x61, count: limit) + Data([0x0a]))
        #expect(await host.waitForError("[testhost:chat:send] channel=1 outcome=sent bytes=\(limit)"))
        #expect(await rig.waitForCoreLog { $0.contains("chat 1 not-json bytes=\(limit)") })
        try host.write(Data("chat send 1 ".utf8) + Data(repeating: 0x61, count: limit + 1) + Data([0x0a]))
        #expect(await host.waitForError("[testhost:chat:send] channel=1 outcome=invalid bytes=\(limit + 1)"))
        try host.say(echo, on: 1)
        #expect(await host.waitForError("[testhost:chat:received] channel=1 type=echo"))
        #expect(rig.coreSpawns == 1)
    }
}
