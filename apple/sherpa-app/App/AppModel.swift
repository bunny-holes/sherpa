import AppKit
import Foundation
import Observation
import SherpaAppChat
import SherpaAppConnection
import SherpaAppPlanner
import SherpaAppServer

/// The app's state for the menu and the status window, and the composition root that binds
/// the server's ports: the planner to the in-process EventKit code, confirmations to windows,
/// and the chat's channels to the chat desk.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let version: String
    private(set) var status: ServerStatus
    /// The MCP switch as the person set it (contract §2), the toggle's own value: the server
    /// learns of a change on `switchQueue`, in order.
    private(set) var mcpEnabled: Bool
    private(set) var setupFailure: String?
    let permissions = PermissionCenter()
    /// The chat window's state, over the desk that holds the open chat (ADR-0012 구현 단계 5).
    let chat: ChatScreenModel
    @ObservationIgnored private let chatChannels: ChatChannelSource
    @ObservationIgnored private var pruneTimer: Timer?
    @ObservationIgnored private var server: AppServer?
    @ObservationIgnored private let confirmationWindows = ConfirmationWindows()
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private let switchQueue = DispatchQueue(label: "dev.xiyo.sherpa.app-model.mcp-switch")

    private init() {
        let bootstrap = AppBootstrap.shared!
        version = bootstrap.version
        let channels = ChatChannelSource()
        chatChannels = channels
        chat = ChatScreenModel(desk: ChatScreenModel.makeDesk(channels: channels, log: AppBootstrap.logger))
        status = ServerStatus(version: bootstrap.version)
        mcpEnabled = MCPSetting.isEnabled(in: AppSettings.defaults)
        status.mcpEnabled = mcpEnabled
        setupFailure = bootstrap.setupFailure
        if let failure = bootstrap.setupFailure {
            status.listener = .failed(reason: failure)
        }
    }

    /// Starts the server once the app has finished launching.
    func start() {
        let bootstrap = AppBootstrap.shared!
        permissions.refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.permissions.refresh() }
        }
        // The saved chats can be read without a core. They are cleared of what has passed its
        // retention period now, and once a day while the app runs (ADR-0012 "보관 기한").
        let desk = chat.desk
        desk.start()
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in desk.prune() }
        guard let configuration = bootstrap.configuration, let lock = bootstrap.lock else { return }
        let server = AppServer(
            configuration: configuration, lock: lock, mcpEnabled: mcpEnabled,
            planner: InProcessPlanner(environment: ProcessInfo.processInfo.environment),
            confirmations: ConfirmationPresenter(windows: confirmationWindows),
            logger: AppBootstrap.logger,
            coreLogger: { line in AppLog.coreLine(line) },
            observe: { [weak self] status in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.status = status } }
            }
        )
        self.server = server
        chatChannels.set(server)
        DispatchQueue.global().async { server.start() }
    }

    /// The toggle in the menu and the status window. Off closes every agent session (§7.6).
    func setMCPEnabled(_ enabled: Bool) {
        guard enabled != mcpEnabled else { return }
        mcpEnabled = enabled
        MCPSetting.set(enabled, in: AppSettings.defaults)
        guard let server else { return }
        switchQueue.async { server.setMCPEnabled(enabled) }
    }

    var canRestartCore: Bool {
        server != nil && (status.core == .failed || status.core == .incompatible)
    }

    func restartCore() {
        guard let server else { return }
        DispatchQueue.global().async { server.restartCore() }
    }

    /// §7.10 on quit. Calls `done` on the main thread when the core and sockets are closed.
    func shutdown(done: @escaping @MainActor () -> Void) {
        refreshTimer?.invalidate()
        pruneTimer?.invalidate()
        let desk = chat.desk
        let server = server
        DispatchQueue.global().async {
            // The open chat first: its channel closes and what it kept is written while the
            // server still carries the close to the core.
            desk.shutdown()
            server?.shutdown()
            // Not DispatchQueue.main: applicationShouldTerminate answers .terminateLater, and
            // AppKit then waits in a nested run loop. Started from a main-queue block (the
            // SIGTERM source), that loop cannot drain the main queue, so the app waited forever
            // (2026-11-21). A run loop block runs inside the nested loop too.
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { done() } }
        }
    }

    var coreSummary: String {
        if status.shuttingDown { return "Shutting down" }
        switch status.listener {
        case let .failed(reason): return "Socket unavailable (\(reason))"
        case .stopped: return "Stopped"
        case .starting, .listening: break
        }
        switch status.core {
        case .starting: return "Starting the core…"
        case .ready: return "Ready"
        case .failed: return "Core stopped after repeated failures"
        case .incompatible: return "Core version does not match the app"
        case .stopped: return "Core stopped"
        }
    }

    /// Where an agent's MCP configuration points (contract §2): this app's own relay.
    var relayPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/sherpa-relay").path
    }
}
