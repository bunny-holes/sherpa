import Foundation
import SherpaAppConnection

/// How a chat channel ended without the app closing it (contract §7.11).
public enum ChatChannelEnd: Sendable, Equatable {
    /// The core closed the channel, with the reason its `close` named: `chat_limit` when it
    /// served four chats already, `unsupported_kind` from a core that serves none.
    case closedByCore(reason: String?)
    /// The core ended. The conversation lived in it, so the chat goes on only on a new channel
    /// that resumes the last state the app kept (§7.8).
    case coreEnded
    /// The app is ending (§7.10).
    case shuttingDown
    /// The receiver refused a message: what it holds for the screen passed its limit (§7.7).
    case slowConsumer

    /// For a log line. The reason is the core's word, so it is written as a log token.
    public var logFields: String {
        switch self {
        case let .closedByCore(reason): "end=closed_by_core reason=\(logToken(reason))"
        case .coreEnded: "end=core_ended"
        case .shuttingDown: "end=shutting_down"
        case .slowConsumer: "end=slow_consumer"
        }
    }
}

/// The app's end of one chat channel. The server calls it on the thread that reads the core,
/// one call at a time for a channel and in the order the core wrote, and reads no further frame
/// of the core until the call returns. So a receiver keeps a conversation state before it
/// returns (§7.11 "대화 상태": the work request that follows a state runs only once that state
/// is kept), and it never waits for the main thread.
///
/// The server holds the receiver of a channel that ended on this side until that core ends: the
/// core does not answer a `close`, so nothing tells the server that no frame can cross it any
/// more. A receiver therefore holds what keeps a state, not the screen of its chat.
public protocol ChatChannelReceiver: AnyObject, Sendable {
    /// One `sherpa.chat.v1` message of the open channel. False when the receiver cannot take
    /// it; the channel then ends as `slow_consumer`.
    func received(_ message: Data, on channel: UInt64) -> Bool
    /// A message that crossed the end of the channel on this side (§7.3): the app had closed it,
    /// or ended it as `slow_consumer`, before the core read that. A conversation state among
    /// them is still the chat's.
    func receivedAfterClose(_ message: Data, on channel: UInt64)
    /// The channel ended and the app did not close it. Called once; `received` is not called
    /// after it.
    func ended(_ end: ChatChannelEnd, on channel: UInt64)
}

/// Why no chat channel was opened.
public enum ChatOpenFailure: Error, Sendable, Equatable {
    case shuttingDown
    /// No core is ready: it is starting, has failed, or does not match the app.
    case coreNotReady
}

/// What became of a message the app sent on a chat channel.
public enum ChatSendOutcome: String, Sendable, Equatable {
    case sent
    /// The channel has ended, or its core has.
    case closed
    /// Not the body of a `data` frame: empty, over 4 MiB, or holding a line feed (§7.2, §7.4).
    case invalid
}

/// An open chat channel, as `AppServer.openChat` returns it.
public final class ChatChannel: Sendable {
    private weak let server: AppServer?
    private let entry: ChatEntry

    init(server: AppServer, entry: ChatEntry) {
        self.server = server
        self.entry = entry
    }

    /// The channel's number (§7.2). A core that starts again counts from 1 again, so the number
    /// names this chat only while its core runs.
    public var number: UInt64 { entry.number }

    /// Sends one `sherpa.chat.v1` message as a `data` frame.
    public func send(_ message: Data) -> ChatSendOutcome {
        server?.sendChat(message, on: entry) ?? .closed
    }

    /// Closes the channel: the core stops what runs on it and writes nothing more (§7.11). What
    /// the core wrote before it read the close still reaches `receivedAfterClose`. Closing a
    /// channel that has ended does nothing.
    public func close() {
        server?.closeChat(entry)
    }

    /// Whether `message` can be the body of a `data` frame (§7.2, §7.4).
    public static func isDataBody(_ message: Data) -> Bool {
        !message.isEmpty && message.count <= MuxLimits.data && !message.contains(0x0a)
    }
}

/// One chat channel in the server's tables. Its lock orders what the receiver hears: one call
/// at a time, and nothing of an open channel once it has ended. The lock is recursive because
/// a receiver may close its channel from inside a call.
final class ChatEntry: @unchecked Sendable {
    let number: UInt64
    let generation: Int
    private let receiver: any ChatChannelReceiver
    private let delivery = NSRecursiveLock()
    private var open = true

    init(number: UInt64, generation: Int, receiver: any ChatChannelReceiver) {
        self.number = number
        self.generation = generation
        self.receiver = receiver
    }

    /// A message the core wrote. False when the receiver refused it: the channel has then ended
    /// as `slow_consumer` and the receiver has heard so.
    func deliver(_ message: Data) -> Bool {
        delivery.lock()
        defer { delivery.unlock() }
        guard open else {
            receiver.receivedAfterClose(message, on: number)
            return true
        }
        if receiver.received(message, on: number) { return true }
        // The receiver may have closed the channel itself while it refused.
        guard open else { return true }
        open = false
        receiver.ended(.slowConsumer, on: number)
        return false
    }

    /// The app closes the channel. False when it had ended already.
    func close() -> Bool {
        delivery.lock()
        defer { delivery.unlock() }
        guard open else { return false }
        open = false
        return true
    }

    /// The channel ended on its own. The receiver hears of it unless the channel had ended.
    func end(_ end: ChatChannelEnd) {
        delivery.lock()
        defer { delivery.unlock() }
        guard open else { return }
        open = false
        receiver.ended(end, on: number)
    }
}
