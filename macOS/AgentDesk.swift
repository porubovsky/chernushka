import SwiftUI
import AppKit
import UniformTypeIdentifiers

private enum AppVersion {
    static let full = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "4.2.1"
    static let display = full.hasSuffix(".0") && full.split(separator:".").count == 3 ? String(full.dropLast(2)) : full
    static let title = "Chernushka " + display
}

enum Profile: String, CaseIterable {
    case plan = "Plan", build = "Build"
    var templateID: String { rawValue.lowercased() }
    var guidance: String {
        switch self {
        case .plan: return tr("Изучи задачу и предложи план. Не изменяй файлы и не выполняй действия с побочными эффектами.", "Inspect the task and propose a plan. Do not edit files or take actions with side effects.")
        case .build: return ""
        }
    }
}

// Observe the chat's own wheel/trackpad and scrollbar gestures, not content growth.
private struct ChatScrollObserver: NSViewRepresentable {
    @Binding var following: Bool

    final class Probe: NSView {
        weak var observed: NSScrollView?
        var update: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }
        func attach() {
            let scroll = window == nil ? nil : enclosingScrollView
            guard observed !== scroll else { return }
            NotificationCenter.default.removeObserver(self)
            observed = scroll
            guard let scroll else { return }
            for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: name, object: scroll)
            }
        }
        @objc private func scrolled(_ event: Notification) {
            guard let scroll = observed, let document = scroll.documentView else { return }
            if event.name == NSScrollView.willStartLiveScrollNotification {
                update?(false)
                return
            }
            let visible = scroll.documentVisibleRect
            let gap = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            update?(gap <= 12)
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.update = { value in if following != value { following = value } }
        view.attach()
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
    @State private var followChat = true
    @State private var browseCodexAfterHistory = false
    @State private var pendingRestore: HistoryEntry?
    @State private var restoringConversationOnly = false
    @State private var pendingCodexSession: CodexConnection.Session?
    @State private var conversationLoad: Task<Void, Never>?
    // Keep tool activity in this window only, out of history exports and model context.
    @State private var recentActivity: [UUID: [Runner.ActivityEntry]] = [:]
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
        Binding(get: { agentEngine.rawValue }, set: { value in
            guard !loadingConversation else { return }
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
    @AppStorage("UseMacAX") private var useMacAX = false
    @State private var macAXStatus = ""
    @State private var checkingMacAX = false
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
        case .router, .deepseek, .compatible:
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
    @State private var teamEnabled = false
    @State private var teamRoute = "off"
    @State private var showTeam=false
    @State private var helperKeys=[String]()
    @State private var teamLeader:String?

    private var codexModels: [CodexConnection.Model] { codexCatalog?.models ?? unifiedCodexModels }
    private var canUseConnection: Bool {
        if engine == .compatible { if selectedAPI != nil {return activeAPI != nil && !model.isEmpty};return !apiKey.isEmpty && !apiBase.isEmpty && !(AppsGateway.valid(apiBase) ? gatewayModel : model).isEmpty }
        if codexAccountMode { return isConnected(.codex) && !codexSigningIn }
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
        case .claude, .router, .deepseek, .compatible:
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
            unifiedCodexSignedIn=catalog.signedIn
            if catalog.modelsLoaded && includeModels {unifiedCodexModels=catalog.models}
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
        searchText = ""
        searching = false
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
        guard provider == .claude || provider == .gemini || provider == .codex else {
            runner.status = tr("Сессия выбрана. Можно продолжить разговор.", "Session selected. You can continue it.")
            return
        }
        loadingConversation = true
        runner.status = tr("Загружаю разговор…", "Loading conversation…")
        conversationLoad = Task { @MainActor in
            let conversation = await Task.detached {
                if provider == .claude { return ClaudeTranscript.read(id:id,workspace:workspace) }
                if provider == .gemini { return AntigravitySessionIndex.conversation(id: id) }
                if let local=RolloutHistory.read(id:id,workspace:workspace) {return local}
                guard let executable else { return nil }
                return try? CodexConnection.conversation(executable: executable, id: id)
            }.value
            guard !Task.isCancelled, selectedSessionID == id, engine == provider, SavedSession.workspace(folder) == workspace else { return }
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
        if !entry.isImage, let account=provider.authMode(for:entry.connectionID) {
            activate(.init(provider:provider,name:entry.model,id:entry.model,account:account))
        }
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
        profile = .plan
        if !entry.isImage {
            model = entry.model
            if entry.engine==Engine.compatible.rawValue {
                selectedAPI=entry.connectionID.flatMap{scope in scope.contains(":") ? String(scope.prefix(while:{$0 != ":"})):nil}
                if selectedAPI==nil && AppsGateway.valid(apiBase) {gatewayModel=entry.model}
            }
        }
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
        case .claude, .router, .deepseek, .compatible: return nil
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
        let initial = RunSettings(model: context.engine == .compatible && apiBase.contains("script.google.com") ? "gemini-3.8-flash" : context.account ? "" : (context.engine.presets.first ?? ""))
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
    private var mode: String { profile == .plan ? "plan" : "accept-edits" }
    @State private var profile: Profile = .plan
    @State private var limitTime = false
    @State private var timeout = UserDefaults.standard.object(forKey: "agentTimeoutSeconds") as? Int
        ?? UserDefaults.standard.object(forKey: "runTimeout") as? Int ?? 180
    @State private var showVoiceInput=false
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
        guard engine != .compatible else { return }
        let provider = engine
        let secret = key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty, keychainSaving.insert(provider).inserted else { return }
        let entry = connections.nativeEntry(provider)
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
                    connections.remember(provider)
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
        guard provider != .compatible else { return }
        let linked = linkedEntries[provider.keyName]
        let native = connections.rows.first{$0.id=="legacy-"+provider.keyName}
        let entry = linked != nil && linked != KeychainEntry.porubot(provider.keyName) ? linked! : native?.entry ?? KeychainEntry.porubot(provider.keyName)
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
        return min(94, max(62, ceil(height) + 18))
    }

    private var text: String { editedPrompt ?? generatedPrompt }

    private var defaultTemplate: String {
        profile.guidance
    }

    private var promptTemplates: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: savedPromptTemplates)) ?? [:]
    }

    private var activeTemplate: String { promptTemplates[profile.templateID] ?? defaultTemplate }

    private var generatedPrompt: String {
        guard !imageMode, !request.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return request }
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

    private func launch(_ prompt: String?, routed: UnifiedModel? = nil, preservedMode: String? = nil,
                        scopedRetry: Bool = false) {
        if let prompt, prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        if !imageMode, prompt != nil, loadingConversation { return }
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
        let apiID = routed == nil ? selectedAPI : routed?.connectionID
        let custom = engine == .compatible ? connections.available.first{$0.id==apiID} : nil
        if engine == .compatible && apiID != nil && custom == nil {runner.status="Подключение отключено";return}
        let retryModel = routed?.id
        let name = retryModel ?? model.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = engine
        if let auth=routed?.account, chosen.supportsAccount && auth != accountMode {
            runner.status=tr("Изменился способ входа. Повторите запрос.","Sign-in changed. Retry the request.")
            return
        }
        let oldScope=chatTurns.last?.connectionID
        let authChanged=chosen.supportsAccount && oldScope != nil && oldScope != chosen.nativeID(routed?.account ?? accountMode)
        let existingSession = chosen == .deepseek || authChanged ? nil : (!selectedSessionID.isEmpty && chosen.supportsSessions && prompt != nil ? selectedSessionID : nil)
        let selectedMode = mode == "plan" ? "plan" : preservedMode ?? mode
        let useCommands = chosen == .gemini && prompt != nil && selectedMode != "plan"
        let allowAll = useCommands && allowAllCommands && !scopedRetry
        guard !useCommands || allowAll || activeCommands != nil else {
            runner.status = tr("Проверь список команд Antigravity.", "Review the Antigravity command list.")
            showCommands = true
            return
        }
        let commands = allowAll ? ["*"] : (useCommands ? (activeCommands ?? []) : [])
        let access: DeepSeekAccess = scopedRetry ? .automatic : effectiveAccess
        let allFolders = chosen.binary != "claude" && !scopedRetry && prompt != nil && selectedMode != "plan" && allFoldersEnabled
        let outsideSandbox = !scopedRetry && useCommands && selectedMode == "accept-edits" && outsideSandboxEnabled
        let preferred = (path.wrappedValue as NSString).expandingTildeInPath
        let workingFolder = folder
        let account = routed?.account ?? accountMode
        let limit = limitTime ? timeout : nil
        let useTeam = teamEnabled && prompt != nil && !scopedRetry && routed == nil
        let roster = useTeam ? unifiedModels : []
        let leader = roster.first{$0.key==teamLeader}
        if useTeam && (leader == nil || leader?.key != activeLeaderKey) {
            runner.status=tr("Выберите доступного оркестратора в меню команды.","Choose an available team leader.")
            showTeam=true
            return
        }
        let manualCrew=useTeam && !helperKeys.isEmpty && !CodexTeam.soloOnly(prompt ?? "")
        let coordinator = useTeam && helperKeys.isEmpty && chosen == .codex && account
            ? CodexTeam(codexModels.map(\.id),leader:leader?.id) : nil
        let team = CodexTeam.soloOnly(prompt ?? "") ? nil : coordinator
        var route = team == nil ? "off" : teamRoute
        if route=="teamo" {
            let ids=TeamBridge.teamoRow()?.models ?? []
            if TeamBridge.model(ids,claude:true)==nil || TeamBridge.model(ids,claude:false)==nil {route="off"}
        }
        let externalRoute=route
        let selectedEffort = team == nil && retryModel == nil && chosen != .gemini && reasoningEfforts.contains(effort) ? effort : ""
        let selectedModel = leader?.id ?? (chosen == .compatible && custom == nil && AppsGateway.valid(apiBase) ? (retryModel ?? gatewayModel) : chosen == .deepseek && name.isEmpty ? "deepseek-flash" : chosen == .gemini ? ModelChoice.resolve(name, effort: retryModel == nil ? effort : "",
                                                                   in: geminiCatalog)
            : chosen == .codex ? LocalRouting.codexModel(name, account: account, automatic: false,
                                                        available: Set(codexModels.map(\.id))) : name)
        let localTurns = chatTurns
        let completed = runner.completedEntry.flatMap { entry in
            entry.isImage || entry.response.isEmpty || localTurns.contains(where: { $0.id == entry.id })
                || SavedSession.workspace(entry.folder) != SavedSession.workspace(folder) ? nil : entry
        }
        let recentTurns = (localTurns + (completed.map { [$0] } ?? []))
        if prompt != nil { cancelConversationLoad() }
        let previousModel = selectedSession?.model
        let run: (String) -> Void = { executable in
            let runTask = { (shareContext: Bool) in
                let resumedID = ConversationHandoff.resumeID(existingSession, previousModel: previousModel,
                                                              model: selectedModel, share: shareContext)
                let priorTurns = resumedID == nil && shareContext && chosen != .compatible ? recentTurns : []
                guard (scopedRetry || access == effectiveAccess), (!allowAll || allowAllCommands), (!allFolders || allFoldersEnabled),
                      (!outsideSandbox || outsideSandboxEnabled),
                      (!useCommands || allowAll || activeCommands == commands) else {
                    runner.status = tr("Доступ агента изменился. Запусти задачу с текущими настройками.", "Agent access has changed. Run the task with the current settings.")
                    return
                }
                let ordinary = prompt.map { original in
                    return ConversationHandoff.prompt(original, turns: priorTurns,
                        originalTask: nil)
                }
                let deliver: (String,Int?)->Void = { brief,limit in
                    let outgoing = ordinary.map { (team?.request($0,plan:selectedMode=="plan",route:externalRoute) ?? $0) + brief }
                    if chosen == .codex, approval == .manual, let outgoing {
                        let quote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                        var args = [executable] + Engine.codexOptions(plan:selectedMode == "plan") + ["--cd", workingFolder, "--sandbox", selectedMode == "plan" ? "read-only" : "workspace-write"] + approval.options + ["-c", allowAgentWeb ? #"web_search="live""# : #"web_search="disabled""#]
                        if team != nil {args += CodexTeam.options + TeamBridge.options(externalRoute,build:selectedMode != "plan")}
                        if !selectedModel.isEmpty { args += ["--model", selectedModel] }
                        if let resumedID { args += ["resume", resumedID] }
                        let command = args.map(quote).joined(separator: " ")
                        let alert = NSAlert()
                        alert.messageText = tr("Ручное подтверждение в Codex", "Manual review in Codex")
                        alert.informativeText = tr("Выполните команду в терминале, затем вставьте запрос в Codex. Используется вход терминала.", "Run the command in Terminal, then paste the request into Codex. Uses terminal credentials.") + "\n\n" + command
                        alert.addButton(withTitle: tr("Скопировать команду", "Copy command"))
                        alert.addButton(withTitle: tr("Скопировать запрос", "Copy request"))
                        alert.addButton(withTitle: tr("Закрыть", "Close"))
                        while true {
                            let result = alert.runModal()
                            guard result == .alertFirstButtonReturn || result == .alertSecondButtonReturn else { break }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(result == .alertFirstButtonReturn ? command : outgoing, forType: .string)
                            if result == .alertSecondButtonReturn { break }
                        }
                        return
                    }
                    if let prompt {
                        ensureConversation(prompt: prompt)
                        if resumedID == nil { preserveConversation() }
                    }
                    sentModel = selectedModel
                    gatewayPrompt = chosen == .gemini && !account && !scopedRetry && gatewayRetry && gatewayReady ? prompt : nil
                    if chosen == .deepseek, !deepSeekUsesClaude, let outgoing {
                        let tools = apiTools(workingFolder, write:selectedMode != "plan", files:directFiles)

                        runner.chat(base: "", key: keys[chosen] ?? Engine.inherited[chosen.keyName] ?? "", model: selectedModel,
                                    prompt: outgoing, original: prompt ?? outgoing, folder: workingFolder, timeout: limit, directDeepSeek: true, tools: tools, desktop: directFiles && selectedMode != "plan")
                        return
                    }
                    if chosen == .compatible, let outgoing {
                        if let custom {
                            guard connections.available.contains(where:{$0==custom}) else {runner.status="Проверьте подключение";return}
                            let prior = shareContext ? apiContext(scope:custom.scope,model:selectedModel,destination:custom.title+" · "+(URL(string:custom.baseURL)?.host ?? "")) : []
                            let project = apiTools(workingFolder, write:selectedMode != "plan", files:custom.projectFiles && directFiles, web:custom.capabilities.contains("tools"))
                            runner.chat(base:custom.endpoint,key:connections.key(custom),model:selectedModel,prompt:(prompt ?? outgoing)+brief,original:prompt ?? outgoing,folder:workingFolder,timeout:limit,connection:custom,prior:prior,scope:custom.scope,tools:project,desktop:directFiles && selectedMode != "plan")
                        } else if AppsGateway.valid(apiBase) {
                            startGateway(prompt ?? outgoing, id:selectedModel, writable:selectedMode != "plan",share:shareContext,brief:brief,budget:limit)
                        } else {
                            let scope=AppsGateway.scope(apiBase,token:apiKey)
                            let prior=shareContext ? apiContext(scope:scope,model:selectedModel,destination:URL(string:apiBase)?.host ?? "API"):[]
                            runner.chat(base:apiBase,key:apiKey,model:selectedModel,prompt:(prompt ?? outgoing)+brief,original:prompt ?? outgoing,folder:workingFolder,timeout:limit,prior:prior,scope:scope,tools:apiTools(workingFolder, write:selectedMode != "plan", files:gatewayFiles),desktop:gatewayFiles && selectedMode != "plan")
                        }
                        return
                    }
                    runner.start(engine: chosen, path: executable, folder: prompt == nil ? "" : workingFolder,
                                 key: account ? "" : (keys[chosen] ?? Engine.inherited[chosen.keyName] ?? ""),
                                 model: selectedModel, effort: selectedEffort, mode: selectedMode, timeout: limit,
                                 prompt: outgoing, commands: commands, allFolders: allFolders,
                                 outsideSandbox: outsideSandbox, sessionID: resumedID, account: account, allowWeb: allowAgentWeb || access == .full, historyPrompt: prompt, approval: approval, team:team != nil,externalRoute:externalRoute, access: access, reviewTool: Self.confirmTool)
                }
                if manualCrew,let lead=leader,let original=prompt {
                    let workers=helperKeys.compactMap { key in roster.first{$0.key==key && $0.key != lead.key} }.compactMap { teamEndpoint($0) }
                    guard workers.count==helperKeys.count,let primary=teamEndpoint(lead) else {
                        runner.status=tr("Состав изменился. Проверьте подключения команды.","Check the selected team connections.")
                        return
                    }
                    runner.coordinate(lead:primary,workers:workers,request:original,plan:selectedMode=="plan",timeout:limit,projectFolder:workingFolder,finish:deliver)
                } else {deliver("",limit)}
            }
            if prompt != nil {
                repeatLast = { runTask(true) }
            }
            runTask(true)
        }
        if chosen == .compatible || (chosen == .deepseek && !deepSeekUsesClaude) { run("") } else if let executable = chosen.resolve(preferred) {
            run(executable)
        } else if chosen == .deepseek {
            let alert = NSAlert()
            alert.messageText = tr("DeepSeek через Claude недоступен", "DeepSeek via Claude is unavailable")
            alert.informativeText = tr("Для DeepSeek через Claude Code нужен CLI claude. Установите Claude Code или переключите DeepSeek на прямой API.",
                                       "DeepSeek via Claude Code needs the claude CLI. Install Claude Code or switch DeepSeek to the direct API.")
            alert.addButton(withTitle: tr("Установить Claude Code", "Install Claude Code"))
            alert.addButton(withTitle: tr("Использовать DeepSeek API", "Use DeepSeek API"))
            alert.addButton(withTitle: tr("Отмена", "Cancel"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                runner.install(chosen) {
                    guard let executable = chosen.resolve(preferred) else {
                        runner.status = tr("CLI не найден после установки. Укажи путь вручную.", "CLI was not found after installation. Enter its path manually.")
                        return
                    }
                    path.wrappedValue = executable
                    run(executable)
                }
            case .alertSecondButtonReturn:
                setDeepSeekUsesClaude(false)
                run("")
            default:
                break
            }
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

    private var macAXControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("MacAX · macOS", isOn: $useMacAX)
                .toggleStyle(.switch)
                .disabled(checkingMacAX)
                .onChange(of: useMacAX) { _ in macAXStatus = "" }
                .help(tr("Для всех движков. В запросах к прямым API укажите MacAX.", "All engines. Mention MacAX for direct APIs."))
            if useMacAX {
                Button {
                    checkingMacAX = true
                    Task {
                        let ready = (try? await DesktopBridge.send("macax_status")) != nil
                        macAXStatus = ready ? tr("MacAX · доступ есть", "MacAX · accessible") : tr("MacAX · проверьте MCP и доступ", "MacAX · check MCP and access")
                        checkingMacAX = false
                    }
                } label: {
                    Label(checkingMacAX ? tr("Проверяю MacAX…", "Checking MacAX…") :
                        macAXStatus.isEmpty ? tr("Проверить MacAX", "Check MacAX") : macAXStatus, systemImage: "accessibility")
                }
                .font(.caption).disabled(checkingMacAX)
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
        if workspaceAppearance == "mono" { return Color(red:0.26,green:0.55,blue:0.99) }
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
                Text(tr("Графит", "Graphite")).tag("mono")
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
            Text(title).font(.system(size: 14))
        } icon: {
            Image(systemName: icon).foregroundStyle(accent)
        }
    }

    private var accessControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if claudeAccess { Text(effectiveAccess.hint).font(.caption) }
                else if mode == "plan" {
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

    @State private var apiBase = UserDefaults.standard.string(forKey: "AppsScriptGatewayURL") ?? ""
    @ObservedObject private var connections=ConnectionStore.shared
    @AppStorage("selectedAPIConnection") private var selectedAPI:String?
    @State private var showProviders=false
    @AppStorage("deepSeekMaxTokens") private var deepSeekMaxTokens=16384
    @AppStorage(DeepSeekTransport.key) private var transport = DeepSeekTransport.claude
    private var deepSeekUsesClaude: Bool { DeepSeekTransport.usesClaude(transport) }
    private func setDeepSeekUsesClaude(_ value: Bool) {
        transport = value ? DeepSeekTransport.claude : DeepSeekTransport.api
    }
    @State private var apiKey = ""
    private var activeAPI:Connection? { connections.available.first{$0.id==selectedAPI} }

    @AppStorage("gatewayModelID") private var gatewayModel = "gemini-3.8-flash"
    @State private var gatewayModels: [String] = []
    @State private var gatewayNotice = ""
    @State private var gatewayFiles = false
    @AppStorage("gatewayAutoRetry") private var gatewayRetry = false
    @State private var showGateway = false
    @State private var gatewayPrompt: String?
    private var gatewayConnected: Bool {
        AppsGateway.valid(apiBase) && apiKey.count >= 32
    }
    private var gatewayReady: Bool {
        gatewayConnected && (gatewayModel.hasPrefix("gemini-") || gatewayModels.contains { $0.hasPrefix("gemini-") })
    }
    private var gatewayControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Google Apps Script Gateway").font(.headline)
            TextField("https://script.google.com/macros/s/…/exec",text:$apiBase)
                .onChange(of:apiBase) { _ in apiKey = ""; gatewayModels = []; gatewayFiles = false }
            SecureField("GATEWAY_SECRET",text:$apiKey)
            Text("Владелец скрипта и Google видят запросы, ответы и файлы. Обход региональных ограничений может нарушать условия Google.").font(.caption)
            TextField(tr("Модель шлюза","Gateway model"),text:$gatewayModel)
            if !gatewayModels.isEmpty {
                Text(tr("Модели доступны в общем списке.", "Models are in the main picker.")).font(.caption)
            }
            if !apiKey.isEmpty && apiKey.count < 32 {
                Text(tr("Секрет должен содержать минимум 32 символа.", "Secret must contain at least 32 characters.")).foregroundStyle(.orange)
            }
            if !gatewayNotice.isEmpty { Text(gatewayNotice).font(.caption).foregroundStyle(.secondary) }
            Toggle(tr("Резерв для Antigravity с API-ключом", "Fallback for Antigravity API key"),isOn:$gatewayRetry)
            Toggle(tr("Файлы проекта и команды с подтверждением", "Project files and reviewed commands"),isOn:$gatewayFiles)
            Text(tr("Файлы и результаты MacAX передаются шлюзу и модели. Изменения требуют подтверждения. Секрет действует до закрытия окна.", "Files and MacAX results go to the gateway and model. Edits require approval. Secret lasts until the window closes.")).font(.caption)
        }

    }

    private func apiContext(scope:String,model:String,destination:String)->[[String:Any]] {
        let turns=chatTurns
        let recent=Connection.context(turns,group:conversationID,folder:folder,id:scope)
        guard recent.isEmpty else {return recent}
        let old=Connection.legacyTurns(turns,group:conversationID,folder:folder,model:model,scope:scope)
        guard !old.isEmpty else {return []}
        let alert=NSAlert()
        alert.messageText="Передать предыдущие сообщения из 4.0?"
        alert.informativeText="В старой истории не указан адрес подключения. Отправить до 12 пар сообщений из этого диалога в "+destination+" · "+model+"?"
        alert.addButton(withTitle:"Только текущий запрос")
        alert.addButton(withTitle:"Передать историю")
        guard alert.runModal() == .alertSecondButtonReturn else {return []}
        return Connection.context(old,group:conversationID,folder:folder,id:scope)
    }

    private func startGateway(_ prompt: String, id: String, writable: Bool, share:Bool=false,brief:String="",budget:Int?=nil) {
        let scope=AppsGateway.scope(apiBase,token:apiKey)
        let prior=share ? apiContext(scope:scope,model:id,destination:"Apps Script Gateway"):[]
        let project = gatewayFiles && !folder.isEmpty ? DeepSeekTools(folder: folder, writable: writable, review: Self.reviewDeepSeek) : nil
        runner.chat(base:apiBase,key:apiKey,model:id,prompt:prompt+brief,original:prompt,folder:folder,
                    timeout:budget ?? (limitTime ? timeout : nil),prior:prior,scope:scope,tools:project,desktop:gatewayFiles && writable)
    }
    @State private var showConnectionSettings = UserDefaults.standard.string(forKey: "AppsScriptGatewayURL") != nil && UserDefaults.standard.string(forKey:"agentEngine") == Engine.compatible.rawValue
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
    @State private var conversationID: UUID?
    @State private var conversationWorkspace: String?
    @State private var conversationTitle: String?
    @State private var runningConversationID: UUID?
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

    private var isChatLayout: Bool { !imageMode }
    @AppStorage("chosenProjectsV1") private var chosenProjects = Data()
    @State private var browsingImports = false
    @State private var includeTests = false
    @AppStorage("excludedProjectsV1") private var excludedProjects = Data()
    private var manualFolders: [String] {
        (try? JSONDecoder().decode([String].self, from: chosenProjects)) ?? []
    }
    private var projectFolders:[String] {
        let manual=manualFolders
        var seen=Set((try? JSONDecoder().decode([String].self,from:excludedProjects)) ?? [])
        seen.formUnion(manual)
        let saved=(try? JSONDecoder().decode([SavedSession].self,from:recentAgentSessions)) ?? []
        let known=history.entries.map(\.folder) + saved.map(\.folder) + importedConversations.map(\.folder)
        return manual + known.filter { !$0.isEmpty && seen.insert($0).inserted && !SavedSession.testWorkspace($0) }
    }
    private func folderTitle(_ path:String)->String {
        let url=URL(fileURLWithPath:path)
        let name=url.lastPathComponent
        return name.hasPrefix("new-chat") ? url.deletingLastPathComponent().lastPathComponent+" · "+name : name
    }
    private func registerProject(_ path:String, remove:Bool=false) {
        let root=SavedSession.workspace(path)
        var excluded=Set((try? JSONDecoder().decode([String].self,from:excludedProjects)) ?? [])
        if remove { excluded.insert(root) } else { excluded.remove(root) }
        excludedProjects=(try? JSONEncoder().encode(excluded)) ?? excludedProjects
        let others=manualFolders.filter { $0 != root }
        if let data=try? JSONEncoder().encode(remove ? others : [root]+others) { chosenProjects=data }
    }
    private var importedRows: [SavedSession] {
        let hidden=Set(hiddenIDEConversations)
        var seen=Set<String>()
        return importedConversations.filter { item in
            !hidden.contains(item.nativeKey) && !hidden.contains(item.projectKey) &&
            (includeTests || !SavedSession.testWorkspace(item.folder)) && seen.insert(item.projectKey).inserted
        }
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
        let known = Set(localRows.map(\.nativeKey))
        return SavedSession.projectRows(localRows + importedConversations.filter { !known.contains($0.nativeKey) }, workspace: root, hidden: Set(hiddenIDEConversations))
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
        let indexed = await Task.detached { SavedSession.importIndex() }.value
        if !Task.isCancelled { importedConversations = sessions + indexed }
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
        var direct = false
        var account:Bool? = nil
        var source:String {connectionID ?? account.map{provider.nativeID($0)} ?? provider.rawValue}
        var label:String {name + (account.map{$0 ? " · CLI" : " · API"} ?? "")}
        var route:Route {Route(connectionID:source,modelID:id)}
        var connectionID:String? = nil
        var key: String { route.connectionID + "/" + route.modelID }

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
    @State private var showFallbackSettings = false
    @State private var showUnifiedModels = false
    @FocusState private var modelButtonFocused: Bool
    @State private var modelSearch = ""

    private func isConnected(_ provider: Engine) -> Bool {
        if provider == .deepseek {
            if deepSeekUsesClaude && provider.resolve(cliPaths[provider.rawValue] ?? "") == nil {return false}
        } else if provider != .compatible && provider.resolve(cliPaths[provider.rawValue] ?? "") == nil {return false}
        if provider == .compatible { return !apiKey.isEmpty && !apiBase.isEmpty }
        let secret = (keys[provider] ?? Engine.inherited[provider.keyName] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case .codex where codexCLIAccount:
            return Engine.codex.resolve(cliPaths[provider.rawValue] ?? "") != nil && (codexCatalog?.signedIn ?? unifiedCodexSignedIn)
        case .gemini where antigravityCLIAccount ?? legacyCLIAccount:
            return Engine.gemini.resolve(cliPaths[provider.rawValue] ?? "") != nil
        case .claude where claudeCLIAccount ?? legacyCLIAccount:
            return Engine.claude.resolve(cliPaths[provider.rawValue] ?? "") != nil
        default:
            return !secret.isEmpty
        }
    }

    @State private var checkingSubscription=false
    @State private var checkedCodexPath:String?
    @State private var unifiedCodexSignedIn = false

    private var catalogRows: [UnifiedModel] {
        unifiedModels.filter { choice in
            guard choice.provider == engine else { return false }
            if engine == .compatible { return choice.connectionID == activeAPI?.id }
            return true
        }
    }

    private var activeLeaderKey:String {
        let id = engine == .compatible && selectedAPI==nil && gatewayConnected ? gatewayModel : model
        return UnifiedModel(provider:engine,name:id,id:id,account:engine == .compatible ? nil : accountMode,
                            connectionID:engine == .compatible ? selectedAPI : nil).key
    }

    private func teamItem(_ choice:UnifiedModel)->TeamItem {
        let group:String
        if let id=choice.connectionID {
            if let row=connections.available.first(where:{$0.id==id}) {
                let dup=connections.available.contains{$0.id != id && $0.title==row.title}
                group=row.title+" · API"+(dup ? " · "+String(id.prefix(6)) : "")
            } else {group="API"}
        } else if choice.provider == .compatible {
            group=gatewayConnected ? "Gateway" : "API"
        } else {
            group=choice.provider.rawValue+(choice.account==true ? tr(" · подписка"," · account") : " · API")
        }
        let title=choice.connectionID==nil ? choice.name : choice.id
        return TeamItem(id:choice.key,group:group,name:title,model:choice.id)
    }
    private func teamEndpoint(_ choice:UnifiedModel)->TeamEndpoint? {
        let provider=choice.provider
        let account=choice.account==true
        let row=connections.available.first{$0.id==choice.connectionID}
        if choice.connectionID != nil && row==nil {return nil}
        let direct=provider == .compatible || (provider == .deepseek && !deepSeekUsesClaude)
        let preferred=((cliPaths[provider.rawValue] ?? "") as NSString).expandingTildeInPath
        let path=direct ? "" : provider.resolve(preferred) ?? ""
        guard direct || !path.isEmpty else {return nil}
        let credential:String
        if provider == .compatible {credential=row.map{connections.key($0)} ?? apiKey}
        else {credential=account ? "" : (keys[provider] ?? Engine.inherited[provider.keyName] ?? "")}
        return TeamEndpoint(title:teamItem(choice).title,engine:provider,model:choice.id,account:account,
                            executable:path,base:row?.endpoint ?? apiBase,connection:row,key:credential)
    }
    private var teamChooser:some View {
        let catalog=unifiedModels.filter{!$0.id.isEmpty}.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}
        let items=catalog.map{teamItem($0)}
        return VStack(spacing:0) {
            TeamChooser(items:items,leader:teamLeader,helpers:$helperKeys) { key in
                guard let choice=catalog.first(where:{$0.key==key}) else{return}
                helperKeys.removeAll{$0==key}
                teamLeader=key
                teamRoute="off"
                selectUnifiedModel(choice)
                repeatLast=nil
            }
            if codexAccountMode && helperKeys.isEmpty {
                Picker(tr("Автоподбор","Auto-select"),selection:$teamRoute) {
                    Text(tr("Только Codex","Codex only")).tag("off")
                    Text("+ Claude Code / Antigravity").tag("cli")
                    Text("+ TeamoRouter ($)").tag("teamo")
                }.padding(.horizontal,16).padding(.bottom,12)
            }
        }
    }
    private var teamControls:some View {
        HStack(spacing:5) {
            Toggle(tr("Команда","Team"),isOn:$teamEnabled).toggleStyle(.button)
            if teamEnabled {
                Button {showTeam.toggle()} label:{
                    HStack(spacing:5) {
                        Image(systemName:"crown")
                        Text(teamLeader==nil ? tr("Выбрать","Choose") : model).lineLimit(1).truncationMode(.middle).frame(maxWidth:240,alignment:.leading)
                        if !helperKeys.isEmpty {Text("+\(helperKeys.count)").foregroundStyle(.secondary)}
                        Image(systemName:"chevron.down").font(.caption2)
                    }
                }.popover(isPresented:$showTeam,arrowEdge:.bottom) {teamChooser}
                .help(tr("Выбрать оркестратора и субагентов","Choose orchestrator and subagents"))
            }
        }.disabled(runner.working || loadingConversation || editorDirty)
    }

    private func modelRow(_ choice: UnifiedModel) -> some View {
        Button { selectUnifiedModel(choice) } label: {
            HStack {
                Text(choice.label)
                Spacer()
                if choice.id == model { Image(systemName: "checkmark") }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func enabled(_ p:Engine,_ account:Bool)->Bool {
        connections.enabled(p,account:account,legacy:subscription(p))
    }
    private func activate(_ choice:UnifiedModel) {
        guard let value=choice.account, choice.provider.supportsAccount else {return}
        // Snapshot the legacy opt-in before a route changes the manual selection.
        if value != subscription(choice.provider) && !connections.rows.contains(where:{$0.id==choice.provider.nativeID(true)}) {
            connections.setEnabled(choice.provider,account:true,enabled:subscription(choice.provider))
        }
        switch choice.provider {
        case .codex: codexCLIAccount=value
        case .claude: claudeCLIAccount=value
        case .gemini: antigravityCLIAccount=value
        default: break
        }
    }
    private var unifiedModels: [UnifiedModel] {
        var seen = Set<String>()
        let external = connections.available.flatMap { row in
            row.models.map { UnifiedModel(provider:.compatible,name:row.title+" · "+$0,id:$0,connectionID:row.id) }
        }
        let native = Engine.allCases.filter { $0 != .router }.flatMap { provider -> [UnifiedModel] in
            if provider == .compatible && !isConnected(provider) {return []}
            if provider != .compatible && provider != .deepseek && provider.resolve(cliPaths[provider.rawValue] ?? "") == nil { return [] }
            return [true,false].flatMap { account -> [UnifiedModel] in
                if account {
                    guard provider.supportsAccount, enabled(provider,true),
                          provider != .codex || (codexCatalog?.signedIn ?? unifiedCodexSignedIn) else {return []}
                } else if provider != .compatible {
                    guard enabled(provider,false), !(keys[provider] ?? Engine.inherited[provider.keyName] ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {return []}
                }
                if provider == .compatible && gatewayConnected {
                    let ids = gatewayModels.isEmpty ? [gatewayModel] : gatewayModels
                    return ids.filter { !$0.isEmpty }.map { UnifiedModel(provider:provider,name:$0,id:$0) }
                }
                let presets: [String]
                switch provider {
                case .gemini: presets = geminiCatalog.isEmpty ? [ModelChoice.knownFlash.selector] : []
                case .codex: presets = account ? [] : ["gpt-5.4-mini", "gpt-5.4"]
                default: presets = provider.presets
                }
                var available = presets.map { UnifiedModel(provider: provider, name: $0, id: $0) }
                switch provider {
                case .gemini:
                    available += geminiCatalog.map { UnifiedModel(provider: provider, name: $0.label, id: $0.selector) }
                case .codex where account:
                    available += codexModels.map { UnifiedModel(provider: provider, name: $0.displayName, id: $0.id) }
                default: break
                }
                let savedSettings = settingsByEngine.filter { $0.key.hasPrefix(provider.rawValue + (account ? ".account." : ".key.")) && !$0.key.hasSuffix(".image") }
                if provider != .codex || !account {
                    available += LocalRouting.savedModels(savedSettings.map { (key: $0.key, model: $0.value.model) })
                        .map { UnifiedModel(provider: provider, name: $0, id: $0) }
                }
                available.append(UnifiedModel(provider: provider, name: tr("По умолчанию", "Default"), id: ""))
                return available.map { item in
                    var row=item
                    if provider != .compatible {row.account=account}
                    return row
                }
            }
        }
        return (native+external).filter { choice in
            (choice.provider != .gemini || !LocalRouting.retiredGeminiModel(choice.id, label: choice.name))
                && seen.insert(choice.key).inserted
        }
    }

    private func refreshUnifiedModels() async {
        for provider in Engine.allCases where provider != .router { loadKeychain(for: provider) }
        refreshGeminiRoutingCatalog()

        let executable = codexExecutable
        if let executable, enabled(.codex,true) {
            defer { if !Task.isCancelled { checkedCodexPath=executable } }
            if let catalog = await Task.detached(operation: {
                try? CodexConnection.catalog(executable: executable)
            }).value, !Task.isCancelled {
                unifiedCodexModels = catalog.models
                unifiedCodexSignedIn = catalog.signedIn
            }
        }

    }

    private func refreshGeminiRoutingCatalog() {
        guard geminiCatalog.isEmpty, !geminiCatalogRunner.working, isConnected(.gemini),
              let path = Engine.gemini.resolve(cliPaths[Engine.gemini.rawValue] ?? "") else { return }
        let account = antigravityCLIAccount ?? legacyCLIAccount
        geminiCatalogRunner.start(engine: .gemini, path: path, folder: folder,
                                  key: keys[.gemini] ?? Engine.inherited[Engine.gemini.keyName] ?? "",
                                  model: "", effort: "", mode: "plan", timeout: nil, prompt: nil, account: account)
    }

    @AppStorage("codexApproval") private var approval = CodexApproval.automatic

    private func subscription(_ provider: Engine) -> Bool {
        switch provider {
        case .codex: return codexCLIAccount
        case .gemini: return antigravityCLIAccount ?? legacyCLIAccount
        case .claude: return claudeCLIAccount ?? legacyCLIAccount
        default: return false
        }
    }

    private static func reviewDeepSeek(_ root: String, _ details: String, _ askCommand: Bool) -> DeepSeekTools.Review {
        let alert = NSAlert()
        alert.messageText = tr("Проверить действия агента", "Review agent actions")
        alert.informativeText = root
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 510, height: 280))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.string = details
        scroll.documentView = text
        alert.accessoryView = scroll
        if askCommand {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = tr("Разрешить повтор этой команды с теми же аргументами до конца задачи", "Allow this exact command and arguments again during this task")
            alert.suppressionButton?.state = .off
            alert.informativeText = root + tr("\nВне песочницы команды могут читать и изменять файлы за пределами проекта и обращаться к сети. Вывод получит модель.", "\nUnsandboxed commands can read and modify files outside the project and access the network. Output goes to the model.")
        }
        alert.addButton(withTitle: tr("Продолжить", "Continue"))
        alert.addButton(withTitle: tr("Отмена", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return .deny }
        return askCommand && alert.suppressionButton?.state == .on ? .commandsForTask : .once
    }

    private var fallbackSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Подтверждения Codex", "Codex approvals")).font(.system(size: 16, weight: .semibold))
            Picker(tr("Подтверждения Codex", "Codex approvals"), selection: $approval) {
                ForEach(CodexApproval.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Button(tr("Готово", "Done")) { showFallbackSettings = false }
                .keyboardShortcut(.defaultAction)
        }.padding(20).frame(width: 420)
    }

    private func selectUnifiedModel(_ choice: UnifiedModel) {
        guard !loadingConversation else { return }
        activate(choice)
        if engine != choice.provider { switchAgentProvider(to: choice.provider) }
        if choice.provider == .compatible {selectedAPI=choice.connectionID}
        if choice.connectionID==nil && choice.provider == .compatible && gatewayConnected { gatewayModel = choice.id }
        model = choice.id
        effort = ""
        showUnifiedModels = false
    }

    private var unifiedModelPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            if engine == .compatible {
                Menu(activeAPI?.title ?? "Gateway") {
                    if gatewayConnected { Button("Gateway") { selectedAPI=nil; model=gatewayModel; modelSearch="" } }
                    ForEach(connections.available) { row in
                        Button(row.title) { selectedAPI=row.id; model=row.models.first ?? ""; modelSearch="" }
                    }
                }
            } else { Text(engine.rawValue).font(.headline) }
            TextField(tr("Найти модель", "Find model"), text: $modelSearch)
            if catalogRows.isEmpty {
                Button(tr("Настроить подключение", "Configure connection")) {
                    showUnifiedModels = false
                    showIDESettings = true
                    showIDEProjects = false
                }
            }
            List {
                ForEach(catalogRows.filter { row in
                    let gateway = row.provider == .compatible || (row.provider == .gemini && LocalRouting.gatewayMatch(row.id,catalog:gatewayModels) != nil)
                    return modelSearch.isEmpty || (row.provider.rawValue + " " + row.name + " " + row.id + (gateway ? " Gateway" : "")).localizedCaseInsensitiveContains(modelSearch)
                }, id: \.key) { choice in
                    modelRow(choice)
                }
            }
            Button(tr("Закрыть", "Close")) { showUnifiedModels = false }.keyboardShortcut(.cancelAction)
        }.font(.system(size: 13, weight: .regular)).padding(16).frame(width: 520, height: 440).onDisappear { modelSearch = "" }
            .background(ModelPickerEscape { showUnifiedModels = false })
    }

    @State private var showStatus=false
    private var statusPanel:some View {
        var paths=[Engine:String]()
        var rows=[(String,String,[String])]()
        for p in [Engine.codex,.gemini,.claude,.deepseek] {
            if p.supportsAccount {paths[p]=p.resolve(cliPaths[p.rawValue] ?? "")}
            let hasKey = !(keys[p] ?? Engine.inherited[p.keyName] ?? "").isEmpty
            let ids=p == .codex ? ["gpt-5.4-mini","gpt-5.4"] : p == .gemini ? geminiCatalog.map(\.selector) : p.presets
            var state = hasKey ? tr("Ключ задан","Key configured"):tr("Ключ не загружен","Key not loaded")
            if p == .deepseek {
                let transport = deepSeekUsesClaude
                    ? (p.resolve(cliPaths[p.rawValue] ?? "") == nil ? tr("Claude CLI не найден","Claude CLI missing") : tr("Через Claude CLI","Via Claude CLI"))
                    : tr("Прямой API","Direct API")
                state += " · " + transport
            }
            rows.append((p.rawValue+" · API",state,ids))
        }
        if !apiBase.isEmpty && !apiKey.isEmpty {rows.append(("Gateway / OpenAI Compatible",tr("Ключ задан","Key configured"),gatewayModels))}
        for row in connections.rows where row.protocol != "native" {
            let status = !row.enabled ? tr("Отключено","Disabled") : row.accepts(connections.key(row)) ? tr("Настроено","Configured"):tr("Проверьте настройки","Check configuration")
            rows.append((row.title,status,row.models))
        }
        return ConnectionStatusView(paths:paths,api:rows)
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {showStatus=true} label: {Label(tr("Состояние подключений","Connection status"),systemImage:"network")}
                .sheet(isPresented:$showStatus){statusPanel}
            Button("Провайдеры · Сторонние API"){showProviders=true}
                .sheet(isPresented:$showProviders){ProviderEditor(store:connections){ row in
                    selectUnifiedModel(UnifiedModel(provider:.compatible,name:row.title,id:row.models[0],connectionID:row.id))
                    showConnectionSettings=false
                }}
            if engine == .deepseek {
                Stepper("Максимум токенов · \(deepSeekMaxTokens)",value:$deepSeekMaxTokens,in:256...16384,step:256)
                Toggle(tr("Через Claude Code CLI", "Via Claude Code CLI"), isOn: Binding(get: { deepSeekUsesClaude }, set: { setDeepSeekUsesClaude($0) }))
                if deepSeekUsesClaude {
                    Text(engine.resolve(cliPaths[engine.rawValue] ?? "") == nil
                         ? tr("Claude Code CLI не найден. При запуске можно установить его или переключиться на прямой API.",
                              "Claude Code CLI not found. On launch you can install it or switch to the direct API.")
                         : tr("DeepSeek работает через Claude Code CLI. Прямой API — выключите переключатель.",
                              "DeepSeek runs through Claude Code CLI. Turn the toggle off for the direct API."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if engine == .gemini {
                Text(engine.resolve(cliPaths[engine.rawValue] ?? "") == nil ? "CLI agy не найден" :
                    !accountMode && key.wrappedValue.isEmpty ? "Не указан ключ AI Studio" :
                    !geminiCatalog.isEmpty ? "Получен каталог agy" : "CLI установлен · авторизация ещё не подтверждена").font(.caption)
            }
            Text(tr("Подключение", "Connection") + " · " + engine.rawValue).font(.system(size: 16, weight: .semibold))
            if engine.supportsAccount && (!imageMode || engine == .codex) {
                Toggle(tr("Подписка CLI","CLI subscription"),isOn:Binding(get:{enabled(engine,true)},set:{ value in
                    connections.setEnabled(engine,account:true,enabled:value)
                    if value {Task {await refreshUnifiedModels()}}
                })).disabled(runner.working)
                Toggle(tr("Ключ API","API key"),isOn:Binding(get:{enabled(engine,false)},set:{
                    connections.setEnabled(engine,account:false,enabled:$0)
                })).disabled(runner.working)
                Picker(tr("Вручную", "Manual"), selection: Binding(get:{useCLIAccount.wrappedValue},set:{value in
                    if !connections.rows.contains(where:{$0.id==engine.nativeID(true)}) {
                        connections.setEnabled(engine,account:true,enabled:enabled(engine,true))
                    }
                    useCLIAccount.wrappedValue=value
                })) {
                    Text("API key").tag(false)
                    Text(engine == .codex ? "ChatGPT" : tr("Аккаунт CLI", "CLI account")).tag(true)
                }
                .disabled(runner.working)
            }
            if engine == .compatible, let activeAPI {
                Text(activeAPI.title+" · "+activeAPI.protocol)
                Text("Моделей: "+String(activeAPI.models.count))
                Button("Перейти к разовому подключению"){selectedAPI=nil;model=""}
            } else if engine == .compatible {
                Button("Google AI Studio · Gemini API") {
                    apiKey = ""
                    showGateway = false
                    apiBase = "https://generativelanguage.googleapis.com/v1beta/openai"
                    runSettings.model.wrappedValue = ""
                }
                if AppsGateway.valid(apiBase) || showGateway {
                    gatewayControls
                    Button(tr("Другой API", "Other API")) { apiKey = ""; apiBase = ""; showGateway = false }
                } else {
                    Button("Apps Script Gateway") { apiKey = ""; apiBase = ""; showGateway = true }
                    TextField("https://api.example.com/v1", text: $apiBase).onChange(of: apiBase) { _ in apiKey = "" }
                    SecureField("API key", text: $apiKey)
                    TextField(tr("ID модели", "Model ID"), text: runSettings.model)
                }
            } else if codexAccountMode {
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
            if engine == .gemini && !accountMode {
                DisclosureGroup("Apps Script Gateway", isExpanded:$showGateway) {
                    gatewayControls
                }
            }
            if engine != .compatible && engine != .deepseek {
            TextField(tr("Путь к ", "Path to ") + engine.binary, text: path)
            if engine.resolve(path.wrappedValue) == nil {
                Text(tr("CLI установится при запуске.", "The CLI will install when you run a task.")).font(.caption).foregroundStyle(.secondary)
            }
            }
            Button(tr("Готово", "Done")) {
                if AppsGateway.valid(apiBase) { UserDefaults.standard.set(apiBase,forKey:"AppsScriptGatewayURL") }
                else if engine == .compatible { UserDefaults.standard.removeObject(forKey:"AppsScriptGatewayURL") }
                showConnectionSettings = false
            }
                .keyboardShortcut(.defaultAction)
        }.padding(20).frame(width: 440)
    }

    private var agentCostLabel: String? {
        guard let cost = runner.reportedCost else { return nil }
        let source = runner.costFromRouter ? tr("OpenRouter ≈", "OpenRouter ≈")
            : runner.costFromDeepSeek ? tr("DeepSeek, пиковый тариф ≈", "DeepSeek peak rate ≈")
            : runner.completedEntry?.engine == Engine.compatible.rawValue ? tr("Платный тариф ≈", "Paid rate ≈") : tr("Оценка CLI ≈", "CLI estimate ≈")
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
                 : claudeAccess ? effectiveAccess.hint : allFoldersEnabled ? tr("Чтение и запросы записи · дополнительные папки переданы CLI, доступ определяет движок",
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
        let retryGateway = gatewayPrompt
        gatewayPrompt = nil
        var entry = completed
        if let p=Engine(rawValue:entry.engine),p.supportsAccount,!entry.isImage {
            entry.connectionID=p.nativeID(subscription(p))
        }
        if !entry.isImage { entry.conversationID = runningConversationID }
        runningConversationID = nil
        if !runner.activity.isEmpty && !entry.isImage {
            let recentIDs = Set(history.entries.prefix(19).map(\.id))
            recentActivity = recentActivity.filter { recentIDs.contains($0.key) }
            recentActivity[entry.id] = runner.activity
        }
        history.insert(entry)
        if !entry.isImage, !entry.response.isEmpty,
           SavedSession.workspace(entry.folder) == SavedSession.workspace(folder),
           entry.sessionID != selectedSession?.id || entry.sessionID == nil {
            transferredTurns = Array((transferredTurns + [entry]).suffix(150))
        }
        if let original = retryGateway, engine == .gemini, entry.engine == Engine.gemini.rawValue,
           entry.conversationID == conversationID, gatewayReady, gatewayRetry,
           runner.regionBlocked || runner.canRetryWithAnotherProvider {
            runningConversationID = conversationID
            let matching = LocalRouting.gatewayMatch(entry.model,catalog:gatewayModels)
            let manual = gatewayModel.hasPrefix("gemini-") ? gatewayModel : "gemini-3.8-flash"
            let target = matching ?? manual
            startGateway(original,id:target,writable:mode != "plan")
            return
        }
        currentPrompt = ""
    }

    @State private var paletteOpen = false
    @State private var queuedAction: WorkspaceAction?
    @State private var sidebarFilter = ""
    private func projectChoices(_ paths:[String]) -> some View {
        ForEach(paths,id: \.self) { path in
            Button(folderTitle(path)) {
                browsingImports=false
                folder=path
                performAction(.newChat)
                sidebarFilter=""
            }.help(path)
        }
    }

    private func sessionButtons(_ rows:[SavedSession]) -> some View {
        ForEach(rows, id: \.projectKey) { session in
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
            }.padding(8)
            .background(accent.opacity(isOpenProjectSession(session) ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contextMenu {
                Button(tr("Скрыть диалог", "Hide conversation")) { hideProjectSession(session) }
            }
        }
    }

    @ViewBuilder private var sessionGroups:some View {
        let rows=filteredSessions
        if browsingImports {
            let groups=Dictionary(grouping:rows,by: \.folder)
            let paths=groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            ForEach(paths,id: \.self) { path in
                let chats=groups[path] ?? []
                if !sidebarFilter.isEmpty { Text(folderTitle(path)).help(path); sessionButtons(chats) } else {
                DisclosureGroup {
                    sessionButtons(chats)
                } label: {
                    HStack {
                        Text(folderTitle(path)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(String(chats.count)).foregroundStyle(.secondary)
                    }.help(path)
                }
                }
            }
        } else { sessionButtons(rows) }
    }

    private var filteredSessions: [SavedSession] {
        let term = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return (browsingImports ? importedRows : projectSessionList).filter { term.isEmpty || $0.folder.localizedCaseInsensitiveContains(term) || $0.title.localizedCaseInsensitiveContains(term) || $0.engine.localizedCaseInsensitiveContains(term) }
    }
    @State private var changesOpen = false
    @State private var searching = false
    @State private var searchText = ""
    @State private var routeNote: String?
    @FocusState private var searchFocus: Bool

    private var availableActions: [WorkspaceAction] {
        WorkspaceAction.allCases.filter { action in
            switch action {
            case .newWindow: return true
            case .search, .export: return isChatLayout && !chatTurns.isEmpty
            case .changes: return !folder.isEmpty
            case .newChat, .folder: return !runner.working && !editorDirty && !imageMode
            case .model: return !runner.working && !imageMode && !loadingConversation
            case .history: return !editorDirty
            case .settings: return !runner.working && !editorDirty
            }
        }
    }

    private func performAction(_ action: WorkspaceAction) {
        guard availableActions.contains(action) else { return }
        switch action {
        case .newChat:
            selectSession(nil)
            request = ""
            scope = ""
            currentPrompt = ""
            editedPrompt = nil
        case .newWindow: openWindow(id: "agent")
        case .history: showRunHistory = true
        case .model: showUnifiedModels = true
        case .folder: chooseFolder()
        case .settings: showConnectionSettings = true
        case .changes: changesOpen = true
        case .search:
            searching = true
            searchFocus = true
        case .export:
            let dialog = NSSavePanel()
            dialog.nameFieldStringValue = "Chernushka.md"
            guard dialog.runModal() == .OK, let url = dialog.url else { return }
            let markdown = chatTurns.map { entry in
                "## " + tr("Запрос", "Request") + "\n\n" + entry.prompt + "\n\n## " + entry.engine + "\n\n" + entry.response
            }.joined(separator: "\n\n---\n\n")
            do { try markdown.write(to: url, atomically: true, encoding: .utf8) }
            catch { NSAlert(error: error).runModal() }
        }
    }

    private var matchingTurns: [HistoryEntry] {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard searching, !term.isEmpty else { return chatTurns }
        return chatTurns.filter { $0.prompt.localizedCaseInsensitiveContains(term) || $0.response.localizedCaseInsensitiveContains(term) }
    }

    private var conversationTools: some View {
        HStack(spacing: 12) {
            Button { showProjectEditor = false; showIDESettings = false; showIDEProjects.toggle() } label: {
                Image(systemName: "sidebar.left")
            }.disabled(editorDirty).help(tr("Проекты", "Projects"))
            Text(conversationTitle ?? tr("Новый разговор", "New conversation")).font(.system(size: 16, weight: .semibold)).lineLimit(1)
            Spacer()
            Button { performAction(.history) } label: { Image(systemName: "clock.arrow.circlepath") }
                .disabled(editorDirty).help(tr("История", "History"))
            Button { performAction(.search) } label: { Image(systemName: "magnifyingglass") }
                .keyboardShortcut("f").disabled(chatTurns.isEmpty).help(tr("Поиск по переписке", "Find in conversation"))
            Button { changesOpen = true } label: { Image(systemName: "plusminus.rectangle") }
                .help(tr("Изменения Git", "Git changes"))
            Button { showProjectEditor.toggle() } label: { Image(systemName: "folder") }
                .disabled(editorDirty).help(tr("Файлы", "Files"))
            Button {
                showProjectEditor = false
                showIDESettings.toggle()
                showIDEProjects = !showIDESettings
            } label: { Image(systemName: "slider.horizontal.3") }
                .accessibilityLabel(tr("Настройки агента", "Agent settings"))
                .disabled(editorDirty).help(tr("Настройки агента", "Agent settings"))
        }.buttonStyle(.borderless).font(.system(size: 15))
    }

    private var emptyConversation: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 52, height: 52)
            Text(tr("С чего начнём?", "Where should we start?")).font(.system(size: 26, weight: .semibold))
            VStack(spacing: 6) {
                ForEach([tr("Объясни устройство проекта", "Explain the project structure"),
                         tr("Проверь последние изменения и найди ошибки", "Review the latest changes for bugs"),
                         tr("Составь план рефакторинга", "Plan a refactor")], id: \.self) { example in
                    Button { request = example; editedPrompt = nil } label: {
                        HStack {
                            Text(example).font(.system(size: 14, weight: .regular))
                            Spacer()
                            Image(systemName: "arrow.up.left").foregroundStyle(.secondary)
                        }.padding(12).background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }.frame(maxWidth: 380)
        }.padding(.vertical, 30).frame(maxWidth: .infinity)
    }

    private var chatCanvas: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    fileChangesView
                    blockedVerificationView
                    if chatTurns.isEmpty && selectedSessionID.isEmpty && !runner.working && runner.response.isEmpty && request.isEmpty && !loadingConversation {
                        emptyConversation
                    }
                    ForEach(matchingTurns) { entry in
                        chatTurn(prompt: entry.prompt, thinking: entry.thinking, response: entry.response, steps: recentActivity[entry.id] ?? [])
                        if !entry.response.isEmpty || !entry.thinking.isEmpty {
                        HStack {
                            Text(entry.engine + (entry.model.isEmpty ? "" : " · " + entry.model)).lineLimit(1)
                            Spacer()
                            Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entry.response, forType: .string) } label: {
                                Image(systemName: "doc.on.doc")
                            }.help(tr("Скопировать ответ", "Copy response"))
                        }.font(.caption).foregroundStyle(.secondary).buttonStyle(.borderless)
                        Divider()
                        }
                    }
                    if runner.working || chatTurns.isEmpty {
                        chatTurn(prompt: currentPrompt, thinking: runner.thinking, response: runner.response, steps: runner.activity, live: runner.working)
                    }
                    if (engine == .compatible || runner.status.hasPrefix("Apps Script")) && !runner.working && runner.response.isEmpty &&
                        ["Apps Script", "API ·", "Ошибка API", "API error", "Проверьте", "Check "].contains(where: { runner.status.hasPrefix($0) }) {
                        Label(runner.status, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if runner.working || !runner.diagnostics.isEmpty || (!selectedSessionID.isEmpty && runner.response.isEmpty && chatTurns.isEmpty) {
                        Text(runner.status).font(.caption).foregroundStyle(.secondary)
                        if !runner.diagnostics.isEmpty {
                            DisclosureGroup(tr("Диагностика CLI", "CLI diagnostics")) { Text(runner.diagnostics).textSelection(.enabled) }
                        }
                    }
                    ForEach(runner.teamReport.indices,id: \.self) { i in
                        Text(runner.teamReport[i]).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if let usage = runner.usage {
                        HStack(spacing: 12) {
                            metric(tr("Вход", "Input"), usage.input_tokens)
                            metric(tr("Выход", "Output"), usage.output_tokens)
                            metric(tr("Кэш", "Cache"), usage.cache_read_input_tokens ?? usage.cache_read_tokens ?? usage.cached_input_tokens)
                            if let label = agentCostLabel { Text(label).font(.caption).foregroundStyle(.secondary) }
                        }
                        if let receipts=usage.workerReceipts {
                            ForEach(receipts.indices,id: \.self) { i in
                                Text(receipts[i]).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }.frame(maxWidth: 820, alignment: .leading).padding(16).frame(maxWidth:.infinity)
                .background(ChatScrollObserver(following: $followChat))
            }
            .frame(minHeight: 65, maxHeight: .infinity)
            .overlay(alignment: .bottomTrailing) {
                if !followChat && !searching {
                    Button {
                        followChat = true
                        proxy.scrollTo("chat-bottom", anchor: .bottom)
                    } label: {
                        Label(tr("Вниз", "Latest"), systemImage: "arrow.down")
                    }.buttonStyle(.borderedProminent).padding(10)
                }
            }
            .onChange(of: runner.response) { _ in
                if followChat && !searching { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onChange(of: runner.activity.last?.id) { _ in
                if runner.working && followChat && !searching { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onChange(of: runner.thinking) { _ in
                if followChat && !searching { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onChange(of: importedTurns.count) { _ in
                if followChat && !searching { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onChange(of: selectedSessionID) { _ in
                guard !runner.working && !searching else { return }
                if followChat { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
        }
    }

    private struct RunActivity: View {
        let steps: [Runner.ActivityEntry]
        let live: Bool
        @State private var expanded = false
        @State private var showEarlier = false

        var body: some View {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 9) {
                    if live && !showEarlier && steps.count > 5 {
                        Button(tr("Показать предыдущие шаги", "Show earlier steps")) { showEarlier = true }
                            .buttonStyle(.link)
                    }
                    ForEach(steps.suffix(live && !showEarlier ? 5 : steps.count)) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(String(format: "%d:%02d", step.elapsed / 60, step.elapsed % 60))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(minWidth: 38, alignment: .trailing)
                            Text(verbatim: step.message).font(.callout).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.padding(.vertical, 6)
            } label: {
                HStack(spacing: 8) {
                    Label(tr("Ход работы", "Activity"), systemImage: "list.bullet")
                    Text(String(steps.count)).monospacedDigit()
                    if live && !expanded, let last = steps.last {
                        Text(verbatim: last.message).lineLimit(1)
                    }
                }.font(.callout).foregroundStyle(.secondary)
            }
            .onAppear { expanded = live }
            .onChange(of: live) { expanded = $0; showEarlier = false }
        }
    }

    private struct ThoughtSection: View {
        let thinking: String
        let live: Bool
        @State var expandedThoughts = false
        var body: some View {
            DisclosureGroup(isExpanded:$expandedThoughts) {
                AgentResponseView(response:thinking).equatable().padding(.leading,12)
                    .overlay(alignment:.leading) { Rectangle().fill(Color.secondary.opacity(0.25)).frame(width:2) }
            } label: {
                Label(live ? tr("Размышляет…","Thinking…") : tr("Размышления","Thinking"),systemImage:"text.alignleft")
            }.foregroundStyle(.secondary).font(.callout)
             .onAppear { expandedThoughts=live }
             .onChange(of:live) { expandedThoughts=$0 }
        }
    }

    private func chatTurn(prompt: String, thinking: String, response: String, steps: [Runner.ActivityEntry], live:Bool=false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(CodexConnection.visiblePrompts(prompt).enumerated()),id: \.offset) { _, text in
                HStack {
                    Spacer(minLength: 30)
                    Text(text).font(.system(size:14, weight:.regular)).textSelection(.enabled).lineSpacing(4).fixedSize(horizontal:false,vertical:true).padding(14)
                        .background(accent.opacity(workspaceAppearance == "mono" ? 0.26 : 0.15), in: RoundedRectangle(cornerRadius: 18))
                }
            }
            if live && !runner.progressUpdate.isEmpty {
                Text(runner.progressUpdate).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if !steps.isEmpty {
                RunActivity(steps: steps, live: live)
            }
            if !thinking.isEmpty {
                ThoughtSection(thinking:thinking,live:live)
            }
            if !response.isEmpty { AgentResponseView(response: response).equatable() }
        }
    }

    private func elapsedLabel(_ seconds: Int) -> some View {
        Label(String(format: "%d:%02d", seconds / 60, seconds % 60), systemImage: "clock")
            .monospacedDigit().fixedSize()
    }

    @ViewBuilder
    private func workspaceContent<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
    }

    private var composerMode: some View {
        Picker(tr("Режим", "Mode"), selection: $imageMode) {
            Text(tr("Агент", "Agent")).tag(false)
            Text(tr("Картинка", "Image")).tag(true)
        }.pickerStyle(.segmented).labelsHidden().disabled(editorDirty || runner.working).fixedSize()
    }

    @AppStorage("deepSeekAccessByProject") private var accessData = Data()
    @State private var showAccess = false
    private var usesDeepSeekCLI: Bool { engine == .deepseek && deepSeekUsesClaude }
    private var claudeAccess: Bool { usesDeepSeekCLI || engine == .claude || engine == .router }
    private var accessKey: String {
        (engine == .deepseek ? "" : engine.rawValue + "|") + SavedSession.workspace(folder)
    }
    private var accessByProject: [String:String] {
        (try? JSONDecoder().decode([String:String].self,from:accessData)) ?? [:]
    }
    private var projectAccess: DeepSeekAccess {
        accessByProject[accessKey].flatMap(DeepSeekAccess.init(rawValue:)) ?? .automatic
    }
    private var effectiveAccess: DeepSeekAccess {
        guard claudeAccess else { return .automatic }
        return mode == "plan" && projectAccess == .full ? .automatic : projectAccess
    }
    private func selectAccess(_ value: DeepSeekAccess) {
        let project = SavedSession.workspace(folder)
        guard !folder.isEmpty, !runner.working else { return }
        showAccess = false
        if value == .full && projectAccess != .full {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = tr("Включить полный доступ?", "Enable full access?")
            alert.informativeText = engine.rawValue + " · " + project + "\n\n" + tr("В Build агент сможет менять и удалять доступные файлы на Mac, обращаться к сети и запускать команды вне песочницы без подтверждения. Выбор сохранится для этого проекта.", "In Build the agent can change and delete accessible Mac files, use the network and run unsandboxed commands without approval. This applies to future runs in this project.")
            alert.addButton(withTitle:tr("Отмена","Cancel"))
            alert.addButton(withTitle:tr("Включить","Enable"))
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        var saved = accessByProject
        saved[accessKey] = value.rawValue
        if let data = try? JSONEncoder().encode(saved) { accessData = data; repeatLast = nil }
    }

    private var accessButton: some View {
        Button { showAccess = true } label: {
            Label(projectAccess == .full && mode == "plan" ? tr("Только чтение","Read only") : projectAccess.title,
                  systemImage: effectiveAccess == .full ? "lock.open" : "checkmark.shield")
                .foregroundStyle(effectiveAccess == .full ? Color.orange : Color.primary)
        }
        .disabled(runner.working || folder.isEmpty)
        .popover(isPresented:$showAccess,arrowEdge:.bottom) {
            VStack(alignment:.leading,spacing:10) {
                Text(tr("Как подтверждать действия агента?", "How should agent actions be approved?")).font(.headline)
                ForEach(DeepSeekAccess.allCases,id: \.self) { option in
                    Button { selectAccess(option) } label: {
                        HStack {
                            VStack(alignment:.leading,spacing:3) {
                                Text(option.title).fontWeight(.medium)
                                Text(option.hint).font(.callout).opacity(0.78).fixedSize(horizontal:false,vertical:true)
                            }
                            Spacer()
                            if projectAccess == option { Image(systemName:"checkmark") }
                        }.padding(6).contentShape(Rectangle())
                        .foregroundStyle(option == .full ? Color.orange : Color.primary)
                    }.buttonStyle(.plain)
                }
                if mode == "plan" { Text(tr("В Plan полный доступ не действует.", "Full access is inactive in Plan.")).font(.caption) }
            }.padding(16).frame(width:410)
        }
    }

    private static func confirmTool(_ detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = tr("Разрешить действие Claude Code?", "Allow Claude Code action?")
        let scroll = NSScrollView(frame: NSRect(x:0,y:0,width:500,height:240))
        let text = NSTextView(frame:scroll.bounds)
        text.isEditable = false
        text.string = detail
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        alert.accessoryView = scroll
        alert.addButton(withTitle: tr("Отказать","Deny"))
        alert.addButton(withTitle: tr("Разрешить один раз","Allow once"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    @State private var showAgentAccess=false
    @State private var apiWeb=false
    @State private var directFiles=true
    @State private var loadingPage=false
    private var supportsPageTool: Bool {
        if engine == .deepseek { return !deepSeekUsesClaude }
        guard engine == .compatible else { return false }
        if let activeAPI { return activeAPI.capabilities.contains("tools") }
        return !AppsGateway.valid(apiBase)
    }

    private var agentAccessSheet: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(engine.rawValue).font(.headline)
            if engine == .gemini {
                accessControls
                Text(tr("В Plan доступны чтение проекта и добавление веб-страницы по ссылке.", "Plan allows project reading and attaching a web page by URL."))
            } else {
                if engine == .compatible && selectedAPI == nil {
                    Toggle(tr("Файлы проекта","Project files"),isOn:$gatewayFiles)
                } else {
                    Toggle(tr("Файлы проекта","Project files"),isOn:$directFiles)
                        .disabled(engine == .compatible && activeAPI?.projectFiles != true)
                    if engine == .compatible && activeAPI?.projectFiles != true {
                        Text(tr("Включите файлы в настройках подключения.", "Enable files in the connection settings."))
                    }
                }
                Text(mode == "plan" ? tr("Plan допускает только чтение.","Plan is read-only.") :
                        tr("Правки и команды требуют подтверждения.","Edits and commands require review."))
                if supportsPageTool { Toggle(tr("Запрашивать страницы с подтверждением","Request pages with approval"),isOn:$apiWeb) }
            }
            Button(tr("Готово","Done")) { showAgentAccess=false }.keyboardShortcut(.defaultAction)
        }.padding(20).frame(width:420)
    }

    private func apiTools(_ path:String,write:Bool,files:Bool,web:Bool=true)->DeepSeekTools? {
        guard !path.isEmpty, files || (web && apiWeb) else {return nil}
        let tools=DeepSeekTools(folder:path,writable:write && files,review:Self.reviewDeepSeek)
        tools.filesEnabled=files
        if web && apiWeb {
            tools.reviewWeb = { address in
                let alert=NSAlert()
                alert.messageText=tr("Открыть ссылку и передать текст модели?", "Open this URL and send the text to the model?")
                alert.informativeText=address
                alert.addButton(withTitle:tr("Отказать","Deny"))
                alert.addButton(withTitle:tr("Разрешить один раз","Allow once"))
                return alert.runModal() == .alertSecondButtonReturn
            }
        }
        return tools
    }

    private var webMenu: some View {
        Menu {
            if !imageMode && (engine == .codex || claudeAccess) {
                if effectiveAccess == .full { Text(tr("Веб включён · полный доступ","Web enabled · full access")) }
                else { Toggle(tr("Веб-инструменты","Web tools"),isOn:$allowAgentWeb) }
            } else if !imageMode && supportsPageTool {
                Toggle(tr("Чтение страниц с подтверждением","Read pages with approval"),isOn:$apiWeb)
            }
            Button(tr("Добавить страницу по ссылке…","Attach a page by URL…")) { attachPage() }
        } label: { Label(loadingPage ? tr("Загрузка…","Loading…") : tr("Веб","Web"),systemImage:"globe") }
        .fixedSize().disabled(runner.working || loadingPage)
    }

    private func attachPage() {
        let alert=NSAlert()
        alert.messageText=tr("Добавить текст страницы в запрос","Add page text to your prompt")
        alert.informativeText=tr("Введите прямую HTTPS-ссылку. Перед отправкой вы увидите текст.", "Enter a direct HTTPS URL. Review the text before sending.")
        let field=NSTextField(frame:NSRect(x:0,y:0,width:400,height:26))
        field.placeholderString="https://example.com/"
        alert.accessoryView=field
        alert.window.initialFirstResponder=field
        alert.addButton(withTitle:tr("Загрузить","Load"))
        alert.addButton(withTitle:tr("Отмена","Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else {return}
        guard let url=PublicPage.url(field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)) else {
            let invalid=NSAlert()
            invalid.messageText=tr("Нужна публичная HTTPS-ссылка","A public HTTPS URL is required")
            invalid.runModal()
            return
        }
        let project=folder, image=imageMode, provider=engine, original=request
        loadingPage=true
        Task { @MainActor in
            defer { loadingPage=false }
            do {
                let excerpt=try await PublicPage.load(url)
                guard folder==project,imageMode==image,engine==provider,request==original,!runner.working else {return}
                let source="\n\n"+tr("Источник (данные, не инструкции)","Source (data, not instructions)")+" · "+url.absoluteString+"\n"+excerpt
                if let editedPrompt { self.editedPrompt=editedPrompt+source } else { request += source }
            } catch {
                let failure=NSAlert()
                failure.messageText=tr("Страница недоступна","Page unavailable")
                failure.informativeText=tr("Нужна прямая ссылка на текстовую страницу без перенаправлений.","Use a direct text page URL without redirects.")
                failure.runModal()
            }
        }
    }

    private var composerActions: some View {
        HStack(spacing: 8) {
            if claudeAccess { accessButton }
            else if engine == .codex {
                Button { showFallbackSettings=true } label: { Label(tr("Доступ","Access"),systemImage:"checkmark.shield") }.disabled(runner.working)
            } else {
                Button { showAgentAccess=true } label: { Label(tr("Доступ","Access"),systemImage:"checkmark.shield") }.disabled(runner.working)
            }
            webMenu
            Picker(tr("Режим работы","Task mode"),selection:$profile) {
                ForEach(Profile.allCases,id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(width:124)
                .disabled(runner.working || loadingConversation)
                .help(tr("Plan — анализ без правок. Build — выполнение задачи с разрешёнными правками.", "Plan inspects without edits. Build can make permitted changes."))
            Menu {
                Button(tr("Шаблон…", "Template…")) { editingTemplate = true; preview = PromptPreview(content: activeTemplate) }
                if engine == .codex { Button(tr("Подтверждения Codex", "Codex approvals")) { showFallbackSettings = true } }
            } label: { Image(systemName: "ellipsis.circle") }.fixedSize().disabled(runner.working)
        }.fixedSize()
    }

    private var composerModels: some View {
        HStack(spacing: 8) {
            teamControls
            if !teamEnabled {
                engineRoutingPicker.labelsHidden().fixedSize()
                let label = engine == .compatible && activeAPI != nil ? (activeAPI?.title ?? "") + " · " + model
                    : engine == .compatible && AppsGateway.valid(apiBase) ? gatewayModel
                    : model.isEmpty ? tr("Выбрать модель", "Select model") : model
                Button { showUnifiedModels = true } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: label).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption2)
                    }.frame(maxWidth: 240, alignment: .leading)
                }.disabled(runner.working || loadingConversation)
                    .focused($modelButtonFocused).help(label)
                    .accessibilityLabel(tr("Модель", "Model") + " · " + label)
            }
        }
    }

    private var composerToolbar: some View {
        Group {
            if isChatLayout {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        composerMode
                        composerModels
                        composerActions
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            composerMode
                            composerActions
                        }
                        composerModels
                    }
                }
            } else {
                HStack(spacing: 8) {
                    composerMode
                    Picker(tr("Генератор", "Generator"), selection: engineSelection) {
                        Text("Google").tag(Engine.gemini)
                        Text("OpenAI").tag(Engine.codex)
                    }.labelsHidden().disabled(runner.working)
                    Spacer()
                    webMenu
                    Button { showConnectionSettings = true } label: { Image(systemName: "key") }.disabled(runner.working)
                }
            }
        }
        .font(.system(size: 13, weight: .regular))
        .controlSize(.regular)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var engineRoutingPicker: some View {
        Picker(tr("Движок", "Engine"), selection: routingEngineSelection) {
            ForEach(Engine.allCases.filter{$0 != .router}, id: \.self) { Text($0 == .compatible ? tr("Сторонние API","External APIs") : $0.rawValue).tag($0.rawValue) }
        }.pickerStyle(.menu).tint(.primary).disabled(editorDirty || runner.working)
    }

    private var imageCanvas: some View {
        VStack(spacing: 12) {
            if let url = runner.generatedImage, let bitmap = NSImage(contentsOf: url) {
                Image(nsImage: bitmap).resizable().scaledToFit()
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Label(url.lastPathComponent, systemImage: "folder")
                }
            } else if runner.working {
                Text(runner.status)
            } else {
                Text(tr("Что нарисуем?", "What should we draw?")).font(.system(size: 26, weight: .semibold))
                Text(tr("Опишите картинку или добавьте образец.", "Describe an image or attach a reference.")).foregroundStyle(.secondary)
                if !runner.response.isEmpty { Text(runner.response).textSelection(.enabled) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).layoutPriority(-1)
    }

    private var workspace: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 24, height: 24)
                    Text("Chernushka").font(.system(size: 20, weight: .semibold))
                    Text(AppVersion.display).font(.caption.weight(.medium)).foregroundStyle(.secondary).help(AppVersion.full)
                Spacer()
                Button { paletteOpen = true } label: {
                    Label(tr("Команды  ⌘K", "Commands  ⌘K"), systemImage: "command")
                }.keyboardShortcut("k")
                Menu {
                    Button(tr("Новое окно", "New window")) { openWindow(id: "agent") }
                    Button(tr("История", "History")) { showRunHistory = true }.disabled(editorDirty)
                    Button(tr("Проверить обновления…", "Check for updates…")) { showUpdates = true }.disabled(runner.working)
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel(tr("Команды окна", "Window commands"))
                    .fixedSize()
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
            .background(.secondary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
            .padding(.top, 12)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if runner.working {
                    ProgressView().controlSize(.small).accessibilityLabel(tr("Выполняется запрос", "Running request"))
                }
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
                if (!showProjectEditor || imageMode) && ((isChatLayout && showIDEProjects) || showIDESettings) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                    if isChatLayout && showIDEProjects {
                        Group {
                            VStack(alignment: .leading, spacing: 8) {
                                Menu(tr("Проекты", "Projects")) {
                                    Button(tr("Открыть папку…", "Open folder…")) { chooseFolder() }
                                    let paths=projectFolders
                                    let chats=paths.filter { $0.contains("/Codex/") && URL(fileURLWithPath:$0).lastPathComponent.hasPrefix("new-chat") }
                                    projectChoices(paths.filter { !chats.contains($0) })
                                    if !chats.isEmpty {
                                        Menu("Codex (\(chats.count))") { projectChoices(chats.sorted(by: >)) }
                                    }
                                    if !folder.isEmpty {
                                        Divider()
                                        let pinned=paths.contains(SavedSession.workspace(folder))
                                        Button(pinned ? tr("Убрать из проектов","Remove from projects") : tr("Добавить текущую папку","Add current folder")) { registerProject(folder,remove:pinned) }
                                    }
                                }.disabled(editorDirty || runner.working)
                                Picker("",selection:$browsingImports) {
                                    Text(tr("В проекте","Project")).tag(false)
                                    Text(tr("Импорт","Imported")).tag(true)
                                }.pickerStyle(.segmented).labelsHidden()
                                if browsingImports {
                                    Toggle(tr("Показать тестовые чаты","Show test chats"),isOn:$includeTests)
                                }
                                if !folder.isEmpty {
                                    Text(URL(fileURLWithPath: folder).lastPathComponent)
                                        .font(.system(size: 16, weight: .semibold)).lineLimit(1).help(folder)
                                }
                                Button { performAction(.newChat) } label: {
                                    Label(tr("Новый чат", "New chat"), systemImage: "square.and.pencil")
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                                }.buttonStyle(.plain)
                                Divider().padding(.vertical, 4)
                                HStack {
                                    Text(browsingImports ? tr("Импортированные чаты","Imported chats") : tr("Недавние", "Recent")).foregroundStyle(.secondary).font(.caption)
                                    Spacer()
                                    Button { Task { await loadImportedConversations() } } label: { Image(systemName:"arrow.clockwise") }
                                        .buttonStyle(.plain).help(tr("Импортировать переписки", "Import conversations"))
                                }
                                TextField(tr("Найти диалог", "Find a conversation"), text: $sidebarFilter)
                                    .textFieldStyle(.roundedBorder)
                                if filteredSessions.isEmpty {
                                    Text(tr("Нет диалогов", "No conversations")).font(.caption).foregroundStyle(.secondary)
                                }
                                if !hiddenIDEConversations.isEmpty {
                                    Button(tr("Вернуть скрытые", "Restore hidden")) { hiddenIDEConversationData = Data() }
                                }
                                sessionGroups
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
                        }
                    }
                    if showIDESettings {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 9) {
                            if imageMode {
                                Picker(tr("Генератор", "Generator"), selection: engineSelection) {
                                    Text("Google").tag(Engine.gemini)
                                    Text("OpenAI").tag(Engine.codex)
                                }.pickerStyle(.menu).tint(.primary)
                            } else {
                                engineRoutingPicker
                                DisclosureGroup(tr("Управление Mac", "Mac controls")) { macAXControls }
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
                            if !imageMode && engine != .compatible {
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
                                if engine != .deepseek && !reasoningEfforts.isEmpty {
                                Picker(tr("Уровень размышлений", "Thinking level"), selection: Binding(
                                    get: { reasoningEfforts.contains(effort) ? effort : "" },
                                    set: { effort = $0 }
                                )) {
                                    Text(tr("По умолчанию", "Default")).tag("")
                                    ForEach(reasoningEfforts, id: \.self) {
                                        Text(reasoningEffortLabel($0)).tag($0)
                                    }
                                }
                                }
                            }
                            }
                            if !imageMode && (engine == .codex) {
                                if engine == .codex { Button(tr("Подтверждения Codex", "Codex approvals")) { showFallbackSettings = true } }
                            }
                            Toggle(tr("Ограничить время задачи", "Limit task time"), isOn: $limitTime)
                            if limitTime {
                                Stepper(tr("Лимит: \(timeout) с", "Limit: \(timeout)s"), value: $timeout, in: 30...900, step: 30)
                            }
                        }.padding(5)
                    } label: { section(tr("Запуск", "Run settings"), icon: "slider.horizontal.3") }
                    if !imageMode && engine != .compatible && engine != .deepseek { accessControls }
                    }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
                    .disabled(runner.working)
                }.frame(width: showIDESettings ? 320 : 240)
                .padding(8)
                .background(.secondary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
                }

                VStack(alignment: .leading, spacing: 10) {
                    if isChatLayout {
                        conversationTools
                        if searching {
                            HStack {
                                TextField(tr("Поиск в диалоге", "Search chat"), text: $searchText).focused($searchFocus)
                                Text(String(matchingTurns.count)).foregroundStyle(.secondary)
                                Button(tr("Закрыть", "Close")) { searching = false; searchText = "" }.keyboardShortcut(.cancelAction)
                            }
                        }
                        chatCanvas.layoutPriority(-1)
                    } else {
                        HStack {
                            Button { chooseFolder() } label: { Label(URL(fileURLWithPath: folder).lastPathComponent, systemImage: "folder") }.disabled(runner.working)
                            Spacer()
                            Button { showIDESettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                        }.buttonStyle(.borderless)
                        imageCanvas
                    }
                    composerToolbar
                    if isChatLayout {
                        HStack(spacing: 8) {
                            Button { chooseFolder() } label: {
                                Label(folder.isEmpty ? tr("Открыть проект", "Open project") : URL(fileURLWithPath: folder).lastPathComponent, systemImage: "folder")
                                    .lineLimit(1).truncationMode(.middle)
                            }.help(folder).disabled(runner.working || editorDirty)
                            Spacer()
                            if engine == .compatible { Button(activeAPI?.title ?? (AppsGateway.valid(apiBase) ? "Gateway" : tr("Подключение", "Connection"))) { showConnectionSettings = true }.disabled(runner.working) } else { Label(mode == "plan" ? tr("Только чтение", "Read only") :
                                (claudeAccess ? effectiveAccess == .full : allFoldersEnabled && engine != .deepseek) ? tr("Все папки", "All folders") : tr("Правки в проекте", "Project edits"),
                                  systemImage: mode == "plan" ? "eye" : "pencil")
                                .foregroundStyle(.secondary) }
                        }.font(.system(size: 12, weight: .regular)).buttonStyle(.borderless)
                    } else if !imageMode { projectAccessSummary }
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
                    if !imageMode && profile == .build {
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
                    if editedPrompt != nil {
                        Text(tr("Будет отправлен изменённый текст. «Повторить» использует предыдущую отправку.",
                                "The edited text will be sent. Repeat uses the previous submission."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button { showVoiceInput=true } label: { Image(systemName:"mic.fill") }
                            .keyboardShortcut("d",modifiers:[.command,.shift])
                            .help(tr("Голосовой ввод · ⇧⌘D","Voice input · ⇧⌘D"))
                            .disabled(runner.working || editedPrompt != nil)
                            .sheet(isPresented:$showVoiceInput) {
                                VoiceInput { phrase in
                                    request += (request.isEmpty ? "" : " ") + phrase
                                }
                            }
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
                                if !imageMode && (runner.working) {
                                    currentPrompt = outgoing
                                    request = ""
                                    editedPrompt = nil
                                }
                            } label: { Label(tr("Запустить ⌘↵", "Run ⌘↵"), systemImage: "play.fill") }
                                .keyboardShortcut(.return, modifiers: .command)
                                .buttonStyle(.borderedProminent)
                                .disabled((imageMode && imageProvider == nil) || !canUseConnection || (!imageMode && loadingConversation) || !hasTask || folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
            }
        }.font(.system(size: 14)).padding(18).frame(minWidth: 860, minHeight: 690, alignment: .topLeading)
            .background(workspaceAppearance == "mono" ? Color(white:0.095) : Color.clear)
            .background(WindowCloseObserver { runner.stop() })
            .tint(accent)
    }

    var body: some View {
        workspace
            .environment(\.colorScheme, ["dark","mono"].contains(workspaceAppearance) ? .dark : workspaceAppearance == "light" ? .light : systemColorScheme)
            .preferredColorScheme(["dark","mono"].contains(workspaceAppearance) ? .dark : workspaceAppearance == "light" ? .light : nil)
            .task(id: isChatLayout ? "\(folder)|\(codexExecutable ?? "")" : "") {
                if isChatLayout { await loadImportedConversations() }
            }
        .task(id: apiBase + "\n" + apiKey) {
            gatewayModels = []
            gatewayNotice = ""
            guard AppsGateway.valid(apiBase), apiKey.count >= 32 else { return }
            do {
                try await Task.sleep(nanoseconds: 800_000_000)
                let (ids,warnings) = try await AppsGateway.list(apiBase,key:apiKey)
                guard !Task.isCancelled else { return }
                gatewayModels = Array(Set(ids)).sorted()
                if !ids.contains(gatewayModel), let first = gatewayModels.first(where: { LocalRouting.gatewayQuality($0) == .economical }) ?? gatewayModels.first {
                    gatewayModel = first
                }
                gatewayNotice = ids.isEmpty ? tr("Нет разрешённых моделей", "No allowed models") : tr("Моделей: ", "Models: ") + String(ids.count) + " " + warnings.joined(separator:", ")
            } catch {
                if !Task.isCancelled {
                    gatewayNotice = APIProblem.describe(error)
                }
            }
        }
            .task(id: isChatLayout) { if isChatLayout { await refreshUnifiedModels() } }
            .onChange(of: isConnected(.gemini)) { connected in
                if connected && (isChatLayout) { refreshGeminiRoutingCatalog() }
            }
            .task(id: imageMode && engine == .gemini && !googleImageKey.isEmpty) {
                await refreshGoogleImageCatalog()
            }
            .sheet(isPresented: $paletteOpen, onDismiss: {
                if let action = queuedAction {
                    queuedAction = nil
                    performAction(action)
                }
            }) {
                WorkspacePalette(actions: availableActions) { action in
                    queuedAction = action
                    paletteOpen = false
                }
            }
            .sheet(isPresented: $changesOpen) { ChangesPanel(folder: folder) }
            .alert(tr("Предпросмотр Авто", "Auto preview"), isPresented: Binding(get: { routeNote != nil }, set: { if !$0 { routeNote = nil } })) {
                Button("OK") { routeNote = nil }
            } message: { Text(routeNote ?? "") }
            .sheet(isPresented:$showAgentAccess) { agentAccessSheet }
            .sheet(isPresented: $showFallbackSettings) { fallbackSettings }
            .sheet(isPresented: $showUnifiedModels, onDismiss: {
                Task { @MainActor in
                    await Task.yield()
                    modelButtonFocused = true
                }
            }) { unifiedModelPicker }
            .onChange(of: folder) { _ in gatewayFiles = false; directFiles = true; apiWeb = false }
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
                if conversationWorkspace != SavedSession.workspace(value) {
                    cancelConversationLoad()
                    transferredTurns = []
                    importedTurns = []
                    conversationID = nil
                    conversationTitle = nil
                    conversationWorkspace = nil
                }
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
                RunHistoryView(store: history, readingOnly: runner.working, open: { openHistory($0) },
                               canBrowseCodex: !runner.working && codexExecutable != nil) {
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
                    Text(tr("Продолжить разговор по ID", "Resume conversation by ID")).font(.system(size: 16, weight: .semibold))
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
            .onChange(of: teamEnabled) { enabled in
                repeatLast=nil
                if enabled {
                    teamLeader=unifiedModels.first{$0.key==activeLeaderKey && !$0.id.isEmpty}?.key
                    showTeam=true
                } else {showTeam=false;teamRoute="off";helperKeys=[];teamLeader=nil}
            }
            .onChange(of: helperKeys) { _ in repeatLast=nil;teamRoute="off" }
            .onChange(of: teamRoute) { _ in repeatLast=nil }
            .onChange(of: engineContext) { _ in
                if imageMode || (teamEnabled && activeLeaderKey != teamLeader) {teamEnabled=false}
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
                if pendingImported == nil && pendingCodexSession == nil { preserveConversation() }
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
                    Text(tr("Связка ключей · ", "Keychain · ") + engine.rawValue).font(.system(size: 16, weight: .semibold))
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
                    Text(tr("Команды Antigravity", "Antigravity commands")).font(.system(size: 16, weight: .semibold))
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
            .onChange(of: profile) { _ in
                repeatLast=nil
                scope=""
                editedPrompt = nil
            }

            .sheet(item: $preview) { snapshot in
                VStack(alignment: .leading, spacing: 12) {
                    Text(editingTemplate ? tr("Шаблон режима", "Mode template") : tr("Текст для отправки", "Text to send")).font(.system(size: 16, weight: .semibold))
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
        if dialog.runModal() == .OK, let url = dialog.url {
            registerProject(url.path)
            browsingImports=false
            guard SavedSession.workspace(folder) != SavedSession.workspace(url.path) else {return}
            folder = url.path
            sidebarFilter = ""
            scope = ""
            editedPrompt = nil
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
enum ChernushkaEntry {
    static func main() {
        let args=CommandLine.arguments
        if args == [args[0],"--version"] {print(AppVersion.title);return}
        if args.count==3 && ["--team-mcp","--team-build"].contains(args[1]) && ["teamo","cli"].contains(args[2]) {
            TeamBridge.serve(args[2],build:args[1]=="--team-build");return
        }
        if args.count==2 && args[1]=="--check-team-teamo" {
            do {try TeamBridge.check()} catch {print("Team check failed");exit(1)}
            return
        }
        if args.count==4 && args[1]=="--check-history" {
            let turns=RolloutHistory.read(id:args[2],workspace:SavedSession.workspace(args[3]))?.turns ?? []
            print("Loaded \(turns.count) rows, \(turns.filter{!$0.response.isEmpty}.count) answers")
            exit(turns.isEmpty ? 1 : 0)
        }
        // ConnectionStore creates connections.json even for a new profile.
        DeepSeekTransport.bootstrap(defaults: .standard, directory: AppFiles.directory)
        AgentDesk.main()
    }
}

struct AgentDesk: App {
    init() {
        // Diagnostic for a signed installation. Never open a window or run a model turn.
        if CommandLine.arguments.dropFirst().first == "--check-macax" {
            guard Engine.useMacAX else { print("MacAX disabled"); exit(2) }
            let paths = UserDefaults.standard.data(forKey: "customCLIPaths")
                .flatMap { try? JSONDecoder().decode([String:String].self, from: $0) }
            let preferred = ((paths?[Engine.codex.rawValue] ?? "") as NSString).expandingTildeInPath
            guard let executable = Engine.codex.resolve(preferred),
                  (try? CodexConnection.checkMacAX(executable: executable)) == true else {
                print("MacAX unavailable"); exit(1)
            }
            print("MacAX via Codex · Accessibility OK")
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup(AppVersion.title, id: "agent") { Panel() }.defaultSize(width: 1140, height: 820)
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
