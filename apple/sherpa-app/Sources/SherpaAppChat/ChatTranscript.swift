import Foundation

/// The line the screen draws for one tool call of the model: the tool and how the call stands.
/// It keeps neither the call's arguments nor its result (ADR-0012 "무엇을 저장하나").
public struct ChatToolLine: Equatable, Sendable {
    /// The tool's name, nil for a tool the model named that the core does not have.
    public var name: String?
    public var status: ChatToolStatus
    public var code: String?

    public init(name: String?, status: ChatToolStatus, code: String? = nil) {
        self.name = name
        self.status = status
        self.code = code
    }
}

/// How a turn ended when it did not end with the model's finished answer.
public enum ChatTurnEnding: Equatable, Sendable {
    /// A `done` with a reason other than `stop`: cut at the output limit, refused, stopped by the
    /// person, and so on.
    case done(ChatDoneReason)
    /// An `error`, with the provider's HTTP status when it gave one.
    case failed(ChatErrorCode, status: Int?)
    /// The channel ended under the turn: the core ended, or the app did.
    case interrupted
}

/// The conversation as the screen shows it and as a saved chat keeps it (ADR-0012 "무엇을
/// 저장하나"): the person's texts, the model's answers, a line for each tool call, and a mark
/// where a turn ended otherwise than with its answer. The format is the app's own. The core
/// reads none of it: what the model continues from is the chat's state.
public struct ChatTranscript: Equatable, Sendable, Codable {
    public enum Item: Equatable, Sendable {
        case person(String)
        case answer(String)
        case tool(ChatToolLine)
        case ending(ChatTurnEnding)
    }

    /// The most characters of a title, and the most bytes: one character may be many.
    static let titleCharacters = 80
    static let titleBytes = 320

    public var items: [Item]

    public init(items: [Item] = []) {
        self.items = items
    }

    /// What the list of saved chats shows: the start of the person's first text, on one line.
    public var title: String {
        for case let .person(text) in items {
            var title = ""
            for word in text.split(whereSeparator: \.isWhitespace) {
                // The space between two words goes in with the character after it, so that no
                // title ends with one.
                var space = title.isEmpty ? "" : " "
                for character in word {
                    let longer = title + space + String(character)
                    guard longer.count <= Self.titleCharacters, longer.utf8.count <= Self.titleBytes else {
                        return title
                    }
                    title = longer
                    space = ""
                }
            }
            return title
        }
        return ""
    }
}

extension ChatToolStatus: Codable {}
extension ChatDoneReason: Codable {}
extension ChatErrorCode: Codable {}

// One object an item, told apart by `kind`. A kind this build does not know fails the whole
// transcript: the file's format version names what a build reads.
extension ChatTranscript.Item: Codable {
    private enum Key: String, CodingKey {
        case kind, text, name, status, code, reason
        case httpStatus = "http_status"
    }

    private enum Kind: String, Codable {
        case person, answer, tool, done, failed, interrupted
    }

    public init(from decoder: any Decoder) throws {
        let object = try decoder.container(keyedBy: Key.self)
        switch try object.decode(Kind.self, forKey: .kind) {
        case .person: self = .person(try object.decode(String.self, forKey: .text))
        case .answer: self = .answer(try object.decode(String.self, forKey: .text))
        case .tool:
            self = .tool(
                ChatToolLine(
                    name: try object.decodeIfPresent(String.self, forKey: .name),
                    status: try object.decode(ChatToolStatus.self, forKey: .status),
                    code: try object.decodeIfPresent(String.self, forKey: .code)
                )
            )
        case .done: self = .ending(.done(try object.decode(ChatDoneReason.self, forKey: .reason)))
        case .failed:
            self = .ending(
                .failed(
                    try object.decode(ChatErrorCode.self, forKey: .code),
                    status: try object.decodeIfPresent(Int.self, forKey: .httpStatus)
                )
            )
        case .interrupted: self = .ending(.interrupted)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var object = encoder.container(keyedBy: Key.self)
        switch self {
        case let .person(text):
            try object.encode(Kind.person, forKey: .kind)
            try object.encode(text, forKey: .text)
        case let .answer(text):
            try object.encode(Kind.answer, forKey: .kind)
            try object.encode(text, forKey: .text)
        case let .tool(line):
            try object.encode(Kind.tool, forKey: .kind)
            try object.encodeIfPresent(line.name, forKey: .name)
            try object.encode(line.status, forKey: .status)
            try object.encodeIfPresent(line.code, forKey: .code)
        case let .ending(.done(reason)):
            try object.encode(Kind.done, forKey: .kind)
            try object.encode(reason, forKey: .reason)
        case let .ending(.failed(code, status)):
            try object.encode(Kind.failed, forKey: .kind)
            try object.encode(code, forKey: .code)
            try object.encodeIfPresent(status, forKey: .httpStatus)
        case .ending(.interrupted):
            try object.encode(Kind.interrupted, forKey: .kind)
        }
    }
}
