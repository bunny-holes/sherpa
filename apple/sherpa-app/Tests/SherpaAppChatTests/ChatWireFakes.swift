import Foundation
import SherpaAppServer

@testable import SherpaAppChat

// The server's side of a chat, as a test plays it.

/// One chat channel. It keeps what the session sent, and the test hands the session what the core
/// would write as the app's server does: one message at a time, on the caller's thread, as what
/// crossed the end once the channel ended on the app's side, and not at all once the core ended it.
final class FakeLine: ChatLine, @unchecked Sendable {
    let number: UInt64
    private let receiver: any ChatChannelReceiver
    private let lock = NSLock()
    private var messages: [Data] = []
    private var closedByApp = false
    private var end: ChatChannelEnd?

    init(number: UInt64, receiver: any ChatChannelReceiver) {
        self.number = number
        self.receiver = receiver
    }

    var sent: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages.map { String(decoding: $0, as: UTF8.self) }
    }

    var isClosedByApp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closedByApp
    }

    func send(_ message: Data) -> ChatSendOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard !closedByApp, end == nil else { return .closed }
        messages.append(message)
        return .sent
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if end == nil { closedByApp = true }
    }

    /// What the core writes on the channel. False when the session refused it.
    @discardableResult
    func core(_ message: String) -> Bool {
        lock.lock()
        let crossed = closedByApp || end == .slowConsumer || end == .shuttingDown
        let gone = end != nil && !crossed
        lock.unlock()
        // The server keeps no entry of a channel the core ended.
        if gone { return true }
        if crossed {
            receiver.receivedAfterClose(Data(message.utf8), on: number)
            return true
        }
        if receiver.received(Data(message.utf8), on: number) { return true }
        lock.lock()
        let closedMeanwhile = closedByApp
        if !closedMeanwhile { end = .slowConsumer }
        lock.unlock()
        if !closedMeanwhile { receiver.ended(.slowConsumer, on: number) }
        return false
    }

    /// The channel ends and the app did not close it.
    func ends(_ end: ChatChannelEnd) {
        lock.lock()
        guard !closedByApp, self.end == nil else {
            lock.unlock()
            return
        }
        self.end = end
        lock.unlock()
        receiver.ended(end, on: number)
    }
}

final class FakeWire: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [FakeLine] = []
    private var refusal: ChatOpenFailure?
    private var endAtOpen: ChatChannelEnd?

    var lines: [FakeLine] {
        lock.lock()
        defer { lock.unlock() }
        return opened
    }

    /// No channel opens while this is set.
    func refuse(_ failure: ChatOpenFailure?) {
        lock.lock()
        defer { lock.unlock() }
        refusal = failure
    }

    /// Every channel ends this way before the session has it, as a fifth chat does (§7.11).
    func endEachAtOpen(_ end: ChatChannelEnd?) {
        lock.lock()
        defer { lock.unlock() }
        endAtOpen = end
    }

    func open(_ receiver: any ChatChannelReceiver) -> Result<any ChatLine, ChatOpenFailure> {
        lock.lock()
        if let refusal {
            lock.unlock()
            return .failure(refusal)
        }
        let line = FakeLine(number: UInt64(opened.count + 1), receiver: receiver)
        opened.append(line)
        let end = endAtOpen
        lock.unlock()
        if let end { line.ends(end) }
        return .success(line)
    }
}
