import Foundation

// One instance per request. Review exact arguments before execution, without shell interpolation.
final class DeepSeekTools {
    typealias Object = [String: Any]
    let root: URL
    let writable: Bool
    var snapshots: [String: Data] = [:]
    private var pending: [String:Data] = [:]
    private var patches: [FileChange] = []
    private var declined = false
    var changes: [FileChange] = []
    var tests: [PytestRun] = []
    private let consent: @MainActor (String, String) -> Bool

    enum Review { case deny, once, commandsForTask }
    private var approvedCommands = Set<Data>()
    private var review: (@MainActor (String, String, Bool) -> Review)?

    convenience init(folder: String, writable: Bool, review: @escaping @MainActor (String, String, Bool) -> Review) {
        self.init(folder: folder, writable: writable) { _,_ in false }
        self.review = review
    }

    init(folder: String, writable: Bool, consent: @escaping @MainActor (String, String) -> Bool) {
        root = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        self.writable = writable
        self.consent = consent
    }

    func schema() throws -> [Object] {
        let file = Bundle.main.url(forResource: "deepseek-tools", withExtension: "json")
            ?? URL(fileURLWithPath: "Shared/deepseek-tools.json")
        guard let tools = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Object] else { throw Failure() }
        return tools.filter { writable || ["list_files","read_file"].contains($0["name"] as? String ?? "") }
    }

    func gatewaySchema() throws -> [Object] {
        let allowed: Set<String> = writable
            ? ["list_files", "read_file", "edit_file", "git_status", "run_tests", "run_command"]
            : ["list_files", "read_file"]
        return try schema().filter { allowed.contains($0["name"] as? String ?? "") }
    }

    struct Failure: Error {}
    private func allowed(_ name: String) -> Bool {
        let n = name.lowercased()
        return !n.isEmpty && !n.hasPrefix(".") && !n.contains(":") && !n.contains("\\")
            && !n.contains(where: { $0.isNewline }) && !["node_modules","vendor","__pycache__","id_rsa","id_ed25519"].contains(n)
            && !["secret","credential","password",".pem",".p12",".key",".env"].contains(where: n.contains)
    }

    func resolve(_ path: String) throws -> URL {
        var url = root
        guard root.path != "/", !path.isEmpty, path.utf8.count < 1024 else { throw Failure() }
        for part in path.components(separatedBy: "/") {
            guard allowed(part) else { throw Failure() }
            url.appendPathComponent(part)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
                guard let type = attrs[.type] as? FileAttributeType, type == .typeDirectory ||
                      (type == .typeRegular && attrs[.referenceCount] as? Int == 1) else { throw Failure() }
            }
        }
        guard url.resolvingSymlinksInPath().path == url.path else { throw Failure() }
        return url
    }

    private func bytes(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.readToEnd() ?? Data()
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw Failure() }
        return data
    }

    @MainActor func flush(command: String? = nil) throws {
        guard !pending.isEmpty || command != nil else { return }
        guard !declined else { throw Failure() }
        var preview = patches.map { $0.path + "\n" + ($0.diff ?? "") }.joined(separator: "\n\n")
        try Task.checkCancellation()
        // Match the complete serialized argv, including byte-distinct Unicode arguments.
        let commandID = command.map { Data($0.utf8) }
        let askCommand = commandID.map { !approvedCommands.contains($0) } ?? false
        if commandID != nil && !askCommand && pending.isEmpty { return }
        if let command { preview = command + tr("\nЛокальная команда вне песочницы. Вывод будет отправлен выбранной модели.", "\nLocal command outside the sandbox. Output goes to the selected model.") + "\n\n" + preview }
        let decision = review?(root.path, preview, askCommand) ?? (consent(root.path, preview) ? .once : .deny)
        switch decision {
        case .deny: declined = true; throw CancellationError()
        case .commandsForTask: if askCommand, writable, let commandID { approvedCommands.insert(commandID) }
        case .once: break
        }
        try Task.checkCancellation()
        func checked(_ path: String) throws -> URL {
            let url = try resolve(path)
            if let original = snapshots[path] { guard try bytes(url) == original else { throw Failure() } }
            else if FileManager.default.fileExists(atPath: url.path) { throw Failure() }
            return url
        }
        for path in pending.keys { _ = try checked(path) }
        for (path,data) in pending {
            let url = try checked(path)
            if snapshots[path] == nil { try data.write(to: url, options: .withoutOverwriting) }
            else { try data.write(to: url, options: .atomic) }
            snapshots[path] = data
            changes += patches.filter { $0.path == path }
        }
        pending.removeAll()
        patches.removeAll()
    }

    @MainActor func perform(_ name: String, _ input: Object) async throws -> String {
        try Task.checkCancellation()
        let path = input["path"] as? String ?? ""
        let offset = input["offset"] as? Int ?? 0
        guard offset >= 0 else { throw Failure() }
        switch name {
        case "list_files":
            let dir = path == "." ? root : try resolve(path)
            guard root.path != "/" else { throw Failure() }
            let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(allowed).sorted()
            guard offset <= entries.count else { throw Failure() }
            let end = offset + min(entries.count - offset, 160)
            return entries[offset..<end].joined(separator: "\n") + (end < entries.count ? "\n[next_offset=\(end)]" : "")
        case "read_file":
            let data: Data
            if let staged = pending[path] { data = staged }
            else if offset > 0, let snapshot = snapshots[path] { data = snapshot }
            else { data = try bytes(resolve(path)); snapshots[path] = data }
            guard offset <= data.count, offset == data.count || data[offset] & 0xC0 != 0x80 else { throw Failure() }
            var end = offset + min(24576, data.count - offset)
            while end < data.count && data[end] & 0xC0 == 0x80 { end -= 1 }
            return String(decoding: data[offset..<end], as: UTF8.self) + (end < data.count ? "\n[next_offset=\(end)]" : "")
        case "edit_file":
            guard writable, let old = input["old_text"] as? String, let new = input["new_text"] as? String,
                  old != new, !new.contains("\0") else { throw Failure() }
            let url = try resolve(path)
            let data: Data
            if old.isEmpty {
                guard pending[path] == nil, !FileManager.default.fileExists(atPath: url.path) else { throw Failure() }
                data = Data(new.utf8)
            } else {
                guard let before = pending[path] ?? snapshots[path] else { throw Failure() }
                let parts = String(decoding: before, as: UTF8.self).components(separatedBy: old)
                guard parts.count == 2 else { throw Failure() }
                data = Data(parts.joined(separator: new).utf8)
            }
            let diff = "- " + old.replacingOccurrences(of: "\n", with: "\n- ") + "\n+ " + new.replacingOccurrences(of: "\n", with: "\n+ ")
            pending[path] = data
            patches.append(FileChange(id: UUID().uuidString, path: path, changedLines: nil, diff: diff, state: .applied))
            return "Staged for review. Applied after final answer or before tests. Continue other edits."
        case "run_command":
            guard writable, let program = input["program"] as? String,
                  program.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+\-]*$"#, options: .regularExpression) != nil,
                  let args = input["arguments"] as? [String],
                  !args.contains(where: { $0.contains("\0") }) else { throw Failure() }
            let command = [program] + args
            let preview = String(decoding: try JSONSerialization.data(withJSONObject: command, options: .withoutEscapingSlashes), as: UTF8.self)
            try flush(command: preview)
            try Task.checkCancellation()
            return try await Self.command(root,command)
        case "git_status", "run_tests":
            let test = name == "run_tests"
            guard writable else { throw Failure() }
            let args = test ? [PytestRun.python(in: root.path),"-m","pytest","-q"] : ["git","-c","core.fsmonitor=false","status","--short","--","."]
            try flush(command: args.joined(separator: " "))
            try Task.checkCancellation()
            let output = try await Self.command(root, args)
            if test, let result = PytestRun.parse(output) { tests.append(result) }
            return output
        default: throw Failure()
        }
    }

    private static func command(_ root: URL, _ args: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.currentDirectoryURL = root
        process.environment = ["PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME":NSHomeDirectory(),"GIT_OPTIONAL_LOCKS":"0","GIT_TERMINAL_PROMPT":"0"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let handle = pipe.fileHandleForReading
        defer { if process.isRunning { process.terminate() }; try? handle.close() }
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var shortened = false
        while true {
            try Task.checkCancellation()
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                if data.count < 65536 { data.append(contentsOf: buffer.prefix(n)) } else { shortened = true }
            } else if !process.isRunning {
                return "exit \(process.terminationStatus)\n" + String(decoding: data, as: UTF8.self) + (shortened ? "\n[output truncated]" : "")
            } else { try await Task.sleep(nanoseconds: 30_000_000) }
        }
    }
}
