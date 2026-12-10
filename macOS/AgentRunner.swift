import Combine
import Darwin
import Foundation

struct Usage: Decodable {
    var input_tokens: Int?
    var output_tokens: Int?
    var thinking_tokens: Int?
    var cache_read_tokens: Int?
    var total_tokens: Int?
    var cached_input_tokens: Int?
    var cache_read_input_tokens: Int?
    var cache_creation_input_tokens: Int?
}

private struct ModelTokenUsage: Decodable {
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadInputTokens: Int
    let cacheCreationInputTokens: Int
}

private enum RouterPricing {
    struct UsageBreakdown: Decodable {
        let modelUsage: [String: ModelTokenUsage]?
    }

    struct Catalog: Decodable {
        struct Model: Decodable {
            let id: String
            let pricing: [String: String]
        }
        let data: [Model]
    }

    static func estimate(_ usage: [String: ModelTokenUsage]) async -> Double? {
        guard !usage.isEmpty, usage.keys.allSatisfy({ $0.contains("/") && !$0.contains("~") }) else { return nil }
        let url = URL(string: "https://openrouter.ai/api/v1/models")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return nil }
        return total(for: usage, in: catalog)
    }

    static func total(for usage: [String: ModelTokenUsage], in catalog: Catalog) -> Double? {
        var total = 0.0
        for (id, tokens) in usage {
            guard let pricing = catalog.data.first(where: { $0.id == id })?.pricing else { return nil }
            for (category, count) in [("prompt", tokens.inputTokens), ("completion", tokens.outputTokens),
                                      ("input_cache_read", tokens.cacheReadInputTokens),
                                      ("input_cache_write", tokens.cacheCreationInputTokens)] {
                guard count >= 0 else { return nil }
                if count == 0 { continue }
                guard let rate = pricing[category].flatMap(Double.init), rate.isFinite, rate >= 0 else { return nil }
                total += Double(count) * rate
            }
        }
        return total
    }
}

private struct Result: Decodable {
    var is_error: Bool?
    var result: String?
    var total_cost_usd: Double?
    var errors: [String]?
    var status: String?
    var response: String?
    var error: String?
    var conversation_id: String?
    var usage: Usage?
}

private struct CodexEvent: Decodable {
    struct Item: Decodable { var type: String; var text: String? }
    struct Failure: Decodable { var message: String? }
    var type: String
    var thread_id: String?
    var item: Item?
    var usage: Usage?
    var error: Failure?
    var message: String?
}

private struct Event: Decodable {
    struct Step: Decodable {
        var tool_name: String?
        var step_type: String?
        var thought: String?
        var thinking: String?
        var text: String?
    }
    var conversation_id: String?
    var step_update: Step?
    var result: Result?
    var event: String?
}

enum AgentActivity {
    static func describe(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "read", "view_file", "view_file_outline", "list_dir", "glob", "grep", "grep_search", "find_by_name":
            return tr("Читаю файлы…", "Reading files…")
        case "edit", "write", "multiedit", "file_change", "write_to_file", "replace_file_content",
             "multi_replace_file_content":
            return tr("Обновляю файлы…", "Updating files…")
        case "bash", "powershell", "run_command", "command_execution", "command_status":
            return tr("Выполняю команду…", "Running a command…")
        case "websearch", "web_search", "search_web", "webfetch", "read_url_content":
            return tr("Ищу информацию…", "Searching…")
        case "mcp_tool_call", "call_mcp_tool", "tool_call":
            return tr("Использую инструмент…", "Using a tool…")
        case "reasoning", "thinking", "planner_response", "user_input":
            return tr("Анализирую задачу…", "Analyzing the task…")
        case "agent_message", "agent_response", "text":
            return tr("Готовлю ответ…", "Preparing the answer…")
        default:
            return nil
        }
    }
}

struct ModelChoice: Hashable {
    let name: String
    let effort: String
    let id: String?
    var label: String { effort.isEmpty ? name : "\(name) · \(effort)" }

    // The installed CLI has accepted this exact ID. A loaded catalog takes precedence.
    static let knownFlash = Self(name: "Gemini 3.8 Flash", effort: "low", id: "gemini-3.8-flash-low")
    var selector: String { id ?? (effort.isEmpty ? name : "\(name) (\(effort == "xhigh" ? "XHigh" : effort.capitalized))") }

    static func variants(for model: String, in catalog: [Self]) -> [Self] {
        let family = model.lowercased()
        let entries = catalog.isEmpty ? [knownFlash] : catalog
        let exact = entries.filter { $0.selector.lowercased() == family && !$0.effort.isEmpty }
        if !exact.isEmpty { return exact }
        return entries.filter {
            let name = $0.name.lowercased()
            return name == family || name.replacingOccurrences(of: " ", with: "-") == family
        }
    }

    static func resolve(_ model: String, effort: String, in catalog: [Self]) -> String {
        let choices = variants(for: model, in: catalog)
        return (choices.first { $0.effort == effort }
            ?? choices.first { $0.effort == "low" } ?? choices.first)?.selector ?? model
    }

    static func catalog(_ output: String) -> [Self] {
        let expression = /(?i)^(.+?)\s+\((none|low|medium|high|xhigh|max|minimal)\)$/
        var entries: [Self] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", maxSplits: 1)
            let id = columns.count == 2 ? String(columns[0]) : nil
            let name = (columns.last ?? line).trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"^[-*•]\s+"#, with: "", options: .regularExpression)
            guard !LocalRouting.retiredGeminiModel(id ?? name, label: name) else { continue }
            if let match = name.wholeMatch(of: expression) {
                entries.append(Self(name: String(match.1), effort: match.2.lowercased(), id: id))
            } else if name.hasPrefix("Gemini ") || name.hasPrefix("gemini-")
                        || (name.hasPrefix("Claude ") && LocalRouting.quality(provider: .gemini, id: name) != nil) {
                entries.append(Self(name: name, effort: "", id: id))
            }
        }
        var seen = Set<Self>()
        return entries.filter { seen.insert($0).inserted }
    }
}

struct SavedSession: Codable, Equatable {
    let id: String
    let engine: String
    let folder: String
    let title: String

    var conversationID: UUID? = nil

    var nativeKey: String { engine + "/" + folder + "/" + id }
    var projectKey: String { conversationID.map { "conversation/" + $0.uuidString } ?? nativeKey }

    static func projectRows(_ sessions: [Self], workspace: String, hidden: Set<String>) -> [Self] {
        var seen = Set<String>()
        return sessions.filter {
            $0.folder == workspace && !hidden.contains($0.nativeKey) && !hidden.contains($0.projectKey)
                && seen.insert($0.projectKey).inserted
        }
    }

    static func workspace(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }
}

func isServiceTitle(_ value: String) -> Bool {
    value.hasPrefix("Previous conversation for context") || value.hasPrefix("Previous conversation (reference context)")
}

func blockedCommandLabel(_ command: String) -> String {
    let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
    let verification = [["pytest"], ["python", "-m", "pytest"], ["python3", "-m", "pytest"],
                        ["python", "-m", "unittest"], ["python3", "-m", "unittest"],
                        ["dotnet", "test"], ["npm", "test"], ["swift", "test"], ["cargo", "test"]].contains(words)
    return verification ? tr("Проверка не выполнена", "Verification did not run")
        : tr("Команда не выполнена", "Command did not run")
}

func lineCountLabel(_ count: Int) -> String {
    let last = count % 10
    let tens = count % 100
    let russian = (11...14).contains(tens) ? "строк" : last == 1 ? "строка" : (2...4).contains(last) ? "строки" : "строк"
    return tr("\(count) \(russian)", count == 1 ? "1 line" : "\(count) lines")
}

struct FileChange: Identifiable {
    enum State { case proposed, applied, rejected }
    let id: String
    let path: String
    let changedLines: Int?
    var diff: String? = nil
    var state: State = .proposed
    var reason: String?
}

@MainActor
final class Runner: ObservableObject {
    @Published var working = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var lastDuration: Int?
    @Published private(set) var completedEntry: HistoryEntry?
    private(set) var canRetryWithAnotherProvider = false

    static func isProviderUnavailable(_ detail: String) -> Bool {
        let text = detail.lowercased()
        return ["insufficient_quota", "insufficient balance", "insufficient credits", "credit balance is too low",
                "quota exceeded", "rate limit exceeded", "resource_exhausted", "service unavailable",
                "connection refused", "connection timed out", "could not resolve host", "network is unreachable",
                "api error: 429", "api error: 503", "api error: 402", "econnrefused", "enotfound",
                "certificate verify failed", "request failed with status 503"].contains { text.contains($0) }
    }
    @Published var status = tr("Готово к запуску", "Ready")
    struct ActivityEntry: Identifiable {
        let id = UUID()
        let elapsed: Int
        let message: String
    }
    @Published private(set) var activity: [ActivityEntry] = []

    private func recordActivity(_ message: String, since start: Date) {
        guard activity.last?.message != message else { return }
        if activity.count >= 100 { activity.removeFirst() }
        activity.append(ActivityEntry(elapsed: max(0, Int(Date().timeIntervalSince(start))), message: message))
    }
    @Published var response = ""
    @Published private(set) var fileChanges: [FileChange] = []
    @Published private(set) var deniedCommands: [String] = []
    @Published private(set) var thinking = ""
    @Published var diagnostics = ""
    @Published var usage: Usage?
    @Published var reportedCost: Double?
    @Published private(set) var costFromRouter = false
    @Published private(set) var costFromDeepSeek = false
    private var pricingJob: Task<Void, Never>?
    @Published var models: [ModelChoice] = []
    @Published private(set) var finishedSession: SavedSession?
    @Published var generatedImage: URL?
    private var imageJob: Task<Void, Never>?
    private var process: Process?
    private var processGroup: pid_t?
    private var stopMessage: String?

    func clearResult(preserveModels: Bool = false) {
        fileChanges = []
        deniedCommands = []
        pricingJob?.cancel()
        status = tr("Готово к запуску", "Ready")
        response = ""
        thinking = ""
        lastDuration = nil
        diagnostics = ""
        usage = nil
        reportedCost = nil
        costFromRouter = false
        costFromDeepSeek = false
        activity = []
        generatedImage = nil
        finishedSession = nil
        if !preserveModels { models = [] }
    }

    func restore(_ entry: HistoryEntry) {
        clearResult(preserveModels: true)
        status = entry.status
        response = entry.response
        thinking = entry.thinking
        lastDuration = entry.duration
        if let path = entry.imagePath, FileManager.default.fileExists(atPath: path) {
            generatedImage = URL(fileURLWithPath: path)
        }
    }

    private static func deepSeekEstimate(model: String, usage: Usage) -> Double? {
        // USD per million tokens, peak rates from DeepSeek's published pricing.
        let rate: (input: Double, cache: Double, output: Double)
        switch model {
        case "deepseek-flash", "deepseek-flash[1m]": rate = (0.30, 0.006, 1.20)
        case "deepseek-v4-pro", "deepseek-v4-pro[1m]": rate = (1.32, 0.044, 3.96)
        default: return nil
        }
        guard let input = usage.input_tokens, let output = usage.output_tokens else { return nil }
        let cache = usage.cache_read_input_tokens ?? 0
        let cacheWrite = usage.cache_creation_input_tokens ?? 0
        return ((Double(input) + Double(cacheWrite)) * rate.input + Double(cache) * rate.cache
                + Double(output) * rate.output) / 1_000_000
    }

    func showConversation(_ conversation: CodexConnection.Conversation) {
        clearResult(preserveModels: true)
        response = conversation.response
        thinking = conversation.thinking
    }

    static let executable = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/bin/agy").path

    func generateImage(using provider: ImageGeneration, prompt: String, key: String, folder: String, timeout: Int?, reference: URL?, codex: String?) {
        guard !working else { return }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue else {
            status = tr("Рабочая папка недоступна.", "The working folder is unavailable.")
            return
        }
        working = true
        let start = Date()
        startedAt = start
        response = ""
        thinking = ""
        lastDuration = nil
        diagnostics = ""
        usage = nil
        pricingJob?.cancel()
        reportedCost = nil
        costFromRouter = false
        costFromDeepSeek = false
        generatedImage = nil
        let name = codex == nil ? provider.name : "ChatGPT"
        status = tr("\(name) создаёт картинку…", "\(name) is generating an image…")
        activity = []
        recordActivity(status, since: start)
        imageJob = Task {
            defer {
                lastDuration = max(0, Int(Date().timeIntervalSince(start)))
                if let generatedImage {
                    let redact = { (text: String) in key.isEmpty ? text : text.replacingOccurrences(
                        of: key, with: tr("[ключ скрыт]", "[key redacted]")) }
                    completedEntry = HistoryEntry(id: UUID(), timestamp: start,
                        engine: provider.isGoogle ? Engine.gemini.rawValue : Engine.codex.rawValue,
                        model: codex == nil ? provider.model : "ChatGPT", folder: folder,
                        sessionID: nil, prompt: redact(prompt), thinking: "", response: "",
                        status: status, duration: lastDuration, imagePath: generatedImage.path)
                }
                recordActivity(status, since: start)
                working = false
                startedAt = nil
                imageJob = nil
            }
            do {
                let directory = URL(fileURLWithPath: folder)
                if let codex {
                    generatedImage = try await CodexConnection.generateImage(executable: codex, prompt: prompt,
                        folder: directory, timeout: timeout, reference: reference)
                } else {
                    generatedImage = try await provider.generate(prompt: prompt, key: key,
                        folder: directory, timeout: timeout, reference: reference)
                }
                status = tr("Картинка готова", "Image ready")
            } catch {
                status = Task.isCancelled ? tr("Генерация остановлена.", "Image generation stopped.") : tr("Не удалось создать картинку.", "Could not generate the image.")
                if !Task.isCancelled { diagnostics = error.localizedDescription }
            }
        }
    }

    func install(_ engine: Engine, finished: @escaping () -> Void) {
        guard !working else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        task.arguments = ["-c",
            #"set -eu; file="$(/usr/bin/mktemp)"; trap '/bin/rm -f "$file"' EXIT; /usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' "$1" -o "$file"; "$2" "$file""#,
            "porubot-install", engine.installer.url, engine.installer.shell]
        var environment = ["HOME": Engine.home, "PATH": Engine.searchPath, "CODEX_NON_INTERACTIVE": "1"]
        if let temp = Engine.inherited["TMPDIR"] { environment["TMPDIR"] = temp }
        task.environment = environment
        run(task, engine: engine, key: "", prompt: nil, timeout: 300, installerCompletion: finished)
    }

    func start(engine: Engine, path: String, folder: String, key: String, model: String,
               effort: String, mode: String, timeout: Int?, prompt: String?, commands: [String] = [], allFolders: Bool = false, outsideSandbox: Bool = false, sessionID: String? = nil, account: Bool = false, allowWeb: Bool = false, historyPrompt: String? = nil) {
        guard !working else { return }
        canRetryWithAnotherProvider = false
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account || !key.isEmpty else { status = tr("Вставь ключ ", "Enter the key for ") + engine.keyName + "."; return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        if prompt != nil {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue else {
                status = tr("Рабочая папка недоступна.", "The working folder is unavailable."); return
            }
            if engine.binary == "claude", mode != "plan", !FileManager.default.isWritableFile(atPath: folder) {
                status = tr("Нет доступа на запись в папку проекта.", "The project folder is not writable.")
                return
            }
            task.currentDirectoryURL = URL(fileURLWithPath: folder)
        }
        task.environment = engine.environment(key: key, account: account)
        let pytest = engine == .deepseek && prompt != nil && mode != "plan" ? PytestRun.command(in: folder) : nil
        task.arguments = engine.arguments(model: model, effort: effort, mode: mode, catalog: prompt == nil, commands: commands, allFolders: allFolders, outsideSandbox: outsideSandbox, sessionID: sessionID, account: account, allowWeb: allowWeb, pytestCommand: pytest)
        run(task, engine: engine, key: key, prompt: prompt, timeout: prompt == nil ? 25 : timeout,
            model: model, resumedSessionID: sessionID, historyPrompt: historyPrompt, pytestCommand: pytest)
    }

    private func run(_ task: Process, engine: Engine, key: String, prompt: String?, timeout: Int?,
                     model: String = "", resumedSessionID: String? = nil, installerCompletion: (() -> Void)? = nil, historyPrompt: String? = nil, pytestCommand: String? = nil) {
        if prompt != nil { fileChanges = []; deniedCommands = [] }
        let installing = installerCompletion != nil
        let output = Pipe()
        let input = Pipe()
        task.standardOutput = output
        task.standardError = output
        task.standardInput = input
        let reader = output.fileHandleForReading
        let writer = input.fileHandleForWriting
        let flags = fcntl(reader.fileDescriptor, F_GETFL)
        guard flags >= 0, fcntl(reader.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            status = tr("Не удалось настроить ввод и вывод CLI.", "Could not configure CLI input and output.")
            return
        }
        do {
            try task.run()
        } catch {
            status = error.localizedDescription
            return
        }

        process = task
        let pid = task.processIdentifier
        processGroup = getpgid(pid) == pid ? pid : nil
        working = true
        let start = Date()
        startedAt = start
        stopMessage = nil
        if installing || prompt != nil {
            response = ""
            thinking = ""
            lastDuration = nil
            diagnostics = ""
            usage = nil
            pricingJob?.cancel()
            reportedCost = nil
            costFromRouter = false
        costFromDeepSeek = false
            generatedImage = nil
            finishedSession = nil
        }
        status = installing ? tr("Устанавливаю \(engine.binary)…", "Installing \(engine.binary)…") : prompt == nil ? tr("Читаю каталог CLI…", "Reading the CLI catalog…") : tr("Запускаю агента…", "Starting the agent…")

        if prompt != nil {
            activity = []
            recordActivity(status, since: start)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            if let prompt, engine != .gemini {
                try? writer.write(contentsOf: Data(prompt.utf8))
            } else if let prompt,
               var payload = try? JSONSerialization.data(withJSONObject: [
                   "event": "user", "message": ["content": prompt]
               ]) {
                payload.append(10)
                try? writer.write(contentsOf: payload)
            }
            try? writer.close()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var catalog = ""
            let decoder = JSONDecoder()
            var displayedResponse = ""
            var reasoning = ""
            var lastThought: String?
            var result: Result?
            var notes: [String] = []
            var partialResponse = ""
            var routerUsage: [String: ModelTokenUsage]?
            var codexResponse = ""
            var codexUsage: Usage?
            var codexCompleted = false
            var codexError: String?
            var sawTool = false
            var edits: [FileChange] = []
            var deniedCommands: [String] = []
            var requestedCommands: [String: String] = [:]
            var testCommandIDs = Set<String>()
            var testRuns: [PytestRun] = []

            func publishEdits() {
                let snapshot = edits
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === task else { return }
                    self.fileChanges = snapshot
                }
            }

            func trackEdit(id: String, tool: String, input: [String: Any]) {
                if ["Bash", "PowerShell"].contains(tool), let command = input["command"] as? String,
                   requestedCommands.count < 100 {
                    requestedCommands[id] = String(redact(command).prefix(2000))
                    if tool == "Bash" && command == pytestCommand { testCommandIDs.insert(id) }
                }
                guard ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(tool),
                      let path = input["file_path"] as? String ?? input["notebook_path"] as? String,
                      !path.isEmpty, edits.count < 100, !edits.contains(where: { $0.id == id }) else { return }
                let resolved = URL(fileURLWithPath: path, relativeTo: task.currentDirectoryURL)
                    .standardizedFileURL.path
                let lines = (input["old_string"] as? String).flatMap { old in
                    (input["new_string"] as? String).map { new in
                        max(old.split(separator: "\n").count, new.split(separator: "\n").count)
                    }
                }
                let diff: String? = (input["old_string"] as? String).flatMap { old in
                    (input["new_string"] as? String).map { new in
                        let before = old.split(separator: "\n", omittingEmptySubsequences: false).map { "- " + $0 }
                        let after = new.split(separator: "\n", omittingEmptySubsequences: false).map { "+ " + $0 }
                        return String(redact((before + after).joined(separator: "\n")).prefix(16_384))
                    }
                }
                edits.append(FileChange(id: id, path: redact(resolved), changedLines: lines, diff: diff))
                publishEdits()
            }

            func finishEdit(id: String, rejected: Bool, reason: String?) {
                if rejected, let command = requestedCommands[id], !deniedCommands.contains(command) {
                    deniedCommands.append(command)
                }
                guard let offset = edits.firstIndex(where: { $0.id == id }) else { return }
                edits[offset].state = rejected ? .rejected : .applied
                edits[offset].reason = reason.map { String(redact($0).prefix(500)) }
                publishEdits()
            }
            var reportedModel: String?
            var sessionID = resumedSessionID
            var phase: String?

            func report(_ next: String?) {
                guard let next, next != phase else { return }
                phase = next
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === task, self.stopMessage == nil else { return }
                    self.status = next
                    if prompt != nil { self.recordActivity(next, since: start) }
                }
            }

            func redact(_ text: String) -> String {
                guard !key.isEmpty else { return text }
                return text.replacingOccurrences(of: key, with: tr("[ключ скрыт]", "[key redacted]"))
            }

            func showResponse(_ text: String) {
                guard !text.isEmpty, text != displayedResponse else { return }
                displayedResponse = text
                let preview = redact(text)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === task, self.stopMessage == nil else { return }
                    self.response = preview
                }
            }

            func appendThinking(_ text: String?) {
                guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty, text != lastThought, reasoning.count < 65_536 else { return }
                lastThought = text
                if !reasoning.isEmpty { reasoning += "\n\n" }
                reasoning += String(redact(text).prefix(max(0, 65_536 - reasoning.count)))
                let snapshot = reasoning
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === task, self.stopMessage == nil else { return }
                    self.thinking = snapshot
                }
            }

            func note(_ text: String) {
                guard !text.isEmpty, notes.count < 80 else { return }
                notes.append(String(redact(text).prefix(1200)))
            }

            func accept(_ bytes: Data) {
                if prompt == nil {
                    if catalog.utf8.count < 100_000 {
                        catalog += String(redact(String(decoding: bytes.prefix(8_192), as: UTF8.self)).prefix(8_192)) + "\n"
                    }
                } else if engine == .gemini, let event = try? decoder.decode(Event.self, from: bytes), event.event != nil {
                    if let final = event.result {
                        result = final
                        if let text = final.response ?? final.result { showResponse(text) }
                    }
                    if let id = event.result?.conversation_id ?? event.conversation_id, !id.isEmpty { sessionID = id }
                    if event.event == "init" { report(tr("Сессия запущена…", "Session started…")) }
                    if let step = event.step_update {
                        if step.tool_name != nil || !["thinking", "reasoning", "planner_response", "agent_response", "text"].contains(step.step_type?.lowercased() ?? "") {
                            sawTool = true
                        }
                        report(AgentActivity.describe(step.tool_name ?? step.step_type ?? ""))
                        let thoughtStep = ["thinking", "reasoning", "planner_response"].contains(step.step_type?.lowercased() ?? "")
                        appendThinking(step.thought ?? step.thinking ?? (thoughtStep ? step.text : nil))
                    }
                } else if engine == .codex, let event = try? decoder.decode(CodexEvent.self, from: bytes) {
                    if event.type == "thread.started", let id = event.thread_id { sessionID = id }
                    if event.type == "turn.started" { report(tr("Анализирую задачу…", "Analyzing the task…")) }
                    if let item = event.item, event.type.hasPrefix("item.") {
                        if !["reasoning", "agent_message", "plan"].contains(item.type) { sawTool = true }
                        if event.type == "item.started" { report(AgentActivity.describe(item.type)) }
                    }
                    if event.type == "item.completed", event.item?.type == "reasoning" {
                        appendThinking(event.item?.text)
                    }
                    if event.type == "item.completed", event.item?.type == "agent_message",
                       let text = event.item?.text, !text.isEmpty {
                        codexResponse = text
                        showResponse(text)
                    }
                    if event.type == "turn.completed" {
                        codexCompleted = true
                        codexUsage = event.usage
                    }
                    if event.type == "turn.failed" {
                        codexError = event.error?.message ?? tr("Codex завершил задачу с ошибкой.", "Codex could not complete the task.")
                    }
                    if event.type == "error", let message = event.message { note(message) }
                } else if engine.binary == "claude",
                          let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                          let type = object["type"] as? String {
                    if let id = object["session_id"] as? String { sessionID = id }
                    if type == "system", object["subtype"] as? String == "init" {
                        reportedModel = object["model"] as? String
                    }
                    if type == "result" {
                        if let denials = object["permission_denials"] as? [[String: Any]], !denials.isEmpty {
                            sawTool = true
                            for denial in denials {
                                guard let id = denial["tool_use_id"] as? String else { continue }
                                trackEdit(id: id, tool: denial["tool_name"] as? String ?? "", input: denial["tool_input"] as? [String: Any] ?? [:])
                                finishEdit(id: id, rejected: true, reason: tr("Инструменту отказано в записи.", "The tool was denied write access."))
                            }
                            let tools = Set(denials.compactMap { $0["tool_name"] as? String }).sorted().joined(separator: ", ")
                            note(tr("Claude Code отклонил инструменты: ", "Claude Code denied tools: ") + tools
                                + tr(". Проверь режим «Правки файлов», выбранную папку и правила Claude Code.",
                                     ". Check Edit files mode, the selected folder, and Claude Code permission rules."))
                        }
                        result = try? decoder.decode(Result.self, from: bytes)
                        if let text = result?.result { showResponse(text) }
                        if engine == .router {
                            routerUsage = (try? decoder.decode(RouterPricing.UsageBreakdown.self, from: bytes))?.modelUsage
                        }
                    }
                    if type == "system", object["subtype"] as? String == "init" { report(tr("Сессия запущена…", "Session started…")) }
                    if type == "user", let message = object["message"] as? [String: Any],
                       let blocks = message["content"] as? [[String: Any]] {
                        for block in blocks where block["type"] as? String == "tool_result" {
                            guard let id = block["tool_use_id"] as? String else { continue }
                            let rejected = block["is_error"] as? Bool == true
                            let reason = block["content"] as? String
                                ?? (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ")
                            if testCommandIDs.remove(id) != nil, let reason, let test = PytestRun.parse(reason) {
                                testRuns.append(test)
                                let count = test.failed.count
                                report(count == 0 ? tr("Pytest прошёл", "Pytest passed") :
                                    tr("Pytest · упали тесты: \(count)", "Pytest · tests failed: \(count)"))
                            } else {
                                finishEdit(id: id, rejected: rejected, reason: rejected ? reason : nil)
                            }
                        }
                    }
                    if type == "assistant", let message = object["message"] as? [String: Any],
                       let blocks = message["content"] as? [[String: Any]] {
                        for block in blocks where block["type"] as? String == "tool_use" {
                            guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                            trackEdit(id: id, tool: name, input: block["input"] as? [String: Any] ?? [:])
                        }
                        let tool = blocks.first { $0["type"] as? String == "tool_use" }
                        if tool != nil { sawTool = true }
                        let activity = tool?["name"] as? String ?? blocks.first?["type"] as? String ?? ""
                        report(AgentActivity.describe(activity))
                        for block in blocks where block["type"] as? String == "thinking" {
                            appendThinking((block["thinking"] as? String) ?? (block["text"] as? String))
                        }
                        let fragments = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                        if !fragments.isEmpty {
                            partialResponse = fragments.joined(separator: "\n")
                            showResponse(partialResponse)
                        }
                    }
                } else {
                    note(String(decoding: bytes, as: UTF8.self))
                }
            }

            Self.readLines(from: reader, whileRunning: { task.isRunning }, accept: accept) {
                note(tr("Пропущена слишком длинная строка вывода CLI.", "An oversized CLI output line was skipped."))
            }
            task.waitUntilExit()
            let code = task.terminationStatus
            let final = result
            let rawAnswer = engine == .codex ? codexResponse : (final?.response ?? final?.result ?? partialResponse)
            let answer = redact(rawAnswer.isEmpty ? displayedResponse : rawAnswer)
            let pricedUsage = routerUsage
            let openAIUsage = codexUsage
            let completedTestRuns = Array(testRuns.suffix(10))
            let valid = engine == .codex ? codexCompleted && codexError == nil
                : engine == .gemini ? final?.status == "SUCCESS" : final?.is_error == false
            let log = [codexError, final?.error, final?.errors?.joined(separator: "\n")]
                .compactMap { $0 }.filter { !$0.isEmpty }.map(redact) + notes
            let collected = catalog
            let hadToolActivity = sawTool
            let confirmedEdits = edits
            let blockedVerification = deniedCommands
            let completedID = sessionID
            let completedModel = model.isEmpty ? (reportedModel ?? "") : model
            let finalThinking = reasoning
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === task else { return }
                self.working = false
                self.startedAt = nil
                self.process = nil
                self.processGroup = nil
                if installing {
                    self.diagnostics = collected
                    if let stopped = self.stopMessage {
                        self.status = stopped
                    } else if code == 0 {
                        self.status = tr("Установка завершена", "Installation complete")
                        installerCompletion?()
                    } else {
                        self.status = tr("Установка завершилась с ошибкой (код \(code)).", "Installation failed (code \(code)).")
                    }
                } else if prompt == nil {
                    let choices = ModelChoice.catalog(collected)
                    if code == 0 && self.stopMessage == nil { self.models = choices }
                    if code != 0 || choices.isEmpty { self.diagnostics = collected }
                    if let stopMessage = self.stopMessage {
                        self.status = stopMessage
                    } else {
                        self.status = code == 0 && !choices.isEmpty
                            ? tr("Каталог обновлён · \(choices.count) вариантов", "Catalog updated · \(choices.count) options")
                            : tr("Каталог не получен. Можно ввести модель вручную.", "Could not load the catalog. Enter the model manually.")
                    }
                } else {
                    self.fileChanges = confirmedEdits
                    self.deniedCommands = blockedVerification
                    self.response = answer
                    self.thinking = finalThinking
                    self.lastDuration = max(0, Int(Date().timeIntervalSince(start)))
                    self.usage = engine == .codex ? openAIUsage : final?.usage
                    self.reportedCost = engine == .claude ? final?.total_cost_usd : nil
                    self.costFromRouter = engine == .router
                    self.costFromDeepSeek = engine == .deepseek
                    if engine == .deepseek, let usage = self.usage {
                        self.reportedCost = Self.deepSeekEstimate(model: completedModel, usage: usage)
                    }
                    if engine == .router, let modelUsage = pricedUsage {
                        self.pricingJob = Task { [weak self] in
                            let estimate = await RouterPricing.estimate(modelUsage)
                            if !Task.isCancelled { self?.reportedCost = estimate }
                        }
                    }
                    self.diagnostics = log.joined(separator: "\n")
                    if let stopMessage = self.stopMessage {
                        self.status = stopMessage
                    } else {
                        let diagnostic = self.diagnostics.lowercased()
                        if engine == .gemini && diagnostic.contains("no output produced")
                            && diagnostic.contains("unsandboxed") {
                            self.status = tr("Antigravity запросил команду вне песочницы", "Antigravity requested a command outside the sandbox")
                        } else if engine == .gemini && diagnostic.contains("no output produced")
                            && diagnostic.contains("command") && diagnostic.contains("permission") {
                            self.status = tr("Antigravity отклонил команду", "Antigravity denied the command")
                        } else {
                            if code == 0 && valid, let id = completedID, UUID(uuidString: id) != nil,
                               let directory = task.currentDirectoryURL, let prompt {
                                let firstLine = (historyPrompt ?? prompt).split(whereSeparator: \.isNewline).first.map(String.init) ?? tr("Разговор", "Conversation")
                                self.finishedSession = SavedSession(id: id, engine: engine.rawValue,
                                    folder: SavedSession.workspace(directory.path), title: String(redact(firstLine).prefix(84)))
                            }
                            self.status = code == 0 && valid ? tr("Завершено", "Done") : tr("CLI завершился без успешного результата (код \(code)).", "CLI exited without a successful result (code \(code)).")
                        }
                    }
                    if self.stopMessage == nil {
                        let applied = confirmedEdits.contains { $0.state == .applied }
                        let rejected = confirmedEdits.contains { $0.state == .rejected }
                        if applied && (rejected || !blockedVerification.isEmpty) {
                            self.status = tr("Выполнено частично", "Partially completed")
                        } else if !blockedVerification.isEmpty {
                            self.status = tr("Задача заблокирована", "Task blocked")
                        } else if rejected {
                            self.status = tr("Изменение не применено", "Change not applied")
                        }
                    }
                    self.recordActivity(self.status, since: start)
                    if let prompt, let directory = task.currentDirectoryURL {
                        let failure = (log + [final?.is_error == true ? (final?.result ?? "") : ""]).joined(separator: "\n")
                        self.canRetryWithAnotherProvider = (code != 0 || !valid)
                            && self.stopMessage == nil && !hadToolActivity
                            && Self.isProviderUnavailable(failure)
                        self.completedEntry = HistoryEntry(id: UUID(), timestamp: start,
                            engine: engine.rawValue, model: redact(completedModel), folder: directory.path,
                            sessionID: completedID, prompt: String(redact(historyPrompt ?? prompt).prefix(131_072)),
                            thinking: finalThinking, response: String(answer.prefix(262_144)),
                            status: self.status, duration: self.lastDuration,
                            pytestRuns: completedTestRuns.isEmpty ? nil : completedTestRuns)
                    }
                }
            }
        }

        guard let timeout else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeout)) { [weak self, weak task] in
            guard let self, let task, self.process === task, self.stopMessage == nil else { return }
            self.stop(reason: tr("Запуск остановлен по лимиту времени.", "Stopped at the time limit."))
        }
    }

    // A descendant can inherit stdout and keep it open after the CLI exits.
    nonisolated private static func readLines(from reader: FileHandle, whileRunning isRunning: () -> Bool,
                                              accept: (Data) -> Void, oversized: () -> Void) {
        let fd = reader.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let maxLineBytes = 8 * 1024 * 1024
        var pending = Data()
        var droppingLine = false
        var postExitReads = 0

        func append(_ fragment: ArraySlice<UInt8>) {
            guard !droppingLine else { return }
            guard pending.count + fragment.count <= maxLineBytes else {
                pending.removeAll()
                droppingLine = true
                oversized()
                return
            }
            pending.append(contentsOf: fragment)
        }

        while postExitReads < 16 {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&ready, 1, isRunning() ? 100 : 0)
            if result == 0 {
                if isRunning() { continue }
                break
            }
            if result < 0 {
                if errno == EINTR { continue }
                break
            }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            guard count > 0 else { break }
            if !isRunning() { postExitReads += 1 }
            var start = 0
            for index in 0..<count where buffer[index] == 10 {
                append(buffer[start..<index])
                if !droppingLine { accept(pending) }
                pending.removeAll(keepingCapacity: true)
                droppingLine = false
                start = index + 1
            }
            append(buffer[start..<count])
        }
        if !droppingLine, !pending.isEmpty { accept(pending) }
    }

    func stop(reason: String = tr("Запуск остановлен.", "Run stopped.")) {
        if let imageJob { imageJob.cancel(); return }
        guard let process, process.isRunning, stopMessage == nil else { return }
        stopMessage = reason
        status = tr("Останавливаю CLI…", "Stopping CLI…")
        let pid = process.processIdentifier
        let group = processGroup
        if let group { kill(-group, SIGTERM) }
        else if process.isRunning { process.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak process] in
            guard let process, process.isRunning else { return }
            kill(group.map { -$0 } ?? pid, SIGKILL)
        }
    }
}
