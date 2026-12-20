import SwiftUI
import AppKit

enum ResponseBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case quote(String)
    case item(String, Int, String)
    case code(String, String)
    case separator
    enum Column: Equatable { case left, center, right }
    case table([Column], [[String]])

    // Optional outer pipes. Escapes and code spans may contain literal pipes.
    private static func cells(_ source: String) -> [String]? {
        let line = source.trimmingCharacters(in: .whitespaces)
        guard line.contains("|") else { return nil }
        var rest = line[...]
        var fields: [String] = []
        var field = ""
        var ticks = 0
        if rest.first == "|" { rest.removeFirst() }
        while let char = rest.popFirst() {
            if char == "\\", let next = rest.popFirst() {
                if next != "|" { field.append(char) }
                field.append(next)
            } else if char == "`" {
                let more = rest.prefix { $0 == "`" }
                let count = 1 + more.count
                if ticks == 0 { ticks = count } else if ticks == count { ticks = 0 }
                field.append(char)
                field += more
                rest = rest.dropFirst(more.count)
            } else if char == "|", ticks == 0 {
                fields.append(field.trimmingCharacters(in: .whitespaces))
                field = ""
            } else {
                field.append(char)
            }
        }
        if !field.isEmpty { fields.append(field.trimmingCharacters(in: .whitespaces)) }
        return fields.isEmpty ? nil : fields
    }

    private static func columns(_ line: String, count: Int) -> [Column]? {
        guard let markers = cells(line), markers.count == count,
              markers.allSatisfy({ $0.wholeMatch(of: /:?-+:?/) != nil }) else { return nil }
        return markers.map { marker in
            guard marker.hasSuffix(":") else { return .left }
            return marker.hasPrefix(":") ? .center : .right
        }
    }


    static func parse(_ response: String) -> [Self] {
        var blocks: [Self] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var code: (fence: String, language: String, lines: [String])?
        let lines = response.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        let escaped = lines.contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("\\#") ||
            $0.range(of: #"^\s*(?:\\[*+-]|\d+\\\.)\s"#, options: .regularExpression) != nil
        }
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }
        var index = 0
        while index < lines.count {
            let original = lines[index]
            index += 1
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
            } else if index < lines.count, lines[index].contains("-"),
                      let header = cells(clean), let layout = columns(lines[index], count: header.count) {
                flush()
                index += 1
                var rows = [header]
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !next.hasPrefix("```"), !next.hasPrefix("~~~"),
                          let row = cells(next), row.count == header.count else { break }
                    rows.append(row)
                    index += 1
                }
                blocks.append(.table(layout, rows))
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

struct AgentResponseView: View, Equatable {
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
                case let .table(columns, rows):
                    table(columns, rows)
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

    private func table(_ columns: [ResponseBlock.Column], _ rows: [[String]]) -> some View {
        ScrollView(.horizontal) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(rows.indices, id: \.self) { row in
                    GridRow(alignment: .top) {
                        ForEach(columns.indices, id: \.self) { column in
                            let alignment: HorizontalAlignment = columns[column] == .left ? .leading :
                                (columns[column] == .right ? .trailing : .center)
                            inline(rows[row][column])
                                .fontWeight(row == 0 ? .semibold : nil)
                                .multilineTextAlignment(columns[column] == .left ? .leading :
                                    (columns[column] == .right ? .trailing : .center))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 300, alignment: Alignment(horizontal: alignment, vertical: .top))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .gridColumnAlignment(alignment)
                        }
                    }
                    .background(Color.secondary.opacity(row == 0 ? 0.15 : (row.isMultiple(of: 2) ? 0.055 : 0)))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.25)))
        }
        .fixedSize(horizontal: false, vertical: true)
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
