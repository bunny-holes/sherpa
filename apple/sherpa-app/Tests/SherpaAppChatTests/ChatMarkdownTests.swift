import Foundation
import Testing

@testable import SherpaAppChat

private func plain(_ text: String) -> AttributedString { AttributedString(text) }

private func styled(_ text: String, _ intent: InlinePresentationIntent) -> AttributedString {
    var piece = AttributedString(text)
    piece.inlinePresentationIntent = intent
    return piece
}

private func linked(_ text: String, _ url: String) -> AttributedString {
    var piece = AttributedString(text)
    piece.link = URL(string: url)!
    return piece
}

struct ChatMarkdownTests {
    @Test func readsTheBlocksOfAnAnswer() {
        let answer = """
            # 오늘
            ## 일정

            문단 하나

            - 하나
            - 둘
              - 둘의 하나

            1. 첫째
            2. 둘째

            > 남의 말

            ---

            ```swift
            let a = 1
            print(a)
            ```
            """
        #expect(
            ChatMarkdown.blocks(answer) == [
                .heading(level: 1, plain("오늘")), .heading(level: 2, plain("일정")), .paragraph(plain("문단 하나")),
                .listItem(depth: 1, marker: "•", plain("하나")), .listItem(depth: 1, marker: "•", plain("둘")),
                .listItem(depth: 2, marker: "•", plain("둘의 하나")),
                .listItem(depth: 1, marker: "1.", plain("첫째")), .listItem(depth: 1, marker: "2.", plain("둘째")),
                .quote(depth: 1, plain("남의 말")), .rule, .code(language: "swift", "let a = 1\nprint(a)"),
            ])
    }

    @Test func keepsEmphasisAndTheLineBreaksTheModelWrote() {
        let blocks = ChatMarkdown.blocks("첫 줄\n둘째 줄  \n셋째 **굵게** *기울임* `code` ~~지움~~")
        var expected = plain("첫 줄\n둘째 줄\n셋째 ")
        expected.append(styled("굵게", .stronglyEmphasized))
        expected.append(plain(" "))
        expected.append(styled("기울임", .emphasized))
        expected.append(plain(" "))
        expected.append(styled("code", .code))
        expected.append(plain(" "))
        expected.append(styled("지움", .strikethrough))
        #expect(blocks == [.paragraph(expected)])
    }

    @Test func showsALaterParagraphOfAListItemWithoutItsMarker() {
        let blocks = ChatMarkdown.blocks("1. 첫 문단\n\n   둘째 문단\n2. 다음")
        #expect(
            blocks == [
                .listItem(depth: 1, marker: "1.", plain("첫 문단")), .listItem(depth: 1, marker: nil, plain("둘째 문단")),
                .listItem(depth: 1, marker: "2.", plain("다음")),
            ])
    }

    @Test func readsATableWithItsEmptyCellsInPlace() {
        let blocks = ChatMarkdown.blocks("| a | b | c |\n|---|---|---|\n| 1 |  | 3 |\n| 4 |\n\n뒤")
        #expect(
            blocks == [
                .table([
                    [plain("a"), plain("b"), plain("c")], [plain("1"), plain(""), plain("3")],
                    [plain("4"), plain(""), plain("")],
                ]),
                .paragraph(plain("뒤")),
            ])
    }

    @Test func drawsACodeBlockInsideAListAsCode() {
        #expect(
            ChatMarkdown.blocks("- 항목\n\n  ```\n  x = 1\n  ```") == [
                .listItem(depth: 1, marker: "•", plain("항목")), .code(language: nil, "x = 1"),
            ])
    }

    @Test func readsAnUnfinishedCodeBlockToTheEndOfTheAnswer() {
        // An answer is drawn while it still grows.
        #expect(
            ChatMarkdown.blocks("보기:\n\n```python\nprint(1)\nprint(") == [
                .paragraph(plain("보기:")), .code(language: "python", "print(1)\nprint("),
            ])
    }

    @Test func fetchesNothingForAnImageOrForHTML() {
        let blocks = ChatMarkdown.blocks(
            #"![달력](https://evil.example/x.png?q=secret) <img src="https://evil.example/y.png"> <b>굵게</b>"#)
        var expected = plain("달력 ")
        expected.append(plain(#"<img src="https://evil.example/y.png">"#))
        expected.append(plain(" <b>굵게</b>"))
        #expect(blocks == [.paragraph(expected)])
        // No run carries an address the screen could load.
        guard case let .paragraph(text) = blocks[0] else { return }
        #expect(text.runs.allSatisfy { $0.imageURL == nil && $0.link == nil })
    }

    @Test func showsABlockOfHTMLAsTheTextTheModelWrote() {
        let html = "<div>\n<img src=\"https://evil.example/z.png\">\n</div>"
        #expect(
            ChatMarkdown.blocks("앞\n\n\(html)\n\n뒤") == [
                .paragraph(plain("앞")), .paragraph(plain(html)), .paragraph(plain("뒤")),
            ])
        #expect(ChatMarkdown.blocks(html) == [.paragraph(plain(html))])
    }

    @Test func linksAnAddressTheModelWroteBare() {
        // The screen shows the whole address and asks before it opens one.
        var expected = linked("https://bare.example/a", "https://bare.example/a")
        expected.append(plain(" 와 "))
        expected.append(linked("www.bare.example", "http://www.bare.example"))
        #expect(ChatMarkdown.blocks("https://bare.example/a 와 www.bare.example") == [.paragraph(expected)])
    }

    @Test func keepsOnlyTheLinksThatOpenInABrowser() {
        let blocks = ChatMarkdown.blocks(
            "[웹](https://example.com/a?b=c) [평문](http://example.com) [스크립트](javascript:alert(1)) "
                + "[파일](file:///etc/passwd) [설정](x-apple.systempreferences:com.apple.preference) "
                + "[메일](mailto:a@example.com) <https://auto.example>")
        var expected = linked("웹", "https://example.com/a?b=c")
        expected.append(plain(" "))
        expected.append(linked("평문", "http://example.com"))
        expected.append(plain(" 스크립트 파일 설정 메일 "))
        expected.append(linked("https://auto.example", "https://auto.example"))
        #expect(blocks == [.paragraph(expected)])
        #expect(ChatMarkdown.isOpenable(URL(string: "HTTPS://Example.com")!))
        for refused in ["https:///path", "ftp://example.com", "shortcuts://run-shortcut?name=x", "tel:123"] {
            #expect(!ChatMarkdown.isOpenable(URL(string: refused)!))
        }
    }

    @Test func drawsAnAnswerTooLongToParseAsPlainText() {
        let long = String(repeating: "**a** ", count: ChatMarkdown.maximumParsedBytes / 6 + 1)
        #expect(ChatMarkdown.blocks(long) == [.paragraph(plain(long))])
        #expect(ChatMarkdown.blocks("") == [])
    }
}
