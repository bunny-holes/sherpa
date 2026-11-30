import AppKit
import SherpaAppChat
import SwiftUI

/// The chat window (ADR-0012 구현 단계 5, contract §2 "채팅 창"): the saved chats beside the open
/// chat and its input.
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    static let shared = ChatWindowController()
    private var window: NSWindow?

    /// Shows the window, with the settings over it for a person who came to connect an AI.
    func show(settings: Bool = false) {
        let model = AppModel.shared.chat
        let window = window ?? makeWindow(model)
        self.window = window
        if settings { model.showsSettings = true }
        WindowPresence.shared.shown(window)
        model.windowShown()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        AppModel.shared.chat.windowClosed()
    }

    private func makeWindow(_ model: ChatScreenModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.title = "Sherpa Chat"
        window.isReleasedWhenClosed = false
        // Shown on the Space the person asked for it on, as the status window is.
        window.collectionBehavior = [.moveToActiveSpace]
        window.delegate = self
        let host = NSHostingView(rootView: ChatWindowView(model: model))
        // The window's size is the person's. The view says only how small it may get.
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.center()
        if AppSettings.keepsWindowFrames { _ = window.setFrameAutosaveName("SherpaChat") }
        return window
    }
}

struct ChatWindowView: View {
    @Bindable var model: ChatScreenModel

    var body: some View {
        HStack(spacing: 0) {
            ChatSidebar(model: model).frame(width: 240)
            Divider()
            ChatDetail(model: model).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 700, minHeight: 440)
        .sheet(isPresented: $model.showsSettings) {
            ChatSettingsView(model: model)
        }
        .sheet(item: Binding(get: { model.consent }, set: { if $0 == nil { model.decline() } })) { consent in
            ChatConsentView(
                consent: consent, retention: model.shot.retention, agree: { model.agree() },
                decline: { model.decline() })
        }
        .sheet(item: $model.link) { link in
            ChatLinkView(link: link, open: { model.openLink() }, cancel: { model.link = nil })
        }
    }
}

/// The saved chats, the latest turn first, between "New Chat" and the settings.
struct ChatSidebar: View {
    let model: ChatScreenModel
    @State private var deleting: ChatRecordID?

    var body: some View {
        let shot = model.shot
        VStack(spacing: 0) {
            HStack {
                Button("New Chat", systemImage: "square.and.pencil") { model.newChat() }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(shot.availability != .ready || shot.address == nil)
                Spacer(minLength: 0)
            }
            .padding(10)
            Divider()
            if let failure = shot.listFailure {
                Text("The saved chats could not be listed. \(failure.sentence)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            List(selection: Binding(get: { model.shot.chat?.id }, set: { id in if let id { model.open(id) } })) {
                ForEach(shot.entries, id: \.id) { entry in
                    ChatEntryRow(entry: entry)
                        .selectionDisabled(entry.isUnreadable)
                        .contextMenu {
                            Button("Delete…", role: .destructive) { deleting = entry.id }
                        }
                }
            }
            .listStyle(.sidebar)
            Divider()
            HStack {
                Button("Settings…", systemImage: "gearshape") { model.showsSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
                Spacer(minLength: 0)
            }
            .padding(10)
        }
        .confirmationDialog(
            "Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { id in
            Button("Delete", role: .destructive) { model.desk.delete(id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The chat is deleted from this Mac. This cannot be undone.")
        }
    }
}

extension ChatRecordEntry {
    fileprivate var isUnreadable: Bool {
        if case .unreadable = self { return true }
        return false
    }
}

struct ChatEntryRow: View {
    let entry: ChatRecordEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch entry {
            case let .chat(_, lastTurn, summary):
                Text(summary.title.isEmpty ? "Chat" : summary.title).lineLimit(1)
                // The day first: it is what the row is found by, and the provider is what a narrow
                // list cuts.
                Text("\(Self.day(lastTurn)) · \(summary.address.provider.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            case let .unreadable(_, failure):
                Text("Unreadable chat")
                Text(failure.sentence)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    /// When the chat's last turn was, from the milliseconds its record carries.
    private static func day(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000).formatted(date: .abbreviated, time: .shortened)
    }
}

/// The open chat, or why there is none.
struct ChatDetail: View {
    let model: ChatScreenModel

    var body: some View {
        let shot = model.shot
        switch shot.availability {
        case .checking:
            ProgressView()
        case .unavailable:
            ContentUnavailableView {
                Label("Chat is not available in this build", systemImage: "key.slash")
            } description: {
                Text(ChatGuide.unavailable)
            }
        case let .keychain(error):
            ContentUnavailableView {
                Label("The keychain did not answer", systemImage: "lock")
            } description: {
                Text(error.sentence)
            } actions: {
                Button("Try Again") { model.desk.refresh() }
            }
        case .ready:
            VStack(spacing: 0) {
                if let notice = shot.notice {
                    ChatNoticeRow(symbol: "exclamationmark.triangle", text: notice.sentence) {
                        Button("Dismiss") { model.desk.dismissNotice() }
                    }
                    .padding([.horizontal, .top], 12)
                }
                if let chat = shot.chat {
                    ChatHeader(model: model, chat: chat)
                    Divider()
                    if chat.transcript.items.isEmpty, chat.turn == nil {
                        Text("Ask about your calendar, reminders, mail and messages.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ChatConversation(chat: chat, model: model).id(chat.id)
                    }
                    Divider()
                    ChatComposerView(model: model, composer: shot.composer, chat: chat)
                } else {
                    ContentUnavailableView {
                        Label("No AI connected", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Choose a provider and enter your API key.")
                    } actions: {
                        Button("Connect an AI…") { model.showsSettings = true }
                    }
                }
            }
        }
    }
}

/// Where the open chat goes and with which model. The model can be chosen until the chat's
/// first turn starts (contract §7.11 "글 차례").
struct ChatHeader: View {
    let model: ChatScreenModel
    let chat: ChatSnapshot
    @State private var picksModel = false

    var body: some View {
        HStack(spacing: 10) {
            Text(chat.address.destination).font(.headline).lineLimit(1).truncationMode(.middle)
            if chat.modelIsOpen {
                Button {
                    picksModel = true
                } label: {
                    HStack(spacing: 4) {
                        Text(chat.model?.id ?? "Choose a model").lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .popover(isPresented: $picksModel, arrowEdge: .bottom) {
                    ChatModelPicker(model: model) { picksModel = false }
                }
            } else if let id = chat.model?.id {
                Text(id).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        // As tall with the model as a text as with the button that chooses it.
        .frame(minHeight: 24)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
