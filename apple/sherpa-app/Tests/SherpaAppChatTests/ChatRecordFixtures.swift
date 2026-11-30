import CryptoKit
import Foundation

@testable import SherpaAppChat

/// A conversation with an item of every kind a saved chat keeps.
func sampleTranscript(first text: String = "내일 3시에 치과 예약 넣어 줘\n그리고 알림도") -> ChatTranscript {
    ChatTranscript(items: [
        .person(text),
        .tool(ChatToolLine(name: "event_create", status: .succeeded)),
        .tool(ChatToolLine(name: nil, status: .failed, code: "chat.invalid_call")),
        .answer("넣었습니다. **내일 15:00** 치과."),
        .person("취소해"),
        .ending(.done(.aborted)),
        .ending(.failed(.providerRateLimited, status: 429)),
        .ending(.failed(.network, status: nil)),
        .ending(.interrupted),
    ])
}

let sampleState = "eyJmb3JtYXQiOiJzaGVycGEuY2hhdC5zdGF0ZS52MSJ9"

/// A saved chat. Each call gives one with a new id.
func sampleRecord(
    id: ChatRecordID = ChatRecordID(), lastTurn: Int64 = 1_796_000_000_000, address: ChatAddress = .anthropic,
    transcript: ChatTranscript = sampleTranscript(), state: String = sampleState
) -> ChatRecord {
    ChatRecord(
        id: id, lastTurn: lastTurn, address: address, model: ChatModel("claude-sonnet-5-5")!, transcript: transcript,
        state: ChatState(base64: Data(state.utf8))!)
}

func bigEndian32(_ value: Int) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) }
}

/// A `.sherpachat` file put together byte by byte as its format is written down (ADR-0012
/// "암호화와 키"; contract §3), not by the code under test: the mark, the format, the id, the time,
/// the two lengths and the two boxes, each sealed over the first 35 bytes and its own name.
func handBuiltFile(
    id: UUID, lastTurn: Int64, summary: Data, conversation: Data, key: SymmetricKey, format: UInt8 = 1
) throws -> Data {
    var head = Data("sherpachat".utf8)
    head.append(format)
    head.append(contentsOf: withUnsafeBytes(of: id.uuid) { Array($0) })
    head.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: UInt64(bitPattern: lastTurn) >> (56 - 8 * $0)) })
    let summaryBox = try AES.GCM.seal(summary, using: key, authenticating: head + [0x53]).combined!
    let conversationBox = try AES.GCM.seal(conversation, using: key, authenticating: head + [0x43]).combined!
    var file = head
    file.append(contentsOf: bigEndian32(summaryBox.count))
    file.append(contentsOf: bigEndian32(conversationBox.count))
    file.append(summaryBox)
    file.append(conversationBox)
    return file
}

/// What a conversation box holds: the length of the transcript's JSON, that JSON, then the state.
func conversationBytes(transcript: String, state: String) -> Data {
    Data(bigEndian32(transcript.utf8.count)) + Data(transcript.utf8) + Data(state.utf8)
}
