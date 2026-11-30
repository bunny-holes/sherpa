import CryptoKit
import Foundation
import Testing

@testable import SherpaAppChat

private let key = SymmetricKey(size: .bits256)
private let megabyte = 1_024 * 1_024

// MARK: the conversation the screen shows (ADR-0012 "무엇을 저장하나")

@Test func titlesAChatWithTheStartOfThePersonsFirstTextOnOneLine() {
    #expect(sampleTranscript().title == "내일 3시에 치과 예약 넣어 줘 그리고 알림도")
    #expect(ChatTranscript(items: [.answer("답"), .person("  \n\t둘째  줄 \r\n"), .person("나중 글")]).title == "둘째 줄")
    #expect(ChatTranscript().title == "")
    #expect(ChatTranscript(items: [.answer("답"), .ending(.interrupted)]).title == "")
    #expect(ChatTranscript(items: [.person(" \n ")]).title == "")
}

@Test func cutsATitleAt80CharactersAnd320Bytes() {
    #expect(ChatTranscript(items: [.person(String(repeating: "가", count: 100))]).title.count == 80)
    // Sixteen words of four characters and the fifteen spaces between them are 79 characters. The
    // space that would be the eightieth is left out with the word it leads.
    let words = ChatTranscript(items: [.person(String(repeating: "가나다라 ", count: 40))]).title
    #expect(words == Array(repeating: "가나다라", count: 16).joined(separator: " "))
    // One character may be many bytes: this one is 25, and thirteen of them pass 320.
    let family = "👨‍👩‍👧‍👦"
    #expect(family.utf8.count == 25)
    let wide = ChatTranscript(items: [.person(String(repeating: family, count: 40))]).title
    #expect(wide.count == 12)
    #expect(wide.utf8.count == 300)
}

@Test func writesAConversationAsOneObjectAnItemAndReadsItBack() throws {
    let transcript = sampleTranscript(first: "안녕")
    let json = try JSONEncoder().encode(transcript)
    #expect(try JSONDecoder().decode(ChatTranscript.self, from: json) == transcript)
    let object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
    let items = try #require(object["items"] as? [NSDictionary])
    #expect(Array(object.keys) == ["items"])
    #expect(
        items == [
            ["kind": "person", "text": "안녕"],
            ["kind": "tool", "name": "event_create", "status": "succeeded"],
            ["kind": "tool", "status": "failed", "code": "chat.invalid_call"],
            ["kind": "answer", "text": "넣었습니다. **내일 15:00** 치과."],
            ["kind": "person", "text": "취소해"],
            ["kind": "done", "reason": "aborted"],
            ["kind": "failed", "code": "provider_rate_limited", "http_status": 429],
            ["kind": "failed", "code": "network"],
            ["kind": "interrupted"],
        ] as [NSDictionary])
}

/// The format of a file names what a build reads, so a conversation that holds something else is
/// not read in part.
@Test(arguments: [
    #"{"items":[{"kind":"note","text":"x"}]}"#, #"{"items":[{"kind":"person"}]}"#, #"{"items":[{"text":"x"}]}"#,
    #"{"items":[{"kind":"tool","name":"t","status":"running"}]}"#, #"{"items":[{"kind":"tool","name":"t"}]}"#,
    #"{"items":[{"kind":"done","reason":"stopped"}]}"#, #"{"items":[{"kind":"failed","code":"nope"}]}"#,
    #"{"items":[{"kind":"failed","code":"network","http_status":"429"}]}"#, #"{"items":{}}"#, "{}", "[]", "",
])
func readsNoConversationThatHoldsWhatThisBuildDoesNotWrite(json: String) {
    #expect(throws: (any Error).self) { try JSONDecoder().decode(ChatTranscript.self, from: Data(json.utf8)) }
}

// MARK: the name of a saved chat (ADR-0012 "위치와 쓰기", "로그")

@Test func namesAChatsFileByItsIdInLowercase() throws {
    let id = ChatRecordID(try #require(UUID(uuidString: "0F8FAD5B-D9CB-469F-A165-70867728950E")))
    #expect(id.fileName == "0f8fad5b-d9cb-469f-a165-70867728950e.sherpachat")
    #expect(ChatRecordID(fileName: id.fileName) == id)
    for other in [
        "0F8FAD5B-D9CB-469F-A165-70867728950E.sherpachat", "0f8fad5b-d9cb-469f-a165-70867728950e",
        "0f8fad5b-d9cb-469f-a165-70867728950e.sherpachat.tmp", "0f8fad5b-d9cb-469f-a165-70867728950e.SHERPACHAT",
        " 0f8fad5b-d9cb-469f-a165-70867728950e.sherpachat", "0f8fad5bd9cb469fa16570867728950e.sherpachat",
        "0f8fad5b-d9cb-469f-a165-70867728950e.sherpachat ", ".sherpachat", "notes.sherpachat", "",
    ] {
        #expect(ChatRecordID(fileName: other) == nil)
    }
    #expect(ChatRecordID() != ChatRecordID())
}

@Test func showsNothingOfAnIdWhenPrinted() throws {
    let id = ChatRecordID(try #require(UUID(uuidString: "0F8FAD5B-D9CB-469F-A165-70867728950E")))
    var dumped = ""
    dump(id, to: &dumped)
    dump(ChatRecordEntry.unreadable(id, .format), to: &dumped)
    for line in ["\(id)", String(reflecting: id), "\([id])", "\(ChatRecordEntry.unreadable(id, .format))", dumped] {
        #expect(!line.lowercased().contains("0f8fad5b"))
    }
    #expect("\(id)" == "ChatRecordID(redacted)")
}

// MARK: the file of a saved chat (ADR-0012 "암호화와 키")

@Test func sealsARecordAndOpensItAgain() throws {
    let server = try #require(ChatAddress(openAICompatible: "https://models.example/v1"))
    let records = [
        sampleRecord(), sampleRecord(lastTurn: 0), sampleRecord(lastTurn: -1), sampleRecord(lastTurn: .max),
        sampleRecord(lastTurn: .min), sampleRecord(address: server), sampleRecord(address: .openai),
        sampleRecord(address: .google, transcript: ChatTranscript()),
    ]
    for record in records {
        let file = try ChatRecordFile.sealed(record, with: key)
        #expect(try ChatRecordFile.opened(file, with: key) == record)
        let header = try ChatRecordFile.header(file)
        #expect(header.id == record.id)
        #expect(header.lastTurn == record.lastTurn)
        #expect(header.fileBytes == file.count)
        #expect(try ChatRecordFile.summary(of: header, in: file, with: key) == record.summary)
    }
}

/// The format as it is written down, read by the code, and the code's bytes where the format
/// puts them. A change of the layout fails here and must take a new format number.
@Test func opensAFilePutTogetherByteByByteAsTheFormatSays() throws {
    let id = UUID()
    let summary =
        #"{"title":"hi there","provider":"openai-compatible","base_url":"https://models.example/v1","model":"m-1"}"#
    let file = try handBuiltFile(
        id: id, lastTurn: 1_796_000_000_123, summary: Data(summary.utf8),
        conversation: conversationBytes(
            transcript: #"{"items":[{"kind":"person","text":"hi there"},{"kind":"answer","text":"hello"}]}"#,
            state: "QUJD"),
        key: key)
    let record = try ChatRecordFile.opened(file, with: key)
    #expect(
        record
            == ChatRecord(
                id: ChatRecordID(id), lastTurn: 1_796_000_000_123,
                address: try #require(ChatAddress(openAICompatible: "https://models.example/v1")),
                model: try #require(ChatModel("m-1")),
                transcript: ChatTranscript(items: [.person("hi there"), .answer("hello")]),
                state: try #require(ChatState(base64: Data("QUJD".utf8)))))

    let written = try ChatRecordFile.sealed(record, with: key)
    #expect(written.prefix(35) == file.prefix(35))
    #expect(Array(written.prefix(11)) == Array("sherpachat".utf8) + [1])
    #expect(Array(written[11..<27]) == withUnsafeBytes(of: id.uuid) { Array($0) })
    #expect(written[27..<35].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } == 1_796_000_000_123)
    let summaryBox = written[35..<39].reduce(0) { $0 << 8 | Int($1) }
    let conversationBox = written[39..<43].reduce(0) { $0 << 8 | Int($1) }
    #expect(written.count == 43 + summaryBox + conversationBox)
    // A box is as long as what it holds and 28 bytes more: a 12-byte nonce and a 16-byte tag.
    let transcript = try JSONEncoder().encode(record.transcript)
    #expect(conversationBox == 4 + transcript.count + 4 + 28)
}

@Test func sealsTheSameRecordIntoOtherBytesEachTime() throws {
    let record = sampleRecord()
    let first = try ChatRecordFile.sealed(record, with: key)
    let second = try ChatRecordFile.sealed(record, with: key)
    #expect(first.count == second.count)
    #expect(first.prefix(43) == second.prefix(43))
    #expect(first != second)
    // Each box takes a new nonce: its first twelve bytes.
    let conversation = 43 + (try ChatRecordFile.header(first).summaryBox)
    #expect(first[43..<55] != second[43..<55])
    #expect(first[conversation..<conversation + 12] != second[conversation..<conversation + 12])
    #expect(first[43..<55] != first[conversation..<conversation + 12])
}

/// Nothing of a chat can be read in its file but its id and its time.
@Test func keepsNothingOfAChatOutsideItsBoxes() throws {
    let server = try #require(ChatAddress(openAICompatible: "https://models.example/v1"))
    let file = try ChatRecordFile.sealed(sampleRecord(address: server), with: key)
    let plain = [
        "치과", "넣었습니다", "event_create", "claude-sonnet-5-5", "openai-compatible", "models.example", sampleState,
        "person", "title", "items", "provider",
    ]
    for text in plain {
        #expect(file.range(of: Data(text.utf8)) == nil)
    }
}

@Test func showsTheIdAndTheTimeOfAChatWithoutItsKey() throws {
    let record = sampleRecord(lastTurn: 1_796_000_123_456)
    let file = try ChatRecordFile.sealed(record, with: key)
    let header = try ChatRecordFile.header(file.prefix(43))
    #expect(header.id == record.id)
    #expect(header.lastTurn == 1_796_000_123_456)
    // The header is read from wherever the bytes lie in a larger buffer.
    let shifted = (Data([9, 9, 9]) + file).dropFirst(3)
    #expect(try ChatRecordFile.header(shifted) == header)
    #expect(try ChatRecordFile.opened(shifted, with: key) == record)
}

/// Every byte of a file is its mark, its format, a length, or under the tag of a box.
@Test func opensNoFileOfWhichAByteWasChanged() throws {
    let file = try ChatRecordFile.sealed(sampleRecord(), with: key)
    for index in file.indices {
        var changed = file
        changed[index] ^= 0x01
        do {
            _ = try ChatRecordFile.opened(changed, with: key)
            Issue.record("opened with byte \(index) changed")
        } catch {
            switch index {
            case 0..<10: #expect(error == .format, "byte \(index)")
            case 10: #expect(error == .version(0), "byte \(index)")
            case 11..<35: #expect(error == .authentication, "byte \(index)")
            case 35..<43: #expect(error == .format || error == .tooLarge, "byte \(index)")
            default: #expect(error == .authentication, "byte \(index)")
            }
        }
    }
}

@Test func opensABoxOnlyInTheFileOfItsChatAtItsTimeAndInItsPlace() throws {
    let record = sampleRecord()
    let file = try ChatRecordFile.sealed(record, with: key)
    let header = try ChatRecordFile.header(file)
    let summaryBox = file[43..<43 + header.summaryBox]
    let conversationBox = file[(43 + header.summaryBox)...]

    // The boxes of an earlier save under the time of a later one, both and each.
    var later = record
    later.lastTurn += 1
    let laterFile = try ChatRecordFile.sealed(later, with: key)
    let laterSummaryBox = laterFile[43..<43 + header.summaryBox]
    #expect(throws: ChatRecordFailure.authentication) {
        try ChatRecordFile.opened(laterFile.prefix(43) + summaryBox + conversationBox, with: key)
    }
    #expect(throws: ChatRecordFailure.authentication) {
        try ChatRecordFile.opened(laterFile.prefix(43) + laterSummaryBox + conversationBox, with: key)
    }
    // The boxes of another chat.
    let otherFile = try ChatRecordFile.sealed(sampleRecord(), with: key)
    #expect(throws: ChatRecordFailure.authentication) {
        try ChatRecordFile.opened(otherFile.prefix(43) + summaryBox + conversationBox, with: key)
    }
    // Each box where the other goes.
    var swapped = Data(file.prefix(35))
    swapped.append(contentsOf: bigEndian32(header.conversationBox))
    swapped.append(contentsOf: bigEndian32(header.summaryBox))
    swapped.append(conversationBox)
    swapped.append(summaryBox)
    let swappedHeader = try ChatRecordFile.header(swapped)
    #expect(swappedHeader.fileBytes == swapped.count)
    #expect(throws: ChatRecordFailure.authentication) { try ChatRecordFile.opened(swapped, with: key) }
    #expect(throws: ChatRecordFailure.authentication) {
        try ChatRecordFile.summary(of: swappedHeader, in: swapped, with: key)
    }
}

@Test func opensNothingWithAnotherKey() throws {
    let file = try ChatRecordFile.sealed(sampleRecord(), with: key)
    let other = SymmetricKey(size: .bits256)
    let header = try ChatRecordFile.header(file)
    #expect(throws: ChatRecordFailure.authentication) { try ChatRecordFile.opened(file, with: other) }
    #expect(throws: ChatRecordFailure.authentication) {
        try ChatRecordFile.summary(of: header, in: file, with: other)
    }
}

@Test func readsNoFormatButItsOwn() throws {
    var file = try ChatRecordFile.sealed(sampleRecord(), with: key)
    for format in [UInt8(0), 2, 255] {
        file[10] = format
        #expect(throws: ChatRecordFailure.version(format)) { try ChatRecordFile.header(file) }
        #expect(throws: ChatRecordFailure.version(format)) { try ChatRecordFile.opened(file, with: key) }
    }
}

@Test func readsNoFileThatIsNotASavedChat() throws {
    let record = sampleRecord()
    let file = try ChatRecordFile.sealed(record, with: key)
    let header = try ChatRecordFile.header(file)
    let others = [
        Data(), Data(file.prefix(42)), Data("SHERPACHAT".utf8) + file.dropFirst(10), Data(repeating: 0, count: 64),
        Data("sherpachat".utf8),
    ]
    for other in others {
        #expect(throws: ChatRecordFailure.format) { try ChatRecordFile.header(other) }
        #expect(throws: ChatRecordFailure.format) { try ChatRecordFile.opened(other, with: key) }
    }
    // A file that ends early or goes on is not the file that was written.
    for other in [Data(file.dropLast()), file + [0], Data(file.prefix(43)), Data(file.prefix(43 + header.summaryBox))] {
        #expect(throws: ChatRecordFailure.format) { try ChatRecordFile.opened(other, with: key) }
    }
    // The summary needs the header and its own box, and no more.
    #expect(
        try ChatRecordFile.summary(of: header, in: file.prefix(43 + header.summaryBox), with: key) == record.summary)
    #expect(throws: ChatRecordFailure.format) {
        try ChatRecordFile.summary(of: header, in: file.prefix(43 + header.summaryBox - 1), with: key)
    }
}

/// A box is at least a nonce and a tag, and at most what a saved chat can hold.
@Test func readsNoLengthABoxCannotHave() throws {
    let file = try ChatRecordFile.sealed(sampleRecord(), with: key)
    func lengths(_ summary: Int, _ conversation: Int) -> Data {
        Data(file.prefix(35)) + bigEndian32(summary) + bigEndian32(conversation)
    }
    #expect(try ChatRecordFile.header(lengths(28, 28)).fileBytes == 43 + 56)
    #expect(try ChatRecordFile.header(lengths(8 * 1_024, 16 * megabyte)).fileBytes == 43 + 8 * 1_024 + 16 * megabyte)
    for (summary, conversation) in [(27, 28), (28, 27), (0, 0)] {
        #expect(throws: ChatRecordFailure.format) { try ChatRecordFile.header(lengths(summary, conversation)) }
    }
    for (summary, conversation) in [(8 * 1_024 + 1, 28), (28, 16 * megabyte + 1), (0xffff_ffff, 0xffff_ffff)] {
        #expect(throws: ChatRecordFailure.tooLarge) { try ChatRecordFile.header(lengths(summary, conversation)) }
    }
}

/// A state fills at most one 4 MiB frame, so no chat comes near the most a file holds. One that
/// did is refused rather than written.
@Test func sealsNoChatLargerThanAFileHolds() throws {
    let transcript = try JSONEncoder().encode(sampleTranscript())
    let most = 16 * megabyte - 28 - 4 - transcript.count
    let fits = try ChatRecordFile.sealed(sampleRecord(state: String(repeating: "A", count: most)), with: key)
    #expect(try ChatRecordFile.header(fits).conversationBox == 16 * megabyte)
    #expect(try ChatRecordFile.opened(fits, with: key).state.base64.count == most)
    #expect(throws: ChatRecordFailure.tooLarge) {
        try ChatRecordFile.sealed(sampleRecord(state: String(repeating: "A", count: most + 1)), with: key)
    }
}

/// A box that opens was sealed with the key, and still the file is read only when it holds what
/// this build writes.
@Test func readsOnlyWhatThisBuildWritesInABoxThatOpens() throws {
    let goodSummary = #"{"title":"t","provider":"anthropic","model":"m-1"}"#
    let goodTranscript = #"{"items":[{"kind":"person","text":"t"}]}"#
    func file(summary: String = goodSummary, conversation: Data? = nil) throws -> Data {
        try handBuiltFile(
            id: UUID(), lastTurn: 1, summary: Data(summary.utf8),
            conversation: conversation ?? conversationBytes(transcript: goodTranscript, state: "QUJD"), key: key)
    }
    #expect(try ChatRecordFile.opened(file(), with: key).transcript == ChatTranscript(items: [.person("t")]))

    let summaries = [
        "", "{}", "[]", #"{"title":"t","provider":"mistral","model":"m-1"}"#,
        #"{"title":"t","provider":"anthropic","base_url":"https://models.example/v1","model":"m-1"}"#,
        #"{"title":"t","provider":"openai-compatible","model":"m-1"}"#,
        #"{"title":"t","provider":"openai-compatible","base_url":"http://models.example/v1","model":"m-1"}"#,
        // Not as the app keeps a base URL: it sends none that ends with a slash.
        #"{"title":"t","provider":"openai-compatible","base_url":"https://models.example/v1/","model":"m-1"}"#,
        #"{"title":"t","provider":"anthropic","model":""}"#, #"{"title":"t","provider":"anthropic"}"#,
        #"{"provider":"anthropic","model":"m-1"}"#, #"{"title":7,"provider":"anthropic","model":"m-1"}"#,
    ]
    for summary in summaries {
        let made = try file(summary: summary)
        let header = try ChatRecordFile.header(made)
        #expect(throws: ChatRecordFailure.contents) { try ChatRecordFile.opened(made, with: key) }
        #expect(throws: ChatRecordFailure.contents) { try ChatRecordFile.summary(of: header, in: made, with: key) }
    }

    let conversations = [
        Data(), Data([0, 0, 0]),
        // A transcript that would end after the box does.
        Data(bigEndian32(goodTranscript.utf8.count + 5)) + Data(goodTranscript.utf8) + Data("QUJD".utf8),
        Data(bigEndian32(0xffff_ffff)) + Data(goodTranscript.utf8),
        conversationBytes(transcript: "{", state: "QUJD"), conversationBytes(transcript: "{}", state: "QUJD"),
        conversationBytes(transcript: #"{"items":[{"kind":"note","text":"t"}]}"#, state: "QUJD"),
        // A saved chat always holds the state its last channel gave.
        conversationBytes(transcript: goodTranscript, state: ""),
        conversationBytes(transcript: goodTranscript, state: "not base64!"),
    ]
    for conversation in conversations {
        let made = try file(conversation: conversation)
        #expect(throws: ChatRecordFailure.contents) { try ChatRecordFile.opened(made, with: key) }
        // The list still shows such a chat: it opens the summary alone.
        #expect(try ChatRecordFile.summary(of: try ChatRecordFile.header(made), in: made, with: key).title == "t")
    }
}
