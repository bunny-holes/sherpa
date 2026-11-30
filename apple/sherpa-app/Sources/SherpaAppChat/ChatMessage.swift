import Foundation
import SherpaAppConnection

/// Where a chat's requests go: one of the three providers whose origin Sherpa fixes, or the base
/// URL of an OpenAI-compatible server. The first turn of a chat fixes it, and the model with it
/// (contract §7.11 "글 차례").
public struct ChatAddress: Hashable, Sendable {
    public let provider: ChatProvider
    /// The base URL of an OpenAI-compatible server without the slashes at its end, as the core
    /// keeps it. Nil for the other three.
    public let baseURL: String?
    /// Which stored key the requests to this address carry.
    public let keySlot: APIKeySlot

    public static let anthropic = ChatAddress(fixed: .anthropic)
    public static let openai = ChatAddress(fixed: .openai)
    public static let google = ChatAddress(fixed: .google)

    private init(fixed keySlot: APIKeySlot) {
        provider = keySlot.provider
        baseURL = nil
        self.keySlot = keySlot
    }

    /// An OpenAI-compatible server. Nil for a base URL whose origin the app cannot read
    /// (`ProviderOrigin`); what follows the origin is the core's to judge (§7.1).
    public init?(openAICompatible baseURL: String) {
        var trimmed = Substring(baseURL)
        while trimmed.last == "/" { trimmed.removeLast() }
        guard let origin = ProviderOrigin(baseURL: String(trimmed)) else { return nil }
        provider = .openAICompatible
        self.baseURL = String(trimmed)
        keySlot = .openAICompatible(origin)
    }

    /// The address a saved chat names. Nil when the two do not go together: a base URL for a
    /// provider whose origin Sherpa fixes, or none for an OpenAI-compatible server.
    public init?(provider: ChatProvider, baseURL: String?) {
        switch (provider, baseURL) {
        case (.anthropic, nil): self = .anthropic
        case (.openai, nil): self = .openai
        case (.google, nil): self = .google
        case (.openAICompatible, let baseURL?): self.init(openAICompatible: baseURL)
        default: return nil
        }
    }
}

/// A model id as a `turn` takes it and a `models` lists it: 1 to 256 bytes with no control
/// character (contract §7.11).
public struct ChatModel: Hashable, Sendable {
    public static let maximumBytes = 256

    public let id: String

    public init?(_ id: String) {
        guard !id.isEmpty, id.utf8.count <= Self.maximumBytes,
            !id.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        self.id = id
    }
}

/// A conversation's state as the core hands it over (contract §7.11 "대화 상태"): the base64 of
/// its `sherpa.chat.state.v1`. The app never reads it. It keeps the last one a chat gave, sealed
/// in that chat's record, and gives it back in the `resume` of a new channel. It holds the whole
/// conversation, so it is no more to be logged than the conversation is.
public struct ChatState: Equatable, Sendable {
    /// The base64 text as its ASCII bytes.
    public let base64: Data

    /// Nil for what is not base64 text: empty, or a byte outside `A-Z a-z 0-9 + / =`.
    public init?(base64: Data) {
        guard !base64.isEmpty, base64.withUnsafeBytes({ $0.allSatisfy(Self.isBase64) }) else { return nil }
        // Its own bytes, counted from 0: what is given may be a part of a frame's buffer, which
        // would otherwise stay in memory as long as the state does.
        self.base64 = Data(base64)
    }

    private static func isBase64(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "="):
            true
        default: false
        }
    }
}

// Printing, interpolating or dumping a state shows its size and nothing of the conversation.
extension ChatState: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ChatState(\(base64.count) bytes)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Why the app does not send a message.
public enum ChatRequestRefusal: Error, Equatable, Sendable {
    /// A provider whose origin Sherpa fixes takes no request without a key.
    case missingKey
    /// The text is empty or over 64 KiB.
    case text
    /// The state does not fit the `resume` of one `data` frame.
    case stateTooLarge
}

/// One message the app sends on a chat channel (contract §7.11), as the body of its `data`
/// frame. A `turn` and a `list_models` carry the API key in that body, so it goes to the channel
/// and nowhere else: not into a log, a file or a description.
public struct ChatRequest: Sendable {
    /// The `type` of a message the app sends; an `error` names it in `in_reply_to`.
    public enum Kind: String, Sendable, CaseIterable {
        case listModels = "list_models"
        case resume
        case turn
        case cancel
    }

    /// The longest text of one turn in UTF-8 bytes.
    public static let maximumTextBytes = 64 * 1_024

    public let kind: Kind
    public let message: Data

    private init(_ kind: Kind, _ message: Data) {
        self.kind = kind
        self.message = message
    }

    /// Stops the turn that runs. The core answers nothing when none runs.
    public static let cancel = ChatRequest(.cancel, Data(#"{"type":"cancel"}"#.utf8))

    /// Asks for the provider's models.
    public static func listModels(at address: ChatAddress, key: APIKey?) throws(ChatRequestRefusal) -> ChatRequest {
        var body = JSONObject(type: .listModels)
        try body.add(address, key)
        return ChatRequest(.listModels, body.closed())
    }

    /// Starts a turn with the person's text, or without one sends the conversation again as it is
    /// ("다시 보내기").
    public static func turn(
        at address: ChatAddress, key: APIKey?, model: ChatModel, text: String?
    ) throws(ChatRequestRefusal) -> ChatRequest {
        var body = JSONObject(type: .turn)
        try body.add(address, key)
        body.add("model", model.id)
        if let text {
            guard !text.isEmpty, text.utf8.count <= maximumTextBytes else { throw .text }
            body.add("text", text)
        }
        return ChatRequest(.turn, body.closed())
    }

    /// Continues a saved chat on a new channel with the state its last channel gave.
    public static func resume(_ state: ChatState) throws(ChatRequestRefusal) -> ChatRequest {
        var message = Data(#"{"type":"resume","state":""#.utf8)
        let end = Data(#""}"#.utf8)
        guard state.base64.count <= MuxLimits.data - message.count - end.count else { throw .stateTooLarge }
        message.reserveCapacity(message.count + state.base64.count + end.count)
        // Base64 text needs no escape, so the state goes back byte for byte.
        message.append(state.base64)
        message.append(end)
        return ChatRequest(.resume, message)
    }
}

// Printing, interpolating or dumping a request shows its kind and size: never the key or the text.
extension ChatRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ChatRequest(\(kind.rawValue), \(message.count) bytes)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The JSON object of one request, written key by key. The core takes no key it does not know
/// and no key with a `null` (its schemas are strict), so a value that is absent is left out.
private struct JSONObject {
    private var text: String

    init(type: ChatRequest.Kind) {
        text = #"{"type":""# + type.rawValue + "\""
    }

    mutating func add(_ key: String, _ value: String) {
        text += ",\"" + key + "\":" + Self.literal(value)
    }

    /// The provider, its base URL when it has one, and the key when there is one.
    mutating func add(_ address: ChatAddress, _ key: APIKey?) throws(ChatRequestRefusal) {
        add("provider", address.provider.rawValue)
        if let baseURL = address.baseURL {
            add("base_url", baseURL)
        } else if key == nil {
            throw .missingKey
        }
        if let key { add("api_key", key.text) }
    }

    func closed() -> Data { Data((text + "}").utf8) }

    /// A JSON string: `"`, `\\` and the control characters below U+0020 escaped, the rest as it
    /// is. So the body holds no line feed, which would end its frame (§7.2).
    private static func literal(_ value: String) -> String {
        var literal = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": literal += "\\\""
            case "\\": literal += "\\\\"
            case "\n": literal += "\\n"
            case "\r": literal += "\\r"
            case "\t": literal += "\\t"
            default:
                if scalar.value < 0x20 {
                    let digits = String(scalar.value, radix: 16)
                    literal += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
                } else {
                    literal.unicodeScalars.append(scalar)
                }
            }
        }
        return literal + "\""
    }
}

/// Where a tool call stands (contract §7.11 "도구"): `started`, then one of the others.
public enum ChatToolStatus: String, Sendable, CaseIterable {
    case started
    case succeeded
    case failed
    /// The change happened in part, or may have happened: not a failure (§10.5).
    case partial
    case uncertain
    /// Refused in the confirmation window.
    case declined
    /// Taken back by the person's cancel before it changed anything.
    case withdrawn
}

/// One `tool` message: a call the model made has started or ended. It carries neither the
/// call's arguments nor its result.
public struct ChatToolUpdate: Equatable, Sendable {
    /// The call's number on its channel, from 1. Its start and its end share it.
    public var call: Int
    /// The tool's name, nil for a tool the model named that the core does not have.
    public var name: String?
    public var status: ChatToolStatus
    public var code: String?
    public var operationID: String?

    public init(call: Int, name: String?, status: ChatToolStatus, code: String? = nil, operationID: String? = nil) {
        self.call = call
        self.name = name
        self.status = status
        self.code = code
        self.operationID = operationID
    }
}

/// Why a turn ended with `done` (contract §7.11 "글 차례").
public enum ChatDoneReason: String, Sendable, CaseIterable {
    case stop
    case length
    case contentFilter = "content-filter"
    case stepLimit = "step-limit"
    case aborted
    case other
}

/// The `code` of an `error` (contract §7.11 "오류").
public enum ChatErrorCode: String, Sendable, CaseIterable {
    case invalidMessage = "invalid_message"
    case busy
    case egressDenied = "egress_denied"
    case network
    case timeout
    case providerCertificate = "provider_certificate"
    case providerAuth = "provider_auth"
    case providerRateLimited = "provider_rate_limited"
    case providerUnavailable = "provider_unavailable"
    case providerRejected = "provider_rejected"
    case providerInvalidResponse = "provider_invalid_response"
    case conversationLimit = "conversation_limit"
    case chatStateInvalid = "chat_state_invalid"
    case chatStateMismatch = "chat_state_mismatch"
    case `internal`
}

/// One `done`: a turn ended.
public struct ChatDone: Equatable, Sendable {
    public var reason: ChatDoneReason
    /// The turn's tokens as the provider told them, nil when it did not.
    public var inputTokens: Int?
    public var outputTokens: Int?
    /// Whether the core would take a `turn` without text sent right after this ("다시 보내기").
    public var resend: Bool

    public init(reason: ChatDoneReason, inputTokens: Int? = nil, outputTokens: Int? = nil, resend: Bool) {
        self.reason = reason
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.resend = resend
    }
}

/// One `error`: a message of the app ended without its answer.
public struct ChatFailure: Equatable, Sendable {
    /// The message it answers, nil when the core could not read that message at all.
    public var inReplyTo: ChatRequest.Kind?
    public var code: ChatErrorCode
    /// Whether the same request may work later. It does not decide a turn's "again"; `resend` does.
    public var retryable: Bool
    /// The provider's HTTP status, when it gave one.
    public var status: Int?
    /// Only on an answer to a `turn`: whether the core would take a `turn` without text now.
    public var resend: Bool?

    public init(
        inReplyTo: ChatRequest.Kind?, code: ChatErrorCode, retryable: Bool, status: Int? = nil, resend: Bool? = nil
    ) {
        self.inReplyTo = inReplyTo
        self.code = code
        self.retryable = retryable
        self.status = status
        self.resend = resend
    }
}

/// One message the core wrote on a chat channel (contract §7.11).
public enum ChatEvent: Equatable, Sendable {
    /// The answer to a `list_models`: the provider's model ids in its order, and whether the
    /// list was cut.
    case models([ChatModel], truncated: Bool)
    /// The answer to a `resume`: this channel continues that conversation.
    case resumed(resend: Bool)
    /// A piece of the model's answer.
    case delta(String)
    case tool(ChatToolUpdate)
    /// The conversation changed, or the chat is full: this state replaces the one the app kept.
    case state(ChatState)
    case done(ChatDone)
    case failed(ChatFailure)

    /// Reads the body of one `data` frame. Nil for what this edition of the core does not write:
    /// the app and the core ship in one bundle and greet with one version (§7.5), so that is a
    /// defect of one of them.
    public init?(message: Data) {
        if let state = Self.stateAsTheCoreWritesIt(message) {
            self = .state(state)
            return
        }
        guard let read = try? JSONDecoder().decode(Wire.self, from: message) else { return nil }
        self = read.event
    }

    /// A `state` is the one large message, up to 4 MiB, and the app reads it on the thread that
    /// reads the core. The core writes `type` first and the base64 needs no unescaping, so the
    /// value is the bytes between two fixed ends, and no parser reads it. Anything else, another
    /// order of the keys included, goes through the parser.
    private static func stateAsTheCoreWritesIt(_ message: Data) -> ChatState? {
        let start = Data(#"{"type":"state","state":""#.utf8)
        let end = Data(#""}"#.utf8)
        guard message.count > start.count + end.count, message.prefix(start.count) == start,
            message.suffix(end.count) == end
        else { return nil }
        return ChatState(base64: message.dropFirst(start.count).dropLast(end.count))
    }

    private struct Wire: Decodable {
        let event: ChatEvent

        private enum Key: String, CodingKey {
            case type, models, truncated, resend, text, state, name, status, code, reason, retryable
            case call = "call_id"
            case operationID = "operation_id"
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case inReplyTo = "in_reply_to"
        }

        private struct Unread: Error {}

        init(from decoder: any Decoder) throws {
            let object = try decoder.container(keyedBy: Key.self)
            func word<Word: RawRepresentable>(_ key: Key) throws -> Word where Word.RawValue == String {
                guard let word = Word(rawValue: try object.decode(String.self, forKey: key)) else { throw Unread() }
                return word
            }
            func count(_ key: Key) throws -> Int? {
                guard let count = try object.decodeIfPresent(Int.self, forKey: key) else { return nil }
                guard count >= 0 else { throw Unread() }
                return count
            }
            switch try object.decode(String.self, forKey: .type) {
            case "models":
                let models = try object.decode([String].self, forKey: .models).map { id throws -> ChatModel in
                    guard let model = ChatModel(id) else { throw Unread() }
                    return model
                }
                event = .models(models, truncated: try object.decode(Bool.self, forKey: .truncated))
            case "resumed":
                event = .resumed(resend: try object.decode(Bool.self, forKey: .resend))
            case "delta":
                event = .delta(try object.decode(String.self, forKey: .text))
            case "tool":
                let call = try object.decode(Int.self, forKey: .call)
                guard call >= 1 else { throw Unread() }
                event = .tool(
                    ChatToolUpdate(
                        call: call,
                        name: try object.decodeIfPresent(String.self, forKey: .name),
                        status: try word(.status),
                        code: try object.decodeIfPresent(String.self, forKey: .code),
                        operationID: try object.decodeIfPresent(String.self, forKey: .operationID)
                    )
                )
            case "state":
                let text = try object.decode(String.self, forKey: .state)
                guard let state = ChatState(base64: Data(text.utf8)) else { throw Unread() }
                event = .state(state)
            case "done":
                event = .done(
                    ChatDone(
                        reason: try word(.reason),
                        inputTokens: try count(.inputTokens),
                        outputTokens: try count(.outputTokens),
                        resend: try object.decode(Bool.self, forKey: .resend)
                    )
                )
            case "error":
                let answered = try object.decodeIfPresent(String.self, forKey: .inReplyTo)
                let inReplyTo = try answered.map { name throws -> ChatRequest.Kind in
                    guard let kind = ChatRequest.Kind(rawValue: name) else { throw Unread() }
                    return kind
                }
                let resend = try object.decodeIfPresent(Bool.self, forKey: .resend)
                // The answer to a turn says whether the conversation can be sent again; no other does.
                guard (inReplyTo == .turn) == (resend != nil) else { throw Unread() }
                event = .failed(
                    ChatFailure(
                        inReplyTo: inReplyTo,
                        code: try word(.code),
                        retryable: try object.decode(Bool.self, forKey: .retryable),
                        status: try count(.status),
                        resend: resend
                    )
                )
            default:
                throw Unread()
            }
        }
    }
}
