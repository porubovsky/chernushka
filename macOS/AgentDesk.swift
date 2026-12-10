import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum Profile: String, CaseIterable {
    case free = "Свободный", code = "Код", data = "Данные", quick = "Вопрос"
    var templateID: String {
        switch self {
        case .free: return "free"
        case .code: return "code"
        case .data: return "data"
        case .quick: return "question"
        }
    }
    var title: String {
        switch self {
        case .free: return tr(rawValue, "Freeform")
        case .code: return tr(rawValue, "Code")
        case .data: return tr(rawValue, "Data")
        case .quick: return tr(rawValue, "Question")
        }
    }
    var guidance: String {
        switch self {
        case .free: return ""
        case .code:
            return tr("Начни с указанных файлов или точечного поиска. Читай только нужные фрагменты, сокращай логи. Сделай минимальное изменение и одну целевую проверку. При повторяющейся ошибке остановись и опиши блокер.", "Start with the specified files or a targeted search. Read only the relevant sections and keep logs short. Make the smallest change and run one focused check. If an error recurs, stop and explain what is blocking progress.")
        case .data:
            return tr("Обрабатывай данные локально скриптом. Для ориентира возьми схему и до 5 строк. Возвращай агрегаты, выводы и ограничения. Сокращай вывод команд и не печатай весь датасет.", "Analyze data locally with a script. Start with the schema and up to five rows. Return aggregates, findings, and limitations. Keep command output short.")
        case .quick:
            return tr("Ответь кратко. Используй файлы и инструменты только если без них нельзя выполнить задачу. Если данных не хватает, назови конкретный пробел.", "Give a brief answer. Use files and tools only when needed. If there is not enough information, say what is missing.")
        }
    }
}

struct Panel: View {
    @StateObject private var runner = Runner()
    @StateObject private var geminiCatalogRunner = Runner()
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppLanguage.preference) private var interfaceLanguage = AppLanguage.current
    @State private var languageChanged = false
    @State private var showUpdates = false
    @State private var showRunHistory = false
    @State private var browseCodexAfterHistory = false
    @State private var pendingRestore: HistoryEntry?
    @State private var restoringConversationOnly = false
    @State private var pendingCodexSession: CodexConnection.Session?
    @State private var conversationLoad: Task<Void, Never>?
    @State private var showThinking = false
    @ObservedObject private var history = HistoryStore.shared
    @State private var showActivity = false
    @State private var repeatLast: (() -> Void)?
    @AppStorage("cliPath") private var cliPath = Runner.executable
    // New windows inherit the last choice, then keep their own working context.
    @State private var folder: String = {
        let defaults = UserDefaults.standard
        let engine = defaults.string(forKey: "agentEngine") ?? defaults.string(forKey: "selectedEngine") ?? Engine.gemini.rawValue
        return defaults.dictionary(forKey: "engineProjectFolders")?[engine] as? String
            ?? defaults.string(forKey: "folder") ?? ""
    }()
    @State private var agentEngine = Engine(rawValue: UserDefaults.standard.string(forKey: "agentEngine")
        ?? UserDefaults.standard.string(forKey: "selectedEngine") ?? "") ?? .gemini
    @State private var imageEngine = Engine(rawValue: UserDefaults.standard.string(forKey: "imageEngine") ?? "") ?? .gemini
    private var engine: Engine { engineSelection.wrappedValue }
    private var engineSelection: Binding<Engine> {
        Binding(get: { imageMode ? imageEngine : agentEngine }, set: { next in
            guard next != engine, !editorDirty else { return }
            if imageMode {
                imageEngine = next
                folder = UserDefaults.standard.dictionary(forKey: "engineProjectFolders")?[next.rawValue] as? String ?? ""
            } else {
                switchAgentProvider(to: next)
            }
        })
    }
    private var routingEngineSelection: Binding<String> {
        Binding(get: { automaticModel ? "auto" : agentEngine.rawValue }, set: { value in
            guard !loadingConversation else { return }
            if value == "auto" { automaticModel = true; return }
            automaticModel = false
            if let selected = Engine(rawValue: value) { engineSelection.wrappedValue = selected }
        })
    }
    @State private var keys: [Engine: String] = [:]
    @AppStorage("rememberAPIKeys") private var rememberAPIKeys = false
    @State private var changedKeys: Set<Engine> = []
    @State private var imageMode = false
    @AppStorage("useCLIAccount") private var legacyCLIAccount = false
    @State private var antigravityCLIAccount = UserDefaults.standard.object(forKey: "antigravityCLIAccount") as? Bool
    @State private var claudeCLIAccount = UserDefaults.standard.object(forKey: "claudeCLIAccount") as? Bool
    @State private var codexCLIAccount = UserDefaults.standard.object(forKey: "codexCLIAccount") as? Bool ?? true
    @State private var codexCatalog: CodexConnection.Catalog?
    @State private var codexCatalogFailed = false
    @State private var codexCatalogRevision = 0
    @State private var codexSigningIn = false
    @State private var codexSignInFailed = false
    @State private var showAccountHelp = false
    private var useCLIAccount: Binding<Bool> {
        switch engine {
        case .gemini:
            return Binding(get: { antigravityCLIAccount ?? legacyCLIAccount },
                           set: { antigravityCLIAccount = $0 })
        case .claude:
            return Binding(get: { claudeCLIAccount ?? legacyCLIAccount },
                           set: { claudeCLIAccount = $0 })
        case .codex:
            return $codexCLIAccount
        case .router, .deepseek:
            return .constant(false)
        }
    }
    private var accountMode: Bool { (!imageMode || engine == .codex) && useCLIAccount.wrappedValue }
    private var codexAccountMode: Bool { engine == .codex && accountMode }
    private var codexExecutable: String? {
        let preferred = ((cliPaths[Engine.codex.rawValue] ?? "") as NSString).expandingTildeInPath
        return Engine.codex.resolve(preferred)
    }
    private var codexCatalogRequest: String? {
        guard codexAccountMode, let codexExecutable else { return nil }
        return "\(codexExecutable):\(imageMode):\(codexCatalogRevision)"
    }
    private var codexModels: [CodexConnection.Model] { codexCatalog?.models ?? unifiedCodexModels }
    private var canUseConnection: Bool {
        if codexAccountMode { return (codexCatalog?.signedIn ?? unifiedCodexSignedIn) && !codexSigningIn }
        return accountMode || !key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var selectedCodexModel: CodexConnection.Model? {
        codexModels.first { model.isEmpty ? $0.isDefault == true : $0.id == model }
    }
    private var geminiCatalog: [ModelChoice] {
        runner.models.isEmpty ? (unifiedGeminiModels.isEmpty ? geminiCatalogRunner.models : unifiedGeminiModels) : runner.models
    }

    private var reasoningEfforts: [String] {
        switch engine {
        case .gemini:
            let variants = ModelChoice.variants(for: model.trimmingCharacters(in: .whitespacesAndNewlines), in: geminiCatalog)
            return ["none", "minimal", "low", "medium", "high", "xhigh", "max"].filter { level in
                variants.contains { $0.effort == level }
            }
        case .codex:
            return selectedCodexModel?.supportedReasoningEfforts?.map(\.reasoningEffort) ?? []
        case .claude, .router, .deepseek:
            return []
        }
    }

    @MainActor
    private func loadCodexCatalog() async {
        guard let request = codexCatalogRequest, let executable = codexExecutable else { return }
        codexCatalogFailed = false
        do {
            try await Task.sleep(for: .milliseconds(200))
            let includeModels = !imageMode
            let catalog = try await Task.detached {
                try CodexConnection.catalog(executable: executable, includeModels: includeModels)
            }.value
            guard !Task.isCancelled, codexCatalogRequest == request else { return }
            codexCatalog = catalog
            codexCatalogFailed = !catalog.modelsLoaded
            guard includeModels, catalog.modelsLoaded else { return }
            if !model.isEmpty && !catalog.models.contains(where: { $0.id == model }) {
                model = ""
            }
            if !reasoningEfforts.contains(effort) { effort = "" }
        } catch {
            guard !Task.isCancelled, codexCatalogRequest == request else { return }
            codexCatalog = nil
            codexCatalogFailed = true
        }
    }

    private func signInToCodex() {
        guard let executable = codexExecutable else {
            runner.install(.codex) { signInToCodexAfterInstall() }
            return
        }
        codexSigningIn = true
        codexSignInFailed = false
        Task { @MainActor in
            let signedIn = (try? await Task.detached {
                try CodexConnection.signIn(executable: executable)
            }.value) == true
            codexSigningIn = false
            codexSignInFailed = !signedIn
            codexCatalogRevision += 1
        }
    }

    private func signInToCodexAfterInstall() {
        guard codexExecutable != nil else {
            codexSignInFailed = true
            return
        }
        signInToCodex()
    }
    private var accountCommand: String {
        let preferred = (path.wrappedValue as NSString).expandingTildeInPath
        guard let executable = engine.resolve(preferred) else { return engine.accountCommand }
        let quotedPath = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return quotedPath + String(engine.accountCommand.dropFirst(engine.binary.count))
    }
    @State private var imageReference: URL?
    @AppStorage("recentAgentSessions") private var recentAgentSessions = Data()
    private struct SessionSelection {
        let id: String
        let workspace: String
        let title: String?
        let provider: Engine
        let model: String?
    }
    @State private var selectedSession: SessionSelection?
    private var selectedSessionID: String {
        guard !folder.isEmpty, let selectedSession, selectedSession.provider == engine,
              selectedSession.workspace == SavedSession.workspace(folder) else { return "" }
        return selectedSession.id
    }
    @State private var showCodexHistory = false
    @State private var showSessionID = false
    @State private var typedSessionID = ""
    @State private var keySaveDebounce: Task<Void, Never>?
    private var savedSessions: [SavedSession] {
        let entries = (try? JSONDecoder().decode([SavedSession].self, from: recentAgentSessions)) ?? []
        return entries.map { session in
            var row = session
            let turns = history.entries.filter {
                $0.sessionID == session.id && $0.engine == session.engine &&
                    SavedSession.workspace($0.folder) == session.folder
            }
            if row.conversationID == nil {
                row.conversationID = turns.compactMap(\.conversationID).first ?? turns.compactMap { $0.routingTask?.id }.first
            }
            if isServiceTitle(row.title) {
                let title = turns.last { !isServiceTitle($0.prompt) }?.prompt.split(whereSeparator: \.isNewline).first
                row = SavedSession(id: row.id, engine: row.engine, folder: row.folder,
                                   title: title.map { String($0.prefix(84)) } ?? tr("Разговор", "Conversation"),
                                   conversationID: row.conversationID)
            }
            return row
        }
    }

    private var matchingSessions: [SavedSession] {
        guard !folder.isEmpty else { return [] }
        let workspace = SavedSession.workspace(folder)
        return SavedSession.projectRows(savedSessions.filter { $0.engine == engine.rawValue }, workspace: workspace,
                                        hidden: Set(hiddenIDEConversations))
    }

    private func selectSession(_ id: String?, title: String? = nil, model: String? = nil, loadConversation: Bool = true,
                               group: UUID? = nil) {
        cancelConversationLoad()
        transferredTurns = []
        importedTurns = []
        repeatLast = nil
        let workspace = SavedSession.workspace(folder)
        let remembered = id.flatMap { native in savedSessions.first { $0.id == native && $0.engine == engine.rawValue && $0.folder == workspace } }
        conversationID = remembered?.conversationID ?? group
        conversationWorkspace = workspace
        conversationTitle = remembered?.title ?? title
        selectedSession = id.map { SessionSelection(id: $0, workspace: SavedSession.workspace(folder), title: title,
                                                     provider: engine, model: model) }
        runner.clearResult(preserveModels: true)
        guard loadConversation, let id else { return }
        let provider = engine
        let executable = codexExecutable
        guard provider == .gemini || (provider == .codex && executable != nil) else {
            runner.status = tr("Сессия выбрана. Можно продолжить разговор.", "Session selected. You can continue it.")
            return
        }
        loadingConversation = true
        runner.status = tr("Загружаю разговор…", "Loading conversation…")
        conversationLoad = Task { @MainActor in
            let conversation = await Task.detached {
                if provider == .gemini { return AntigravitySessionIndex.conversation(id: id) }
                guard let executable else { return nil }
                return try? CodexConnection.conversation(executable: executable, id: id)
            }.value
            guard !Task.isCancelled, selectedSessionID == id, engine == provider else { return }
            loadingConversation = false
            conversationLoad = nil
            if let conversation, !conversation.response.isEmpty || !conversation.thinking.isEmpty || !conversation.turns.isEmpty {
                let workspace = folder
                importedTurns = conversation.turns.enumerated().map { index, turn in
                    HistoryEntry(id: UUID(), timestamp: Date.distantPast.addingTimeInterval(Double(index)),
                                 engine: provider.rawValue, model: "", folder: workspace, sessionID: id,
                                 prompt: turn.prompt, thinking: turn.thinking, response: turn.response, status: "", duration: nil)
                }
                runner.showConversation(conversation)
            } else {
                runner.status = tr("В локальном индексе нет текста. Можно продолжить этот разговор.", "There is no transcript in the local index. You can continue this conversation.")
            }
        }
    }

    private func selectCodexSession(_ session: CodexConnection.Session) {
        guard !editorDirty else { return }
        if folder.isEmpty || SavedSession.workspace(folder) != SavedSession.workspace(session.cwd) {
            folder = session.cwd
        }
        selectSession(session.id, title: session.title)
    }

    private func openHistory(_ entry: HistoryEntry, conversationOnly: Bool = false) {
        guard !runner.working, !editorDirty, let provider = Engine(rawValue: entry.engine) else { return }
        let previous = engineContext
        imageMode = entry.isImage
        if entry.isImage { imageEngine = provider } else { agentEngine = provider }
        if !entry.folder.isEmpty { folder = entry.folder }
        restoringConversationOnly = conversationOnly
        pendingRestore = entry
        if engineContext == previous { restorePendingHistory() }
        showRunHistory = false
    }

    private func restorePendingHistory() {
        guard let entry = pendingRestore else { return }
        pendingRestore = nil
        cancelConversationLoad()
        transferredTurns = []
        importedTurns = []
        selectedSession = nil
        repeatLast = nil
        if !entry.isImage {
            selectSession(entry.sessionID, title: nil, model: entry.model, loadConversation: false,
                          group: entry.conversationID ?? entry.routingTask?.id)
        }
        // Keep the saved outgoing prompt as-is, including any template present at the time.
        profile = .free
        if !entry.isImage { model = entry.model }
        request = restoringConversationOnly ? "" : entry.prompt
        if restoringConversationOnly { currentPrompt = "" }
        restoringConversationOnly = false
        editedPrompt = nil
        runner.restore(entry)
    }

    private func rememberSession(_ session: SavedSession) {
        var all = savedSessions
        let existing = all.first { $0.id == session.id && $0.engine == session.engine && $0.folder == session.folder }
        all.removeAll { $0.id == session.id && $0.engine == session.engine && $0.folder == session.folder }
        let selectedTitle = conversationTitle ?? (selectedSessionID == session.id ? selectedSession?.title : nil)
        let saved = SavedSession(id: session.id, engine: session.engine, folder: session.folder,
                                 title: [selectedTitle, existing?.title, session.title].compactMap { $0 }
                                    .first { !isServiceTitle($0) } ?? tr("Разговор", "Conversation"),
                                 conversationID: runningConversationID ?? existing?.conversationID)
        conversationTitle = saved.title
        all.insert(saved, at: 0)
        if let stored = try? JSONEncoder().encode(Array(all.prefix(200))) { recentAgentSessions = stored }
        if engine.rawValue == session.engine && SavedSession.workspace(folder) == session.folder {
            selectedSession = SessionSelection(id: saved.id, workspace: saved.folder, title: saved.title,
                                               provider: engine, model: sentModel)
        }
    }

    private func queueKeySave() {
        keySaveDebounce?.cancel()
        guard rememberAPIKeys, changedKeys.contains(engine) else { return }
        let provider = engine
        keySaveDebounce = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            if !Task.isCancelled, engine == provider { saveCurrentKey() }
        }
    }
    @AppStorage("googleImageModel") private var googleImageModel = "gemini-nano-banana-3"
    @AppStorage("customGoogleImageModel") private var customGoogleImageModel = ""
    @State private var googleCatalogMessage: String?
    @State private var discoveredGoogleImages: [ImageGeneration.GoogleModel] = []
    private let googleImageModels: [ImageGeneration] = [.google, .google21, .google2]

    private var googleImageKey: String {
        (keys[.gemini] ?? Engine.inherited[Engine.gemini.keyName] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refreshGoogleImageCatalog() async {
        guard imageMode && engine == .gemini && !googleImageKey.isEmpty else { return }
        do {
            let models = try await ImageGeneration.googleCatalog(key: googleImageKey)
            guard !Task.isCancelled else { return }
            discoveredGoogleImages = models
            googleCatalogMessage = models.isEmpty ? tr("В каталоге Google пока нет моделей изображений.", "Google returned no image models.") : nil
        } catch {
            guard !Task.isCancelled else { return }
            googleCatalogMessage = (error as? ImageGeneration.Failure)?.errorDescription ??
                tr("Не удалось прочитать каталог Google. Повторите позже.", "Could not read the Google catalog. Retry later.")
        }
    }

    private var imageProvider: ImageGeneration? {
        switch engine {
        case .gemini:
            if googleImageModel == "custom" {
                let id = customGoogleImageModel.trimmingCharacters(in: .whitespacesAndNewlines)
                return id.isEmpty ? nil : .customGoogle(id)
            }
            return googleImageModels.first { $0.model == googleImageModel } ?? .customGoogle(googleImageModel)
        case .codex: return .openAI
        case .claude, .router, .deepseek: return nil
        }
    }
    @AppStorage("agentCLIPaths") private var storedCLIPaths = Data()
    @AppStorage("customCLIPaths") private var geminiVersionCLIPaths = Data()
    @AppStorage("keychainEntries") private var keychainEntries = Data()
    @State private var showKeychain = false
    @State private var keychainService = ""
    @State private var keychainAccount = ""
    @State private var keychainMessage: [Engine: String] = [:]
    @State private var keychainLoading: Set<Engine> = []
    @State private var keychainSaving: Set<Engine> = []
    private var linkedEntries: [String: KeychainEntry] {
        (try? JSONDecoder().decode([String: KeychainEntry].self, from: keychainEntries)) ?? [:]
    }
    private var key: Binding<String> {
        let provider = engine
        return Binding(
            get: { keys[provider] ?? Engine.inherited[provider.keyName] ?? "" },
            set: { value in
                guard value != (keys[provider] ?? Engine.inherited[provider.keyName] ?? "") else { return }
                keys[provider] = value
                changedKeys.insert(provider)
                keychainMessage.removeValue(forKey: provider)
            }
        )
    }
    private var cliPaths: [String: String] {
        let decoder = JSONDecoder()
        let previous = (try? decoder.decode([String: String].self, from: geminiVersionCLIPaths)) ?? [:]
        let current = (try? decoder.decode([String: String].self, from: storedCLIPaths)) ?? [:]
        return previous.merging(current) { _, latest in latest }
    }
    private var path: Binding<String> {
        let provider = engine
        if provider == .gemini { return $cliPath }
        return Binding(get: { cliPaths[provider.rawValue] ?? provider.resolve("") ?? "" }, set: { value in
            var paths = cliPaths
            paths[provider.rawValue] = value
            if let encoded = try? JSONEncoder().encode(paths) { storedCLIPaths = encoded }
        })
    }
    private struct RunSettings: Codable, Equatable {
        var model = ""
        var effort = ""
        var mode = "accept-edits"
    }
    private struct EngineContext: Hashable {
        let engine: Engine
        let account: Bool
        let image: Bool

        var settingsKey: String { "\(engine.rawValue).\(account ? "account" : "key").\(image ? "image" : "agent")" }
    }
    private var engineContext: EngineContext {
        EngineContext(engine: engine, account: accountMode, image: imageMode)
    }
    @State private var settingsByEngine: [String: RunSettings] = Panel.savedRunSettings()
    private static func savedRunSettings() -> [String: RunSettings] {
        guard let data = UserDefaults.standard.data(forKey: "engineRunSettings") else { return [:] }
        return (try? JSONDecoder().decode([String: RunSettings].self, from: data)) ?? [:]
    }
    private var runSettings: Binding<RunSettings> {
        let context = engineContext
        let initial = RunSettings(model: context.account ? "" : (context.engine.presets.first ?? ""))
        return Binding(get: { settingsByEngine[context.settingsKey] ?? initial }, set: { value in
            guard value != (settingsByEngine[context.settingsKey] ?? initial) else { return }
            settingsByEngine[context.settingsKey] = value
            var defaults = Self.savedRunSettings()
            defaults[context.settingsKey] = value
            if let encoded = try? JSONEncoder().encode(defaults) {
                UserDefaults.standard.set(encoded, forKey: "engineRunSettings")
            }
        })
    }
    private var model: String {
        get { runSettings.model.wrappedValue }
        nonmutating set { runSettings.model.wrappedValue = newValue }
    }
    private var effort: String {
        get { runSettings.effort.wrappedValue }
        nonmutating set { runSettings.effort.wrappedValue = newValue }
    }
    private var mode: String { runSettings.mode.wrappedValue }
    @State private var profile = Profile(rawValue: UserDefaults.standard.string(forKey: "selectedProfile") ?? "") ?? .free
    @State private var limitTime = false
    @State private var timeout = UserDefaults.standard.object(forKey: "agentTimeoutSeconds") as? Int
        ?? UserDefaults.standard.object(forKey: "runTimeout") as? Int ?? 180
    @State private var agentDraft = ""
    @State private var imageDraft = ""
    @State private var observedImageMode = false
    private var request: String {
        get { imageMode ? imageDraft : agentDraft }
        nonmutating set { if imageMode { imageDraft = newValue } else { agentDraft = newValue } }
    }
    @State private var requestWidth: CGFloat = 460
    @State private var scope = ""
    private struct PromptPreview: Identifiable {
        let id = UUID()
        let content: String
    }
    @State private var preview: PromptPreview?
    @State private var promptDraft = ""
    @State private var editingTemplate = false
    @AppStorage("taskPromptTemplates") private var savedPromptTemplates = Data()
    @State private var agentOverride: String?
    @State private var imageOverride: String?
    private var editedPrompt: String? {
        get { imageMode ? imageOverride : agentOverride }
        nonmutating set { if imageMode { imageOverride = newValue } else { agentOverride = newValue } }
    }
    @State private var showDiagnostics = false
    @State private var commandText = UserDefaults.standard.string(forKey: "antigravityCommandText") ?? ""
    @State private var showCommands = false
    @State private var allowAllCommands = UserDefaults.standard.bool(forKey: "antigravityAllCommands")
    @State private var folderAccessByEngine = Panel.savedFolderAccess()
    private var allFoldersEnabled: Bool {
        get { folderAccessByEngine[engine.rawValue] == true }
        nonmutating set {
            folderAccessByEngine[engine.rawValue] = newValue
            var defaults = Self.savedFolderAccess()
            defaults[engine.rawValue] = newValue
            if let encoded = try? JSONEncoder().encode(defaults) {
                UserDefaults.standard.set(encoded, forKey: "agentAllFoldersByEngine")
            }
        }
    }
    private static func savedFolderAccess() -> [String: Bool] {
        guard let data = UserDefaults.standard.data(forKey: "agentAllFoldersByEngine") else { return [:] }
        return (try? JSONDecoder().decode([String: Bool].self, from: data)) ?? [:]
    }
    @State private var confirmAllFolders = false
    @State private var outsideSandboxEnabled = UserDefaults.standard.bool(forKey: "antigravityOutsideSandbox")
    @State private var confirmOutsideSandbox = false
    private var activeCommands: [String]? { Engine.commandPrefixes(commandText) }

    private func openKeychainSettings() {
        let entry = linkedEntries[engine.keyName]
        keychainService = entry?.service ?? engine.keyName
        keychainAccount = entry?.account ?? ""
        showKeychain = true
    }

    private func autoloadSetting(_ provider: Engine) -> String {
        "skipKeychainAutoload." + provider.keyName
    }

    private func linkKeychain(_ entry: KeychainEntry?) {
        UserDefaults.standard.set(entry == nil, forKey: autoloadSetting(engine))
        var entries = linkedEntries
        entries[engine.keyName] = entry
        guard let encoded = try? JSONEncoder().encode(entries) else { return }
        keychainEntries = encoded
        keys.removeValue(forKey: engine)
        changedKeys.remove(engine)
        keychainMessage.removeValue(forKey: engine)
        showKeychain = false
        if entry != nil { loadKeychain(for: engine) }
    }

    private func openPasswords() {
        let provider = engine
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Passwords")
            ?? [URL(fileURLWithPath: "/System/Applications/Passwords.app")].first(where: {
                FileManager.default.fileExists(atPath: $0.path)
            }) else {
            keychainMessage[provider] = tr("Приложение «Пароли» недоступно на этой версии macOS.", "The Passwords app is unavailable on this version of macOS.")
            return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard error != nil else { return }
            DispatchQueue.main.async { keychainMessage[provider] = tr("Не удалось открыть «Пароли».", "Could not open Passwords.") }
        }
    }

    private func saveCurrentKey() {
        let provider = engine
        let secret = key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty, keychainSaving.insert(provider).inserted else { return }
        let entry = KeychainEntry.porubot(provider.keyName)
        keychainMessage[provider] = tr("Сохраняю ключ…", "Saving key…")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = entry.save(secret).flatMap {
                entry.read().flatMap { $0 == secret ? .success(()) : .failure(.empty) }
            }
            DispatchQueue.main.async {
                keychainSaving.remove(provider)
                switch result {
                case .success:
                    UserDefaults.standard.removeObject(forKey: autoloadSetting(provider))
                    var entries = linkedEntries
                    entries[provider.keyName] = entry
                    if let encoded = try? JSONEncoder().encode(entries) { keychainEntries = encoded }
                    if keys[provider] == nil { keys[provider] = secret }
                    if keys[provider] == secret { changedKeys.remove(provider) }
                    keychainMessage[provider] = tr("Ключ сохранён в Связке ключей", "Key saved in Keychain")
                case let .failure(error):
                    keychainMessage[provider] = error.message
                }
            }
        }
    }

    private func loadKeychain(for provider: Engine) {
        let linked = linkedEntries[provider.keyName]
        let entry = linked ?? KeychainEntry.porubot(provider.keyName)
        guard !UserDefaults.standard.bool(forKey: autoloadSetting(provider)),
              keys[provider] == nil, keychainLoading.insert(provider).inserted else { return }
        keychainMessage[provider] = tr("Читаю Связку ключей…", "Reading Keychain…")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = entry.read()
            DispatchQueue.main.async {
                keychainLoading.remove(provider)
                guard !UserDefaults.standard.bool(forKey: autoloadSetting(provider)),
                      linkedEntries[provider.keyName] == linked, keys[provider] == nil else {
                    keychainMessage.removeValue(forKey: provider)
                    if linkedEntries[provider.keyName] != linked { loadKeychain(for: provider) }
                    return
                }
                switch result {
                case let .success(secret):
                    keys[provider] = secret
                    keychainMessage[provider] = tr("Ключ из Связки ключей", "Key loaded from Keychain")
                case let .failure(error) where linked == nil && error.isMissing:
                    keychainMessage.removeValue(forKey: provider)
                case let .failure(error):
                    keychainMessage[provider] = error.message
                }
            }
        }
    }

    private var requestHeight: CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        let text = NSAttributedString(string: request + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 14), .paragraphStyle: style
        ])
        let size = NSSize(width: max(60, requestWidth - 26), height: 10_000)
        let height = text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return min(isChatLayout ? 94 : 210, max(62, ceil(height) + 18))
    }

    private var text: String { editedPrompt ?? generatedPrompt }

    private var defaultTemplate: String {
        tr("Работай точечно. ", "Keep the work focused. ") + profile.guidance
            + tr(" Не расширяй задачу. В конце кратко укажи результат и проверку.", " Stay within scope. Briefly summarize the result and verification.")
    }

    private var promptTemplates: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: savedPromptTemplates)) ?? [:]
    }

    private var activeTemplate: String { promptTemplates[profile.templateID] ?? defaultTemplate }

    private var generatedPrompt: String {
        guard !imageMode, profile != .free else { return request }
        let focus = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        let constraints = focus.isEmpty ? "" : tr("Границы задачи и условие готовности:\n", "Scope and completion criteria:\n") + focus
        return [request, constraints, activeTemplate].filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.joined(separator: "\n\n")
    }

    private var hasTask: Bool {
        let input = editedPrompt ?? request
        return !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveTemplate() {
        var templates = promptTemplates
        templates[profile.templateID] = promptDraft == defaultTemplate ? nil : promptDraft
        if let encoded = try? JSONEncoder().encode(templates) { savedPromptTemplates = encoded }
        editedPrompt = nil
    }

    private func routingPrice(_ provider: Engine, model: String) -> Double? {
        if provider == .router { return unifiedRouterModels.first { $0.id == model }?.indicativeCost }
        return LocalRouting.referenceCost(provider: provider, id: model)
    }

    private enum RouteDecision { case currentRequest, withContext, keepCurrent }

    private func confirmAutoRoute(_ provider: Engine, model: String, simple: Bool, canShare: Bool,
                                  current: String, restoreTask: Bool = false, repeatedFailure: Bool = false) -> RouteDecision? {
        let alert = NSAlert()
        alert.messageText = tr("Авто · подбор модели", "Auto · model selection")
        let upgrade = simple && !repeatedFailure && !restoreTask && LocalRouting.quality(provider: provider, id: model) != .economical
            ? tr("Экономичная модель недоступна. Выбрана модель более высокого класса.\n\n",
                 "An economy model is unavailable. A higher-tier model was selected.\n\n") : ""
        let label = model.isEmpty ? tr("По умолчанию", "Default") : model
        let estimate = routingPrice(provider, model: model).map {
            let dollars = String(format: "$%.6f", $0)
            return tr("Ориентир за 1 000 входных и 300 выходных токенов: \(dollars).\n",
                      "Reference for 1,000 input and 300 output tokens: \(dollars).\n")
        } ?? ""
        let rationale = repeatedFailure
            ? tr("Те же тесты упали повторно. Предлагаю более сильную модель.\n\n",
                 "The same tests failed again. A stronger model is available.\n\n") : ""
        alert.informativeText = provider.rawValue + " · " + label + "\n\n" + rationale + upgrade + estimate +
            tr("Стоимость задачи неизвестна. За один запуск CLI может обратиться к модели несколько раз.",
               "The task cost is unknown. The CLI may call the model more than once during a task.") +
            (canShare ? "\n" + tr("Выбери, приложить ли контекст разговора.",
                                 "Choose whether to include conversation context.") : "")
        alert.addButton(withTitle: restoreTask ? tr("Возобновить первую задачу", "Resume first task")
            : canShare ? tr("Только текущий запрос", "Current request only") : tr("Запустить задачу", "Run task"))
        alert.addButton(withTitle: tr("Отмена", "Cancel"))
        let keep = alert.addButton(withTitle: tr("Остаться на текущей модели", "Keep current model"))
        keep.toolTip = current
        if canShare && !restoreTask { alert.addButton(withTitle: tr("Запустить с контекстом", "Run with context")) }
        let result = alert.runModal()
        switch result {
        case .alertFirstButtonReturn: return restoreTask ? .withContext : .currentRequest
        case .alertThirdButtonReturn: return .keepCurrent
        default:
            let withContext = NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1
            return canShare && result.rawValue == withContext ? .withContext : nil
        }
    }

    private var lastConversationRoute: (Engine, String)? {
        if let selection = selectedSession { return (selection.provider, selection.model ?? "") }
        guard let turn = chatTurns.last(where: { !$0.response.isEmpty }), let provider = Engine(rawValue: turn.engine) else { return nil }
        return (provider, turn.model)
    }

    private func continueManually(_ prompt: String, on route: (Engine, String), routingID: UUID? = nil) {
        automaticModel = false
        let choice = UnifiedModel(provider: route.0, name: route.1, id: route.1)
        if route.0 != engine {
            pendingAutoRun = (prompt, choice, mode, true, false, routingID, nil, false, nil)
            switchAgentProvider(to: route.0)
            return
        }
        model = route.1
        launch(prompt, routed: choice, scopedRetry: true, autoConsent: true, routingID: routingID)
    }

    private struct PytestOffer {
        let conversation: UUID
        let task: LocalRouting.TaskState
        let tests: PytestRun
        let model: UnifiedModel
    }

    private struct TaskResume {
        let route: HistoryEntry
        let turns: [HistoryEntry]
    }

    private func launch(_ prompt: String?, routed: UnifiedModel? = nil, preservedMode: String? = nil,
                        scopedRetry: Bool = false, autoConsent: Bool? = nil, quickGreeting: Bool = false,
                        routingID: UUID? = nil, taskState: LocalRouting.TaskState? = nil, escalation: Bool = false, taskResume: TaskResume? = nil, pytestOffer: PytestOffer? = nil) {
        if !imageMode, prompt != nil, loadingConversation { return }
        if !imageMode, !scopedRetry, automaticModel, routed == nil, let prompt {
            let task = [prompt, scope].joined(separator: "\n")
            let turns = chatTurns
            let firstID = LocalRouting.returnsToFirstTask(task) ? turns.first(where: { $0.routingTask != nil })?.routingTask?.id : nil
            let firstTurns = firstID.map { id in turns.filter { $0.routingTask?.id == id } } ?? []
            let target = firstTurns.last
            let resume = target.map { TaskResume(route: $0, turns: firstTurns) }
            let decision = pytestOffer.map { offer in
                LocalRouting.TurnDecision(task: offer.task, kind: offer.task.kind, reason: "repeated_pytest_output")
            } ?? LocalRouting.taskDecision(task, state: turns.reversed().compactMap(\.routingTask).first,
                                           previous: Array(turns.suffix(12)).map(\.prompt),
                                           firstTask: target?.routingTask)
            let kind = decision.kind
            let id = UUID()
            var classification: [String: Any] = ["taskClass": String(describing: kind),
                                                 "inputBytes": task.utf8.count, "availableTurns": turns.count,
                                                 "reason": decision.reason]
            classification["taskID"] = decision.task?.id.uuidString
            if decision.reason == "retry_same_agent" || decision.reason == "repeated_test_failure" {
                classification["attempt"] = decision.reason == "retry_same_agent" ? 1 : 2
            }
            classification.merge(RoutingLog.text(prompt, secrets: routingSecrets)) { first, _ in first }
            RoutingLog.write(id, "classified", classification)
            guard kind != .unclear else {
                RoutingLog.write(id, "needs_clarification")
                runner.status = decision.reason == "task_not_found"
                    ? tr("Авто · в этой переписке нет сохранённой первой задачи.", "Auto · there is no saved first task in this conversation.")
                    : tr("Авто · что нужно исправить или сделать?", "Auto · what should I fix or do?")
                return
            }
            let previous = resume.flatMap { saved in Engine(rawValue: saved.route.engine).map { ($0, saved.route.model) } }
                ?? lastConversationRoute
            let current = previous.flatMap { route -> UnifiedModel? in
                guard isConnected(route.0), route.0 != .gemini || !LocalRouting.retiredGeminiModel(route.1) else { return nil }
                let id = route.0 == .codex && codexCLIAccount ? "" : route.1
                return .init(provider: route.0, name: id, id: id)
            }
            if resume != nil && current == nil {
                RoutingLog.write(id, "restore_unavailable")
                runner.status = tr("Авто · подключи провайдера первой задачи.", "Auto · reconnect the provider for the first task.")
                return
            }
            let repeatedTests = ["repeated_test_failure", "repeated_pytest_output"].contains(decision.reason)
            let failureEscalation = decision.reason == "reported_failure" || repeatedTests
            let quality: LocalRouting.Quality? = previous.flatMap { route in
                if route.0 == .codex && codexCLIAccount { return .standard }
                let label = route.0 == .gemini ? geminiCatalog.first { $0.selector == route.1 }?.label ?? "" : ""
                return LocalRouting.quality(provider: route.0, id: route.1, label: label)
            }
            let minimum = decision.keepsRoute && previous != nil
                ? quality?.rawValue ?? (kind == .simple ? 0 : 1)
                : LocalRouting.minimumQuality(decision, current: quality)
            let ranked: UnifiedModel?
            if decision.keepsRoute, current != nil {
                ranked = current
                RoutingLog.write(id, "ranking_skipped", ["reason": decision.reason])
            } else if decision.escalates, current != nil, quality == nil {
                ranked = failureEscalation ? nil : current
                RoutingLog.write(id, "ranking_skipped", ["reason": "unrated_current_model"])
            } else {
                ranked = localModel(for: kind, routingID: id, minimumQuality: minimum,
                                    escalating: decision.escalates, repeatedTests: repeatedTests)
            }
            if ranked == nil && failureEscalation {
                RoutingLog.write(id, "escalation_unavailable")
                runner.status = tr("Авто · нет доступной модели более высокого класса.", "Auto · no higher-tier model is available.")
                return
            }
            guard let candidate = ranked ?? (decision.escalates ? current : nil) else {
                RoutingLog.write(id, "no_candidate")
                runner.status = tr("Авто · уточни задачу или подключи подходящую модель.",
                                   "Auto · clarify the task or connect a suitable model.")
                return
            }
            if ranked == nil { RoutingLog.write(id, "escalation_unavailable") }
            let quick = !decision.keepsRoute && LocalRouting.isGreeting(task) &&
                LocalRouting.quality(provider: candidate.provider, id: candidate.id) == .economical
            let nativeContext = candidate.provider == engine && !selectedSessionID.isEmpty
            let canShare = nativeContext || !chatTurns.isEmpty || runner.completedEntry.map {
                !$0.isImage && !$0.response.isEmpty && SavedSession.workspace($0.folder) == SavedSession.workspace(folder)
            } == true
            var consent = !quick && !decision.resetsContext
            RoutingLog.write(id, "proposed", ["provider": candidate.provider.rawValue, "model": RoutingLog.model(candidate.id),
                                             "quickGreeting": quick])
            if let current = lastConversationRoute,
               LocalRouting.routeChanged(from: current, to: candidate.provider, model: candidate.id) {
                guard let decision = confirmAutoRoute(candidate.provider, model: candidate.id,
                                                      simple: kind == .simple, canShare: canShare && !quick && !decision.resetsContext,
                                                      current: current.0.rawValue + " · " + current.1,
                                                      restoreTask: resume != nil,
                                                      repeatedFailure: repeatedTests) else {
                    RoutingLog.write(id, "cancelled")
                    return
                }
                RoutingLog.write(id, "switch_decision", ["choice": String(describing: decision),
                                                        "previousProvider": current.0.rawValue, "previousModel": RoutingLog.model(current.1)])
                if decision == .keepCurrent { continueManually(prompt, on: current, routingID: id); return }
                consent = decision == .withContext
            }
            if candidate.provider != engine {
                ensureConversation(prompt: prompt)
                pendingAutoRun = (prompt, candidate, mode, consent, quick, id, decision.task, decision.escalates, resume)
                switchAgentProvider(to: candidate.provider)
                return
            }
            launch(prompt, routed: candidate, autoConsent: consent, quickGreeting: quick, routingID: id,
                   taskState: decision.task, escalation: decision.escalates, taskResume: resume)
            return
        }
        if prompt != nil, !accountMode, rememberAPIKeys, changedKeys.contains(engine) { saveCurrentKey() }
        if imageMode, prompt != nil {
            guard let provider = imageProvider else { return }
            conversationLoad?.cancel()
            let imagePrompt = prompt ?? ""
            let imageFolder = folder
            let reference = imageReference
            let limit = limitTime ? timeout : nil
            let chosen = engine
            let codex = codexAccountMode ? codexExecutable : nil
            if codexAccountMode && codex == nil { return }
            let run = {
                runner.generateImage(using: provider, prompt: imagePrompt,
                    key: keys[chosen] ?? Engine.inherited[chosen.keyName] ?? "", folder: imageFolder, timeout: limit, reference: reference, codex: codex)
            }
            repeatLast = run
            run()
            return
        }
        let selectedAutomatically = routed?.id
        let name = selectedAutomatically ?? model.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = engine
        let existingSession = taskResume == nil
            ? (!selectedSessionID.isEmpty && chosen.supportsSessions && prompt != nil ? selectedSessionID : nil)
            : taskResume?.route.sessionID
        let protectedAuto = automaticModel && prompt != nil
        let selectedMode = quickGreeting ? "plan" : preservedMode ?? mode
        let useCommands = chosen == .gemini && prompt != nil && selectedMode != "plan"
        let allowAll = useCommands && allowAllCommands && !protectedAuto && !scopedRetry
        guard !useCommands || allowAll || activeCommands != nil else {
            runner.status = tr("Проверь список команд Antigravity.", "Review the Antigravity command list.")
            showCommands = true
            return
        }
        let commands = allowAll ? ["*"] : (useCommands ? (activeCommands ?? []) : [])
        let allFolders = !scopedRetry && !protectedAuto && prompt != nil && selectedMode != "plan" && allFoldersEnabled
        let outsideSandbox = !scopedRetry && !protectedAuto && useCommands && selectedMode == "accept-edits" && outsideSandboxEnabled
        let preferred = (path.wrappedValue as NSString).expandingTildeInPath
        let workingFolder = folder
        let account = accountMode
        let limit = limitTime ? timeout : nil
        let selectedEffort = selectedAutomatically == nil && chosen != .gemini && reasoningEfforts.contains(effort) ? effort : ""
        let selectedModel = chosen == .gemini ? ModelChoice.resolve(name, effort: selectedAutomatically == nil ? effort : "",
                                                                   in: geminiCatalog)
            : chosen == .codex ? LocalRouting.codexModel(name, account: account, automatic: protectedAuto,
                                                        available: Set(codexModels.map(\.id))) : name
        let localTurns = chatTurns
        let completed = runner.completedEntry.flatMap { entry in
            entry.isImage || entry.response.isEmpty || localTurns.contains(where: { $0.id == entry.id })
                || SavedSession.workspace(entry.folder) != SavedSession.workspace(folder) ? nil : entry
        }
        let recentTurns = taskResume?.turns ?? (localTurns + (completed.map { [$0] } ?? []))
        let canShare = existingSession != nil || !recentTurns.isEmpty
        func confirm() -> Bool? {
            guard protectedAuto, let current = lastConversationRoute,
                  LocalRouting.routeChanged(from: current, to: chosen, model: selectedModel)
            else { return !quickGreeting }
            let simple = prompt.map { LocalRouting.classify($0) == .simple } ?? false
            guard let decision = confirmAutoRoute(chosen, model: selectedModel, simple: simple,
                                                  canShare: canShare && !quickGreeting,
                                                  current: current.0.rawValue + " · " + current.1) else { return nil }
            if decision == .keepCurrent, let prompt {
                continueManually(prompt, on: current)
                return nil
            }
            return decision == .withContext
        }
        guard let initialConsent = autoConsent ?? confirm() else { return }
        if prompt != nil { cancelConversationLoad() }
        let previousModel = taskResume != nil ? selectedModel : selectedSession?.model
        let run: (String) -> Void = { executable in
            let runTask = { (shareContext: Bool, id: UUID?) in
                let resumedID = ConversationHandoff.resumeID(existingSession, previousModel: previousModel,
                                                              model: selectedModel, share: shareContext && !quickGreeting)
                let priorTurns = resumedID == nil && shareContext ? recentTurns : []
                guard (!allowAll || allowAllCommands), (!allFolders || allFoldersEnabled),
                      (!outsideSandbox || outsideSandboxEnabled),
                      (!useCommands || allowAll || activeCommands == commands) else {
                    RoutingLog.write(id, "permissions_changed")
                    runner.status = tr("Доступ агента изменился. Запусти задачу с текущими настройками.", "Agent access has changed. Run the task with the current settings.")
                    return
                }
                let outgoing = prompt.map { original in
                    if quickGreeting {
                        return original + tr("\n\nОтветь кратко, без инструментов.", "\n\nReply briefly without using tools.")
                    }
                    return ConversationHandoff.prompt(original, turns: priorTurns,
                        originalTask: (escalation || taskResume != nil) && shareContext && resumedID == nil ? taskState?.anchor : nil)
                }
                if let prompt {
                    pendingPytestOffer = nil
                    ensureConversation(prompt: prompt)
                    if resumedID == nil { preserveConversation() }
                }
                sentModel = selectedModel
                runningRoutingID = id
                runningTaskState = taskState
                RoutingLog.write(id, "launch", ["provider": chosen.rawValue, "model": RoutingLog.model(selectedModel),
                                               "connection": account ? "account" : "api_key",
                                               "context": resumedID != nil ? "native_session" : priorTurns.isEmpty ? "none" : "excerpt",
                                               "excerptTurns": min((escalation || taskResume != nil) && taskState != nil ? 2 : 5, priorTurns.count)])
                runner.start(engine: chosen, path: executable, folder: prompt == nil ? "" : workingFolder,
                             key: account ? "" : (keys[chosen] ?? Engine.inherited[chosen.keyName] ?? ""),
                             model: selectedModel, effort: selectedEffort, mode: selectedMode, timeout: limit,
                             prompt: outgoing, commands: commands, allFolders: allFolders,
                             outsideSandbox: outsideSandbox, sessionID: resumedID, account: account, allowWeb: !quickGreeting && allowAgentWeb, historyPrompt: prompt)
                if !runner.working {
                    RoutingLog.write(id, "launch_failed")
                    runningRoutingID = nil
                }
            }
            if prompt != nil {
                repeatLast = {
                    guard let share = confirm() else { return }
                    let repeatID = (protectedAuto || routingID != nil) ? UUID() : nil
                    var fields = RoutingLog.text(prompt ?? "", secrets: routingSecrets)
                    fields["originalDecision"] = routingID?.uuidString
                    RoutingLog.write(repeatID, "repeat", fields)
                    runTask(share, repeatID)
                }
            }
            runTask(initialConsent, routingID)
        }
        if let executable = chosen.resolve(preferred) {
            run(executable)
        } else {
            runner.install(chosen) {
                guard let executable = chosen.resolve(preferred) else {
                    runner.status = tr("CLI не найден после установки. Укажи путь вручную.", "CLI was not found after installation. Enter its path manually.")
                    return
                }
                path.wrappedValue = executable
                run(executable)
            }
        }
    }

    private var codexAccountControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if codexCatalog?.signedIn == true {
                Label(tr("Вход через ChatGPT выполнен", "Signed in with ChatGPT"), systemImage: "checkmark.circle")
                    .font(.caption)
            } else {
                Button(codexSigningIn
                    ? tr("Ожидаю вход в браузере…", "Waiting for browser sign-in…")
                    : tr("Войти через ChatGPT…", "Sign in with ChatGPT…")) { signInToCodex() }
                    .disabled(codexSigningIn)
            }
            if codexExecutable != nil {
                Button(imageMode ? tr("Проверить вход", "Check sign-in") : tr("Обновить модели Codex", "Refresh Codex models")) { codexCatalogRevision += 1 }
                    .disabled(codexSigningIn)
            }
            if codexSignInFailed || codexCatalogFailed {
                Text(codexSignInFailed
                    ? tr("Вход не завершён. Попробуй снова.", "Sign-in did not complete. Try again.")
                    : tr("Каталог Codex недоступен. Обнови модели или проверь путь к CLI.", "Codex catalog unavailable. Refresh the models or check the CLI path."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @Environment(\.colorScheme) private var systemColorScheme
    @AppStorage("workspaceAppearance") private var workspaceAppearance = "system"
    @AppStorage("workspaceAccent") private var workspaceAccent = "blue"
    private var accent: Color {
        switch workspaceAccent {
        case "green": return Color(nsColor: .systemGreen)
        case "orange": return Color(nsColor: .systemOrange)
        case "gray": return Color(nsColor: .systemGray)
        case "indigo": return Color(nsColor: .systemIndigo)
        default: return Color(nsColor: .systemBlue)
        }
    }

    private var appearanceMenu: some View {
        Menu {
            Picker(tr("Оформление", "Appearance"), selection: $workspaceAppearance) {
                Text(tr("Системное", "System")).tag("system")
                Text(tr("Светлое", "Light")).tag("light")
                Text(tr("Тёмное", "Dark")).tag("dark")
            }
            Picker(tr("Цвет акцента", "Accent color"), selection: $workspaceAccent) {
                Text(tr("Синий", "Blue")).tag("blue")
                Text(tr("Зелёный", "Green")).tag("green")
                Text(tr("Оранжевый", "Orange")).tag("orange")
                Text(tr("Серый", "Gray")).tag("gray")
                Text(tr("Фиолетовый", "Indigo")).tag("indigo")
            }
        } label: { Image(systemName: "paintpalette") }
        .help(tr("Цветовая тема", "Color theme"))
        .accessibilityLabel(tr("Цветовая тема", "Color theme"))
        .fixedSize()
    }
    private var surface: Color { Color(nsColor: .controlBackgroundColor) }

    private func section(_ title: String, icon: String) -> some View {
        Label {
            Text(title).font(.custom("AvenirNext-DemiBold", size: 14, relativeTo: .headline))
        } icon: {
            Image(systemName: icon).foregroundStyle(accent)
        }
    }

    private var accessControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if mode == "plan" {
                    Label(tr("В режиме «План» расширенный доступ не применяется.", "Extended access is disabled in Plan mode."), systemImage: "lock")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if engine == .gemini {
                        Toggle(isOn: $allowAllCommands) {
                            Label(tr("Все команды", "All commands"), systemImage: "terminal")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .help(tr("Разрешает любую команду, включая удаление или перезапись, в пределах песочницы.", "Allow any command within the sandbox, including deletion and overwriting."))
                        Button { showCommands = true } label: {
                            Label(tr("Выбрать команды…", "Choose commands…"), systemImage: "list.bullet.rectangle")
                        }
                        .disabled(allowAllCommands)
                        if mode == "accept-edits" {
                            Toggle(isOn: Binding(
                                get: { outsideSandboxEnabled },
                                set: { if $0 { confirmOutsideSandbox = true } else { outsideSandboxEnabled = false } }
                            )) {
                                Label(tr("Команды без песочницы", "Commands outside sandbox"), systemImage: "lock.open")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .alert(tr("Запустить Antigravity без песочницы команд?", "Run Antigravity commands outside the sandbox?"), isPresented: $confirmOutsideSandbox) {
                                Button(tr("Отмена", "Cancel"), role: .cancel) {}
                                Button(tr("Включить", "Enable")) { outsideSandboxEnabled = true }
                            } message: {
                                Text(tr("Разрешённые команды смогут работать с файлами и сетью вне песочницы. Настройка сохранится для следующих задач.", "Allowed commands will be able to access files and the network outside the sandbox. This setting applies to future tasks."))
                            }
                        }
                    } else {
                        Label(tr("Команды: правила движка", "Commands: engine rules"), systemImage: "terminal")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(isOn: Binding(
                        get: { allFoldersEnabled },
                        set: { if $0 { confirmAllFolders = true } else { allFoldersEnabled = false } }
                    )) {
                        Label(tr("Все доступные папки", "All accessible folders"), systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text(tr("Настройки действуют, пока включены.", "Settings apply while enabled."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.toggleStyle(.switch).padding(5)
        } label: {
            section(tr("Доступ агента", "Agent access"), icon: "lock.shield")
        }
        .confirmationDialog(tr("Открыть агенту доступ ко всем папкам?", "Allow the agent to access all folders?"), isPresented: $confirmAllFolders, titleVisibility: .visible) {
            Button(tr("Включить", "Enable")) { allFoldersEnabled = true }
            Button(tr("Отмена", "Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Агент сможет читать и править файлы за пределами выбранной папки. Доступ останется включённым, пока ты его не отключишь.", "The agent can read and edit files outside the working folder. Access stays enabled until you turn it off."))
        }
    }

    private var sessionMenu: some View {
        Menu {
            Button(tr("Новый разговор", "New conversation")) {
                selectSession(nil)
            }.disabled(folder.isEmpty)
            if engine == .codex {
                Button(tr("Переписки Codex…", "Codex conversations…")) { showCodexHistory = true }
                    .disabled(codexExecutable == nil)
            }
            ForEach(matchingSessions, id: \.id) { session in
                Button(session.title) { selectSession(session.id, title: session.title) }
            }
            Button(tr("Открыть по ID…", "Open by ID…")) { typedSessionID = ""; showSessionID = true }
                .disabled(folder.isEmpty)
        } label: {
            Label(selectedSessionID.isEmpty ? tr("Новый разговор", "New conversation") :
                    selectedSession?.title ?? tr("Разговор по ID", "Conversation by ID"),
                  systemImage: "bubble.left.and.bubble.right")
                .lineLimit(1)
        }.disabled(runner.working || (folder.isEmpty && engine != .codex))
    }

    @AppStorage("showIDEWorkspace") private var ideMode = false
    @AppStorage("autoSelectTaskModel") private var automaticModel = false
    @State private var showConnectionSettings = false
    @State private var editorDirty = false
    @State private var showProjectEditor = false
    @State private var showIDESettings = false
    @State private var showIDEProjects = true
    @State private var importedConversations: [SavedSession] = []
    @State private var pendingImported: SavedSession?
    @State private var currentPrompt = ""
    @State private var transferredTurns: [HistoryEntry] = []
    @State private var importedTurns: [HistoryEntry] = []
    @State private var loadingConversation = false
    @State private var sentModel: String?
    @State private var runningRoutingID: UUID?
    @State private var runningTaskState: LocalRouting.TaskState?
    @State private var pendingPytestOffer: PytestOffer?
    @State private var conversationID: UUID?
    @State private var conversationWorkspace: String?
    @State private var conversationTitle: String?
    @State private var runningConversationID: UUID?
    private var routingSecrets: [String] { Array(keys.values) + Engine.allCases.compactMap { Engine.inherited[$0.keyName] } }
    @AppStorage("allowAgentWeb") private var allowAgentWeb = false

    private func cancelConversationLoad() {
        conversationLoad?.cancel()
        conversationLoad = nil
        loadingConversation = false
    }

    private func preserveConversation() {
        transferredTurns = Array(chatTurns.suffix(150))
        importedTurns = []
    }

    private func ensureConversation(prompt: String) {
        let workspace = SavedSession.workspace(folder)
        if conversationID == nil || conversationWorkspace != workspace { conversationID = UUID() }
        conversationWorkspace = workspace
        conversationTitle = conversationTitle ?? prompt.split(whereSeparator: \.isNewline).first.map { String($0.prefix(84)) }
        runningConversationID = conversationID
        bindSelectedSessionToConversation()
    }

    private func bindSelectedSessionToConversation() {
        guard let group = conversationID, let session = selectedSession else { return }
        var saved = savedSessions
        let segment = SavedSession(id: session.id, engine: session.provider.rawValue, folder: session.workspace,
                                   title: conversationTitle ?? session.title ?? tr("Разговор", "Conversation"), conversationID: group)
        if let index = saved.firstIndex(where: { $0.nativeKey == segment.nativeKey }) {
            guard saved[index].conversationID != group else { return }
            saved[index] = segment
        } else {
            saved.insert(segment, at: 0)
        }
        if let data = try? JSONEncoder().encode(Array(saved.prefix(200))) { recentAgentSessions = data }
    }

    private func switchAgentProvider(to provider: Engine) {
        guard provider != agentEngine, !loadingConversation else { return }
        preserveConversation()
        if conversationID == nil, let session = selectedSession {
            conversationID = UUID()
            conversationWorkspace = session.workspace
            conversationTitle = session.title
        }
        bindSelectedSessionToConversation()
        selectedSession = nil
        agentEngine = provider
    }

    private var isChatLayout: Bool { ideMode && !imageMode }
    private var projectFolders: [String] {
        let configured = UserDefaults.standard.dictionary(forKey: "engineProjectFolders")?.values.compactMap { $0 as? String } ?? []
        let known = savedSessions.map(\.folder) + history.entries.map(\.folder) + configured
        return Array(Set(([folder] + known).filter { !$0.isEmpty }.map(SavedSession.workspace))).sorted()
    }

    @AppStorage("hiddenIDEConversations") private var hiddenIDEConversationData = Data()
    private var hiddenIDEConversations: [String] {
        (try? JSONDecoder().decode([String].self, from: hiddenIDEConversationData)) ?? []
    }

    private func sessionKey(_ session: SavedSession) -> String {
        session.projectKey
    }

    private func hideProjectSession(_ session: SavedSession) {
        let key = sessionKey(session)
        if !hiddenIDEConversations.contains(key),
           let data = try? JSONEncoder().encode(hiddenIDEConversations + [key]) {
            hiddenIDEConversationData = data
        }
        if isOpenProjectSession(session) {
            selectSession(nil)
            currentPrompt = ""
        }
    }

    private var projectSessionList: [SavedSession] {
        let root = SavedSession.workspace(folder)
        let saved = savedSessions
        let synthetic = projectConversations.compactMap { entry -> SavedSession? in
            guard let group = entry.conversationID, !saved.contains(where: { $0.conversationID == group && $0.folder == root }) else { return nil }
            return SavedSession(id: entry.id.uuidString, engine: entry.engine, folder: root,
                                title: String(entry.prompt.prefix(84)), conversationID: group)
        }
        let byGroup = Dictionary(grouping: projectConversations) { entry in
            entry.conversationID ?? entry.routingTask?.id ?? entry.id
        }
        let localRows = (saved + synthetic).enumerated().sorted { lhs, rhs in
            let first = lhs.element.conversationID.flatMap { byGroup[$0]?.first?.timestamp } ?? .distantPast
            let second = rhs.element.conversationID.flatMap { byGroup[$0]?.first?.timestamp } ?? .distantPast
            return first == second ? lhs.offset < rhs.offset : first > second
        }.map(\.element)
        return SavedSession.projectRows(localRows + importedConversations, workspace: root, hidden: Set(hiddenIDEConversations))
    }

    private func isOpenProjectSession(_ session: SavedSession) -> Bool {
        if let group = session.conversationID { return group == conversationID }
        return selectedSessionID == session.id && engine.rawValue == session.engine
    }

    private func entriesForConversation(_ id: UUID, workspace: String) -> [HistoryEntry] {
        let segmentKeys = Set(savedSessions.filter { $0.conversationID == id && $0.folder == workspace }.map(\.nativeKey))
        return HistoryEntry.conversationTurns(history.entries, id: id, workspace: workspace, segmentKeys: segmentKeys)
    }

    private func newestProjectEntry(_ session: SavedSession) -> HistoryEntry? {
        if let group = session.conversationID {
            if let latest = projectConversations.first(where: { $0.conversationID == group && !$0.response.isEmpty }) { return latest }
            let turns = entriesForConversation(group, workspace: session.folder)
            return turns.first { !$0.response.isEmpty } ?? turns.first
        }
        return projectConversations.first { $0.sessionID == session.id && $0.engine == session.engine }
    }

    private var chatTurns: [HistoryEntry] {
        let workspace = SavedSession.workspace(folder)
        var entries = transferredTurns + importedTurns
        if let group = conversationID, conversationWorkspace == workspace {
            entries += entriesForConversation(group, workspace: workspace)
        }
        if let selection = selectedSession, selection.workspace == workspace {
            entries += history.entries.filter {
                $0.sessionID == selection.id && $0.engine == selection.provider.rawValue &&
                    SavedSession.workspace($0.folder) == workspace
            }
        }
        var seen = Set<UUID>()
        return entries.filter { seen.insert($0.id).inserted }.sorted { $0.timestamp < $1.timestamp }
    }

    private func openProjectSession(_ session: SavedSession) {
        guard !editorDirty, !runner.working, let provider = Engine(rawValue: session.engine) else { return }
        if let local = newestProjectEntry(session) {
            openHistory(local, conversationOnly: true)
        } else {
            let previous = engineContext
            agentEngine = provider
            folder = session.folder
            request = ""
            currentPrompt = ""
            if previous == engineContext { selectSession(session.id, title: session.title, group: session.conversationID) }
            else { pendingImported = session }
        }
    }

    private func loadImportedConversations() async {
        let path = codexExecutable
        async let codex: [SavedSession] = Task.detached {
            guard let path else { return [] }
            return ((try? CodexConnection.sessions(executable: path)) ?? []).map {
                SavedSession(id: $0.id, engine: Engine.codex.rawValue,
                             folder: SavedSession.workspace($0.cwd), title: $0.title)
            }
        }.value
        async let agy = Task.detached { AntigravitySessionIndex.load() }.value
        let sessions = await codex + agy
        let known = Set(projectFolders)
        if !Task.isCancelled { importedConversations = sessions.filter { known.contains($0.folder) } }
    }

    private var projectConversations: [HistoryEntry] {
        guard !folder.isEmpty else { return [] }
        let root = SavedSession.workspace(folder)
        var seen = Set<String>()
        return history.entries.filter { entry in
            guard !entry.isImage, SavedSession.workspace(entry.folder) == root else { return false }
            return seen.insert(entry.engine + "/" + (entry.sessionID ?? entry.id.uuidString)).inserted
        }
    }

    private struct UnifiedModel {
        let provider: Engine
        let name: String
        let id: String
        var key: String { provider.rawValue + "/" + id }

        var economy: Bool {
            let model = id.lowercased()
            return ["flash", "haiku", "mini", "nano", ":free"].contains { model.contains($0) }
        }

        var advanced: Bool {
            !economy && (provider == .codex || ["pro", "opus", "astra", "sonnet", "neon", "carbon", "hydrogen", "argon"].contains { id.lowercased().contains($0) })
        }
    }

    @State private var unifiedCodexModels: [CodexConnection.Model] = []
    @State private var unifiedGeminiModels: [ModelChoice] = []
    @State private var unifiedRouterModels: [RouterModelIndex.Model] = []
    @State private var showFallbackSettings = false
    @AppStorage("fallbackProviderList") private var fallbackProviderList = ""
    @AppStorage("shareFallbackContext") private var shareFallbackContext = false
    @State private var pendingAutoRun: (prompt: String, model: UnifiedModel, mode: String, consent: Bool, quick: Bool, routingID: UUID?, taskState: LocalRouting.TaskState?, escalation: Bool, taskResume: TaskResume?)?
    @State private var showUnifiedModels = false
    @FocusState private var modelButtonFocused: Bool
    @State private var modelSearch = ""

    private func isConnected(_ provider: Engine) -> Bool {
        let secret = (keys[provider] ?? Engine.inherited[provider.keyName] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case .codex where codexCLIAccount:
            return unifiedCodexSignedIn || codexCatalog?.signedIn == true
        case .gemini where antigravityCLIAccount ?? legacyCLIAccount:
            return Engine.gemini.resolve(cliPaths[provider.rawValue] ?? "") != nil
        case .claude where claudeCLIAccount ?? legacyCLIAccount:
            return Engine.claude.resolve(cliPaths[provider.rawValue] ?? "") != nil
        default:
            return !secret.isEmpty
        }
    }

    @State private var unifiedCodexSignedIn = false

    private var unifiedModels: [UnifiedModel] {
        var seen = Set<String>()
        return Engine.allCases.filter { isConnected($0) }.flatMap { provider -> [UnifiedModel] in
            let presets: [String]
            switch provider {
            case .gemini: presets = geminiCatalog.isEmpty ? [ModelChoice.knownFlash.selector] : []
            case .codex: presets = codexCLIAccount ? [] : ["gpt-5.4-mini", "gpt-5.4"]
            default: presets = provider.presets
            }
            var available = presets.map { UnifiedModel(provider: provider, name: $0, id: $0) }
            switch provider {
            case .gemini:
                available += geminiCatalog.map { UnifiedModel(provider: provider, name: $0.label, id: $0.selector) }
            case .codex where codexCLIAccount:
                available += codexModels.map { UnifiedModel(provider: provider, name: $0.displayName, id: $0.id) }
            case .router:
                available += unifiedRouterModels.map { UnifiedModel(provider: provider, name: $0.id, id: $0.id) }
            default: break
            }
            let settings = settingsByEngine.filter { $0.key.hasPrefix(provider.rawValue + ".") && !$0.key.hasSuffix(".image") }
            if provider != .codex || !codexCLIAccount {
                available += settings.values.map { UnifiedModel(provider: provider, name: $0.model, id: $0.model) }
            }
            return available + [UnifiedModel(provider: provider, name: tr("По умолчанию", "Default"), id: "")]
        }.filter { choice in
            (choice.provider != .gemini || !LocalRouting.retiredGeminiModel(choice.id, label: choice.name))
                && seen.insert(choice.key).inserted
        }
    }

    private func refreshUnifiedModels() async {
        for provider in Engine.allCases { loadKeychain(for: provider) }
        refreshGeminiRoutingCatalog()
        async let routerIDs = RouterModelIndex.load()
        let executable = codexExecutable
        if let executable, codexCLIAccount {
            if let catalog = await Task.detached(operation: {
                try? CodexConnection.catalog(executable: executable)
            }).value, !Task.isCancelled {
                unifiedCodexModels = catalog.models
                unifiedCodexSignedIn = catalog.signedIn
            }
        }
        let ids = await routerIDs
        if !Task.isCancelled { unifiedRouterModels = ids }
    }

    private func refreshGeminiRoutingCatalog() {
        guard geminiCatalog.isEmpty, !geminiCatalogRunner.working, isConnected(.gemini),
              let path = Engine.gemini.resolve(cliPaths[Engine.gemini.rawValue] ?? "") else { return }
        let account = antigravityCLIAccount ?? legacyCLIAccount
        geminiCatalogRunner.start(engine: .gemini, path: path, folder: folder,
                                  key: keys[.gemini] ?? Engine.inherited[Engine.gemini.keyName] ?? "",
                                  model: "", effort: "", mode: "plan", timeout: nil, prompt: nil, account: account)
    }

    private func localModel(for kind: LocalRouting.TaskClass, routingID: UUID?, minimumQuality: Int,
                            escalating: Bool, repeatedTests: Bool) -> UnifiedModel? {
        var excluded: [String: Int] = [:]
        var rejected: [[String: Any]] = []
        let catalog = geminiCatalog
        let choices = unifiedModels.compactMap { choice -> (UnifiedModel, LocalRouting.Quality, Double?)? in
            if choice.provider == .codex && codexCLIAccount {
                if choice.id.isEmpty && minimumQuality <= LocalRouting.Quality.standard.rawValue { return (choice, .standard, nil) }
                excluded[choice.id.isEmpty ? "below_escalation_tier" : "codex_account_uses_default", default: 0] += 1
                return nil
            }
            let id = choice.provider == .gemini ? ModelChoice.resolve(choice.id, effort: "", in: geminiCatalog) : choice.id
            guard let quality = LocalRouting.quality(provider: choice.provider, id: id, label: choice.name) else {
                excluded[choice.provider.rawValue + ":unclassified", default: 0] += 1
                return nil
            }
            if choice.provider == .gemini, let variant = catalog.first(where: { $0.selector == id }), !variant.effort.isEmpty,
               id != ModelChoice.resolve(variant.name, effort: quality == .economical ? "low" : "medium", in: catalog) {
                return nil
            }
            let price = routingPrice(choice.provider, model: id)
            if quality.rawValue < minimumQuality || (kind == .complex && quality == .economical) {
                let reason = quality.rawValue < minimumQuality ? "below_escalation_tier" : "economical_excluded_for_complex"
                rejected.append(["provider": choice.provider.rawValue, "model": RoutingLog.model(id),
                                 "reason": reason, "referenceUSD": price as Any? ?? NSNull()])
                return nil
            }
            return (UnifiedModel(provider: choice.provider, name: choice.name, id: id), quality, price)
        }.sorted { lhs, rhs in
            LocalRouting.prefers((lhs.0.provider, lhs.0.id, lhs.1), over: (rhs.0.provider, rhs.0.id, rhs.1),
                                 for: kind, current: engine, candidatePrice: lhs.2, otherPrice: rhs.2,
                                 escalating: escalating, repeatedTests: repeatedTests)
        }
        let ranked: [[String: Any]] = choices.map { choice, quality, price in
            ["provider": choice.provider.rawValue, "model": RoutingLog.model(choice.id), "quality": String(describing: quality),
             "tier": LocalRouting.tier(for: kind, quality: quality, escalating: escalating), "referenceUSD": price as Any? ?? NSNull()]
        }
        RoutingLog.write(routingID, "ranking", ["ranked": ranked, "excluded": excluded, "rejected": rejected,
                                                "unavailableProviders": Engine.allCases.filter { !isConnected($0) }.map(\.rawValue),
                                                "currentProvider": engine.rawValue])
        return choices.first?.0
    }

    private var fallbackProviders: Set<String> {
        Set(fallbackProviderList.split(separator: "|").map(String.init))
    }

    private var fallbackSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Резервные провайдеры", "Fallback providers")).font(.headline)
            Text(tr("Автоматический резерв выключен для CLI без гарантированного потолка расходов.",
                    "Automatic fallback is disabled for CLI connections without a guaranteed spending cap."))
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Engine.allCases, id: \.self) { provider in
                Toggle(provider.rawValue, isOn: Binding(
                    get: { fallbackProviders.contains(provider.rawValue) },
                    set: { enabled in
                        var values = fallbackProviders
                        if enabled { values.insert(provider.rawValue) } else { values.remove(provider.rawValue) }
                        fallbackProviderList = values.sorted().joined(separator: "|")
                    }
                )).disabled(true)
            }
            Toggle(tr("Передавать контекст резервному провайдеру", "Share context with fallback provider"),
                   isOn: $shareFallbackContext).disabled(true)
            Button(tr("Готово", "Done")) { showFallbackSettings = false }
                .keyboardShortcut(.defaultAction)
        }.padding(20).frame(width: 420)
    }

    private func selectUnifiedModel(_ choice: UnifiedModel) {
        guard !loadingConversation else { return }
        automaticModel = false
        if engine != choice.provider { switchAgentProvider(to: choice.provider) }
        model = choice.id
        effort = ""
        showUnifiedModels = false
    }

    private var unifiedModelPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(tr("Найти модель или провайдера", "Find model or provider"), text: $modelSearch)
            List {
                ForEach(unifiedModels.filter {
                    modelSearch.isEmpty || ($0.provider.rawValue + " " + $0.name).localizedCaseInsensitiveContains(modelSearch)
                }, id: \.key) { choice in
                    Button { selectUnifiedModel(choice) } label: {
                        VStack(alignment: .leading) {
                            Text(choice.name)
                            Text(choice.provider.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
            }
            Button(tr("Закрыть", "Close")) { showUnifiedModels = false }.keyboardShortcut(.cancelAction)
        }.padding(16).frame(width: 520, height: 440)
            .background(ModelPickerEscape { showUnifiedModels = false })
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Подключение", "Connection") + " · " + engine.rawValue).font(.headline)
            if engine.supportsAccount && (!imageMode || engine == .codex) {
                Picker(tr("Вход", "Sign-in"), selection: useCLIAccount) {
                    Text("API key").tag(false)
                    Text(engine == .codex ? "ChatGPT" : tr("Аккаунт CLI", "CLI account")).tag(true)
                }
                .disabled(runner.working)
            }
            if codexAccountMode {
                codexAccountControls
            } else if accountMode {
                Button(tr("Как войти…", "How to sign in…")) { showAccountHelp = true }
            } else {
                SecureField(engine.keyName, text: key)
                    .onSubmit { if rememberAPIKeys { saveCurrentKey() } }
                Toggle(tr("Запоминать ключ", "Remember key"), isOn: $rememberAPIKeys)
                    .font(.caption)
                Menu {
                    Button(tr("Открыть «Пароли»", "Open Passwords")) { openPasswords() }
                    Button(tr("Привязать существующую запись…", "Link an existing entry…")) { openKeychainSettings() }
                } label: { Label(tr("Пароли и ключи", "Passwords and keys"), systemImage: "key") }
                HStack {
                    if key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(tr("Загрузить ключ", "Load key")) {
                            UserDefaults.standard.removeObject(forKey: autoloadSetting(engine))
                            keys.removeValue(forKey: engine)
                            changedKeys.remove(engine)
                            loadKeychain(for: engine)
                        }.disabled(keychainLoading.contains(engine))
                    } else {
                        Button(tr("Сохранить ключ", "Save key")) { saveCurrentKey() }
                            .disabled(keychainSaving.contains(engine))
                    }
                }
                if let message = keychainMessage[engine] {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            TextField(tr("Путь к ", "Path to ") + engine.binary, text: path)
            if engine.resolve(path.wrappedValue) == nil {
                Text(tr("CLI установится при запуске.", "The CLI will install when you run a task.")).font(.caption).foregroundStyle(.secondary)
            }
            Button(tr("Готово", "Done")) { showConnectionSettings = false }
                .keyboardShortcut(.defaultAction)
        }.padding(20).frame(width: 440)
    }

    private var agentCostLabel: String? {
        guard let cost = runner.reportedCost else { return nil }
        let source = runner.costFromRouter ? tr("OpenRouter ≈", "OpenRouter ≈")
            : runner.costFromDeepSeek ? tr("DeepSeek, пиковый тариф ≈", "DeepSeek peak rate ≈")
            : tr("Оценка CLI ≈", "CLI estimate ≈")
        return source + " " + cost.formatted(.currency(code: "USD").precision(.fractionLength(2...6)))
    }

    @State private var retryableEdit: HistoryEntry?

    private var projectAccessSummary: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label(folder.isEmpty ? tr("Папка не выбрана", "No project folder") : folder, systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle).help(folder)
                Spacer(minLength: 0)
                Menu {
                    Button(tr("Открыть в Finder", "Open in Finder")) { NSWorkspace.shared.open(URL(fileURLWithPath: folder)) }
                    Button(tr("Скопировать путь", "Copy path")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(folder, forType: .string)
                    }
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(tr("Действия с папкой", "Project folder actions"))
                    .disabled(folder.isEmpty)
            }
            Text(mode == "plan" ? tr("Чтение · режим «План» без записи", "Read · Plan mode cannot write")
                 : allFoldersEnabled ? tr("Чтение и запросы записи · дополнительные папки переданы CLI, доступ определяет движок",
                                          "Read and write requests · extra folders passed to CLI; engine rules apply")
                 : tr("Чтение и запросы записи в проекте · доступ определяет движок",
                      "Read and write requests in project · engine rules apply"))
                .foregroundStyle(.secondary)
        }.font(.caption)
    }

    private var fileChangesView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(runner.fileChanges) { change in
                VStack(alignment: .leading, spacing: 4) {
                    let status = change.state == .applied ? tr("Применено", "Applied")
                        : change.state == .rejected ? tr("Не применено", "Not applied") : tr("Предложено", "Proposed")
                    Text(status + (change.changedLines.map { " · " + lineCountLabel($0) } ?? ""))
                        .fontWeight(.semibold)
                    Text(change.path).font(.caption.monospaced()).textSelection(.enabled)
                    if let reason = change.reason { Text(reason).foregroundStyle(.secondary) }
                    if let diff = change.diff {
                        DisclosureGroup(tr("Показать diff", "Show diff")) {
                            ScrollView {
                                Text(diff).font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(maxHeight: 120)
                        }
                    }
                    if change.state == .rejected, change.path.hasPrefix("/"),
                       !change.path.contains("[ключ скрыт]"), !change.path.contains("[key redacted]"),
                       folder != "/", !SavedSession.workspace(change.path).hasPrefix(SavedSession.workspace(folder) + "/"),
                       FileManager.default.fileExists(atPath: URL(fileURLWithPath: change.path).deletingLastPathComponent().path) {
                        Button(tr("Открыть папку как проект", "Open folder as project")) {
                            retryableEdit = runner.completedEntry
                            folder = URL(fileURLWithPath: change.path).deletingLastPathComponent().path
                            selectSession(nil)
                        }.disabled(editorDirty || runner.working)
                    }
                }.font(.caption)
            }
        }
    }

    private func retryScopedEdit(_ entry: HistoryEntry) {
        guard !runner.working, canUseConnection, entry.engine == engine.rawValue else { return }
        let choice = UnifiedModel(provider: engine, name: entry.model, id: entry.model)
        launch(entry.prompt, routed: choice, preservedMode: "accept-edits", scopedRetry: true)
        if runner.working {
            retryableEdit = nil
            if isChatLayout { currentPrompt = entry.prompt }
        }
    }

    @ViewBuilder
    private var blockedVerificationView: some View {
        if !runner.deniedCommands.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(runner.deniedCommands, id: \.self) { command in
                    Text(blockedCommandLabel(command)).fontWeight(.semibold)
                    Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                Text(tr("CLI отказал в запуске. Проверь правила Bash или PowerShell и песочницу в настройках Claude Code для проекта, затем повтори запрос.",
                        "The CLI denied execution. Check the Bash or PowerShell permissions and sandbox in the project's Claude Code settings, then retry."))
                Button(tr("Повторить исходный запрос", "Retry original request")) { repeatLast?() }
                    .disabled(runner.working || repeatLast == nil)
            }.font(.caption)
        }
    }

    private func recordCompletedRun(_ completed: HistoryEntry) {
        var entry = completed
        if entry.pytestRuns != nil || (!entry.response.isEmpty && (runner.finishedSession != nil || entry.status == tr("Завершено", "Done"))) {
            if let task = runningTaskState {
                let anchor = routingSecrets.filter { !$0.isEmpty }.reduce(task.anchor) { $0.replacingOccurrences(of: $1, with: "[redacted]") }
                entry.routingTask = .init(id: task.id, kind: task.kind, anchor: anchor, active: task.active, testFailure: task.testFailure)
            }
        }
        runningTaskState = nil
        if !entry.isImage { entry.conversationID = runningConversationID }
        runningConversationID = nil
        history.insert(entry)
        var result: [String: Any] = ["status": entry.status, "provider": entry.engine,
                                     "model": RoutingLog.model(entry.model), "durationSeconds": entry.duration as Any? ?? NSNull()]
        result.merge(RoutingLog.text(entry.response, secrets: routingSecrets)) { first, _ in first }
        RoutingLog.write(runningRoutingID, "finished", result)
        if let tests = entry.pytestRuns {
            RoutingLog.write(runningRoutingID, "pytest_results", ["runs": tests.map { ["failedCount": $0.failed.count] }])
            offerPytestEscalation(after: entry, tests: tests)
        }
        runningRoutingID = nil
        if !entry.isImage, !entry.response.isEmpty,
           SavedSession.workspace(entry.folder) == SavedSession.workspace(folder),
           entry.sessionID != selectedSession?.id || entry.sessionID == nil {
            transferredTurns = Array((transferredTurns + [entry]).suffix(150))
        }
        if pendingAutoRun == nil { currentPrompt = "" }
    }

    private func offerPytestEscalation(after entry: HistoryEntry, tests: [PytestRun]) {
        guard automaticModel, entry.engine == Engine.deepseek.rawValue,
              let group = entry.conversationID, group == conversationID,
              let task = entry.routingTask,
              let quality = LocalRouting.quality(provider: .deepseek, id: entry.model) else { return }
        let priorRuns = chatTurns.reversed().filter { $0.id != entry.id && $0.routingTask?.id == task.id }
            .prefix { $0.engine == entry.engine && $0.model == entry.model }.reversed()
            .flatMap { $0.pytestRuns ?? [] }
        guard let failure = PytestRun.repeatedFailure(priorRuns + tests) else { return }
        guard let candidate = localModel(for: task.kind, routingID: nil, minimumQuality: quality.rawValue + 1,
                                         escalating: true, repeatedTests: true) else {
            RoutingLog.write(runningRoutingID, "pytest_escalation_unavailable")
            return
        }
        pendingPytestOffer = .init(conversation: group, task: task, tests: failure, model: candidate)
        RoutingLog.write(runningRoutingID, "pytest_escalation_offered", ["provider": candidate.provider.rawValue,
                          "model": RoutingLog.model(candidate.id), "taskID": task.id.uuidString])
    }

    @ViewBuilder
    private var pytestEscalationView: some View {
        if let offer = pendingPytestOffer, automaticModel, conversationID == offer.conversation, !runner.working {
            HStack {
                Text(tr("Те же тесты упали дважды.", "The same tests failed twice."))
                Button(tr("Продолжить с \(offer.model.provider.rawValue)…", "Continue with \(offer.model.provider.rawValue)…")) {
                    let names = offer.tests.failed.joined(separator: ", ")
                    let prompt = "The same pytest tests failed in two actual runs: " + names +
                        ". Continue the current task. Reproduce the failures, fix the cause and verify the result."
                    launch(prompt, pytestOffer: offer)
                }
                Button(tr("Скрыть", "Dismiss")) { pendingPytestOffer = nil }
            }.font(.caption)
        }
    }

    private var chatCanvas: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    fileChangesView
                    blockedVerificationView
                    ForEach(chatTurns) { entry in
                        chatTurn(prompt: entry.prompt, thinking: entry.thinking, response: entry.response)
                    }
                    if runner.working || chatTurns.isEmpty {
                        chatTurn(prompt: currentPrompt, thinking: runner.thinking, response: runner.response)
                    }
                    if runner.working || !runner.diagnostics.isEmpty || (!selectedSessionID.isEmpty && runner.response.isEmpty && chatTurns.isEmpty) {
                        Text(runner.status).font(.caption).foregroundStyle(.secondary)
                        if !runner.diagnostics.isEmpty {
                            DisclosureGroup(tr("Диагностика CLI", "CLI diagnostics")) { Text(runner.diagnostics).textSelection(.enabled) }
                        }
                    }
                    if let usage = runner.usage {
                        HStack(spacing: 12) {
                            metric(tr("Вход", "Input"), usage.input_tokens)
                            metric(tr("Выход", "Output"), usage.output_tokens)
                            metric(tr("Кэш", "Cache"), usage.cache_read_input_tokens ?? usage.cache_read_tokens ?? usage.cached_input_tokens)
                            if let label = agentCostLabel { Text(label).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .frame(minHeight: 65, maxHeight: .infinity)
            .onChange(of: runner.response) { _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
            .onChange(of: runner.thinking) { _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
            .onChange(of: selectedSessionID) { _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
        }
    }

    private func chatTurn(prompt: String, thinking: String, response: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !prompt.isEmpty {
                HStack {
                    Spacer(minLength: 30)
                    Text(prompt).textSelection(.enabled).padding(10)
                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            if !thinking.isEmpty {
                DisclosureGroup(tr("Размышления", "Thinking")) { AgentResponseView(response: thinking) }
                    .font(.caption)
            }
            if !response.isEmpty { AgentResponseView(response: response) }
        }
    }

    private func elapsedLabel(_ seconds: Int) -> some View {
        Label(String(format: "%d:%02d", seconds / 60, seconds % 60), systemImage: "clock")
            .monospacedDigit().fixedSize()
    }

    @ViewBuilder
    private func workspaceContent<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if isChatLayout {
            content()
        } else {
            ScrollView {
                content().frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private var engineRoutingPicker: some View {
        Picker(tr("Движок", "Engine"), selection: routingEngineSelection) {
            Text(tr("Авто", "Auto")).tag("auto")
            ForEach(Engine.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
        }.pickerStyle(.menu).tint(.primary).disabled(editorDirty || runner.working)
    }

    private var workspace: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Chernushka").font(.custom("AvenirNext-DemiBold", size: 26, relativeTo: .title))
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Label(imageMode ? (codexAccountMode ? "ChatGPT" : imageProvider?.name ?? tr("Картинка", "Image")) : engine.rawValue, systemImage: engine.symbol)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button(tr("Новое окно", "New window")) { openWindow(id: "agent") }
                    Button(tr("История", "History")) { showRunHistory = true }.disabled(runner.working)
                    Button(tr("Проверить обновления…", "Check for updates…")) { showUpdates = true }.disabled(runner.working)
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel(tr("Команды окна", "Window commands"))
                    .fixedSize()
                Picker(tr("Вид", "View"), selection: $ideMode) {
                    Text(tr("Обычный", "Classic")).tag(false)
                    Text("IDE").tag(true)
                }.pickerStyle(.segmented).tint(.primary).fixedSize().disabled(editorDirty)
                appearanceMenu
                Picker(tr("Язык", "Language"), selection: $interfaceLanguage) {
                    Text("Русский").tag("ru")
                    Text("English").tag("en")
                }
                .labelsHidden()
                .pickerStyle(.menu).tint(.primary)
                .fixedSize()
                .accessibilityLabel(tr("Язык", "Language"))
                .onChange(of: interfaceLanguage) {
                    UserDefaults.standard.set([$0], forKey: "AppleLanguages")
                    languageChanged = $0 != AppLanguage.current
                }
                .alert(tr("Язык интерфейса", "Interface language"), isPresented: $languageChanged) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(tr("Новый язык включится при следующем запуске Chernushka.", "The new language will take effect the next time you open Chernushka."))
                }
            }
            .padding(12)
            .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            .padding(.top, 12)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(runner.status).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let start = runner.startedAt {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        elapsedLabel(max(0, Int(context.date.timeIntervalSince(start))))
                    }.fixedSize()
                } else if let seconds = runner.lastDuration {
                    elapsedLabel(seconds)
                }
            }.font(.caption).foregroundStyle(.secondary)
            workspaceContent {
            HStack(alignment: .top, spacing: 16) {
                if isChatLayout && showProjectEditor {
                    ProjectEditor(root: folder, dirty: $editorDirty).id(folder).frame(width: 290)
                }
                if !isChatLayout || (!showProjectEditor && (showIDEProjects || showIDESettings)) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                    if isChatLayout && showIDEProjects {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                Menu(tr("Проекты", "Projects")) {
                                    Button(tr("Открыть папку…", "Open folder…")) { chooseFolder() }
                                    ForEach(projectFolders, id: \.self) { path in
                                        Button(path) { folder = path; selectSession(nil); currentPrompt = ""; request = "" }
                                    }
                                }.disabled(editorDirty)
                                if !folder.isEmpty {
                                    Text(URL(fileURLWithPath: folder).lastPathComponent)
                                        .font(.headline).lineLimit(1).help(folder)
                                }
                                if projectSessionList.isEmpty {
                                    Text(tr("В этом проекте пока нет переписок в списке.", "No conversations are listed for this project yet."))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Button(tr("Новый разговор", "New conversation")) {
                                    selectSession(nil)
                                    request = ""
                                    currentPrompt = ""
                                    editedPrompt = nil
                                }
                                if !hiddenIDEConversations.isEmpty {
                                    Button(tr("Вернуть скрытые", "Restore hidden")) { hiddenIDEConversationData = Data() }
                                }
                                ForEach(projectSessionList, id: \.projectKey) { session in
                                    HStack {
                                    Button { openProjectSession(session) } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(session.title).lineLimit(1)
                                                .fontWeight(isOpenProjectSession(session) ? .semibold : .regular)
                                            let latest = newestProjectEntry(session)
                                            let label = latest?.engine ?? session.engine
                                            Text((latest?.model ?? "").isEmpty ? label : label + " · " + (latest?.model ?? ""))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                    }.buttonStyle(.plain)
                                    .disabled(editorDirty)
                                    Button { hideProjectSession(session) } label: { Image(systemName: "minus.circle") }
                                        .buttonStyle(.borderless)
                                        .help(tr("Убрать из списка", "Remove from list"))
                                        .accessibilityLabel(tr("Убрать из списка", "Remove from list"))
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
                        } label: { section(tr("Переписки проекта", "Project conversations"), icon: "bubble.left.and.bubble.right") }
                    }
                    if !isChatLayout || showIDESettings {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 9) {
                            if imageMode {
                                Picker(tr("Генератор", "Generator"), selection: engineSelection) {
                                    Text("Google").tag(Engine.gemini)
                                    Text("OpenAI").tag(Engine.codex)
                                }.pickerStyle(.menu).tint(.primary)
                            } else {
                                engineRoutingPicker
                            }
                            Button { showConnectionSettings = true } label: {
                                Label(tr("Настройки подключения…", "Connection settings…"), systemImage: "gearshape")
                            }
                            HStack {
                                Button { chooseFolder() } label: { Label(tr("Папка…", "Folder…"), systemImage: "folder") }.disabled(editorDirty)
                                Text(folder.isEmpty ? tr("Папка не выбрана", "No folder selected") : folder)
                                    .font(.caption).lineLimit(1).truncationMode(.middle).help(folder)
                                if !folder.isEmpty {
                                    Button {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true))
                                    } label: { Image(systemName: "arrow.up.right.square") }
                                        .help(tr("Открыть папку в Finder", "Open folder in Finder"))
                                        .accessibilityLabel(tr("Открыть папку в Finder", "Open folder in Finder"))
                                }
                            }
                        }.padding(5)
                    } label: { section(tr("Подключение", "Connection"), icon: "key") }
                    GroupBox {
                        VStack(alignment: .leading, spacing: 9) {
                            Group {
                                HStack {
                                    if engine == .gemini {
                                        Button(tr("Загрузить модели", "Load models")) { launch(nil) }
                                            .disabled(!accountMode && key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                    }
                                    if engine != .gemini && !engine.presets.isEmpty {
                                        Menu(tr("Модели", "Models")) {
                                            ForEach(engine.presets, id: \.self) { item in
                                                Button(item) { model = item }
                                            }
                                        }
                                    } else if !runner.models.isEmpty {
                                        Menu(tr("Выбрать", "Choose")) {
                                            ForEach(runner.models, id: \.self) { option in
                                                Button(option.label) { model = option.name; effort = option.effort }
                                            }
                                        }
                                    }
                                }
                                if codexAccountMode {
                                    Picker(tr("Модель", "Model"), selection: runSettings.model) {
                                        Text(tr("По умолчанию", "Default")).tag("")
                                        ForEach(codexModels) { model in Text(model.displayName).tag(model.id) }
                                    }
                                    .disabled(codexModels.isEmpty)
                                } else {
                                    TextField(tr("Имя или ID модели", "Model name or ID"), text: runSettings.model)
                                }
                                Picker(tr("Уровень размышлений", "Thinking level"), selection: Binding(
                                    get: { reasoningEfforts.contains(effort) ? effort : "" },
                                    set: { effort = $0 }
                                )) {
                                    Text(tr("По умолчанию", "Default")).tag("")
                                    ForEach(reasoningEfforts, id: \.self) {
                                        Text(reasoningEffortLabel($0)).tag($0)
                                    }
                                }
                                .disabled(reasoningEfforts.isEmpty)
                                Picker(tr("Режим CLI", "CLI mode"), selection: runSettings.mode) {
                                    if engine == .gemini { Text(tr("Авто в песочнице", "Automatic in sandbox")).tag("auto") }
                                    Text(tr("Правки файлов", "Edit files")).tag("accept-edits")
                                    Text(tr("План", "Plan")).tag("plan")
                                }
                            }.disabled(imageMode)
                            Toggle(tr("Ограничить время задачи", "Limit task time"), isOn: $limitTime)
                            if limitTime {
                                Stepper(tr("Лимит: \(timeout) с", "Limit: \(timeout)s"), value: $timeout, in: 30...900, step: 30)
                            }
                        }.padding(5)
                    } label: { section(tr("Запуск", "Run settings"), icon: "slider.horizontal.3") }
                    if !imageMode { accessControls }
                    }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
                    .disabled(runner.working)
                }.frame(width: 320)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Picker(tr("Режим", "Mode"), selection: $imageMode) {
                            Text(tr("Агент", "Agent")).tag(false)
                            Text(tr("Картинка", "Image")).tag(true)
                        }.pickerStyle(.segmented).labelsHidden().tint(.primary).disabled(editorDirty || runner.working)
                        if ideMode && !imageMode {
                            Button { showProjectEditor = false; showIDEProjects.toggle() } label: { Image(systemName: "sidebar.left") }
                                .accessibilityLabel(tr("Проекты и переписки", "Projects and conversations")).disabled(editorDirty)
                            Button {
                                showProjectEditor = false
                                showIDESettings.toggle()
                                if showIDESettings { showIDEProjects = false }
                            } label: { Image(systemName: "slider.horizontal.3") }
                                .accessibilityLabel(tr("Модель и настройки", "Model and settings")).disabled(editorDirty)
                            Button { showProjectEditor.toggle() } label: { Image(systemName: "folder") }
                                .accessibilityLabel(tr("Файлы", "Files")).disabled(editorDirty)
                        }
                    }
                    if isChatLayout {
                        HStack {
                            Button(automaticModel ? tr("Модель: Авто", "Model: Auto") : (model.isEmpty ? tr("Модель: по умолчанию", "Model: default") : model)) {
                                showUnifiedModels = true
                            }.disabled(runner.working || loadingConversation)
                                .help(tr("При смене модели будут переданы последние реплики этого разговора.",
                                         "Switching models carries over the latest messages in this conversation."))
                                .focusable().focused($modelButtonFocused)
                            Button { showFallbackSettings = true } label: { Image(systemName: "arrow.triangle.branch") }
                                .accessibilityLabel(tr("Резервные провайдеры", "Fallback providers"))
                                .help(tr("Резервные провайдеры", "Fallback providers")).disabled(runner.working)
                            if engine == .deepseek || engine == .claude || engine == .router {
                                Toggle(tr("Веб", "Web"), isOn: $allowAgentWeb).disabled(runner.working)
                            }
                            engineRoutingPicker
                                .help(tr("Подбирает модель для каждого запроса из подключённых движков.",
                                         "Chooses a model from connected engines for each request."))
                        }
                    }
                    HStack {
                        if !imageMode {
                            Picker(tr("Режим работы", "Task mode"), selection: $profile) {
                                ForEach(Profile.allCases, id: \.self) { Text($0.title).tag($0) }
                            }.pickerStyle(.menu)
                            if profile != .free {
                                Button(tr("Шаблон…", "Template…")) {
                                    editingTemplate = true
                                    preview = PromptPreview(content: activeTemplate)
                                }
                                .disabled(runner.working)
                            }
                        }
                    }
                    if !imageMode && engine.supportsSessions && !isChatLayout { sessionMenu }
                    if isChatLayout { chatCanvas.layoutPriority(-1) }
                    if !imageMode { projectAccessSummary }
                    if let entry = retryableEdit {
                        Button(tr("Повторить правку в этой папке", "Retry edit in this folder")) { retryScopedEdit(entry) }
                            .disabled(runner.working || !canUseConnection || entry.engine != engine.rawValue)
                    }
                    if imageMode && engine == .gemini {
                        Picker(tr("Модель изображения", "Image model"), selection: $googleImageModel) {
                            ForEach(googleImageModels, id: \.model) { item in Text(item.name).tag(item.model) }
                            ForEach(discoveredGoogleImages.filter { item in
                                !googleImageModels.contains { $0.model == item.id }
                            }, id: \.id) { item in Text(item.label).tag(item.id) }
                            if googleImageModel != "custom",
                               !googleImageModels.contains(where: { $0.model == googleImageModel }),
                               !discoveredGoogleImages.contains(where: { $0.id == googleImageModel }) {
                                Text(googleImageModel).tag(googleImageModel)
                            }
                            Text(tr("Свой ID модели…", "Custom model ID…")).tag("custom")
                        }.tint(.primary).disabled(runner.working)
                        Text(tr("ID модели: ", "Model ID: ") + (imageProvider?.model ?? "—"))
                            .font(.caption).textSelection(.enabled)
                        if let googleCatalogMessage {
                            Text(googleCatalogMessage).font(.caption)
                            Button(tr("Обновить каталог", "Refresh catalog")) { Task { await refreshGoogleImageCatalog() } }
                                .disabled(runner.working)
                        }
                        if googleImageModel == "custom" {
                            TextField(tr("ID модели Gemini API", "Gemini API model ID"), text: $customGoogleImageModel)
                                .textFieldStyle(.roundedBorder).disabled(runner.working)
                        }
                    }
                    section(imageMode ? tr("Описание картинки", "Image prompt") : tr("Задача", "Task"), icon: imageMode ? "photo" : "square.and.pencil")
                    TextEditor(text: Binding(get: { request }, set: { request = $0; editedPrompt = nil }))
                        .font(.system(size: 14)).lineSpacing(4)
                        .scrollContentBackground(.hidden)
                        .padding(8).frame(height: requestHeight)
                        .background {
                            GeometryReader { geometry in
                                Color.clear
                                    .onAppear { requestWidth = geometry.size.width }
                                    .onChange(of: geometry.size.width) { requestWidth = $0 }
                            }
                        }
                        .background(surface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.20)))
                        .overlay(alignment: .topLeading) {
                            if request.isEmpty {
                                Text(tr("Опишите, что нужно сделать", "Describe what you need done"))
                                    .font(.system(size: 14)).foregroundStyle(.secondary)
                                    .padding(.top, 9).padding(.leading, 13).allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel(tr("Опишите, что нужно сделать", "Describe what you need done"))
                    if !imageMode && profile != .free {
                        TextField(tr("Файлы, границы и критерий готовности", "Files, scope, and completion criteria"), text: $scope)
                    } else if imageMode && imageProvider != nil {
                        HStack {
                            Button { chooseImageReference() } label: {
                                Label(imageReference == nil ? tr("Добавить образец…", "Add reference…") : tr("Заменить образец…", "Replace reference…"), systemImage: "photo.badge.plus")
                            }
                            if let imageReference {
                                Text(imageReference.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    .help(imageReference.lastPathComponent)
                                Button(tr("Убрать", "Remove")) { self.imageReference = nil }
                            } else {
                                Text(tr("PNG, JPEG или WebP · до 10 МБ", "PNG, JPEG or WebP · up to 10 MB")).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .disabled(runner.working)
                    }
                    if !imageMode { pytestEscalationView }
                    if editedPrompt != nil {
                        Text(tr("Будет отправлен изменённый текст. «Повторить» использует предыдущую отправку.",
                                "The edited text will be sent. Repeat uses the previous submission."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button { editingTemplate = false; preview = PromptPreview(content: text) } label: {
                            Label(tr("Текст для отправки", "Text to send"), systemImage: "pencil")
                        }.disabled(runner.working)
                        if editedPrompt != nil {
                            Button(tr("Сбросить замену", "Reset override")) { editedPrompt = nil }
                                .help(tr("Сейчас будет отправлен текст из редактора. Повтор использует предыдущую отправку.",
                                         "The editor override is active. Repeat uses the previous submission."))
                                .font(.caption)
                        }
                        Spacer()
                        if runner.working {
                            Button { runner.stop() } label: { Label(tr("Остановить", "Stop"), systemImage: "stop.fill") }
                                .keyboardShortcut(".", modifiers: .command)
                        } else {
                            Button { repeatLast?() } label: { Label(tr("Повторить", "Repeat"), systemImage: "arrow.clockwise") }
                                .disabled(repeatLast == nil)
                                .help(tr("Повторно отправить последний запрос с прежними настройками. Действия агента могут повториться.", "Send the last request again with the same settings. Agent actions may be repeated."))
                            Button {
                                let outgoing = text
                                launch(outgoing)
                                if isChatLayout && (runner.working || pendingAutoRun != nil) {
                                    currentPrompt = outgoing
                                    request = ""
                                    editedPrompt = nil
                                }
                            } label: { Label(tr("Запустить ⌘↵", "Run ⌘↵"), systemImage: "play.fill") }
                                .keyboardShortcut(.return, modifiers: .command)
                                .buttonStyle(.borderedProminent)
                                .disabled((imageMode && imageProvider == nil) || (!canUseConnection && !(!imageMode && automaticModel)) || (!imageMode && loadingConversation) || !hasTask || folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    if !isChatLayout {
                    Divider()
                    DisclosureGroup(tr("Ход работы", "Activity"), isExpanded: $showActivity) {
                        if runner.activity.isEmpty {
                            Text(tr("Здесь появятся этапы обработки запроса.", "Progress will appear here when you run a task."))
                                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(runner.activity) { entry in
                                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                                Text(String(format: "%d:%02d", entry.elapsed / 60, entry.elapsed % 60))
                                                    .monospacedDigit().foregroundStyle(.secondary)
                                                Text(entry.message)
                                            }.id(entry.id)
                                        }
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                                }.frame(height: 112)
                                    .onAppear {
                                        if let id = runner.activity.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                                    }
                                    .onChange(of: runner.activity.last?.id) { id in
                                        if let id { proxy.scrollTo(id, anchor: .bottom) }
                                    }
                            }.font(.caption)
                        }
                    }
                    if !imageMode {
                        DisclosureGroup(tr("Размышления", "Thinking"), isExpanded: $showThinking) {
                            if runner.thinking.isEmpty {
                                Text(tr("CLI пока не передал размышления для этого диалога.", "The CLI has not provided thinking for this conversation."))
                                    .foregroundStyle(.secondary)
                            } else {
                                ScrollView {
                                    AgentResponseView(response: runner.thinking)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.frame(maxHeight: 180)
                            }
                        }
                    }
                    HStack {
                        section(tr("Результат", "Result"), icon: "text.alignleft")
                        Spacer()
                        if !runner.response.isEmpty {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(runner.response, forType: .string)
                            } label: { Label(tr("Скопировать", "Copy"), systemImage: "doc.on.doc") }
                        }
                    }
                    if let usage = runner.usage {
                        HStack(spacing: 10) {
                            metric(tr("Вход", "Input"), usage.input_tokens)
                            metric(tr("Выход", "Output"), usage.output_tokens)
                            metric(tr("Размышления", "Thinking"), usage.thinking_tokens)
                            metric(tr("Кэш", "Cache"), usage.cache_read_tokens ?? usage.cached_input_tokens ?? usage.cache_read_input_tokens)
                            metric(tr("Всего", "Total"), usage.total_tokens)
                        }
                    }
                    if let label = agentCostLabel { Text(label).font(.caption) }
                    fileChangesView
                    blockedVerificationView
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if let url = runner.generatedImage {
                                if let image = NSImage(contentsOf: url) {
                                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 420)
                                }
                                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                                    Label(url.lastPathComponent, systemImage: "folder")
                                }
                            } else if runner.response.isEmpty {
                                Text(tr("Здесь появится ответ агента.", "The agent's response will appear here.")).foregroundStyle(.secondary)
                            } else {
                                AgentResponseView(response: runner.response)
                            }
                            if !runner.diagnostics.isEmpty {
                                DisclosureGroup(tr("Диагностика CLI", "CLI diagnostics"), isExpanded: $showDiagnostics) {
                                    Text(runner.diagnostics).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.frame(minHeight: 220, maxHeight: .infinity)
                        .background(surface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.20)))
                    }
                }
            }
            }
        }.padding(18).frame(minWidth: 860, minHeight: 690, alignment: .topLeading)
            .background(WindowCloseObserver { runner.stop() })
            .tint(accent)
    }

    var body: some View {
        workspace
            .environment(\.colorScheme, workspaceAppearance == "dark" ? .dark : workspaceAppearance == "light" ? .light : systemColorScheme)
            .preferredColorScheme(workspaceAppearance == "dark" ? .dark : workspaceAppearance == "light" ? .light : nil)
            .task(id: isChatLayout ? "\(folder)|\(codexExecutable ?? "")" : "") {
                if isChatLayout { await loadImportedConversations() }
            }
            .task(id: isChatLayout || automaticModel) { if isChatLayout || automaticModel { await refreshUnifiedModels() } }
            .onChange(of: isConnected(.gemini)) { connected in
                if connected && (isChatLayout || automaticModel) { refreshGeminiRoutingCatalog() }
            }
            .task(id: imageMode && engine == .gemini && !googleImageKey.isEmpty) {
                await refreshGoogleImageCatalog()
            }
            .sheet(isPresented: $showFallbackSettings) { fallbackSettings }
            .sheet(isPresented: $showUnifiedModels, onDismiss: {
                Task { @MainActor in
                    await Task.yield()
                    modelButtonFocused = true
                }
            }) { unifiedModelPicker }
            .sheet(isPresented: $showConnectionSettings) { connectionSettings }
            .background { windowPreferences }
            .task(id: engine) { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, !accountMode else { return }
                loadKeychain(for: engine)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if codexAccountMode && !codexSigningIn { codexCatalogRevision += 1 }
                if !accountMode && keychainMessage[engine] == nil { loadKeychain(for: engine) }
            }
            .onChange(of: key.wrappedValue) { _ in queueKeySave() }
            .onChange(of: rememberAPIKeys) { if $0 { saveCurrentKey() } else { keySaveDebounce?.cancel() } }
            .onChange(of: folder) { value in
                transferredTurns = []
                importedTurns = []
                if conversationWorkspace != SavedSession.workspace(value) {
                    conversationID = nil
                    conversationTitle = nil
                    conversationWorkspace = nil
                }
                cancelConversationLoad()
                UserDefaults.standard.set(value, forKey: "folder")
                var folders = UserDefaults.standard.dictionary(forKey: "engineProjectFolders") ?? [:]
                folders[engine.rawValue] = value
                UserDefaults.standard.set(folders, forKey: "engineProjectFolders")
                if selectedSessionID.isEmpty { selectedSession = nil }
                repeatLast = nil
            }
            .task(id: codexCatalogRequest) { await loadCodexCatalog() }
            .onChange(of: codexExecutable) { _ in
                codexCatalog = nil
                if codexAccountMode { repeatLast = nil }
            }
            .onChange(of: path.wrappedValue) { _ in repeatLast = nil }
            .onChange(of: runner.finishedSession) { if let session = $0 { rememberSession(session) } }
            .onChange(of: runner.completedEntry) { if let entry = $0 { recordCompletedRun(entry) } }
            .sheet(isPresented: $showRunHistory, onDismiss: {
                if browseCodexAfterHistory {
                    browseCodexAfterHistory = false
                    showCodexHistory = true
                }
            }) {
                RunHistoryView(store: history, open: { openHistory($0) },
                               canBrowseCodex: codexExecutable != nil) {
                    browseCodexAfterHistory = true
                    showRunHistory = false
                }
            }
            .sheet(isPresented: $showUpdates) { ReleaseUpdateView() }
            .sheet(isPresented: $showCodexHistory) {
                if let executable = codexExecutable {
                    CodexHistoryView(executable: executable, folder: folder) { session in
                        if engineContext.engine == .codex && !imageMode {
                            selectCodexSession(session)
                        } else {
                            pendingCodexSession = session
                            imageMode = false
                            agentEngine = .codex
                        }
                    }
                }
            }
            .sheet(isPresented: $showSessionID) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(tr("Продолжить разговор по ID", "Resume conversation by ID")).font(.headline)
                    TextField(tr("UUID сессии из CLI", "Session UUID from CLI"), text: $typedSessionID)
                    HStack {
                        Button(tr("Отмена", "Cancel")) { showSessionID = false }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button(tr("Выбрать", "Choose")) {
                            selectSession(typedSessionID.trimmingCharacters(in: .whitespacesAndNewlines))
                            showSessionID = false
                        }.keyboardShortcut(.defaultAction)
                        .disabled(UUID(uuidString: typedSessionID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                    }
                }.padding(20).frame(width: 440)
            }
            .onChange(of: engineContext) { _ in
                if observedImageMode != imageMode {
                    observedImageMode = imageMode
                    repeatLast = nil
                    if pendingRestore == nil {
                        runner.clearResult(preserveModels: true)
                        if !imageMode, let entry = chatTurns.last { runner.restore(entry) }
                        return
                    }
                }
                if imageMode && pendingRestore == nil {
                    runner.clearResult(preserveModels: true)
                    if !accountMode { loadKeychain(for: engine) }
                    return
                }
                if pendingImported == nil && pendingCodexSession == nil && pendingAutoRun == nil { preserveConversation() }
                cancelConversationLoad()
                repeatLast = nil
                selectedSession = nil
                codexCatalog = nil
                codexCatalogFailed = false
                codexSignInFailed = false
                runner.clearResult()
                if let session = pendingCodexSession {
                    pendingCodexSession = nil
                    selectCodexSession(session)
                }
                restorePendingHistory()
                if let session = pendingImported {
                    pendingImported = nil
                    selectSession(session.id, title: session.title, group: session.conversationID)
                }
                if !accountMode { loadKeychain(for: engine) }
                if let pending = pendingAutoRun, pending.model.provider == engine {
                    pendingAutoRun = nil
                    if !automaticModel { model = pending.model.id }
                    launch(pending.prompt, routed: pending.model, preservedMode: pending.mode, scopedRetry: !automaticModel,
                           autoConsent: pending.consent, quickGreeting: pending.quick, routingID: pending.routingID,
                           taskState: pending.taskState, escalation: pending.escalation, taskResume: pending.taskResume)
                }
            }
            .alert(tr("Вход в CLI", "Sign in to the CLI"), isPresented: $showAccountHelp) {
                Button(tr("Скопировать команду", "Copy command")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(accountCommand, forType: .string)
                }
                Button(tr("Закрыть", "Close"), role: .cancel) {}
            } message: {
                Text(tr("Выполни в Терминале: ", "Run in Terminal: ") + accountCommand
                     + tr("\nЗаверши вход у провайдера и вернись в Chernushka.", "\nComplete sign-in with the provider, then return to Chernushka.")
                     + (engine == .gemini ? tr("\nЕсли в настройках agy задан modelProvider: gemini, убери его для входа в Терминале.",
                                                "\nIf modelProvider: gemini is set in agy settings, remove it for terminal sign-in.") : ""))
            }
            .onChange(of: runner.status) { status in
                showDiagnostics = status.hasPrefix(tr("Не удалось создать картинку", "Could not generate the image")) || status.hasPrefix("Antigravity ") || status.hasPrefix(tr("CLI завершился", "CLI exited")) || status.hasPrefix(tr("Каталог не получен", "Could not load the catalog")) || status.hasPrefix(tr("Установка завершилась", "Installation failed"))
            }
            .onChange(of: runner.models) { value in
                if engine == .gemini, !value.isEmpty { unifiedGeminiModels = value }
            }
            .onChange(of: runner.models) { models in
                guard model.isEmpty, let first = models.first(where: {
                    $0.name.localizedCaseInsensitiveContains("flash") && $0.effort == "low"
                }) else { return }
                model = first.name
                effort = first.effort
            }
            .sheet(isPresented: $showKeychain) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(tr("Связка ключей · ", "Keychain · ") + engine.rawValue).font(.headline)
                    Text(tr("Укажи имя службы и учётную запись существующей записи типа «Пароль приложения». При выборе движка Chernushka будет читать ключ из этой записи.", "Enter the service and account of an existing application password. Chernushka will load the key from this entry when you select the engine."))
                    TextField(tr("Имя службы", "Service name"), text: $keychainService)
                    TextField(tr("Учётная запись", "Account"), text: $keychainAccount)
                    HStack {
                        if linkedEntries[engine.keyName] != nil {
                            Button(tr("Отвязать", "Unlink")) { linkKeychain(nil) }
                        }
                        Spacer()
                        Button(tr("Отмена", "Cancel")) { showKeychain = false }.keyboardShortcut(.cancelAction)
                        Button(tr("Подключить", "Link")) {
                            linkKeychain(KeychainEntry(
                                service: keychainService.trimmingCharacters(in: .whitespacesAndNewlines),
                                account: keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines)
                            ))
                        }.keyboardShortcut(.defaultAction)
                            .disabled(keychainService.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.padding(20).frame(width: 485)
            }
            .sheet(isPresented: $showCommands) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(tr("Команды Antigravity", "Antigravity commands")).font(.headline)
                    Text(tr("Один префикс на строку, например npm run test или python3 analysis.py. Правило разрешает и дополнительные аргументы после префикса.", "Enter one prefix per line, such as npm run test or python3 analysis.py. The rule also allows arguments after the prefix."))
                    TextEditor(text: $commandText)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel(tr("Разрешённые команды", "Allowed commands"))
                        .border(Color.secondary.opacity(0.25))
                    if activeCommands == nil {
                        Text(tr("До 20 строк. В каждой укажи команду с аргументом, без кавычек, шаблонов и операторов оболочки.", "Up to 20 lines. Include a command and an argument on each line. Omit quotes, patterns, and shell operators."))
                            .foregroundStyle(.red)
                    }
                    Button(tr("Готово", "Done")) { showCommands = false }
                        .keyboardShortcut(.defaultAction)
                        .disabled(activeCommands == nil)
                }.padding(20).frame(width: 500, height: 270)
            }
            .onChange(of: scope) { _ in agentOverride = nil }
            .onChange(of: profile) {
                UserDefaults.standard.set($0.rawValue, forKey: "selectedProfile")
                editedPrompt = nil
            }

            .sheet(item: $preview) { snapshot in
                VStack(alignment: .leading, spacing: 12) {
                    Text(editingTemplate ? tr("Шаблон режима", "Mode template") : tr("Текст для отправки", "Text to send")).font(.headline)
                    TextEditor(text: $promptDraft)
                        .font(.body)
                        .accessibilityLabel(tr("Текст промпта", "Prompt text"))
                        .border(Color.secondary.opacity(0.25))
                    HStack {
                        Button(tr("Восстановить исходный текст", "Restore original text")) { promptDraft = editingTemplate ? defaultTemplate : generatedPrompt }
                        Spacer()
                        Button(tr("Отмена", "Cancel")) { preview = nil }.keyboardShortcut(.cancelAction)
                        Button(tr("Применить", "Apply")) {
                            if editingTemplate { saveTemplate() }
                            else { editedPrompt = promptDraft == generatedPrompt ? nil : promptDraft }
                            preview = nil
                        }.keyboardShortcut(.defaultAction)
                    }
                }.padding(20).frame(minWidth: 580, minHeight: 360)
                    .onAppear { promptDraft = snapshot.content }
            }
    }

    private var windowPreferences: some View {
        ZStack {
            enginePreferences
            accessPreferences
        }
    }

    private var enginePreferences: some View {
        Color.clear
            .onChange(of: agentEngine) { UserDefaults.standard.set($0.rawValue, forKey: "agentEngine") }
            .onChange(of: imageEngine) { UserDefaults.standard.set($0.rawValue, forKey: "imageEngine") }
            .onChange(of: antigravityCLIAccount) {
                UserDefaults.standard.set($0 as Any?, forKey: "antigravityCLIAccount")
            }
            .onChange(of: claudeCLIAccount) {
                UserDefaults.standard.set($0 as Any?, forKey: "claudeCLIAccount")
            }
            .onChange(of: codexCLIAccount) { UserDefaults.standard.set($0, forKey: "codexCLIAccount") }
    }

    private var accessPreferences: some View {
        Color.clear
            .onChange(of: timeout) { UserDefaults.standard.set($0, forKey: "agentTimeoutSeconds") }
            .onChange(of: commandText) { UserDefaults.standard.set($0, forKey: "antigravityCommandText") }
            .onChange(of: allowAllCommands) { UserDefaults.standard.set($0, forKey: "antigravityAllCommands") }
            .onChange(of: outsideSandboxEnabled) { UserDefaults.standard.set($0, forKey: "antigravityOutsideSandbox") }
    }

    private func metric(_ label: String, _ value: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(.secondary)
            Text(value.map { $0.formatted() } ?? "—").monospacedDigit()
        }.font(.caption)
    }

    private func chooseImageReference() {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [.png, .jpeg, .webP]
        dialog.allowsMultipleSelection = false
        dialog.prompt = tr("Выбрать", "Choose")
        if dialog.runModal() == .OK { imageReference = dialog.url }
    }

    private func chooseFolder() {
        let dialog = NSOpenPanel()
        dialog.canChooseFiles = false
        dialog.canChooseDirectories = true
        dialog.allowsMultipleSelection = false
        if dialog.runModal() == .OK, let url = dialog.url,
           SavedSession.workspace(folder) != SavedSession.workspace(url.path) {
            folder = url.path
            selectSession(nil)
        }
    }
}

/// Follow the actual window close so switching tabs does not interrupt a run.
private struct WindowCloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView() }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onClose = onClose
    }

    final class ObserverView: NSView {
        var onClose: (() -> Void)?
        private var observation: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observation { NotificationCenter.default.removeObserver(observation) }
            observation = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated { self?.onClose?() }
                }
            }
        }

        deinit {
            if let observation { NotificationCenter.default.removeObserver(observation) }
        }
    }
}

@main
struct AgentDesk: App {
    var body: some Scene {
        WindowGroup("Chernushka", id: "agent") { Panel() }
    }
}

private struct ModelPickerEscape: NSViewRepresentable {
    let dismiss: () -> Void

    final class Coordinator {
        var monitor: Any?
        var dismiss: () -> Void

        init(dismiss: @escaping () -> Void) { self.dismiss = dismiss }
    }

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator] event in
            guard event.keyCode == 53, let window = view?.window,
                  (event.window ?? NSApp.keyWindow) === window, let coordinator else { return event }
            coordinator.dismiss()
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.dismiss = dismiss }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }
}

private struct ProjectEditor: View {
    let root: String
    @Binding var dirty: Bool
    @State private var directory: URL?
    @State private var entries: [URL] = []
    @State private var file: URL?
    @State private var original = ""
    @State private var content = ""
    @State private var error: String?

    private var project: URL? {
        root.isEmpty ? nil : URL(fileURLWithPath: SavedSession.workspace(root), isDirectory: true)
    }

    var body: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(tr("Файлы проекта", "Project files"), systemImage: "folder")
                    Spacer()
                    Button { if let directory { list(directory.deletingLastPathComponent()) } } label: {
                        Image(systemName: "arrow.up")
                    }.disabled(directory == project || directory == nil)
                    Button { if let directory { list(directory) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }.disabled(directory == nil)
                }
                List(entries, id: \.self) { url in
                    Button { open(url) } label: {
                        Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc")
                            .lineLimit(1)
                    }.buttonStyle(.plain)
                        .disabled(dirty && !url.hasDirectoryPath)
                }
            }.frame(minHeight: 130)
            VStack(alignment: .leading, spacing: 6) {
                Text(file?.lastPathComponent ?? tr("Выбери текстовый файл", "Select a text file")).lineLimit(1)
                if dirty {
                    Text(tr("Сохраните или сбросьте изменения, чтобы сменить вкладку.",
                            "Save or discard this file to switch tabs.")).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(tr("Сбросить", "Discard")) { content = original }.disabled(!dirty)
                    Button(tr("Сохранить", "Save"), action: save).disabled(!dirty)
                }
                if file != nil {
                    TextEditor(text: $content).font(.system(.body, design: .monospaced))
                        .accessibilityLabel(tr("Редактор файла", "File editor"))
                }
                if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            }.frame(minHeight: 160)
        }
        .onAppear { if let project { list(project) } }
        .onChange(of: content) { dirty = $0 != original }
    }

    private func belongs(_ url: URL) -> Bool {
        guard let project else { return false }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path == project.path || path.hasPrefix(project.path + "/")
    }

    private func list(_ url: URL) {
        guard belongs(url) else { return }
        do {
            entries = Array(try FileManager.default.contentsOfDirectory(at: url,
                includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
                .filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true }
                .sorted {
                    if $0.hasDirectoryPath != $1.hasDirectoryPath { return $0.hasDirectoryPath }
                    return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }.prefix(500))
            directory = url
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func read(_ url: URL) throws -> String {
        guard belongs(url), try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 1_048_577) ?? Data()
        guard data.count <= 1_048_576, !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    private func open(_ url: URL) {
        if url.hasDirectoryPath { list(url); return }
        guard !dirty else { return }
        do {
            let text = try read(url)
            original = text
            content = text
            file = url
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard let file else { return }
        do {
            guard try read(file) == original else {
                error = tr("Файл изменился на диске. Скопируй правки и открой файл заново.", "The file changed on disk. Copy your edits and reopen the file.")
                return
            }
            try Data(content.utf8).write(to: file, options: .atomic)
            original = content
            dirty = false
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
