import SwiftUI

struct RunHistoryView: View {
    @ObservedObject var store: HistoryStore
    let readingOnly: Bool
    let open: (HistoryEntry) -> Void
    let canBrowseCodex: Bool
    let browseCodex: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: UUID?
    @State private var confirmClear = false
    @State private var pendingDelete: UUID?
    @State private var didClear = false

    private var matches: [HistoryEntry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return store.entries }
        return store.entries.filter { entry in
            [entry.prompt, entry.response, entry.thinking, entry.engine, entry.model, entry.folder]
                .contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }

    var body: some View {
        let entries = matches
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(tr("История общения", "Conversation history")).font(.headline)
                Spacer()
                Button(tr("Переписки Codex…", "Codex conversations…")) { browseCodex() }
                    .disabled(!canBrowseCodex)
                Button(tr("Закрыть", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField(tr("Поиск по истории", "Search history"), text: $query)
                .textFieldStyle(.roundedBorder)
            if let error = store.error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if entries.isEmpty {
                Text(store.entries.isEmpty ? (didClear ? tr("История запусков очищена.", "Run history cleared.") : tr("Здесь появятся завершённые запуски.", "Completed runs will appear here."))
                     : tr("Ничего не найдено.", "No matches found."))
                    .foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                HSplitView {
                    List(entries, selection: $selection) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.engine + (entry.model.isEmpty ? "" : " · " + entry.model))
                                .font(.caption.weight(.semibold)).lineLimit(1)
                            Text(entry.prompt).lineLimit(2)
                            Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 3).tag(entry.id)
                    }.frame(minWidth: 225, idealWidth: 255)
                    if let entry = entries.first(where: { $0.id == selection }) ?? entries.first {
                        detail(entry)
                    }
                }
            }
            Button(tr("Показать журнал «Авто» в Finder", "Show Auto routing log in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([RoutingLog.url])
            }.disabled(!FileManager.default.fileExists(atPath: RoutingLog.url.path))
            if !store.entries.isEmpty {
                Button(tr("Очистить историю…", "Clear history…"), role: .destructive) { confirmClear = true }.disabled(readingOnly)
            }
        }
        .padding(18).frame(width: 810, height: 560)
        .confirmationDialog(tr("Удалить все записи запусков?", "Delete all run history entries?"), isPresented: $confirmClear) {
            Button(tr("Очистить историю", "Clear history"), role: .destructive) { store.clear(); didClear = store.entries.isEmpty }
        } message: {
            Text(tr("Удаляются записи запусков. Переписки проектов сохранятся.", "Run history entries are removed. Project conversations are kept."))
        }
    }

    private var deleting: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    private func detail(_ entry: HistoryEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button(tr("Открыть в окне", "Open in window")) { open(entry) }.disabled(readingOnly)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.response, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .disabled(entry.response.isEmpty)
                        .help(tr("Копировать ответ", "Copy response"))
                    Spacer()
                    Button(role: .destructive) { pendingDelete = entry.id } label: { Image(systemName: "trash") }.disabled(readingOnly)
                        .help(tr("Удалить запись", "Delete entry"))
                }
                HStack {
                    Text(entry.status)
                    if let seconds = entry.duration { Text(String(format: "%d:%02d", seconds / 60, seconds % 60)).monospacedDigit() }
                }.font(.caption).foregroundStyle(.secondary)
                GroupBox(tr("Запрос", "Prompt")) {
                    Text(entry.prompt).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                if !entry.thinking.isEmpty {
                    DisclosureGroup(tr("Размышления", "Thinking")) {
                        AgentResponseView(response: entry.thinking)
                    }
                }
                if !entry.response.isEmpty { AgentResponseView(response: entry.response) }
                if let path = entry.imagePath, let image = NSImage(contentsOfFile: path) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 320)
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minWidth: 420)
            .confirmationDialog(tr("Удалить запись запуска?", "Delete this run entry?"), isPresented: deleting) {
                Button(tr("Удалить", "Delete"), role: .destructive) {
                    if let id = pendingDelete { store.delete(id) }
                    pendingDelete = nil
                }
                Button(tr("Отмена", "Cancel"), role: .cancel) { pendingDelete = nil }
            }
    }
}
