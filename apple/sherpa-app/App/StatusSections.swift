import AppKit
import SherpaAppChat
import SherpaAppServer
import SwiftUI

// Parts of the status window that take plain values, not the app model.

/// One of the two things the first screen offers side by side: connect an AI, and turn MCP on
/// (ADR-0012 결정 6, contract §2 "첫 화면"). A tile says its state in a line and holds one control.
/// How it works is behind its help button; the window itself carries no instructions (owner
/// decision, 2026-11-22).
struct Tile<Guide: View, Control: View>: View {
    let title: String
    let state: String
    let isOn: Bool
    /// What the help button opens, as its tooltip. Nil for a tile that has no help now.
    let guideHint: String?
    @ViewBuilder let guide: () -> Guide
    @ViewBuilder let control: () -> Control
    @State private var showsGuide = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(isOn ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 9, height: 9)
                    Text(title).font(.headline)
                    Spacer(minLength: 8)
                    if let guideHint {
                        HelpLink { showsGuide = true }
                            .help(guideHint)
                            .popover(isPresented: $showsGuide, arrowEdge: .bottom) { guide() }
                    }
                }
                // As tall as the help button, so the two tiles' lines stay level without it.
                .frame(minHeight: 24)
                Text(state)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                control()
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onChange(of: guideHint) { _, hint in
            if hint == nil { showsGuide = false }
        }
    }
}

/// The chat tile: whether an AI is connected, and the way into the chat window. In a build that
/// cannot keep a key the chat is unavailable, and the tile says so (ADR-0012 "프로필이 없을 때").
struct ChatTile: View {
    let shot: ChatDeskSnapshot
    /// Opens the chat window, with its settings when the person has an AI to connect first.
    let open: (_ settings: Bool) -> Void

    var body: some View {
        Tile(
            title: "AI chat", state: state, isOn: shot.isConnected,
            guideHint: "What connecting an AI means, what is sent and what is kept"
        ) {
            ChatGuide(shot: shot)
        } control: {
            switch shot.availability {
            case .checking, .unavailable:
                Button("Connect an AI…") {}.disabled(true)
            case .keychain:
                Button("Open Chat") { open(false) }
            case .ready:
                if shot.isConnected {
                    Button("Open Chat") { open(false) }
                } else {
                    Button("Connect an AI…") { open(true) }
                }
            }
        }
    }

    private var state: String {
        switch shot.availability {
        case .checking: return "Checking the keychain…"
        case .unavailable: return "Not available in this build"
        case let .keychain(error): return error.sentence
        case .ready: break
        }
        guard let address = shot.address else { return "No AI connected" }
        guard shot.isConnected else { return "\(address.destination) · no API key" }
        return "\(address.destination) · \(shot.model?.id ?? "no model chosen")"
    }
}

/// The MCP tile (contract §2 "MCP 켜기와 연결 안내"): the switch and a short state. How to connect
/// an agent sits behind the tile's help button, shown while MCP is on.
struct MCPTile: View {
    @Binding var enabled: Bool
    let sessions: Int
    let relayPath: String

    var body: some View {
        Tile(
            title: "MCP server", state: enabled ? "On · \(sessions) connected" : "Off",
            isOn: enabled, guideHint: enabled ? "How to connect an agent" : nil
        ) {
            AgentGuide(relayPath: relayPath)
        } control: {
            Toggle("MCP server", isOn: $enabled)
                .toggleStyle(.switch)
                .labelsHidden()
        }
        .help(
            enabled
                ? "Agents that start Sherpa connect to it. Turning MCP off closes every connected session."
                : "Agents that start Sherpa are turned away until you turn MCP on."
        )
    }
}

/// How to register this app's relay with each agent Sherpa was measured with, and the relay
/// itself: the MCP tile's help popover. Every command and the path wrap rather than being cut,
/// and each has its own Copy.
struct AgentGuide: View {
    static let width: CGFloat = 520
    let relayPath: String
    @State private var agent: AgentSetup.Agent = .claudeCode

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connect an agent").font(.headline)
            Picker("Agent", selection: $agent) {
                ForEach(AgentSetup.Agent.allCases, id: \.self) { agent in
                    Text(agent.title).tag(agent)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let steps = AgentSetup.steps(for: agent, relayPath: relayPath)
            ForEach(steps, id: \.command) { step in
                Text(step.caption)
                CopyableText(step.command)
            }
            Text(
                "Run \(steps.count == 1 ? "it" : "them in order") in Terminal. \(agent.afterRegistering) "
                    + "Using the Sherpa plugin (sherpa@plug-hole)? It registers this server for you."
            )
            .font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()
            Text("The MCP server \"\(AgentSetup.serverName)\" is this command, with no arguments:")
                .fixedSize(horizontal: false, vertical: true)
            CopyableText(relayPath)
        }
        .padding(16)
        .frame(width: Self.width, alignment: .leading)
    }
}

/// A command or a path shown whole: it wraps instead of being cut with "…"
/// (bunny-holes/sherpa#52), it can be selected, and Copy puts exactly this text on the
/// pasteboard.
struct CopyableText: View {
    let text: String
    @State private var copied = false

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
            } label: {
                Text(copied ? "Copied" : "Copy").frame(minWidth: 50)
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .padding(8)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
    }
}
