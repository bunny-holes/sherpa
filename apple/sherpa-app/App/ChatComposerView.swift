import AppKit
import SherpaAppChat
import SwiftUI

/// What the person can do in the open chat, below the conversation: what the last request came
/// to, then the input, or why the chat takes no message.
struct ChatComposerView: View {
    @Bindable var model: ChatScreenModel
    let composer: ChatComposer
    let chat: ChatSnapshot
    @State private var inputHeight = ChatInput.minimumHeight

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = chat.saveFailure {
                // The chat goes on, and its next state is written again (ADR-0012 "위치와 쓰기").
                ChatNoticeRow(
                    symbol: "externaldrive.badge.exclamationmark",
                    text: "The last of this chat is not saved yet. \(failure.sentence)")
            }
            if let notice = chat.notice, !chat.noticeIsInTranscript {
                ChatNoticeRow(symbol: "exclamationmark.triangle", text: notice.sentence) {
                    if notice.pointsToSettings {
                        Button("Open Settings…") { model.showsSettings = true }
                    }
                }
            }
            switch composer {
            case .noChat:
                EmptyView()
            case let .readOnly(why):
                ChatNoticeRow(symbol: "lock", text: why.sentence) {
                    if why == .noKey {
                        Button("Open Settings…") { model.showsSettings = true }
                    }
                }
            case let .stopped(stop):
                ChatNoticeRow(symbol: "stop.circle", text: stop.sentence) {
                    Button("New Chat") { model.newChat() }
                }
            case .running, .ready:
                if resend != nil || offersSettings {
                    HStack(spacing: 8) {
                        if let resend {
                            // A turn without a new text (contract §7.11 "다시 보내기").
                            Button(resend == .continue ? "Continue" : "Send Again") { model.resend() }
                        }
                        if offersSettings {
                            Button("Open Settings…") { model.showsSettings = true }
                        }
                    }
                }
                input
            }
        }
        .padding(12)
    }

    /// The conversation's last mark says what went wrong, so this place keeps only the way to put
    /// it right.
    private var offersSettings: Bool {
        chat.noticeIsInTranscript && chat.notice?.pointsToSettings == true
    }

    private var resend: ChatResend? {
        if case let .ready(resend) = composer { return resend }
        return nil
    }

    /// One field through a turn and after it: what the person types while the model answers keeps
    /// its cursor and its composition when the turn ends. Only the button beside it changes.
    private var input: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ChatInput(text: $model.draft, height: $inputHeight, focus: model.focus) { model.send() }
                .frame(height: inputHeight)
                .overlay(alignment: .topLeading) {
                    if model.draft.isEmpty {
                        Text("Message")
                            .foregroundStyle(.tertiary)
                            .padding(.leading, ChatInput.inset.width + 5)
                            .padding(.top, ChatInput.inset.height)
                            .allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            if case let .running(stopping) = composer {
                Button("Stop", systemImage: "stop.fill") { model.stop() }
                    .labelStyle(.iconOnly)
                    .disabled(stopping)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop the turn")
            } else {
                Button("Send", systemImage: "arrow.up") { model.send() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Send (Return). Shift-Return starts a new line.")
            }
        }
    }
}

/// One line about the chat that is not part of the conversation, with what the person can do
/// about it.
struct ChatNoticeRow<Action: View>: View {
    let symbol: String
    let text: String
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .font(.callout)
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }
}

extension ChatNoticeRow where Action == EmptyView {
    init(symbol: String, text: String) {
        self.init(symbol: symbol, text: text) { EmptyView() }
    }
}

/// The input field: an AppKit text view, because the chat needs what a SwiftUI text field does
/// not give. Return sends and Shift-Return starts a line, but a Return that ends an input
/// method's composition (Korean, Japanese, Chinese) only ends the composition. The field grows
/// with its text up to a height, then scrolls.
struct ChatInput: NSViewRepresentable {
    static let minimumHeight: CGFloat = 34
    static let maximumHeight: CGFloat = 190
    static let inset = NSSize(width: 4, height: 8)

    @Binding var text: String
    @Binding var height: CGFloat
    /// Grows each time the cursor is to be put into the field.
    let focus: Int
    let onSend: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        // TextKit 1, whose layout manager says how tall the text is.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        // A text view made around a container does not hold the storage.
        coordinator.storage = storage

        let view = ChatInputTextView(frame: .zero, textContainer: container)
        view.delegate = coordinator
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .preferredFont(forTextStyle: .body)
        view.textContainerInset = Self.inset
        // A chat takes commands and code as they are typed.
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel("Message")
        view.setAccessibilityIdentifier("chat.input")
        view.string = text
        view.onWidthChange = { [weak coordinator, weak view] in
            if let view { coordinator?.measure(view) }
        }
        view.onWindow = { [weak coordinator, weak view] in
            DispatchQueue.main.async {
                if let view { coordinator?.giveCursor(to: view) }
            }
        }

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.string != text {
            // The text was changed from outside: sent, or given back by the chat. A composition
            // that is under way ends with it.
            if view.hasMarkedText() { view.inputContext?.discardMarkedText() }
            view.string = text
            coordinator.measure(view)
        }
        if coordinator.focus != focus {
            coordinator.focus = focus
            coordinator.wantsCursor = true
            // Not inside the view update this is called from.
            DispatchQueue.main.async { [weak coordinator, weak view] in
                if let view { coordinator?.giveCursor(to: view) }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInput
        var storage: NSTextStorage?
        var focus = -1
        /// The cursor is to go into the field, and has not yet: the field was in no window.
        var wantsCursor = false

        init(_ parent: ChatInput) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            if parent.text != view.string { parent.text = view.string }
            measure(view)
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            // The Return of a composition belongs to the input method.
            if view.hasMarkedText() { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                view.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            if parent.text != view.string { parent.text = view.string }
            parent.onSend()
            return true
        }

        /// Puts the cursor into the field. A field that is in no window yet keeps the wish until it
        /// is in one (`ChatInputTextView.onWindow`).
        func giveCursor(to view: NSTextView) {
            guard wantsCursor, let window = view.window else { return }
            wantsCursor = false
            window.makeFirstResponder(view)
        }

        /// Sets the field's height to its text's, between the two bounds.
        func measure(_ view: NSTextView) {
            guard let layout = view.layoutManager, let container = view.textContainer else { return }
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height + 2 * view.textContainerInset.height
            let height = min(max(used.rounded(.up), ChatInput.minimumHeight), ChatInput.maximumHeight)
            guard abs(parent.height - height) > 0.5 else { return }
            // Not inside the view update this may have been called from.
            DispatchQueue.main.async { [weak self] in
                guard let self, abs(parent.height - height) > 0.5 else { return }
                parent.height = height
            }
        }
    }
}

/// Tells when its width changed: the text wraps anew, and the field's height follows. And when it
/// came into a window, where a cursor it was to have can be put.
final class ChatInputTextView: NSTextView {
    var onWidthChange: (() -> Void)?
    var onWindow: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onWindow?() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let before = frame.width
        super.setFrameSize(newSize)
        if before != newSize.width { onWidthChange?() }
    }
}
