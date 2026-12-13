import Combine
import Foundation

struct HistoryEntry: Codable, Equatable, Identifiable {
    let id: UUID
    let timestamp: Date
    let engine: String
    let model: String
    let folder: String
    let sessionID: String?
    let prompt: String
    let thinking: String
    let response: String
    let status: String
    let duration: Int?
    var imagePath: String? = nil
    var routingTask: LocalRouting.TaskState? = nil
    var conversationID: UUID? = nil
    var connectionID: String? = nil
    var pytestRuns: [PytestRun]? = nil

    static func conversationTurns(_ entries: [Self], id: UUID, workspace: String, segmentKeys: Set<String>) -> [Self] {
        entries.filter { entry in
            guard !entry.isImage, SavedSession.workspace(entry.folder) == workspace else { return false }
            if let group = entry.conversationID { return group == id }
            if entry.routingTask?.id == id { return true }
            return entry.sessionID.map { segmentKeys.contains(entry.engine + "/" + workspace + "/" + $0) } ?? false
        }
    }

    var isImage: Bool { imagePath != nil }
}

enum ConversationHandoff {
    static func resumeID(_ sessionID: String?, previousModel: String?, model: String, share: Bool) -> String? {
        guard share, previousModel.map({ $0.caseInsensitiveCompare(model) == .orderedSame }) ?? model.isEmpty else { return nil }
        return sessionID
    }

    static func prompt(_ text: String, turns: [HistoryEntry], originalTask: String? = nil) -> String {
        let excerpt = turns.filter { !$0.isImage && (!$0.prompt.isEmpty || !$0.response.isEmpty) }.suffix(originalTask == nil ? 5 : 2).map { turn in
            var lines: [String] = []
            if !turn.prompt.isEmpty && turn.prompt != originalTask { lines.append("User: " + String(turn.prompt.prefix(1500))) }
            if !turn.response.isEmpty { lines.append("Assistant: " + String(turn.response.prefix(2000))) }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
        var sections: [String] = []
        if let originalTask, !originalTask.isEmpty { sections.append("Original task:\n" + originalTask) }
        if !excerpt.isEmpty { sections.append("Previous conversation for context. Do not repeat completed actions.\n\n" + excerpt) }
        guard !sections.isEmpty else { return text }
        return (sections + ["Current request:\n" + text]).joined(separator: "\n\n")
    }
}

@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore(fileURL: AppFiles.directory.appendingPathComponent("history.json"))

    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var error: String?
    private let fileURL: URL
    private var readable = true
    private let limit = 150

    init(fileURL: URL) {
        self.fileURL = fileURL
        do {
            let data = try Data(contentsOf: fileURL)
            entries = Array(try JSONDecoder().decode([HistoryEntry].self, from: data).prefix(limit))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            // The first completed run creates the history.
        } catch {
            readable = false
            self.error = tr("Не удалось прочитать history.json.", "Could not read history.json.")
        }
    }

    func insert(_ entry: HistoryEntry) {
        save(Array(([entry] + entries.filter { $0.id != entry.id }).prefix(limit)))
    }

    func delete(_ id: UUID) { save(entries.filter { $0.id != id }) }
    func clear() { save([]) }

    private func save(_ updated: [HistoryEntry]) {
        guard readable else { return }
        let files = FileManager.default
        let folder = fileURL.deletingLastPathComponent()
        // Stage private data on the same volume before atomically replacing the previous history.
        let staging = folder.appendingPathComponent(".history-\(UUID().uuidString)", isDirectory: true)
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: staging) }
            let next = staging.appendingPathComponent("history.json")
            try JSONEncoder().encode(updated).write(to: next, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: next.path)
            guard rename(next.path, fileURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            entries = updated
            error = nil
        } catch {
            self.error = tr("Не удалось сохранить историю.", "Could not save conversation history.")
        }
    }
}


enum RoutingLog {
    #if PRIVATE_ROUTING_TEXT
    private static let filename = "routing-private.jsonl"
    #else
    private static let filename = "routing.jsonl"
    #endif
    static let url = AppFiles.directory.appendingPathComponent(filename)
    private static let limit: UInt64 = 2 * 1024 * 1024
    private static let lock = NSLock()

    static func model(_ value: String) -> String {
        if value.isEmpty { return "default" }
        guard value.count <= 120, value.range(of: #"^[~a-zA-Z0-9][a-zA-Z0-9 ._~:/()\[\]-]*$"#, options: .regularExpression) != nil,
              !value.lowercased().hasPrefix("sk-"), !value.hasPrefix("AIza") else { return "[redacted]" }
        return value
    }

    static func text(_ value: String, secrets: [String]) -> [String: Any] {
        #if PRIVATE_ROUTING_TEXT
        var clean = value
        for secret in secrets where !secret.isEmpty { clean = clean.replacingOccurrences(of: secret, with: "[redacted]") }
        clean = clean.replacingOccurrences(of: #"(?i)\b(?:sk-[A-Za-z0-9_-]{12,}|AIza[A-Za-z0-9_-]{20,})\b"#,
                                           with: "[redacted]", options: .regularExpression)
        return ["text": String(clean.prefix(12_000))]
        #else
        return [:]
        #endif
    }

    static func write(_ id: UUID?, _ event: String, _ fields: [String: Any] = [:], to file: URL = url) {
        guard let id else { return }
        var row = fields
        row["id"] = id.uuidString
        row["event"] = event
        row["time"] = ISO8601DateFormatter().string(from: Date())
        guard var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        data.append(10)
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        do {
            let parent = file.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let size = (try? fm.attributesOfItem(atPath: file.path)[.size]) as? NSNumber,
               size.uint64Value + UInt64(data.count) > limit {
                _ = rename(file.path, file.deletingPathExtension().appendingPathExtension("previous.jsonl").path)
            }
            if !fm.fileExists(atPath: file.path) {
                guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch { }
    }
}

enum AppFiles {
    static let directory: URL = {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let folder = base.appendingPathComponent("Chernushka")
        let old = base.appendingPathComponent("Chernushka Preview")
        if fm.fileExists(atPath:old.path), !fm.fileExists(atPath:folder.path) {
            do { try fm.copyItem(at:old,to:folder) } catch { return old }
        }
        return folder
    }()
}
