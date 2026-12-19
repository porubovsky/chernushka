import Foundation

enum CodexConnection {
    struct Model: Decodable, Identifiable {
        let model: String
        let displayName: String
        let hidden: Bool?
        let isDefault: Bool?
        let supportedReasoningEfforts: [Effort]?

        var id: String { model }

        struct Effort: Decodable {
            let reasoningEffort: String
        }
    }

    struct Conversation {
        struct Turn {
            let prompt: String
            let response: String
            let thinking: String
        }
        let response: String
        let thinking: String
        var turns: [Turn] = []
    }

    struct Session: Decodable, Identifiable {
        let id: String
        let name: String?
        let preview: String
        let cwd: String
        let updatedAt: TimeInterval

        var title: String {
            for text in [name ?? "", preview] {
                if let line = text.split(whereSeparator: \.isNewline).first {
                    let title = line.trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty { return String(title.prefix(120)) }
                }
            }
            return tr("Разговор без названия", "Untitled conversation")
        }
    }

    private struct Page<Entry: Decodable>: Decodable {
        let data: [Entry]
        let nextCursor: String?
    }

    struct Catalog {
        let signedIn: Bool
        let models: [Model]
        let modelsLoaded: Bool
    }

    // Read-only RPCs never start a turn. A partial macax override would create
    // an invalid MCP transport on machines without a MacAX registration.
    private static func accountServer(_ executable:String) -> Process {
        makeProcess(executable,arguments:["app-server","-c",#"model_provider="openai""#])
    }

    static func report(executable:String) throws -> ServiceReport {
        try withServer(accountServer(executable),timeout:20) { server in
            guard try server.isSignedIn() else {
                return ServiceReport(state:tr("Нет входа через ChatGPT","ChatGPT not signed in"),cacheAllowed:false)
            }
            let models:[Model] = (try? server.list("model/list",params:["includeHidden":false])) ?? []
            let usage=try? server.request("account/rateLimits/read")
            return ServiceReport(state:ServiceReport.signedIn+" · ChatGPT",models:models.filter{$0.hidden != true}.map(\.model),
                                 limits:ServiceReport.quotas(usage ?? [:]))
        }
    }

    static func catalog(executable: String, includeModels: Bool = true) throws -> Catalog {
        try withServer(accountServer(executable)) { server in
            let signedIn = try server.isSignedIn()
            guard signedIn, includeModels else { return Catalog(signedIn: signedIn, models: [], modelsLoaded: true) }
            let models: [Model]? = try? server.list("model/list", params: ["includeHidden": false])
            return Catalog(signedIn: true, models: models?.filter { $0.hidden != true } ?? [], modelsLoaded: models != nil)
        }
    }

    // Check an existing registration without opening a desktop window or starting a model turn.
    static func checkMacAX(executable: String) throws -> Bool {
        try withServer(makeServer(executable), experimental: true) { server in
            let list = try server.request("mcpServerStatus/list")
            let servers = list["data"] as? [[String: Any]] ?? []
            guard let tools = servers.first(where: { $0["name"] as? String == "macax" })?["tools"] as? [String: Any],
                  ["status", "tree", "frame", "press", "set_text"].allSatisfy({ tools[$0] != nil }) else { return false }
            let start = try server.request("thread/start", ["ephemeral": true])
            guard let thread = start["thread"] as? [String: Any], let id = thread["id"] as? String else { return false }
            let result = try server.request("mcpServer/tool/call", [
                "threadId": id, "server": "macax", "tool": "status", "arguments": [String: String]()
            ])
            let blocks = result["content"] as? [[String: Any]] ?? []
            return result["isError"] as? Bool != true && blocks.contains { $0["text"] as? String == "Accessibility OK" }
        }
    }

    static func sessions(executable: String) throws -> [Session] {
        try withServer(accountServer(executable)) { server in
            let sessions: [Session] = try server.list("thread/list", params: [
                "limit": 50, "sortKey": "updated_at", "modelProviders": [],
                "sourceKinds": ["cli", "vscode", "exec", "appServer", "unknown"]
            ])
            return sessions.filter { UUID(uuidString: $0.id) != nil && $0.cwd.hasPrefix("/") }
        }
    }

    // One CLI turn can contain several user messages and structured replies.
    static func visiblePrompts(_ raw: String) -> [String] {
        let start = "<send_user_message_question_reply>"
        let end = "</send_user_message_question_reply>"
        guard raw.contains(start) else { return raw.isEmpty ? [] : [raw] }
        var result = [String](), buffer = "", inside = false, fenced = false
        func flush() {
            let text = buffer.trimmingCharacters(in:.newlines)
            buffer = ""
            if !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {result.append(text)}
        }
        for line in raw.components(separatedBy:"\n") {
            if !inside && line.trimmingCharacters(in:.whitespaces).hasPrefix("```") { fenced.toggle() }
            var rest = line[...]
            while !fenced, let delimiter = rest.range(of:inside ? end : start) {
                buffer += rest[..<delimiter.lowerBound]
                rest = rest[delimiter.upperBound...]
                if inside {
                    if let rows = try? JSONSerialization.jsonObject(with:Data(buffer.utf8)) as? [[String:Any]] {
                        for row in rows {
                            guard let answer=row["answer"] as? String, !answer.isEmpty else {continue}
                            let question=row["question"] as? String ?? ""
                            result.append(question.isEmpty ? answer : question+"\n\n"+answer)
                        }
                    }
                    buffer = ""
                } else { flush() }
                inside.toggle()
            }
            buffer += rest + "\n"
        }
        if !inside {flush()}
        return result
    }

    static func conversation(executable: String, id: String) throws -> Conversation {
        try withServer(accountServer(executable), experimental:true) { server in
            let turns: [[String: Any]]
            do {
                let response = try server.request("thread/turns/list", [
                    "threadId": id, "limit": 5, "sortDirection": "desc", "itemsView": "full"
                ])
                turns = response["data"] as? [[String: Any]] ?? []
            } catch is ImageGeneration.Failure {
                let response = try server.request("thread/read", ["threadId": id, "includeTurns": true])
                let thread = response["thread"] as? [String: Any]
                turns = Array((thread?["turns"] as? [[String: Any]] ?? []).suffix(5).reversed())
            }
            let exchanges: [Conversation.Turn] = turns.reversed().flatMap { turn -> [Conversation.Turn] in
                let items = turn["items"] as? [[String: Any]] ?? []
                let questions = items.filter { $0["type"] as? String == "userMessage" }
                    .flatMap { $0["content"] as? [[String: Any]] ?? [] }
                    .filter { $0["type"] as? String == "text" }
                    .compactMap { $0["text"] as? String }.flatMap(visiblePrompts)
                let answers = items.filter { $0["type"] as? String == "agentMessage" }
                let final = answers.filter { $0["phase"] as? String == "final_answer" }
                let answer = (final.isEmpty ? answers : final).compactMap { $0["text"] as? String }
                    .filter { !$0.isEmpty }.joined(separator: "\n\n")
                let thinking = items.filter { $0["type"] as? String == "reasoning" }
                    .flatMap { $0["summary"] as? [String] ?? [] }.joined(separator: "\n\n")
                guard !questions.isEmpty || !answer.isEmpty || !thinking.isEmpty else { return [] }
                var rows = questions.dropLast().map { Conversation.Turn(prompt:$0,response:"",thinking:"") }
                rows.append(.init(prompt:questions.last ?? "", response:answer, thinking:String(thinking.prefix(65_536))))
                return rows
            }
            let last = exchanges.last { !$0.response.isEmpty || !$0.thinking.isEmpty }
            return Conversation(response: last?.response ?? "", thinking: last?.thinking ?? "", turns: exchanges)
        }
    }

    static func generateImage(executable: String, prompt: String, folder: URL, timeout: Int?, reference: URL?) async throws -> URL {
        let process = makeServer(executable, arguments: ["--enable", "image_generation", "--disable", "shell_tool"])
        let worker = Task.detached {
            let files = FileManager.default
            let temporary = files.temporaryDirectory.appendingPathComponent("porubot-image-\(UUID().uuidString)", isDirectory: true)
            try files.createDirectory(at: temporary, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: temporary) }

            var input: [[String: Any]] = [["type": "text", "text": prompt, "text_elements": []]]
            if let reference {
                let sample = try ImageGeneration.readReference(reference)
                let file = temporary.appendingPathComponent("reference.\(sample.ext)")
                try sample.bytes.write(to: file)
                input.append(["type": "localImage", "path": file.path])
            }
            return try withServer(process, timeout: timeout) { server in
                guard try server.isSignedIn() else {
                    throw ImageGeneration.Failure(tr("Войди в ChatGPT через Codex.", "Sign in to ChatGPT through Codex."))
                }
                let reply = try server.request("thread/start", [
                    "cwd": temporary.path, "sandbox": "read-only", "approvalPolicy": "never", "ephemeral": true,
                    "developerInstructions": "Generate exactly one image using the built-in image generation tool. Use the attached image as a reference if provided. The app saves the result. Do not use shell commands, external services, or other tools."
                ])
                guard let thread = reply["thread"] as? [String: Any], let id = thread["id"] as? String else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                var image: Data?
                var completion: [String: Any]?
                func accept(_ event: [String: Any]) {
                    guard let params = event["params"] as? [String: Any], params["threadId"] as? String == id else { return }
                    if event["method"] as? String == "item/completed",
                       let item = params["item"] as? [String: Any],
                       item["type"] as? String == "imageGeneration" {
                        if let path = item["savedPath"] as? String, path.hasPrefix("/") {
                            image = try? Data(contentsOf: URL(fileURLWithPath: path))
                        }
                        if image == nil, let result = item["result"] as? String {
                            image = Data(base64Encoded: result)
                        }
                    }
                    if event["method"] as? String == "turn/completed" {
                        completion = params["turn"] as? [String: Any]
                    }
                }
                _ = try server.request("turn/start", ["threadId": id, "input": input], onEvent: accept)
                while completion == nil { accept(try server.read()) }
                guard completion?["status"] as? String == "completed", let image else {
                    let error = completion?["error"] as? [String: Any]
                    throw ImageGeneration.Failure((error?["message"] as? String)
                        ?? tr("Codex завершил запрос без картинки.", "Codex completed the request without an image."))
                }
                try Task.checkCancellation()
                return try ImageGeneration.saveCodexImage(image, in: folder)
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
            if process.isRunning { process.terminate() }
        }
    }

    private static func makeServer(_ executable: String, arguments: [String] = []) -> Process {
        makeProcess(executable, arguments: Engine.codexHostOptions + ["app-server", "-c", #"model_provider="openai""#] + arguments)
    }

    private static func withServer<T>(_ process: Process, timeout seconds: Int? = 25, experimental: Bool = false, body: (Server) throws -> T) throws -> T {
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try Task.checkCancellation()
        try process.run()
        let timeout = seconds.map { terminateAfter($0, process: process) }
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        defer {
            timeout?.cancel()
            try? writer.close()
            if process.isRunning { process.terminate() }
        }
        let server = Server(writer: writer, reader: output.fileHandleForReading)
        _ = try server.request("initialize", ["capabilities": ["experimentalApi": experimental], "clientInfo": [
            "name": "porubot_agent", "title": "Chernushka", "version":
                Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        ]])
        try server.send(["method": "initialized"])
        return try body(server)
    }

    private final class Server {
        let writer: FileHandle
        let reader: FileHandle
        private var pending = Data()
        private var nextID = 0

        init(writer: FileHandle, reader: FileHandle) {
            self.writer = writer
            self.reader = reader
        }

        func send(_ message: [String: Any]) throws {
            try Task.checkCancellation()
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(10)
            try writer.write(contentsOf: line)
        }

        func read() throws -> [String: Any] {
            var scanned=0
            while true {
                try Task.checkCancellation()
                guard let newline = pending.dropFirst(scanned).firstIndex(of: 10) else {
                    scanned=pending.count
                    let chunk = reader.availableData
                    guard !chunk.isEmpty else { throw CocoaError(.fileReadUnknown) }
                    pending.append(chunk)
                    continue
                }
                let line = Data(pending.prefix(upTo: newline))
                pending.removeSubrange(...newline)
                scanned=0
                if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { return event }
            }
        }

        func request(_ method: String, _ params: [String: Any] = [:], onEvent: ([String: Any]) -> Void = { _ in }) throws -> [String: Any] {
            nextID += 1
            try send(["id": nextID, "method": method, "params": params])
            while true {
                let reply = try read()
                guard reply["id"] as? Int == nextID else { onEvent(reply); continue }
                if let error = reply["error"] as? [String: Any], let message = error["message"] as? String {
                    throw ImageGeneration.Failure(message)
                }
                guard let result = reply["result"] as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
                return result
            }
        }

        func isSignedIn() throws -> Bool {
            let result = try request("account/read", ["refreshToken": false])
            let account = result["account"] as? [String: Any]
            return ["chatgpt", "chatgptAuthTokens"].contains(account?["type"] as? String ?? "")
        }

        func list<Entry: Decodable & Identifiable>(_ method: String, params initial: [String: Any]) throws -> [Entry] {
            var params = initial
            var seen = Set<Entry.ID>()
            var cursors = Set<String>()
            var entries: [Entry] = []
            repeat {
                let data = try JSONSerialization.data(withJSONObject: request(method, params))
                let page = try JSONDecoder().decode(Page<Entry>.self, from: data)
                entries += page.data.filter { seen.insert($0.id).inserted }
                guard let cursor = page.nextCursor else { return entries }
                guard cursors.insert(cursor).inserted else { throw CocoaError(.fileReadCorruptFile) }
                params["cursor"] = cursor
            } while true
        }
    }

    static func signIn(executable: String) throws -> Bool {
        let process = makeProcess(executable, arguments: ["login"])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let timeout = terminateAfter(300, process: process)
        defer { timeout.cancel() }
        process.waitUntilExit()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    private static func makeProcess(_ executable: String, arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Engine.codex.environment(key: "", account: true)
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        return process
    }

    private static func terminateAfter(_ seconds: Int, process: Process) -> DispatchWorkItem {
        let timeout = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout)
        return timeout
    }
}

enum AntigravitySessionIndex {
    static func load() -> [SavedSession] {
        let sql = """
        SELECT conversation_id, substr(coalesce(nullif(trim(title), ''), trim(preview)),1,160) AS title, workspace_uris
        FROM conversation_summaries WHERE trim(title) != '' OR trim(preview) != ''
        ORDER BY last_modified_time DESC LIMIT 200
        """
        return (query(sql, as: [Row].self) ?? []).flatMap(\.sessions)
    }

    static func conversation(id: String) -> CodexConnection.Conversation? {
        guard UUID(uuidString: id) != nil else { return nil }
        struct Chunk: Decodable { let user: String?; let agent: String? }
        let rows = query("""
        SELECT substr(user_body,1,2000) AS user, substr(agent_body,1,5000) AS agent
        FROM conversations_fts WHERE conversation_id = '\(id)'
        ORDER BY CAST(chunk_index AS INTEGER) DESC LIMIT 5
        """, as: [Chunk].self) ?? []
        let parts = rows.reversed().flatMap { row -> [String] in
            var lines: [String] = []
            if let user = row.user, !user.isEmpty { lines.append("**" + tr("Ты", "You") + "**\n\n" + user) }
            if let agent = row.agent, !agent.isEmpty { lines.append("**Antigravity**\n\n" + agent) }
            return lines
        }
        guard !parts.isEmpty else { return nil }
        let turns: [CodexConnection.Conversation.Turn] = rows.reversed().map {
            .init(prompt: $0.user ?? "", response: $0.agent ?? "", thinking: "")
        }
        return .init(response: parts.joined(separator: "\n\n"), thinking: "", turns: turns)
    }

    private static func query<T: Decodable>(_ sql: String, as type: T.Type) -> T? {
        let db = Engine.home + "/.gemini/antigravity-cli/conversation_summaries.db"
        guard FileManager.default.isReadableFile(atPath: db) else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", "-json", db, sql]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return (try JSONDecoder().decode(type, from: data))
        } catch { return nil }
    }

    private struct Row: Decodable {
        let conversation_id: String?
        let title: String
        let workspace_uris: String

        var sessions: [SavedSession] {
            guard let id = conversation_id, UUID(uuidString: id) != nil,
                  let uris = try? JSONDecoder().decode([String].self, from: Data(workspace_uris.utf8)) else { return [] }
            return uris.compactMap { uri in
                guard let url = URL(string: uri), url.isFileURL else { return nil }
                return SavedSession(id: id, engine: Engine.gemini.rawValue, folder: SavedSession.workspace(url.path),
                    title: title.isEmpty ? tr("Разговор без названия", "Untitled conversation") : title)
            }
        }
    }
}

enum RouterModelIndex {
    struct Model: Decodable {
        let id: String
        let pricing: [String: String]?
        let supported_parameters: [String]?

        var indicativeCost: Double? {
            guard let pricing, let inputText = pricing["prompt"], let outputText = pricing["completion"],
                  let input = Double(inputText), let output = Double(outputText),
                  input.isFinite, output.isFinite, input >= 0, output >= 0 else { return nil }
            return 1000 * input + 300 * output
        }
    }

    static func load() async -> [Model] {
        struct Catalog: Decodable { let data: [Model] }
        let url = URL(string: "https://openrouter.ai/api/v1/models")!
        let request = URLRequest(url: url, timeoutInterval: 8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return [] }
        return catalog.data.filter { $0.supported_parameters?.contains("tools") == true }
            .sorted { $0.id < $1.id }
    }
}

enum ClaudeTranscript {
    static func read(id:String,workspace:String) -> CodexConnection.Conversation? {
        guard UUID(uuidString:id) != nil else { return nil }
        let fm = FileManager.default
        let home = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath:$0) }
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let root = home.appendingPathComponent("projects").resolvingSymlinksInPath()
        guard let dirs = try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil) else {return nil}
        for dir in dirs {
            let path = dir.appendingPathComponent(id+".jsonl")
            guard (try? dir.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false,
                  (try? path.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let size = (try? fm.attributesOfItem(atPath:path.path))?[.size] as? NSNumber,
                  size.intValue <= 32*1024*1024, let data=try? Data(contentsOf:path) else {continue}
            var turns=[CodexConnection.Conversation.Turn]()
            var prompt="", answer=""
            func flush() {
                if !prompt.isEmpty {turns.append(.init(prompt:prompt,response:answer,thinking:""))}
                prompt="";answer=""
            }
            for line in data.split(separator:10) {
                guard let row=try? JSONSerialization.jsonObject(with:Data(line)) as? [String:Any],
                      row["sessionId"] as? String == id, row["isSidechain"] as? Bool != true,
                      let cwd=row["cwd"] as? String, SavedSession.workspace(cwd)==workspace,
                      let message=row["message"] as? [String:Any], let role=message["role"] as? String else {continue}
                let blocks=message["content"] as? [[String:Any]] ?? []
                let text=message["content"] as? String ?? blocks.filter{$0["type"] as? String=="text"}.compactMap{$0["text"] as? String}.joined(separator:"\n")
                if text.isEmpty {continue}
                if role=="user" {flush();prompt=text}
                if role=="assistant" {answer += (answer.isEmpty ? "" : "\n")+text}
            }
            flush()
            if let last=turns.last {return .init(response:last.response,thinking:"",turns:Array(turns.suffix(150)))}
        }
        return nil
    }
}
