import Foundation

/// One block of a model's answer, as the chat screen draws it.
public enum ChatMarkdownBlock: Equatable, Sendable {
    case paragraph(AttributedString)
    case heading(level: Int, AttributedString)
    /// One paragraph of a list item, `depth` lists deep. The marker is nil for a later paragraph of an
    /// item that has shown its marker.
    case listItem(depth: Int, marker: String?, AttributedString)
    case quote(depth: Int, AttributedString)
    case code(language: String?, String)
    /// The rows of a table, the header first.
    case table([[AttributedString]])
    case rule
}

/// A model's answer read as Markdown for the chat screen (ADR-0012 구현 단계 5, "위험" 2).
///
/// Drawing an answer fetches nothing: an image stays its alternative text, and HTML stays the text
/// the model wrote. A link is kept only when it is `http` or `https`, so no answer hands the person a
/// link that opens a file or another app, and the screen asks before it opens one. What leaves the
/// Mac for an answer is then what the person chose to open.
public enum ChatMarkdown {
    /// An answer longer than this is drawn as plain text: the screen reads the answer again as it
    /// grows, and a core that does not stop writing must not stall it. An answer of this size took
    /// up to 0.43 s to read where it was measured (contract §7.11 "모델 답 그리기"), so the screen
    /// reads off the main thread.
    public static let maximumParsedBytes = 256 * 1_024

    /// Whether the screen may offer to open the link.
    public static func isOpenable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return !(url.host() ?? "").isEmpty
    }

    public static func blocks(_ text: String) -> [ChatMarkdownBlock] {
        guard text.utf8.count <= maximumParsedBytes else { return [.paragraph(AttributedString(text))] }
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .full
        options.failurePolicy = .returnPartiallyParsedIfPossible
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            return [.paragraph(AttributedString(text))]
        }
        var reader = Reader()
        for run in parsed.runs {
            reader.take(String(parsed[run.range].characters), run)
        }
        return reader.finished()
    }

    private enum Shape: Equatable {
        case paragraph
        case heading(Int)
        case listItem(depth: Int, item: Int, marker: String)
        case quote(Int)
        case code(String?)
        case cell(table: Int, row: Int, column: Int)
        case rule
    }

    private struct Reader {
        var blocks: [ChatMarkdownBlock] = []
        /// The block the runs are in, by the identity of its innermost part.
        private var identity: Int?
        private var shape = Shape.paragraph
        private var text = AttributedString()
        private var plain = ""
        /// The table whose cells are being read, and its rows as they fill.
        private var table: Int?
        private var rows: [(row: Int, cells: [AttributedString])] = []
        /// The list items that have shown their marker.
        private var marked: Set<Int> = []

        mutating func take(_ characters: String, _ run: AttributedString.Runs.Run) {
            let parts = run.presentationIntent?.components ?? []
            let innermost = parts.first?.identity
            if innermost != identity {
                close()
                identity = innermost
                shape = Self.shape(of: parts)
            }
            if case .code = shape {
                plain += characters
                return
            }
            text.append(Self.inline(characters, run))
        }

        mutating func finished() -> [ChatMarkdownBlock] {
            close()
            closeTable()
            return blocks
        }

        private mutating func close() {
            defer {
                text = AttributedString()
                plain = ""
            }
            guard identity != nil || !text.characters.isEmpty else { return }
            if case let .cell(id, row, column) = shape {
                if table != id {
                    closeTable()
                    table = id
                }
                if rows.last?.row != row { rows.append((row, [])) }
                // An empty cell brings no run, so the cell after it would take its place.
                while rows[rows.count - 1].cells.count < column {
                    rows[rows.count - 1].cells.append(AttributedString())
                }
                rows[rows.count - 1].cells.append(text)
                return
            }
            closeTable()
            switch shape {
            case .paragraph:
                // A block of HTML comes as the text the model wrote, with the line feed that ended it.
                while text.characters.last == "\n" { text.characters.removeLast() }
                if !text.characters.isEmpty { blocks.append(.paragraph(text)) }
            case let .heading(level): blocks.append(.heading(level: level, text))
            case let .listItem(depth, item, marker):
                blocks.append(.listItem(depth: depth, marker: marked.insert(item).inserted ? marker : nil, text))
            case let .quote(depth): blocks.append(.quote(depth: depth, text))
            case let .code(language):
                blocks.append(.code(language: language, plain.hasSuffix("\n") ? String(plain.dropLast()) : plain))
            case .rule: blocks.append(.rule)
            case .cell: break
            }
        }

        private mutating func closeTable() {
            guard table != nil else { return }
            let columns = rows.map(\.cells.count).max() ?? 0
            blocks.append(
                .table(rows.map { $0.cells + Array(repeating: AttributedString(), count: columns - $0.cells.count) }))
            table = nil
            rows = []
        }

        /// The innermost part comes first. A code block or a table inside a list or a quote is drawn
        /// as a code block or a table.
        private static func shape(of parts: [PresentationIntent.IntentType]) -> Shape {
            var lists = 0
            var quotes = 0
            var item: (identity: Int, ordinal: Int, ordered: Bool)?
            var row: Int?
            var column = 0
            for (index, part) in parts.enumerated() {
                switch part.kind {
                case let .codeBlock(language): return .code(language.flatMap { $0.isEmpty ? nil : $0 })
                case let .header(level): return .heading(level)
                case .thematicBreak: return .rule
                case let .tableCell(index): column = index
                case .tableHeaderRow, .tableRow: row = part.identity
                case .table: return .cell(table: part.identity, row: row ?? part.identity, column: column)
                case .orderedList, .unorderedList: lists += 1
                case let .listItem(ordinal):
                    guard item == nil else { break }
                    var ordered = false
                    if index + 1 < parts.count, case .orderedList = parts[index + 1].kind { ordered = true }
                    item = (part.identity, ordinal, ordered)
                case .blockQuote: quotes += 1
                default: break
                }
            }
            if let item {
                return .listItem(
                    depth: max(lists, 1), item: item.identity, marker: item.ordered ? "\(item.ordinal)." : "•")
            }
            return quotes > 0 ? .quote(quotes) : .paragraph
        }

        /// The run as the screen draws it: its emphasis, a link the screen may offer, and nothing
        /// that would fetch.
        private static func inline(_ characters: String, _ run: AttributedString.Runs.Run) -> AttributedString {
            let intent = run.inlinePresentationIntent ?? []
            // One line break in what the model wrote is one on the screen, as in a chat.
            var piece = AttributedString(intent.contains(.softBreak) || intent.contains(.lineBreak) ? "\n" : characters)
            let kept = intent.intersection([.emphasized, .stronglyEmphasized, .code, .strikethrough])
            if !kept.isEmpty { piece.inlinePresentationIntent = kept }
            if let link = run.link, ChatMarkdown.isOpenable(link) { piece.link = link }
            return piece
        }
    }
}
