import Darwin
import Foundation
import SherpaAppChat
import SherpaAppConnection
import SherpaAppPlanner
import SherpaAppServer

// The socket server of Sherpa.app without its menu, for the process tests of contract
// §13.2. It reads the same DEBUG test variables as the app and answers confirmations with a
// scripted decision. A release build only prints the configuration it resolves, so the gate
// can give it every test variable and see that a release build ignores them.
//
// The MCP switch starts as `--mcp on|off` says, off without it as in the app's first launch,
// and a line `mcp on` or `mcp off` on standard input turns it as the app's toggle does.
//
// The lines `chat open`, `chat send N <message>` and `chat close N` stand for the app's chat
// (contract §7.11): they open a chat channel, send one body on channel N and close it. The
// receiver of a channel logs what it hears. `chat refuse N` makes it turn the next message
// away as a full queue does, and `--chat-state-delay <seconds>` is how long it takes to keep a
// conversation state.
//
// With `--chats <folder>` the lines that begin with `session` drive the app's chat sessions over
// those channels and keep their chats in that folder: see `SessionBoard`.

/// `--print-configuration`: what this build resolves from its environment, one field a line.
func printConfiguration() -> Never {
    let directory = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
    guard
        let configuration = try? AppServerConfiguration.resolve(
            executableDirectory: directory, version: "0.0.0", environment: ProcessInfo.processInfo.environment
        )
    else {
        FileHandle.standardError.write(Data("[testhost:config:resolve] reason=home_unavailable\n".utf8))
        exit(70)
    }
    print("socket=\(configuration.socket.socketPath)")
    print("socket_override=\(configuration.socket.isOverride)")
    print("core=\(configuration.corePath)")
    print("core_requirement=\(configuration.coreRequirement)")
    print("relay_requirement=\(configuration.relayRequirement)")
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "--print-configuration" { printConfiguration() }

#if DEBUG
struct ScriptedConfirmations: ConfirmationPort {
    let decision: ConfirmationDecision?
    let logger: SherpaLogger

    func present(
        _ request: ConfirmationRequest, from kind: MuxChannelKind,
        decide: @escaping @Sendable (ConfirmationDecision) -> Void
    ) {
        logger.info(
            "testhost:confirm:present",
            "id=\(request.id) lines=\(request.lines.count) channel=\(request.channel) kind=\(kind.rawValue)")
        guard let decision else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { decide(decision) }
    }

    func withdraw(id: UInt64) {
        logger.info("testhost:confirm:withdraw", "id=\(id)")
    }

    func withdrawAll() {
        logger.info("testhost:confirm:withdraw-all")
    }
}

/// The fields of a chat message a test looks for. A test program's log: the app's receiver logs
/// nothing of a message.
func chatFields(_ message: Data) -> String {
    guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else { return "type=none" }
    var fields = "type=\(logToken(object["type"] as? String))"
    for key in ["in_reply_to", "code"] {
        if let value = object[key] as? String { fields += " \(key)=\(logToken(value))" }
    }
    return fields
}

final class LoggingChatReceiver: ChatChannelReceiver, @unchecked Sendable {
    private let logger: SherpaLogger
    private let stateDelay: Double
    private let lock = NSLock()
    private var refusing = false

    init(logger: SherpaLogger, stateDelay: Double) {
        self.logger = logger
        self.stateDelay = stateDelay
    }

    func refuseNext() {
        lock.withLock { refusing = true }
    }

    func received(_ message: Data, on channel: UInt64) -> Bool {
        let refuse = lock.withLock {
            defer { refusing = false }
            return refusing
        }
        guard !refuse else {
            logger.info("testhost:chat:received", "channel=\(channel) status=refused bytes=\(message.count)")
            return false
        }
        let fields = chatFields(message)
        if fields.hasPrefix("type=state") {
            // The time the state takes to reach the disk.
            if stateDelay > 0 { Thread.sleep(forTimeInterval: stateDelay) }
            logger.info("testhost:chat:state", "channel=\(channel) status=kept bytes=\(message.count)")
        } else {
            logger.info("testhost:chat:received", "channel=\(channel) \(fields) bytes=\(message.count)")
        }
        return true
    }

    func receivedAfterClose(_ message: Data, on channel: UInt64) {
        logger.info("testhost:chat:late", "channel=\(channel) \(chatFields(message)) bytes=\(message.count)")
    }

    func ended(_ end: ChatChannelEnd, on channel: UInt64) {
        logger.info("testhost:chat:ended", "channel=\(channel) \(end.logFields)")
    }
}

signal(SIGPIPE, SIG_IGN)
let environment = ProcessInfo.processInfo.environment
let logger = SherpaLogger.standardError(threshold: LogLevel.threshold(environment: environment))
var version = "0.0.0"
var decision: ConfirmationDecision? = .approved
var timing = ServerTiming()
var mcpEnabled = false
var chatStateDelay = 0.0
var chatFolder: String?
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let name = arguments.removeFirst()
    guard let value = arguments.first else {
        logger.error("testhost:cli:arguments", "reason=missing_value")
        exit(64)
    }
    arguments.removeFirst()
    switch name {
    case "--version": version = value
    case "--confirm": decision = value == "ignore" ? nil : ConfirmationDecision(rawValue: value)
    case "--restart-scale": timing.restartScale = Double(value) ?? 1
    case "--hello-timeout": timing.helloTimeout = Double(value) ?? 10
    case "--exit-handling-delay": timing.exitHandlingDelay = Double(value) ?? 0
    case "--chat-state-delay": chatStateDelay = Double(value) ?? 0
    case "--chats": chatFolder = value
    case "--mcp":
        guard value == "on" || value == "off" else {
            logger.error("testhost:cli:arguments", "reason=invalid_mcp_value")
            exit(64)
        }
        mcpEnabled = value == "on"
    default:
        logger.error("testhost:cli:arguments", "reason=unknown_argument")
        exit(64)
    }
}

let executableDirectory = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
var configuration: AppServerConfiguration
do {
    configuration = try AppServerConfiguration.resolve(
        executableDirectory: executableDirectory, version: version, environment: environment
    )
} catch {
    logger.error("testhost:config:resolve", "reason=home_unavailable")
    exit(70)
}
configuration.timing = timing

let lock: InstanceLock
switch InstanceLock.acquire(location: configuration.socket) {
case let .acquired(acquired):
    lock = acquired
case .heldByAnotherProcess:
    logger.info("app:lock:acquire", "status=held_by_another_process")
    exit(0)
case let .failed(step, code):
    logger.error("app:lock:acquire", "status=failed step=\(step) errno=\(code)")
    exit(70)
}

let server = AppServer(
    configuration: configuration, lock: lock, mcpEnabled: mcpEnabled,
    planner: InProcessPlanner(environment: environment),
    confirmations: ScriptedConfirmations(decision: decision, logger: logger), logger: logger,
    coreLogger: { @Sendable line in FileHandle.standardError.write(Data(("core: " + line + "\n").utf8)) },
    observe: { @Sendable status in
        logger.debug("testhost:status", "core=\(status.core.rawValue) sessions=\(status.sessions)")
    }
)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
signal(SIGTERM, SIG_IGN)
terminate.setEventHandler { @Sendable in
    server.shutdown()
    exit(0)
}
terminate.resume()
let stateDelay = chatStateDelay
let board = chatFolder.map { SessionBoard(server: server, folder: $0, logger: logger) }
Thread.detachNewThread {
    var chats: [UInt64: (channel: ChatChannel, receiver: LoggingChatReceiver)] = [:]
    while let line = readLine() {
        if let board, board.run(line) { continue }
        switch line {
        case "mcp on": server.setMCPEnabled(true)
        case "mcp off": server.setMCPEnabled(false)
        case "chat open":
            let receiver = LoggingChatReceiver(logger: logger, stateDelay: stateDelay)
            switch server.openChat(receiver: receiver) {
            case let .success(channel):
                chats[channel.number] = (channel, receiver)
                logger.info("testhost:chat:open", "channel=\(channel.number)")
            case .failure(.shuttingDown):
                logger.warn("testhost:chat:open", "status=failed reason=shutting_down")
            case .failure(.coreNotReady):
                logger.warn("testhost:chat:open", "status=failed reason=core_not_ready")
            }
        default:
            // `chat send N <message>`, `chat close N`, `chat refuse N`.
            let words = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
            guard words.count >= 3, words[0] == "chat", let number = UInt64(words[2]), let chat = chats[number] else {
                logger.warn("testhost:control:read", "reason=unknown_command")
                continue
            }
            switch words[1] {
            case "send":
                let message = Data((words.count == 4 ? words[3] : "").utf8)
                let outcome = chat.channel.send(message)
                logger.info(
                    "testhost:chat:send", "channel=\(number) outcome=\(outcome.rawValue) bytes=\(message.count)")
            case "close":
                chat.channel.close()
                logger.info("testhost:chat:close", "channel=\(number)")
            case "refuse":
                chat.receiver.refuseNext()
            default:
                logger.warn("testhost:control:read", "reason=unknown_command")
            }
        }
    }
}
server.start()
dispatchMain()
#else
FileHandle.standardError.write(Data("sherpa-app-testhost runs only in a DEBUG build\n".utf8))
exit(70)
#endif
