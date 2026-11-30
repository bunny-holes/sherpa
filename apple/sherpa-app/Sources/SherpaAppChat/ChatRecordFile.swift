import CryptoKit
import Foundation

/// The name of one saved chat: a random UUID, which is also its file's name. It says nothing of
/// the chat, and like the chat it is kept out of every log (ADR-0012 "위치와 쓰기", "로그").
public struct ChatRecordID: Hashable, Sendable {
    static let fileExtension = "sherpachat"

    public let uuid: UUID

    public init(_ uuid: UUID = UUID()) {
        self.uuid = uuid
    }

    /// `<id>.sherpachat`, the id in lowercase.
    var fileName: String { uuid.uuidString.lowercased() + "." + Self.fileExtension }

    /// The id of a file with exactly that name. A name spelled another way is not a saved chat.
    init?(fileName: String) {
        let ending = "." + Self.fileExtension
        guard fileName.hasSuffix(ending), let uuid = UUID(uuidString: String(fileName.dropLast(ending.count))) else {
            return nil
        }
        self.init(uuid)
        guard self.fileName == fileName else { return nil }
    }
}

// Printing or interpolating an id shows none of it, so that it reaches no log by accident.
extension ChatRecordID: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ChatRecordID(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What the list of saved chats shows of one chat. It is sealed apart from the conversation, so
/// that drawing the list opens no conversation (ADR-0012 "암호화와 키").
public struct ChatRecordSummary: Equatable, Sendable {
    public var title: String
    public var address: ChatAddress
    public var model: ChatModel

    public init(title: String, address: ChatAddress, model: ChatModel) {
        self.title = title
        self.address = address
        self.model = model
    }
}

/// One saved chat (ADR-0012 "무엇을 저장하나"): the conversation as the screen shows it, and the
/// state its last channel gave, with which a new channel continues it.
public struct ChatRecord: Equatable, Sendable {
    public var id: ChatRecordID
    /// When the chat's last turn began or ended, in milliseconds since 1970 UTC. The retention
    /// period counts from it, and it is the one fact about the chat a file shows without its key.
    public var lastTurn: Int64
    /// The provider and the model the chat's first turn fixed.
    public var address: ChatAddress
    public var model: ChatModel
    public var transcript: ChatTranscript
    public var state: ChatState

    public init(
        id: ChatRecordID, lastTurn: Int64, address: ChatAddress, model: ChatModel, transcript: ChatTranscript,
        state: ChatState
    ) {
        self.id = id
        self.lastTurn = lastTurn
        self.address = address
        self.model = model
        self.transcript = transcript
        self.state = state
    }

    public var summary: ChatRecordSummary {
        ChatRecordSummary(title: transcript.title, address: address, model: model)
    }
}

/// Why a file is not a saved chat this build can open.
public enum ChatRecordFailure: Error, Equatable, Sendable {
    /// Not a saved chat: too short, another mark at its start, or lengths that do not add up.
    case format
    /// A format this build does not read.
    case version(UInt8)
    /// The key does not open it: it was sealed with another key, or it was changed.
    case authentication
    /// It opened, and holds something this build does not write.
    case contents
    /// Larger than a saved chat can be.
    case tooLarge

    /// For a log line.
    public var reason: String {
        switch self {
        case .format: "format"
        case .version: "version"
        case .authentication: "authentication"
        case .contents: "contents"
        case .tooLarge: "too_large"
        }
    }
}

/// The bytes of a `.sherpachat` file, format 1 (ADR-0012 "암호화와 키"). Integers are big-endian.
///
///     0   10  the ASCII mark "sherpachat"
///     10   1  the format, 1
///     11  16  the chat's id, the bytes of its UUID
///     27   8  the last turn, milliseconds since 1970 UTC, signed
///     35   4  the length of the summary box
///     39   4  the length of the conversation box
///     43   …  the summary box, then the conversation box
///
/// Each box is an AES-256-GCM `combined` box: a random 12-byte nonce, the ciphertext and a 16-byte
/// tag. Its additional authenticated data is bytes 0 to 34 of the file and one byte that names the
/// box, so a box opens only in the file of its chat, at its time and in its place. The summary
/// box holds the JSON of the title, the provider, the base URL and the model. The conversation
/// box holds the length of the transcript's JSON in four bytes, that JSON, and then the state
/// as the core gave it. Nothing of the chat is outside the boxes but its id and its time.
enum ChatRecordFile {
    static let mark = Data("sherpachat".utf8)
    static let format: UInt8 = 1
    /// The bytes both boxes authenticate: the mark, the format, the id and the time.
    static let authenticatedBytes = 35
    static let headerBytes = 43
    /// The overhead of a box: its nonce and its tag.
    static let boxBytes = 28
    static let maximumSummaryBox = 8 * 1_024
    /// A state fills at most one 4 MiB frame, and the transcript holds less than the conversation
    /// the state holds, so this is far from what a chat reaches.
    static let maximumConversationBox = 16 * 1_024 * 1_024

    /// What a file shows without its key.
    struct Header: Equatable {
        var id: ChatRecordID
        var lastTurn: Int64
        var summaryBox: Int
        var conversationBox: Int

        var fileBytes: Int { ChatRecordFile.headerBytes + summaryBox + conversationBox }
    }

    private enum Box: UInt8 {
        case summary = 0x53
        case conversation = 0x43
    }

    private struct StoredSummary: Codable {
        var title: String
        var provider: String
        var baseURL: String?
        var model: String

        private enum CodingKeys: String, CodingKey {
            case title, provider, model
            case baseURL = "base_url"
        }
    }

    /// Reads the header from the start of a file. It needs the first 43 bytes and reads no more.
    static func header(_ file: Data) throws(ChatRecordFailure) -> Header {
        let bytes = [UInt8](file.prefix(headerBytes))
        guard bytes.count == headerBytes, Data(bytes[..<mark.count]) == mark else { throw .format }
        guard bytes[mark.count] == format else { throw .version(bytes[mark.count]) }
        let id = bytes[11..<27].withUnsafeBufferPointer { NSUUID(uuidBytes: $0.baseAddress) as UUID }
        let header = Header(
            id: ChatRecordID(id),
            lastTurn: Int64(bitPattern: bytes[27..<35].reduce(0) { $0 << 8 | UInt64($1) }),
            summaryBox: Int(bytes[35..<39].reduce(0) { $0 << 8 | UInt32($1) }),
            conversationBox: Int(bytes[39..<43].reduce(0) { $0 << 8 | UInt32($1) })
        )
        guard header.summaryBox >= boxBytes, header.conversationBox >= boxBytes else { throw .format }
        guard header.summaryBox <= maximumSummaryBox, header.conversationBox <= maximumConversationBox else {
            throw .tooLarge
        }
        return header
    }

    /// The file of a record, sealed with the key. Two calls give different bytes: each box takes
    /// a new random nonce.
    static func sealed(_ record: ChatRecord, with key: SymmetricKey) throws(ChatRecordFailure) -> Data {
        let stored = StoredSummary(
            title: record.summary.title, provider: record.address.provider.rawValue,
            baseURL: record.address.baseURL, model: record.model.id)
        guard let summary = try? JSONEncoder().encode(stored),
            let transcript = try? JSONEncoder().encode(record.transcript)
        else { throw .contents }
        guard summary.count + boxBytes <= maximumSummaryBox,
            4 + transcript.count + record.state.base64.count + boxBytes <= maximumConversationBox
        else { throw .tooLarge }

        var file = mark
        file.append(format)
        file.append(withUnsafeBytes(of: record.id.uuid.uuid) { Data($0) })
        file.append(bigEndian(UInt64(bitPattern: record.lastTurn)))
        let authenticated = file

        var conversation = bigEndian(UInt32(transcript.count))
        conversation.append(transcript)
        conversation.append(record.state.base64)
        let summaryBox = try seal(summary, as: .summary, of: authenticated, with: key)
        let conversationBox = try seal(conversation, as: .conversation, of: authenticated, with: key)
        file.append(bigEndian(UInt32(summaryBox.count)))
        file.append(bigEndian(UInt32(conversationBox.count)))
        file.append(summaryBox)
        file.append(conversationBox)
        return file
    }

    /// Opens the summary box. `file` holds at least the header and that box.
    static func summary(of header: Header, in file: Data, with key: SymmetricKey) throws(ChatRecordFailure)
        -> ChatRecordSummary
    {
        guard file.count >= headerBytes + header.summaryBox else { throw .format }
        let start = file.startIndex + headerBytes
        let plain = try open(
            file[start..<start + header.summaryBox], as: .summary, of: file.prefix(authenticatedBytes), with: key)
        guard let stored = try? JSONDecoder().decode(StoredSummary.self, from: plain),
            let provider = ChatProvider(rawValue: stored.provider),
            let address = ChatAddress(provider: provider, baseURL: stored.baseURL),
            // The address a file names is the one its chat sent, so it is already as the app keeps it.
            address.baseURL == stored.baseURL,
            let model = ChatModel(stored.model)
        else { throw .contents }
        return ChatRecordSummary(title: stored.title, address: address, model: model)
    }

    /// Opens a whole file.
    static func opened(_ file: Data, with key: SymmetricKey) throws(ChatRecordFailure) -> ChatRecord {
        let header = try header(file)
        guard file.count == header.fileBytes else { throw .format }
        let summary = try summary(of: header, in: file, with: key)
        let start = file.startIndex + headerBytes + header.summaryBox
        let plain = try open(
            file[start..<start + header.conversationBox], as: .conversation, of: file.prefix(authenticatedBytes),
            with: key)
        guard plain.count >= 4 else { throw .contents }
        let length = Int(plain.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
        let rest = plain.dropFirst(4)
        guard length <= rest.count,
            let transcript = try? JSONDecoder().decode(ChatTranscript.self, from: rest.prefix(length)),
            let state = ChatState(base64: Data(rest.dropFirst(length)))
        else { throw .contents }
        return ChatRecord(
            id: header.id, lastTurn: header.lastTurn, address: summary.address, model: summary.model,
            transcript: transcript, state: state)
    }

    private static func seal(
        _ plain: Data, as box: Box, of authenticated: Data, with key: SymmetricKey
    ) throws(ChatRecordFailure) -> Data {
        // A box sealed without a nonce of the caller's takes a random 12-byte one, and only a
        // nonce of another length has no `combined`.
        guard let sealed = try? AES.GCM.seal(plain, using: key, authenticating: authenticated + [box.rawValue]),
            let combined = sealed.combined
        else { throw .contents }
        return combined
    }

    private static func open(
        _ sealed: Data, as box: Box, of authenticated: Data, with key: SymmetricKey
    ) throws(ChatRecordFailure) -> Data {
        guard let sealedBox = try? AES.GCM.SealedBox(combined: sealed),
            let plain = try? AES.GCM.open(sealedBox, using: key, authenticating: authenticated + [box.rawValue])
        else { throw .authentication }
        return plain
    }

    private static func bigEndian<Value: FixedWidthInteger>(_ value: Value) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
