import SwiftUI
import AppKit

enum WorkspaceAction: String, CaseIterable, Identifiable {
    case newChat, newWindow, search, changes, route, model, history, folder, export, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .newChat: return tr("Новый разговор", "New conversation")
        case .newWindow: return tr("Новое окно агента", "New agent window")
        case .search: return tr("Поиск по переписке", "Find in conversation")
        case .changes: return tr("Изменения Git", "Git changes")
        case .route: return tr("Какую модель выберет Авто?", "Preview Auto routing")
        case .model: return tr("Выбрать модель", "Choose model")
        case .history: return tr("История запусков", "Run history")
        case .folder: return tr("Открыть проект", "Open project")
        case .export: return tr("Сохранить диалог в Markdown", "Export conversation to Markdown")
        case .settings: return tr("Настройки подключения", "Connection settings")
        }
    }
    var symbol: String {
        switch self {
        case .newChat: return "square.and.pencil"
        case .newWindow: return "macwindow.badge.plus"
        case .search: return "magnifyingglass"
        case .changes: return "plusminus.rectangle"
        case .route: return "point.3.connected.trianglepath.dotted"
        case .model: return "cpu"
        case .history: return "clock.arrow.circlepath"
        case .folder: return "folder"
        case .export: return "square.and.arrow.up"
        case .settings: return "gearshape"
        }
    }
}

struct WorkspacePalette: View {
    let actions: [WorkspaceAction]
    let perform: (WorkspaceAction) -> Void
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    var matches: [WorkspaceAction] {
        actions.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.rawValue.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(tr("Найти команду", "Find a command"), text: $query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { if matches.indices.contains(index) { perform(matches[index]) } }
                    .onChange(of: query) { _ in index = 0 }
                Button("Esc") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(10)
            Divider()
            if matches.isEmpty { Text(tr("Нет совпадений", "No matches")).padding() }
            ForEach(Array(matches.enumerated()), id: \.element.id) { offset, item in
                Button { perform(item) } label: {
                    HStack {
                        Image(systemName: item.symbol).frame(width: 24).foregroundStyle(Color.accentColor)
                        Text(item.title)
                        Spacer()
                        if offset == index { Image(systemName: "return").foregroundStyle(.secondary) }
                    }.padding(8).contentShape(Rectangle())
                        .background(Color.accentColor.opacity(offset == index ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 7))
                }.buttonStyle(.plain).onHover { if $0 { index = offset } }
            }
        }.padding(12).frame(width: 470)
        .onAppear { focused = true }
        .onMoveCommand { direction in
            if direction == .down { index = min(index + 1, max(matches.count - 1, 0)) }
            if direction == .up { index = max(0, index - 1) }
        }
    }
}

enum ProjectDiff {
    static func read(folder: String, staged: Bool) throws -> String {
        guard !folder.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        task.arguments = ["--no-pager", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false",
                          "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--stat", "--patch"]
            + (staged ? ["--cached"] : []) + ["--", "."]
        task.environment = ["PATH": "/usr/bin:/bin", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        try task.run()
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        var data = Data()
        let limit = 512 * 1024
        while let chunk = try reader.read(upToCount: 32768), !chunk.isEmpty {
            data.append(chunk)
            if data.count > limit {
                try reader.close()
                if task.isRunning { task.terminate() }
                task.waitUntilExit()
                return String(decoding: data.prefix(limit), as: UTF8.self) + tr("\n… Показаны первые 512 КБ", "\n… Showing the first 512 KB")
            }
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: data, as: UTF8.self)
    }
}

struct ChangesPanel: View {
    let folder: String
    @State private var staged = false
    @State private var revision = UUID()
    @State private var output: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(tr("Изменения Git", "Git changes"), systemImage: "plusminus.rectangle").font(.title2.bold())
                Spacer()
                Button { revision = UUID() } label: { Image(systemName: "arrow.clockwise") }
                Button(tr("Готово", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(folder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Picker("", selection: $staged) {
                Text(tr("Рабочая папка", "Working tree")).tag(false)
                Text(tr("В индексе", "Staged")).tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if let output {
                ScrollView([.vertical, .horizontal]) {
                    Text(output).font(.system(.body, design: .monospaced)).textSelection(.enabled).padding()
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            Text(tr("Все отслеживаемые изменения проекта, включая сделанные вручную.", "All tracked project changes, including manual edits."))
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(width: 740, height: 510)
        .task(id: "\(staged)-\(revision)") {
            output = nil
            let cached = staged
            let path = folder
            let diff = await Task.detached { try? ProjectDiff.read(folder: path, staged: cached) }.value
            guard !Task.isCancelled else { return }
            if let diff { output = diff.isEmpty ? tr("Изменений нет", "No changes") : diff }
            else { output = tr("Проверь, что папка доступна и входит в репозиторий Git.", "Check that the folder is accessible and belongs to a Git repository.") }
        }
    }
}
