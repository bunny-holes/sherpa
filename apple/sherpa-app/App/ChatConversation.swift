import AppKit
import Observation
import SherpaAppChat
import SwiftUI

/// The conversation of the open chat: what is kept, then the turn that runs. A row keeps its
/// place when the core's next state moves it from the turn into what is kept, so what the row
/// has read of its answer stays. The rows are not made lazily, for the same reason: a row that
/// left the screen would read its answer again when it came back, and jump as it did. A
/// conversation is bounded by the core's limit (contract §7.11 "대화 한도").
struct ChatConversation: View {
    private static let whole = "conversation"

    let chat: ChatSnapshot
    let model: ChatScreenModel
    @State private var place = ChatScrollPlace()

    private var rows: [ChatTranscript.Item] {
        var rows = chat.transcript.items
        if let turn = chat.turn {
            if let text = turn.text { rows.append(.person(text)) }
            rows += turn.items
        }
        return rows
    }

    var body: some View {
        let rows = rows
        GeometryReader { visible in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, item in
                            ChatRowView(item: item)
                        }
                        if let turn = chat.turn {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(turn.isStopping ? "Stopping…" : "Working…").foregroundStyle(.secondary)
                            }
                        } else if let tokens = Self.tokens(of: chat.closingDone) {
                            Text(tokens).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 760, alignment: .leading)
                    // A conversation shorter than the window starts at the window's top.
                    .frame(maxWidth: .infinity, minHeight: visible.size.height, alignment: .top)
                    .id(Self.whole)
                    .onGeometryChange(for: ChatScrollPlace.Reading?.self) { content in
                        content.bounds(of: .scrollView).map {
                            ChatScrollPlace.Reading(offset: $0.minY, below: content.size.height - $0.maxY)
                        }
                    } action: { reading in
                        if let reading, place.moved(to: reading) { proxy.scrollTo(Self.whole, anchor: .bottom) }
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: chat.turn != nil) { _, runs in
                    // What the person sent is shown wherever they were reading.
                    guard runs else { return }
                    place.follows = true
                    proxy.scrollTo(Self.whole, anchor: .bottom)
                }
                .onChange(of: visible.size.height) {
                    if place.follows { proxy.scrollTo(Self.whole, anchor: .bottom) }
                }
            }
        }
        // A link in an answer opens nothing by itself: the person is shown where it leads first
        // (ADR-0012 "위험" 2).
        .environment(
            \.openURL,
            OpenURLAction { url in
                model.follow(url)
                return .handled
            })
    }

    /// The tokens of the last turn as the provider told them. No price: Sherpa does not know the
    /// person's plan (ADR-0012 "비용과 모델 선택").
    private static func tokens(of done: ChatDone?) -> String? {
        guard let done else { return nil }
        switch (done.inputTokens, done.outputTokens) {
        case let (input?, output?): return "\(input.formatted()) tokens in · \(output.formatted()) out"
        case let (input?, nil): return "\(input.formatted()) tokens in"
        case let (nil, output?): return "\(output.formatted()) tokens out"
        case (nil, nil): return nil
        }
    }
}

/// Where the conversation is in its scroll view, and whether it follows its end. A SwiftUI scroll
/// view anchored at its bottom follows an answer as it grows and lets go once the person scrolls
/// away, but it keeps its offset when the space it has gets shorter: the input field grew by four
/// lines and the last rows went under it (measured 2026-12-01 on macOS 27.3). So the conversation
/// brings its own end back then, and whenever it is at its end again after the person came back
/// to it. Not observed: nothing is drawn from it.
@MainActor
final class ChatScrollPlace {
    struct Reading: Equatable, Sendable {
        /// How far the visible part is from the conversation's start.
        var offset: CGFloat
        /// How much of the conversation is below the visible part.
        var below: CGFloat
    }

    /// How much may be below the visible part while the conversation still counts as at its end.
    private static let slack: CGFloat = 4

    var follows = true
    private var offset: CGFloat = 0

    /// Takes where the conversation is now, and says whether its end is to be brought back.
    func moved(to now: Reading) -> Bool {
        if now.offset < offset - 0.5 {
            // Toward the start: the person scrolled, unless the end came along because the
            // conversation or the space for it changed.
            follows = now.below <= Self.slack
        } else if now.below <= Self.slack {
            follows = true
        }
        offset = now.offset
        return follows && now.below > 0.5
    }
}

struct ChatRowView: View {
    let item: ChatTranscript.Item

    var body: some View {
        switch item {
        case let .person(text):
            HStack {
                Spacer(minLength: 60)
                Text(text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
            }
        case let .answer(text):
            ChatAnswerView(text: text)
        case let .tool(line):
            HStack(spacing: 6) {
                if line.status == .started {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: line.status.symbol)
                }
                Text(line.name ?? "A tool Sherpa does not have").font(.system(.callout, design: .monospaced))
                Text(line.code.map { "\(line.status.title) (\($0))" } ?? line.status.title)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        case let .ending(ending):
            Label(ending.sentence, systemImage: Self.isStop(ending) ? "stop.circle" : "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private static func isStop(_ ending: ChatTurnEnding) -> Bool {
        if case .done(.aborted) = ending { return true }
        return false
    }
}

/// What one row has read of its answer. Reading is Markdown parsing, which took up to 0.43 s for
/// the longest answer it reads (contract §7.11 "모델 답 그리기"), so it happens off the main
/// thread, one reading at a time: an answer that grows is read again when the reading before it
/// is done, and shows what was read last until then.
@MainActor
@Observable
final class ChatAnswerBlocks {
    private(set) var blocks: [ChatMarkdownBlock]?
    @ObservationIgnored private var read: String?
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var isReading = false

    func take(_ text: String) {
        guard text != read else {
            wanted = nil
            return
        }
        // Another answer in this row's place: nothing of the one before is shown for it.
        if let read, !text.hasPrefix(read) {
            blocks = nil
            self.read = nil
        }
        wanted = text
        guard !isReading else { return }
        isReading = true
        Task { [weak self] in
            while let text = self?.wanted {
                self?.wanted = nil
                let blocks = await Task.detached(priority: .userInitiated) { ChatMarkdown.blocks(text) }.value
                self?.blocks = blocks
                self?.read = text
            }
            self?.isReading = false
        }
    }
}

struct ChatAnswerView: View {
    let text: String
    @State private var reading = ChatAnswerBlocks()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let blocks = reading.blocks {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    ChatBlockView(block: block)
                }
            } else {
                // Until the first reading is done the answer is the text the model wrote.
                Text(text).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: text, initial: true) { _, text in
            reading.take(text)
        }
        .contextMenu {
            Button("Copy Answer") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
}

/// One block of an answer. Nothing here fetches: an image is its alternative text and HTML is
/// the text the model wrote, as the reader left them.
struct ChatBlockView: View {
    let block: ChatMarkdownBlock

    var body: some View {
        switch block {
        case let .paragraph(text):
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        case let .heading(level, text):
            Text(text)
                .font(level <= 1 ? .title2 : level == 2 ? .title3 : .headline)
                .fontWeight(.semibold)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case let .listItem(depth, marker, text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker ?? "")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 18, alignment: .trailing)
                Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(max(depth - 1, 0)) * 18)
        case let .quote(depth, text):
            Text(text)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 3) }
                .padding(.leading, CGFloat(max(depth - 1, 0)) * 12)
        case let .code(language, code):
            VStack(alignment: .leading, spacing: 0) {
                if let language {
                    Text(language).font(.caption).foregroundStyle(.secondary).padding([.top, .horizontal], 10)
                }
                ScrollView(.horizontal) {
                    Text(code)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(10)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
        case let .table(rows):
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, cells in
                    GridRow {
                        ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                            Text(cell)
                                .fontWeight(index == 0 ? .semibold : .regular)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if index == 0 { Divider() }
                }
            }
        case .rule:
            Divider()
        }
    }
}
