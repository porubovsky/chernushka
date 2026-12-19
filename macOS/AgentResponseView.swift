import SwiftUI
import AppKit

enum ResponseBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case quote(String)
    case item(String, Int, String)
    case code(String, String)
    case separator

    static func parse(_ response: String) -> [Self] {
        var blocks: [Self] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var code: (fence: String, language: String, lines: [String])?
        let lines = response.components(separatedBy: .newlines)
        let escaped = lines.contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("\\#") ||
            $0.range(of: #"^\s*(?:\\[*+-]|\d+\\\.)\s"#, options: .regularExpression) != nil
        }
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }
        for original in lines {
            let line = escaped && code == nil
                ? original.replacingOccurrences(of: #"\\([#*_`\[\]().+!-])"#, with: "$1", options: .regularExpression)
                : original
            let clean = line.trimmingCharacters(in: .whitespaces)
            if let content = code {
                let closing = clean.prefix(while: { $0 == content.fence.first })
                if closing.count >= content.fence.count && closing.count == clean.count {
                    blocks.append(.code(content.language, content.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    code?.lines.append(original)
                }
            } else if clean.hasPrefix("```") || clean.hasPrefix("~~~") {
                flush()
                let fence = clean.prefix(while: { $0 == clean.first })
                let language = clean.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                code = (String(fence), language, [])
            } else if clean.isEmpty {
                flush()
            } else if clean.hasPrefix(">") {
                if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
                let text = String(clean.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { quote.append(text) }
            } else if let heading = clean.wholeMatch(of: /(#{1,6})\s+(.+)/) {
                flush()
                blocks.append(.heading(heading.1.count, String(heading.2)))
            } else if let item = clean.wholeMatch(of: /([-*+]|[0-9]{1,9}[.)])\s+(.+)/) {
                flush()
                let marker = String(item.1)
                blocks.append(.item(marker.count == 1 ? "•" : marker,
                                    min(3, max(0, (line.count - line.drop(while: \.isWhitespace).count) / 2)),
                                    String(item.2)))
            } else if ["---", "***", "___"].contains(clean) {
                flush()
                blocks.append(.separator)
            } else {
                if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))); quote = [] }
                paragraph.append(clean)
            }
        }
        flush()
        if let code { blocks.append(.code(code.language, code.lines.joined(separator: "\n"))) }
        return blocks
    }
}

struct AgentResponseView: View {
    let response: String

    var body: some View {
        let blocks = ResponseBlock.parse(response)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case let .heading(level, title):
                    inline(title).font(.system(size: level <= 2 ? 20 : 16, weight: .semibold))
                        .padding(.top, index == 0 ? 0 : 6).accessibilityAddTraits(.isHeader)
                case let .paragraph(text):
                    inline(text)
                case let .quote(text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(.secondary.opacity(0.45))
                            .frame(width: 3)
                        inline(text).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                case let .item(marker, depth, text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).fontWeight(.medium).foregroundStyle(.secondary)
                        inline(text)
                    }.padding(.leading, CGFloat(depth) * 14)
                case let .code(language, text):
                    CodeBlockView(language: language, code: text)
                case .separator:
                    Divider().padding(.vertical, 4)
                }
            }
        }
        .font(.system(size: 14)).lineSpacing(4)
        .textSelection(.enabled)
        .tint(.blue)
        .environment(\.openURL, OpenURLAction { url in
            if url.isFileURL {
                guard url.host == nil || url.host == "" || url.host == "localhost",
                      FileManager.default.fileExists(atPath: url.path) else { return .discarded }
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return .handled
            }
            return ["https", "http"].contains(url.scheme?.lowercased() ?? "")
                ? .systemAction : .discarded
        })
    }

    private func inline(_ source: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let value=Self.linkedText(source,options:options) else {return Text(verbatim:source)}
        return Text(value)
    }

    static func linkedText(_ source:String, options:AttributedString.MarkdownParsingOptions = .init(interpretedSyntax:.inlineOnlyPreservingWhitespace)) -> AttributedString? {
        guard var value = try? AttributedString(markdown:source, options:options) else {return nil}
        let plain = String(value.characters)
        if plain.localizedCaseInsensitiveContains("http"), let detector=Self.linkDetector {
            for match in detector.matches(in:plain,range:NSRange(plain.startIndex...,in:plain)) {
                guard let url=match.url, ["http","https"].contains(url.scheme?.lowercased() ?? ""),
                      let range=Range(match.range,in:value),
                      value[range].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }) else {continue}
                value[range].link=url
            }
        }
        return value
    }

    private static let linkDetector: NSDataDetector? = {
        try? NSDataDetector(types:NSTextCheckingResult.CheckingType.link.rawValue)
    }()
}

private struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(tr("Копировать код", "Copy code"))
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
            ScrollView(.horizontal) {
                Text(verbatim: code).font(.system(.body, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                    .padding(.top, 4)
            }
        }
        .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }
}
