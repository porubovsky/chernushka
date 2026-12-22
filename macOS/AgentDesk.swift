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
        pendingPytestOffer = nil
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

    private func routingPrice(_ provider: Engine, model: String) -> Double? {

        return LocalRouting.referenceCost(provider: provider, id: model)
    }

    private enum RouteDecision { case currentRequest, withContext, keepCurrent }

    private func confirmAutoRoute(_ provider: Engine, model: String, simple: Bool, canShare: Bool,
                                  current: String, restoreTask: Bool = false, repeatedFailure: Bool = false) -> RouteDecision? {
        if provider != .compatible && current.hasPrefix(provider.rawValue + " · ") { return canShare ? .withContext : .currentRequest }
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
        let lastScope=chatTurns.last?.connectionID
        let previous=connections.available.first{$0.scope==lastScope}
        if route.0 == .compatible && lastScope != nil && previous == nil && lastScope != AppsGateway.scope(apiBase,token:apiKey) {
            runner.status="Подключение прошлого диалога недоступно";return
        }
        let choice = UnifiedModel(provider: route.0, name: route.1, id: route.1,connectionID:previous?.id)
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
                        routingID: UUID? = nil, taskState: LocalRouting.TaskState? = nil, escalation: Bool = false, taskResume: TaskResume? = nil, pytestOffer: PytestOffer? = nil, previewOnly: Bool = false) {
        if let prompt, prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        if previewOnly && (imageMode || scopedRetry || routed != nil || prompt == nil) { return }
        if !imageMode, prompt != nil, loadingConversation { return }
        if !imageMode, !scopedRetry, automaticModel || previewOnly, routed == nil, let prompt {
            if let path=codexExecutable, enabled(.codex,true), codexCatalog == nil, checkedCodexPath != path {
                guard !checkingSubscription else {return}
                checkingSubscription=true
                let source=conversationID, workspace=folder
                runner.status=tr("Проверяю подписку Codex…","Checking Codex subscription…")
                Task { @MainActor in
                    await refreshUnifiedModels()
                    checkingSubscription=false
                    guard source==conversationID, workspace==folder, !runner.working, !imageMode,
                          automaticModel || previewOnly, checkedCodexPath==path else {return}
                    launch(prompt,pytestOffer:pytestOffer,previewOnly:previewOnly)
                }
                return
            }
            let task = prompt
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
            let id: UUID? = previewOnly ? nil : UUID()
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
                if previewOnly { routeNote = tr("Недостаточно данных или нет подходящей модели.", "Insufficient information or no matching model."); return }
                runner.status = decision.reason == "task_not_found"
                    ? tr("Авто · в этой переписке нет сохранённой первой задачи.", "Auto · there is no saved first task in this conversation.")
                    : tr("Авто · что нужно исправить или сделать?", "Auto · what should I fix or do?")
                return
            }
            let previous = resume.flatMap { saved in Engine(rawValue: saved.route.engine).map { ($0, saved.route.model) } }
                ?? lastConversationRoute
            let blocked = previous.map { !LocalRouting.allowedInAuto($0.0, $0.1) } ?? false
            let current = previous.flatMap { route -> UnifiedModel? in
                if route.0 == .compatible,let scope=(target ?? turns.last)?.connectionID {
                    if let row=connections.available.first(where:{$0.scope==scope && $0.models.contains(route.1)}) {
                        guard !blocked, !LocalRouting.isCoding(task) || row.projectFiles,
                              row.protocol != "gateway" || LocalRouting.gatewayQuality(route.1) != nil else {return nil}
                        return .init(provider:.compatible,name:row.title+" · "+route.1,id:route.1,connectionID:row.id)
                    }
                    guard scope==AppsGateway.scope(apiBase,token:apiKey) else {return nil}
                }
                if let auth=route.0.authMode(for:(target ?? turns.last)?.connectionID) {
                    guard !blocked, !auth || (quotaUntil[route.0] ?? .distantPast)<=Date() else {return nil}
                    return unifiedModels.first{$0.provider==route.0 && $0.account==auth && $0.id==route.1}
                }
                guard !blocked, route.0 == .compatible || enabled(route.0,subscription(route.0)), route.0 != .compatible || (gatewayConnected && gatewayModels.contains(route.1) && LocalRouting.gatewayQuality(route.1) != nil), (quotaUntil[route.0] ?? .distantPast) <= Date(), isConnected(route.0), route.0 != .gemini || !LocalRouting.retiredGeminiModel(route.1) else { return nil }
                let id = route.0 == .codex && codexCLIAccount ? LocalRouting.codexModel(route.1, account: true, automatic: true, available: Set(codexModels.map(\.id))) : route.1
                return .init(provider: route.0, name: id, id: id, account:route.0.supportsAccount ? subscription(route.0):nil)
            }
            if resume != nil && current == nil && !blocked {
                RoutingLog.write(id, "restore_unavailable")
                if previewOnly { routeNote = tr("Недостаточно данных или нет подходящей модели.", "Insufficient information or no matching model."); return }
                runner.status = tr("Авто · подключи провайдера первой задачи.", "Auto · reconnect the provider for the first task.")
                return
            }
            let repeatedTests = ["repeated_test_failure", "repeated_pytest_output"].contains(decision.reason)
            let failureEscalation = decision.reason == "reported_failure" || repeatedTests
            let quality: LocalRouting.Quality? = previous.flatMap { route in
                if route.0 == .codex && (current?.account ?? codexCLIAccount) { return LocalRouting.subscriptionQuality(route.1) ?? .standard }
                let label = route.0 == .gemini ? geminiCatalog.first { $0.selector == route.1 }?.label ?? "" : ""
                return LocalRouting.quality(provider: route.0, id: route.1, label: label)
            }
            let minimum = blocked ? (decision.escalates ? 1 : 0) : decision.keepsRoute && previous != nil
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
                                    escalating: decision.escalates, repeatedTests: repeatedTests, text: decision.keepsRoute ? "" : task)
            }
            if ranked == nil && failureEscalation {
                RoutingLog.write(id, "escalation_unavailable")
                if previewOnly { routeNote = tr("Недостаточно данных или нет подходящей модели.", "Insufficient information or no matching model."); return }
                runner.status = tr("Авто · нет доступной модели более высокого класса.", "Auto · no higher-tier model is available.")
                return
            }
            guard let candidate = ranked ?? (decision.escalates ? current : nil) else {
                let available = unifiedModels
                let empty = available.isEmpty
                let tools = !empty && LocalRouting.isCoding(task) && !available.contains { choice in
                    guard choice.provider == .compatible else { return true }
                    guard let id = choice.connectionID else { return gatewayFiles }
                    return connections.available.contains { $0.id == id && $0.projectFiles }
                }
                let reason = empty ? "no-connections" : tools ? "tools-unavailable":"no-matching-tier"
                RoutingLog.write(id, "no_candidate",["reason":reason])
                let info = empty ? "Авто · нет включённых подключений. Проверьте CLI, вход и ключи." : tools ? "Авто · включите инструменты проекта в подключении." : "Авто · нет модели подходящего класса."
                if previewOnly {routeNote=info} else {runner.status=info}
                return
            }
            if ranked == nil { RoutingLog.write(id, "escalation_unavailable") }
            if previewOnly {
                let reason: String
                if decision.keepsRoute && current != nil { reason = tr("Продолжение текущей задачи", "Continuing the active task") }
                else if decision.escalates { reason = tr("Запрошена более сильная модель", "A stronger model was requested") }
                else if kind == .complex { reason = tr("Сложная задача", "Complex task") }
                else if kind == .working { reason = tr("Работа с проектом", "Project task") }
                else { reason = tr("Простой запрос", "Simple request") }
                let name = candidate.id.isEmpty ? tr("По умолчанию", "Default") : candidate.id + (candidate.direct ? " · API" : "")
                routeNote = candidate.provider.rawValue + " · " + (candidate.account == nil ? name : candidate.label) + "\n" + reason
                return
            }
            let quick = !decision.keepsRoute && LocalRouting.isGreeting(task) &&
                LocalRouting.quality(provider: candidate.provider, id: candidate.id) == .economical
            let nativeContext = candidate.provider == engine && !selectedSessionID.isEmpty
            let canShare = nativeContext || !chatTurns.isEmpty || runner.completedEntry.map {
                !$0.isImage && !$0.response.isEmpty && SavedSession.workspace($0.folder) == SavedSession.workspace(folder)
            } == true
            var consent = !quick && !decision.resetsContext
            RoutingLog.write(id, "proposed", ["provider": candidate.provider.rawValue, "model": RoutingLog.model(candidate.id),
                                             "quickGreeting": quick])
            let targetScope = candidate.connectionID.flatMap { key in connections.available.first{$0.id==key}?.scope } ?? AppsGateway.scope(apiBase,token:apiKey)
            let previousScope=turns.last?.connectionID
            let continuingPaid = decision.keepsRoute && current?.source == candidate.source && previousScope != nil
            let paidSwitch = !continuingPaid && candidate.account != true && (quotaUntil.values.contains(where:{$0>Date()}) ||
                previousScope?.hasPrefix("cli-")==true)
            if paidSwitch && !confirmPaid(candidate) {return}
            let changedAPI = (candidate.provider == .compatible && previousScope != targetScope) ||
                (candidate.provider.authMode(for:previousScope).map{$0 != candidate.account} ?? false)
            if paidSwitch {consent=shareFallbackContext}
            if !paidSwitch, let current = lastConversationRoute,
               changedAPI || LocalRouting.routeChanged(from: current, to: candidate.provider, model: candidate.id) {
                guard let decision = confirmAutoRoute(candidate.provider, model: candidate.label,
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
            if candidate.provider == .compatible {selectedAPI=candidate.connectionID}
            let changingAuth = candidate.account.map{$0 != subscription(candidate.provider)} ?? false
            activate(candidate)
            if candidate.provider != engine || changingAuth {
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
        let apiID = routed == nil ? selectedAPI : routed?.connectionID
        let custom = engine == .compatible ? connections.available.first{$0.id==apiID} : nil
        if engine == .compatible && apiID != nil && custom == nil {runner.status="Подключение отключено";return}
        let selectedAutomatically = routed?.id
        let name = selectedAutomatically ?? model.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = engine
        if let auth=routed?.account, chosen.supportsAccount && auth != accountMode {
            runner.status=tr("Изменился способ входа. Повторите запрос.","Sign-in changed. Retry the request.")
            return
        }
        let oldScope=(taskResume?.route ?? chatTurns.last)?.connectionID
        let authChanged=chosen.supportsAccount && oldScope != nil && oldScope != chosen.nativeID(routed?.account ?? accountMode)
        let existingSession = chosen == .deepseek || authChanged ? nil : taskResume == nil
            ? (!selectedSessionID.isEmpty && chosen.supportsSessions && prompt != nil ? selectedSessionID : nil)
            : (taskResume?.route.engine == chosen.rawValue ? taskResume?.route.sessionID : nil)
        let protectedAuto = automaticModel && prompt != nil
        let selectedMode = quickGreeting || mode == "plan" ? "plan" : preservedMode ?? mode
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
        let manualCrew=useTeam && !helperKeys.isEmpty && !quickGreeting && !CodexTeam.soloOnly(prompt ?? "")
        let coordinator = useTeam && helperKeys.isEmpty && chosen == .codex && account
            ? CodexTeam(codexModels.map(\.id),leader:leader?.id) : nil
        let team = quickGreeting || CodexTeam.soloOnly(prompt ?? "") ? nil : coordinator
        var route = team == nil ? "off" : teamRoute
        if route=="teamo" {
            let ids=TeamBridge.teamoRow()?.models ?? []
            if TeamBridge.model(ids,claude:true)==nil || TeamBridge.model(ids,claude:false)==nil {route="off"}
        }
        let externalRoute=route
        let selectedEffort = team == nil && selectedAutomatically == nil && chosen != .gemini && reasoningEfforts.contains(effort) ? effort : ""
        let selectedModel = leader?.id ?? (chosen == .compatible && custom == nil && AppsGateway.valid(apiBase) ? (selectedAutomatically ?? gatewayModel) : chosen == .deepseek && name.isEmpty ? "deepseek-flash" : chosen == .gemini ? ModelChoice.resolve(name, effort: selectedAutomatically == nil ? effort : "",
                                                                   in: geminiCatalog)
            : chosen == .codex ? LocalRouting.codexModel(name, account: account, automatic: protectedAuto,
                                                        available: Set(codexModels.map(\.id))) : name)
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
                let priorTurns = resumedID == nil && shareContext && chosen != .compatible ? recentTurns : []
                guard (!allowAll || allowAllCommands), (!allFolders || allFoldersEnabled),
                      (!outsideSandbox || outsideSandboxEnabled),
                      (!useCommands || allowAll || activeCommands == commands) else {
                    RoutingLog.write(id, "permissions_changed")
                    runner.status = tr("Доступ агента изменился. Запусти задачу с текущими настройками.", "Agent access has changed. Run the task with the current settings.")
                    return
                }
                let ordinary = prompt.map { original in
                    if quickGreeting {
                        return original + tr("\n\nОтветь кратко, без инструментов.", "\n\nReply briefly without using tools.")
                    }
                    return ConversationHandoff.prompt(original, turns: priorTurns,
                        originalTask: (escalation || taskResume != nil) && shareContext && resumedID == nil ? taskState?.anchor : nil)
                }
                let deliver: (String,Int?)->Void = { brief,limit in
                    let outgoing = ordinary.map { (team?.request($0,plan:selectedMode=="plan",route:externalRoute) ?? $0) + brief }
                    if chosen == .codex, approval == .manual, let outgoing {
                        let quote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                        var args = [executable] + Engine.codexOptions(plan:selectedMode == "plan") + ["--cd", workingFolder, "--sandbox", selectedMode == "plan" ? "read-only" : "workspace-write"] + approval.options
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
                        pendingPytestOffer = nil
                        ensureConversation(prompt: prompt)
                        if resumedID == nil { preserveConversation() }
                    }
                    sentModel = selectedModel
                    runningRoutingID = id
                    gatewayPrompt = !retryingSubscription && chosen == .gemini && !account && !scopedRetry && gatewayRetry && gatewayReady && (!protectedAuto || automaticQuotaRetry) ? prompt : nil
                    fallbackRequest = !retryingSubscription && protectedAuto && (account || chosen == .gemini) && !scopedRetry && taskState != nil ? prompt : nil
                    retryingSubscription=false
                    runningTaskState = taskState
                    RoutingLog.write(id, "launch", ["provider": chosen.rawValue, "model": RoutingLog.model(selectedModel),
                                                   "connection": account ? "account" : "api_key",
                                                   "context": resumedID != nil ? "native_session" : priorTurns.isEmpty ? "none" : "excerpt",
                                                   "excerptTurns": min((escalation || taskResume != nil) && taskState != nil ? 2 : 5, priorTurns.count)])
                    if chosen == .deepseek, !deepSeekUsesClaude, let outgoing {
                        let tools = routed?.direct == true || LocalRouting.directText(outgoing) ? nil :
                            DeepSeekTools(folder: workingFolder, writable: selectedMode != "plan", review: Self.reviewDeepSeek)

                        runner.chat(base: "", key: keys[chosen] ?? Engine.inherited[chosen.keyName] ?? "", model: selectedModel,
                                    prompt: outgoing, original: prompt ?? outgoing, folder: workingFolder, timeout: limit, directDeepSeek: true, tools: tools, desktop: selectedMode != "plan")
                        return
                    }
                    if chosen == .compatible, let outgoing {
                        if let custom {
                            guard connections.available.contains(where:{$0==custom}) else {runner.status="Проверьте подключение";return}
                            let prior = shareContext ? apiContext(scope:custom.scope,model:selectedModel,destination:custom.title+" · "+(URL(string:custom.baseURL)?.host ?? "")) : []
                            let project = custom.projectFiles && !workingFolder.isEmpty ? DeepSeekTools(folder:workingFolder,writable:selectedMode != "plan",review:Self.reviewDeepSeek):nil
                            runner.chat(base:custom.endpoint,key:connections.key(custom),model:selectedModel,prompt:(prompt ?? outgoing)+brief,original:prompt ?? outgoing,folder:workingFolder,timeout:limit,connection:custom,prior:prior,scope:custom.scope,tools:project,desktop:selectedMode != "plan")
                        } else if AppsGateway.valid(apiBase) {
                            startGateway(prompt ?? outgoing, id:selectedModel, writable:selectedMode != "plan",share:shareContext,brief:brief,budget:limit)
                        } else {
                            let scope=AppsGateway.scope(apiBase,token:apiKey)
                            let prior=shareContext ? apiContext(scope:scope,model:selectedModel,destination:URL(string:apiBase)?.host ?? "API"):[]
                            runner.chat(base:apiBase,key:apiKey,model:selectedModel,prompt:(prompt ?? outgoing)+brief,original:prompt ?? outgoing,folder:workingFolder,timeout:limit,prior:prior,scope:scope,tools:gatewayFiles && !workingFolder.isEmpty ? DeepSeekTools(folder:workingFolder,writable:selectedMode != "plan",review:Self.reviewDeepSeek) : nil,desktop:selectedMode != "plan")
                        }
                        return
                    }
                    runner.start(engine: chosen, path: executable, folder: prompt == nil ? "" : workingFolder,
                                 key: account ? "" : (keys[chosen] ?? Engine.inherited[chosen.keyName] ?? ""),
                                 model: selectedModel, effort: selectedEffort, mode: selectedMode, timeout: limit,
                                 prompt: outgoing, commands: commands, allFolders: allFolders,
                                 outsideSandbox: outsideSandbox, sessionID: resumedID, account: account, allowWeb: !quickGreeting && allowAgentWeb, historyPrompt: prompt, approval: approval, team:team != nil,externalRoute:externalRoute)
                    if !runner.working {
                        RoutingLog.write(id, "launch_failed")
                        runningRoutingID = nil
                    }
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

    @State private var apiBase = UserDefaults.standard.string(forKey: "AppsScriptGatewayURL") ?? ""
    @ObservedObject private var connections=ConnectionStore.shared
    @AppStorage("selectedAPIConnection") private var selectedAPI:String?
    @State private var showProviders=false
    @AppStorage("deepSeekMaxTokens") private var deepSeekMaxTokens=16384
    private static let deepSeekTransportMigration: String = {
        let defaults = UserDefaults.standard
        let files = FileManager.default
        let profile = defaults.object(forKey: "agentEngine") != nil || defaults.object(forKey: "selectedEngine") != nil
            || defaults.object(forKey: "folder") != nil
            || files.fileExists(atPath: AppFiles.directory.appendingPathComponent("connections.json").path)
            || files.fileExists(atPath: AppFiles.directory.appendingPathComponent("history.json").path)
        return DeepSeekTransport.migrate(defaults: defaults, profileExists: profile)
    }()
    private var deepSeekUsesClaude: Bool {
        _ = Self.deepSeekTransportMigration
        return DeepSeekTransport.usesClaude(UserDefaults.standard.string(forKey: DeepSeekTransport.key))
    }
    private func setDeepSeekUsesClaude(_ value: Bool) {
        _ = Self.deepSeekTransportMigration
        UserDefaults.standard.set(value ? DeepSeekTransport.claude : DeepSeekTransport.api, forKey: DeepSeekTransport.key)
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
        guard recent.isEmpty, !automaticModel else {return recent}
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
                    timeout:budget ?? (limitTime ? timeout : nil),prior:prior,scope:scope,tools:project,desktop:writable)
    }
    private var automaticModel: Bool { false }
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
    @State private var runningRoutingID: UUID?
    @State private var runningTaskState: LocalRouting.TaskState?
    @State private var pendingPytestOffer: PytestOffer?
    @State private var conversationID: UUID?
    @State private var conversationWorkspace: String?
    @State private var conversationTitle: String?
    @State private var runningConversationID: UUID?
    private var routingSecrets: [String] { [apiKey] + connections.available.map{connections.key($0)} + Array(keys.values) + Engine.allCases.compactMap { Engine.inherited[$0.keyName] } }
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
    private var projectFolders: [String] {
        let configured = UserDefaults.standard.dictionary(forKey: "engineProjectFolders")?.values.compactMap { $0 as? String } ?? []
        let known = savedSessions.map(\.folder) + history.entries.map(\.folder) + configured + importedConversations.map(\.folder)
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
    @AppStorage("fallbackProviderList") private var fallbackProviderList = ""
    @AppStorage("shareFallbackContext") private var shareFallbackContext = false
    @State private var pendingAutoRun: (prompt: String, model: UnifiedModel, mode: String, consent: Bool, quick: Bool, routingID: UUID?, taskState: LocalRouting.TaskState?, escalation: Bool, taskResume: TaskResume?)?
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
    private func confirmPaid(_ choice:UnifiedModel)->Bool {
        let alert=NSAlert()
        alert.messageText=tr("Перейти на платный API?", "Switch to a paid API?")
        alert.informativeText=choice.provider.rawValue+" · "+choice.label
        alert.addButton(withTitle:tr("Отмена","Cancel"))
        alert.addButton(withTitle:tr("Продолжить","Continue"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    private var unifiedModels: [UnifiedModel] {
        var seen = Set<String>()
        let external = connections.available.flatMap { row in
            row.models.map { UnifiedModel(provider:.compatible,name:row.title+" · "+$0,id:$0,connectionID:row.id) }
        }
        let native = Engine.allCases.filter { $0 != .router }.flatMap { provider -> [UnifiedModel] in
            if provider == .compatible && !isConnected(provider) {return []}
            if provider != .compatible && provider != .deepseek && provider.resolve(cliPaths[provider.rawValue] ?? "") == nil { return [] }
            if provider == .deepseek && deepSeekUsesClaude && provider.resolve(cliPaths[provider.rawValue] ?? "") == nil { return [] }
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
    @AppStorage("directShortText") private var directShortText = false
    @AppStorage("preferGemini") private var preferGemini = false
    @State private var quotaUntil: [Engine: Date] = [:]
    @AppStorage("automaticQuotaRetry") private var automaticQuotaRetry = true
    @State private var fallbackRequest: String?
    @State private var retryingSubscription=false

    private func subscription(_ provider: Engine) -> Bool {
        switch provider {
        case .codex: return codexCLIAccount
        case .gemini: return antigravityCLIAccount ?? legacyCLIAccount
        case .claude: return claudeCLIAccount ?? legacyCLIAccount
        default: return false
        }
    }

    private func localModel(for kind: LocalRouting.TaskClass, routingID: UUID?, minimumQuality: Int,
                            escalating: Bool, repeatedTests: Bool, reserve: Bool = false, text: String = "") -> UnifiedModel? {
        var excluded: [String: Int] = [:]
        var rejected: [[String: Any]] = []
        let catalog = geminiCatalog
        let visual = preferGemini || LocalRouting.prefersGemini(text)
        let short = !escalating && kind == .simple && minimumQuality == 0 && LocalRouting.directText(text)
        let choices = unifiedModels.compactMap { choice -> (UnifiedModel, LocalRouting.Quality, Double?)? in
            if !LocalRouting.allowedInAuto(choice.provider, choice.id) { return nil }
            let custom=connections.available.first{$0.id==choice.connectionID}
            if let custom {
                if LocalRouting.isCoding(text) && !custom.projectFiles {excluded["tools",default:0]+=1;return nil}
                if custom.protocol=="gateway" && LocalRouting.gatewayQuality(choice.id)==nil {return nil}
            } else if choice.provider == .compatible {
                guard gatewayConnected, gatewayModels.contains(choice.id), LocalRouting.gatewayQuality(choice.id) != nil else { return nil }
                if LocalRouting.isCoding(text) && !gatewayFiles { excluded["tools",default:0]+=1;return nil }
            }
            if (choice.account ?? subscription(choice.provider)) && (quotaUntil[choice.provider] ?? .distantPast) > Date() { return nil }
            if reserve && choice.account != true && !fallbackProviders.isEmpty && !fallbackProviders.contains(choice.provider.rawValue) { return nil }
            if choice.provider == .codex && choice.account == true {
                if let quality = LocalRouting.subscriptionQuality(choice.id), quality.rawValue >= minimumQuality,
                   kind != .complex || quality != .economical { return (choice, quality, nil) }
                if codexModels.contains(where: { LocalRouting.subscriptionQuality($0.id) != nil }) { return nil }
                if choice.id.isEmpty && minimumQuality <= LocalRouting.Quality.standard.rawValue { return (choice, .standard, nil) }
                excluded[choice.id.isEmpty ? "below_escalation_tier" : "codex_account_uses_default", default: 0] += 1
                return nil
            }
            let id = choice.provider == .gemini ? ModelChoice.resolve(choice.id, effort: "", in: geminiCatalog) : choice.id
            let paired = choice.provider == .gemini && LocalRouting.gatewayMatch(id,catalog:gatewayModels) != nil
            let known=(paired ? LocalRouting.gatewayQuality(id) : nil) ?? LocalRouting.quality(provider:choice.provider,id:id,label:choice.name)
            guard known != nil || Connection.textModel(id) else {excluded["not-text",default:0]+=1;return nil}
            let quality = known ?? Connection.tier(id,custom?.tierOverride)
            if choice.provider == .gemini, let variant = catalog.first(where: { $0.selector == id }), !variant.effort.isEmpty,
               id != ModelChoice.resolve(variant.name, effort: quality == .economical ? "low" : "medium", in: catalog) {
                return nil
            }
            let price = custom == nil ? routingPrice(choice.provider, model: id) : custom?.rates?.reference
            if quality.rawValue < minimumQuality || (kind == .complex && quality == .economical) {
                let reason = quality.rawValue < minimumQuality ? "below_escalation_tier" : "economical_excluded_for_complex"
                rejected.append(["provider": choice.provider.rawValue, "model": RoutingLog.model(id),
                                 "reason": reason, "referenceUSD": price as Any? ?? NSNull()])
                return nil
            }
            return (UnifiedModel(provider: choice.provider, name: choice.name, id: id, account:choice.account,connectionID:choice.connectionID), quality, price)
        }.sorted { lhs, rhs in
            let left = lhs.0.account == true, right = rhs.0.account == true
            if left != right { return left }
            if !left && !escalating {
                let goal: LocalRouting.Quality = kind == .complex ? .premium : kind == .simple ? .economical : .standard
                func preferred(_ item: (UnifiedModel, LocalRouting.Quality, Double?)) -> Int {
                    guard item.0.provider == .compatible || item.0.provider == .gemini,
                          LocalRouting.gatewayQuality(item.0.id) == goal else { return 2 }
                    return item.0.provider == .gemini ? 0 : 1
                }
                if preferred(lhs) != preferred(rhs) { return preferred(lhs) < preferred(rhs) }
            }
            if short && directShortText {
                let x = lhs.0.provider == .deepseek && lhs.0.id == "deepseek-flash"
                let y = rhs.0.provider == .deepseek && rhs.0.id == "deepseek-flash"
                if x != y { return x }
            }
            if left {
                let a = LocalRouting.subscriptionRank(lhs.1, kind: kind, escalating: escalating)
                let b = LocalRouting.subscriptionRank(rhs.1, kind: kind, escalating: escalating)
                if a != b { return a < b }
                if visual && (lhs.0.provider == .gemini) != (rhs.0.provider == .gemini) { return lhs.0.provider == .gemini }
                let x = lhs.0.provider == .codex && !lhs.0.id.isEmpty
                let y = rhs.0.provider == .codex && !rhs.0.id.isEmpty
                if x != y { return x }
                if x { return lhs.0.id.compare(rhs.0.id, options: .numeric) == .orderedDescending }
            }
            return LocalRouting.prefers((lhs.0.provider, lhs.0.id, lhs.1), over: (rhs.0.provider, rhs.0.id, rhs.1),
                                 for: kind, current: engine, candidatePrice: lhs.2, otherPrice: rhs.2,
                                 escalating: escalating, repeatedTests: repeatedTests)
        }
        let ranked: [[String: Any]] = choices.map { choice, quality, price in
            ["provider": choice.provider.rawValue, "connectionID":choice.source,
             "reason":LocalRouting.quality(provider:choice.provider,id:choice.id,label:choice.name)==nil ? "unknown-model-fallback":"known-model",
             "model": RoutingLog.model(choice.id), "quality": String(describing: quality),
             "tier": LocalRouting.tier(for: kind, quality: quality, escalating: escalating), "referenceUSD": price as Any? ?? NSNull()]
        }
        RoutingLog.write(routingID, "ranking", ["ranked": ranked, "excluded": excluded, "rejected": rejected,
                                                "unavailableProviders": Engine.allCases.filter { !isConnected($0) }.map(\.rawValue),
                                                "currentProvider": engine.rawValue])
        guard var winner = choices.first?.0 else { return nil }
        winner.direct = short && winner.provider == .deepseek && winner.id == "deepseek-flash"
        return winner
    }

    private var fallbackProviders: Set<String> {
        Set(fallbackProviderList.split(separator: "|").map(String.init))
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
            alert.suppressionButton?.title = tr("Разрешить команды до конца задачи", "Allow commands for this task")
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
        let retryGateway = gatewayPrompt
        gatewayPrompt = nil
        let retryPrompt = fallbackRequest
        let retryTask = runningTaskState
        fallbackRequest = nil
        var entry = completed
        if let p=Engine(rawValue:entry.engine),p.supportsAccount,!entry.isImage {
            entry.connectionID=p.nativeID(subscription(p))
        }
        if entry.pytestRuns != nil || (!entry.response.isEmpty && (runner.finishedSession != nil || entry.status == tr("Завершено", "Done"))) {
            if let task = runningTaskState {
                let anchor = routingSecrets.filter { !$0.isEmpty }.reduce(task.anchor) { $0.replacingOccurrences(of: $1, with: "[redacted]") }
                entry.routingTask = .init(id: task.id, kind: task.kind, anchor: anchor, active: task.active, testFailure: task.testFailure)
            }
        }
        runningTaskState = nil
        if !entry.isImage { entry.conversationID = runningConversationID }
        runningConversationID = nil
        if !runner.activity.isEmpty && !entry.isImage {
            let recentIDs = Set(history.entries.prefix(19).map(\.id))
            recentActivity = recentActivity.filter { recentIDs.contains($0.key) }
            recentActivity[entry.id] = runner.activity
        }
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
        if runner.quotaBlocked || (runner.regionBlocked && accountMode), automaticModel, !entry.isImage, let prompt = retryPrompt,
           let task = retryTask, entry.conversationID == conversationID, entry.engine == engine.rawValue {
            quotaUntil[engine] = Date().addingTimeInterval(300)
            if automaticQuotaRetry, let next = localModel(for: task.kind, routingID: nil, minimumQuality: 0,
                    escalating: false, repeatedTests: false, reserve: true, text: prompt), next.provider != engine || next.account == false {
                guard next.account == true || (!runner.regionBlocked && confirmPaid(next)) else {currentPrompt="";return}
                retryingSubscription=true
                activate(next)
                if next.provider == .compatible {selectedAPI=next.connectionID}
                runner.status = (runner.regionBlocked ? tr("Gemini недоступен в регионе · ", "Gemini unavailable in region · ") : tr("Лимит исчерпан · ", "Quota reached · ")) + next.provider.rawValue
                pendingAutoRun = (prompt, next, mode, shareFallbackContext, false, UUID(), task, false, nil)
                switchAgentProvider(to: next.provider)
                return
            }
        }
        if let original = retryGateway, engine == .gemini, entry.engine == Engine.gemini.rawValue,
           entry.conversationID == conversationID, gatewayReady, gatewayRetry,
           runner.regionBlocked || runner.canRetryWithAnotherProvider {
            if automaticModel, let alternate = localModel(for: retryTask?.kind ?? .working, routingID:nil,
                    minimumQuality:0, escalating:false, repeatedTests:false, reserve:true, text:original),
               alternate.account == true, alternate.provider != .gemini {
                activate(alternate)
                pendingAutoRun = (original,alternate,mode,shareFallbackContext,false,UUID(),retryTask,false,nil)
                switchAgentProvider(to:alternate.provider)
                return
            }
            runningConversationID = conversationID
            runningTaskState = retryTask
            let matching = LocalRouting.gatewayMatch(entry.model,catalog:gatewayModels)
            let manual = gatewayModel.hasPrefix("gemini-") ? gatewayModel : "gemini-3.8-flash"
            let target = automaticModel
                ? (matching.flatMap { LocalRouting.gatewayQuality($0) == nil ? nil : $0 } ?? "gemini-3.8-flash")
                : (matching ?? manual)
            startGateway(original,id:target,writable:mode != "plan")
            return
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

    @State private var paletteOpen = false
    @State private var queuedAction: WorkspaceAction?
    @State private var sidebarFilter = ""
    private var filteredSessions: [SavedSession] {
        let term = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return projectSessionList.filter { term.isEmpty || $0.title.localizedCaseInsensitiveContains(term) || $0.engine.localizedCaseInsensitiveContains(term) }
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

    private var composerActions: some View {
        HStack(spacing: 8) {
            Picker(tr("Режим работы","Task mode"),selection:$profile) {
                ForEach(Profile.allCases,id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(width:124)
                .disabled(runner.working || loadingConversation)
                .help(tr("Plan — анализ без правок. Build — выполнение задачи с разрешёнными правками.", "Plan inspects without edits. Build can make permitted changes."))
            Menu {
                Button(tr("Шаблон…", "Template…")) { editingTemplate = true; preview = PromptPreview(content: activeTemplate) }
                if engine == .claude || engine == .router {
                    Toggle(tr("Веб", "Web"), isOn: $allowAgentWeb)
                }
                Button(tr("Подтверждения Codex", "Codex approvals")) { showFallbackSettings = true }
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
                                    ForEach(projectFolders, id: \.self) { path in
                                        Button(path) { folder = path; performAction(.newChat); sidebarFilter = "" }
                                    }
                                }.disabled(editorDirty)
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
                                    Text(tr("Недавние", "Recent")).foregroundStyle(.secondary).font(.caption)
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
                                ForEach(filteredSessions, id: \.projectKey) { session in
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
                            if !imageMode && (automaticModel || engine == .codex) {
                                Button(tr("Подтверждения Codex", "Codex approvals")) { showFallbackSettings = true }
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
                            if engine == .compatible && !automaticModel { Button(activeAPI?.title ?? (AppsGateway.valid(apiBase) ? "Gateway" : tr("Подключение", "Connection"))) { showConnectionSettings = true }.disabled(runner.working) } else { Label(mode == "plan" ? tr("Только чтение", "Read only") :
                                allFoldersEnabled && !automaticModel && engine != .deepseek ? tr("Все папки", "All folders") : tr("Правки в проекте", "Project edits"),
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
                                if !imageMode && (runner.working || pendingAutoRun != nil) {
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
            .task(id: isChatLayout || automaticModel) { if isChatLayout || automaticModel { await refreshUnifiedModels() } }
            .onChange(of: isConnected(.gemini)) { connected in
                if connected && (isChatLayout || automaticModel) { refreshGeminiRoutingCatalog() }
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
            .sheet(isPresented: $showFallbackSettings) { fallbackSettings }
            .sheet(isPresented: $showUnifiedModels, onDismiss: {
                Task { @MainActor in
                    await Task.yield()
                    modelButtonFocused = true
                }
            }) { unifiedModelPicker }
            .onChange(of: folder) { _ in gatewayFiles = false }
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
        if dialog.runModal() == .OK, let url = dialog.url,
           SavedSession.workspace(folder) != SavedSession.workspace(url.path) {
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
