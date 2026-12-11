import Foundation

@main
struct RunnerChecks {
    private static let id = "00000000-0000-0000-0000-000000000001"

    @MainActor
    static func main() async throws {
        precondition(blockedCommandLabel("python3 -c \"p.write_text('text')\"") == tr("Команда не выполнена", "Command did not run"))
        precondition(blockedCommandLabel("python3 -m pytest") == tr("Проверка не выполнена", "Verification did not run"))
        precondition(LocalRouting.providerOrder(economy: true, coding: false).first == .deepseek)
        precondition(LocalRouting.providerOrder(economy: false, coding: true).first == .codex)
        precondition(LocalRouting.isCoding("Исправь тест в скрипте"))
        struct RoutingFixture: Decodable {
            let prompt: String
            let historyBytes: Int
            let classification: String
            let greeting: Bool?
        }
        let fixtureData = try Data(contentsOf: URL(fileURLWithPath: "tests/auto-routing.json"))
        for item in try JSONDecoder().decode([RoutingFixture].self, from: fixtureData) {
            let actual = LocalRouting.classify(item.prompt, historyCharacters: item.historyBytes)
            precondition(String(describing: actual) == item.classification)
            if let greeting = item.greeting { precondition(LocalRouting.isGreeting(item.prompt) == greeting) }
        }
        let geminiCatalog = ModelChoice.catalog(
            "flash-low\tGemini 3.8 Flash (Low)\nflash-high\tGemini 3.8 Flash (High)\nGemini Test (XHigh)\n"
        )
        let flash = "Gemini 3.8 Flash"
        precondition(ModelChoice.variants(for: flash, in: geminiCatalog).map(\.effort) == ["low", "high"])
        precondition(ModelChoice.resolve(flash, effort: "high", in: geminiCatalog) == "flash-high")
        precondition(ModelChoice.resolve(flash, effort: "xhigh", in: geminiCatalog) == "flash-low")
        precondition(ModelChoice.resolve("flash-high", effort: "low", in: geminiCatalog) == "flash-high")
        precondition(ModelChoice.resolve(flash, effort: "", in: []) == "gemini-3.8-flash-low")
        precondition(ModelChoice.resolve("Gemini Test", effort: "xhigh", in: geminiCatalog) == "Gemini Test (XHigh)")
        precondition(LocalRouting.quality(provider: .gemini, id: "gemini-4-neon-xhigh") == .premium)
        precondition(LocalRouting.quality(provider: .gemini, id: "Gemini 4 Carbon (Medium)") == .premium)
        precondition(LocalRouting.quality(provider: .gemini, id: "opaque-id", label: "Gemini 4 Hydrogen · high") == .standard)
        precondition(LocalRouting.quality(provider: .gemini, id: "gemini-4-argon-low") == nil)
        precondition(ModelChoice.catalog("opaque-argon\tGemini 4 Argon (Medium)\ngemini-4-neon-medium\tGemini 4 Neon (Medium)").map(\.selector) == ["gemini-4-neon-medium"])
        precondition(LocalRouting.quality(provider: .gemini, id: "Gemini 3.7 Flash (High)") == .economical)
        precondition(LocalRouting.quality(provider: .gemini, id: "gemini-4-neon-image") == nil)
        precondition(LocalRouting.referenceCost(provider: .gemini, id: "gemini-3.7-flash") == nil)
        precondition(LocalRouting.quality(provider: .claude, id: "claude-haiku-4-5-20251001") == .economical)
        precondition(LocalRouting.quality(provider: .claude, id: "sonnet") == .standard)
        precondition(LocalRouting.quality(provider: .router, id: "anthropic/claude-opus-4.8") == .premium)
        precondition(LocalRouting.quality(provider: .claude, id: "claude-fable-5-2") == .premium)
        let claudeCatalog = ModelChoice.catalog("custom-sonnet\tClaude Sonnet 5.5 (thinking)")
        precondition(claudeCatalog.count == 1 && LocalRouting.quality(provider: .gemini, id: claudeCatalog[0].selector, label: claudeCatalog[0].label) == .standard)
        for effort in ["", "low"] {
            let args = Engine.gemini.arguments(model: flash, effort: effort, mode: "plan", catalog: false)
            precondition(!args.contains("--effort"))
        }
        let deepSeekFlash: (Engine, String, LocalRouting.Quality) = (.deepseek, "deepseek-flash", .economical)
        let geminiFlash: (Engine, String, LocalRouting.Quality) = (.gemini, "gemini-3.8-flash-low", .economical)
        precondition(LocalRouting.prefers(deepSeekFlash, over: geminiFlash, for: .simple, current: .gemini))
        precondition(LocalRouting.prefers(deepSeekFlash, over: geminiFlash, for: .working, current: .gemini))
        let haiku: (Engine, String, LocalRouting.Quality) = (.claude, "haiku", .economical)
        let pro: (Engine, String, LocalRouting.Quality) = (.deepseek, "deepseek-v4-pro", .premium)
        let codexStandard: (Engine, String, LocalRouting.Quality) = (.codex, "gpt-5.4", .standard)
        precondition(LocalRouting.prefers(haiku, over: deepSeekFlash, for: .simple, current: .deepseek))
        precondition(LocalRouting.prefers(codexStandard, over: haiku, for: .working, current: .claude))
        precondition(LocalRouting.prefers(pro, over: codexStandard, for: .complex, current: .codex))
        let codexAccount: (Engine, String, LocalRouting.Quality) = (.codex, "", .standard)
        let hydrogen: (Engine, String, LocalRouting.Quality) = (.gemini, "gemini-4-hydrogen-medium", .standard)
        let neon: (Engine, String, LocalRouting.Quality) = (.gemini, "gemini-4-neon-medium", .premium)
        let carbon: (Engine, String, LocalRouting.Quality) = (.gemini, "gemini-4-carbon-medium", .premium)
        precondition(LocalRouting.prefers(codexAccount, over: hydrogen, for: .simple, current: .deepseek, escalating: true, repeatedTests: true))
        precondition(LocalRouting.prefers(hydrogen, over: pro, for: .complex, current: .deepseek, escalating: true))
        precondition(LocalRouting.prefers(codexStandard, over: pro, for: .complex, current: .deepseek, escalating: true))
        precondition(LocalRouting.prefers(neon, over: carbon, for: .complex, current: .deepseek, escalating: true))
        precondition(LocalRouting.referenceCost(provider: .gemini, id: "Gemini 4 Carbon (High)") == 0.01)
        precondition(LocalRouting.referenceCost(provider: .gemini, id: "gemini-4-neon-xhigh") == 0.0075)
        precondition(LocalRouting.classifyTurn("Продолжай!", previous: ["Проверь безопасность авторизации", "Продолжай"]) == .complex)
        precondition(LocalRouting.classifyTurn("Переведи слово security", previous: ["Проверь безопасность авторизации"]) == .simple)
        let before = LocalRouting.referenceCost(provider: .gemini, id: "gemini-3.8-flash-low", date: Date(timeIntervalSince1970: 1_798_761_599))
        let after = LocalRouting.referenceCost(provider: .gemini, id: "gemini-3.8-flash-low", date: Date(timeIntervalSince1970: 1_798_761_600))
        precondition(before.map { $0 * 2 } == after)
        precondition(ConversationHandoff.resumeID(id, previousModel: "gemini-3.8-flash-low", model: "gemini-3.8-flash-low", share: true) == id)
        precondition(ConversationHandoff.resumeID(id, previousModel: "gemini-3.8-flash-low", model: "gemini-3.8-flash-high", share: true) == nil)
        precondition(ConversationHandoff.resumeID(id, previousModel: "gemini-3.8-flash-low", model: "gemini-3.8-flash-low", share: false) == nil)
        let exchanges = (1...6).map { index in
            HistoryEntry(id: UUID(), timestamp: Date(), engine: Engine.gemini.rawValue, model: "gemini-3.8-flash-low",
                         folder: "/tmp", sessionID: id, prompt: "Question \(index)", thinking: "Internal detail",
                         response: "Answer \(index)", status: "Done", duration: nil)
        }
        let handoff = ConversationHandoff.prompt("New request", turns: exchanges)
        precondition(!handoff.contains("Question 1") && handoff.contains("User: Question 2"))
        precondition(handoff.contains("Assistant: Answer 6") && !handoff.contains("Internal detail"))
        precondition(handoff.hasSuffix("Current request:\nNew request"))
        precondition(ConversationHandoff.prompt("New request", turns: []) == "New request")
        precondition(LocalRouting.codexModel("gpt-5.4", account: true, automatic: true, available: ["gpt-5.4"]) == "")
        precondition(LocalRouting.codexModel("gpt-5.4", account: true, automatic: false, available: ["gpt-6-sol"]) == "")
        precondition(LocalRouting.codexModel("gpt-5.4", account: false, automatic: true, available: []) == "gpt-5.4")
        precondition(!LocalRouting.routeChanged(from: (.deepseek, "deepseek-flash"), to: .deepseek, model: "deepseek-flash"))
        precondition(LocalRouting.routeChanged(from: (.deepseek, "deepseek-flash"), to: .deepseek, model: "deepseek-v4-pro"))
        precondition(LocalRouting.routeChanged(from: (.deepseek, "deepseek-flash"), to: .codex, model: ""))
        let puzzle = LocalRouting.taskDecision("Докажи решение задачи о монетах", state: nil, previous: [])
        let confusion = LocalRouting.taskDecision("Во блин, ничего не понял", state: puzzle.task, previous: [])
        precondition(confusion.keepsRoute && confusion.kind == .complex && confusion.reason == "explanation")
        precondition(confusion.task?.id == puzzle.task?.id)
        let failed = LocalRouting.taskDecision("Решение неверное", state: puzzle.task, previous: [])
        precondition(failed.escalates && LocalRouting.minimumQuality(failed, current: .standard) == 2)
        let closed = LocalRouting.taskDecision("Задача решена", state: puzzle.task, previous: [])
        let reopenedTask = LocalRouting.taskDecision("Решение неверное", state: closed.task, previous: [])
        precondition(closed.task?.active == false && reopenedTask.task?.active == true && reopenedTask.task?.id == puzzle.task?.id)
        let newTask = LocalRouting.taskDecision("Новая задача: переведи слово security", state: puzzle.task, previous: [])
        precondition(newTask.resetsContext && newTask.kind == .simple && newTask.task?.id != puzzle.task?.id)
        let handoffOnFailure = ConversationHandoff.prompt("Решение неверное", turns: exchanges, originalTask: "Original problem")
        precondition(handoffOnFailure.contains("Original problem") && !handoffOnFailure.contains("Question 4"))
        precondition(handoffOnFailure.contains("Question 5") && handoffOnFailure.contains("Answer 6"))
        let testReport = "Упали test_boundary_is_half_open и test_retry_after_exact. Вывод: AssertionError"
        let firstTestReport = LocalRouting.taskDecision(testReport, state: puzzle.task, previous: [])
        let sameReport = LocalRouting.taskDecision("FAILED test_retry_after_exact and test_boundary_is_half_open",
                                                  state: firstTestReport.task, previous: [])
        let differentReport = LocalRouting.taskDecision("Упал test_keys_are_independent", state: firstTestReport.task, previous: [])
        precondition(firstTestReport.reason == "retry_same_agent" && firstTestReport.keepsRoute)
        precondition(sameReport.reason == "repeated_test_failure" && sameReport.escalates && sameReport.task?.testFailure == nil)
        precondition(differentReport.reason == "retry_same_agent")
        precondition(LocalRouting.testFailureSignature("401 Unauthorized while test_boundary_is_half_open failed") == nil)
        let readme = LocalRouting.taskDecision("Ок, новая задача: напиши README модуля, 20 строк", state: puzzle.task, previous: [])
        let restoredTask = LocalRouting.taskDecision("Вернись к первой задаче: добавь счётчик отказов",
                                                     state: readme.task, previous: [], firstTask: puzzle.task)
        precondition(readme.resetsContext && readme.task?.id != puzzle.task?.id)
        precondition(restoredTask.keepsRoute && restoredTask.reason == "return_to_task" && restoredTask.task?.id == puzzle.task?.id)
        precondition(LocalRouting.taskDecision("Вернись к первой задаче", state: nil, previous: []).reason == "task_not_found")
        let oldChat = LocalRouting.taskDecision("А почему?", state: nil, previous: ["Проверь безопасность авторизации"])
        precondition(oldChat.keepsRoute && oldChat.kind == .complex)
        print("PASS shared economy-routing fixtures")
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("porubot-tests-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }

        let routingFile = folder.appendingPathComponent("routing.jsonl")
        let routingID = UUID()
        var routingFields: [String: Any] = ["taskClass": "simple", "model": "deepseek-flash"]
        routingFields.merge(RoutingLog.text("sample prompt with local-secret", secrets: ["local-secret"])) { first, _ in first }
        RoutingLog.write(routingID, "classified", routingFields, to: routingFile)
        RoutingLog.write(routingID, "finished", ["durationSeconds": 1], to: routingFile)
        let routeLines = try String(contentsOf: routingFile, encoding: .utf8).split(separator: "\n")
        precondition(routeLines.count == 2 && routeLines.allSatisfy { $0.contains(routingID.uuidString) })
        #if PRIVATE_ROUTING_TEXT
        precondition(routeLines[0].contains("sample prompt") && !routeLines[0].contains("local-secret"))
        #else
        precondition(!routeLines[0].contains("sample prompt"))
        #endif
        let logPermissions = try files.attributesOfItem(atPath: routingFile.path)[.posixPermissions] as? NSNumber
        precondition(logPermissions?.intValue == 0o600)
        let conversation = UUID()
        let workspace = SavedSession.workspace(folder.path)
        let firstSegment = SavedSession(id: "claude-segment", engine: Engine.deepseek.rawValue, folder: workspace,
                                        title: "One conversation", conversationID: conversation)
        let latestSegment = SavedSession(id: "codex-segment", engine: Engine.codex.rawValue, folder: workspace,
                                         title: "One conversation", conversationID: conversation)
        let independent = SavedSession(id: "unrelated", engine: Engine.codex.rawValue, folder: workspace, title: "Another chat")
        let segments = [latestSegment, firstSegment, independent]
        precondition(SavedSession.projectRows(segments, workspace: workspace, hidden: []) == [latestSegment, independent])
        precondition(SavedSession.projectRows(segments, workspace: workspace, hidden: [latestSegment.projectKey]) == [independent])
        let rows = segments.map { session in
            HistoryEntry(id: UUID(), timestamp: Date(), engine: session.engine, model: "", folder: session.folder,
                         sessionID: session.id, prompt: session.title, thinking: "", response: "Reply", status: "Done", duration: nil)
        }
        precondition(HistoryEntry.conversationTurns(rows, id: conversation, workspace: workspace,
            segmentKeys: [latestSegment.nativeKey, firstSegment.nativeKey]).map(\.sessionID) == [latestSegment.id, firstSegment.id])
        let validPNG = folder.appendingPathComponent("valid.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!.write(to: validPNG)
        let reference = try ImageGeneration.readReference(validPNG)
        precondition(reference.mime == "image/png")
        let mismatched = folder.appendingPathComponent("wrong.jpg")
        try reference.bytes.write(to: mismatched)
        let renamed = folder.appendingPathComponent("renamed.png")
        try Data("invalid image".utf8).write(to: renamed)
        precondition((try? ImageGeneration.readReference(mismatched)) == nil)
        precondition((try? ImageGeneration.readReference(renamed)) == nil)
        precondition((try? ImageGeneration.saveCodexImage(Data("invalid".utf8), in: folder)) == nil)
        print("PASS image decoding and declared-format validation")

        func fixture(_ name: String, _ script: String) throws -> String {
            let file = folder.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + script).utf8).write(to: file)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file.path
        }
        func start(_ runner: Runner, at path: String, engine: Engine = .codex,
                   prompt: String? = "Test task", key: String = "", timeout: Int = 8) {
            runner.start(engine: engine, path: path, folder: folder.path, key: key,
                         model: "", effort: "", mode: "plan", timeout: timeout,
                         prompt: prompt, account: key.isEmpty)
        }

        try files.createDirectory(at: folder.appendingPathComponent("tests"), withIntermediateDirectories: false)
        let pytest = try requireValue(PytestRun.command(in: folder.path))
        let nodeID = "tests/test_case.py::TestExamples::test_example[случай - 1: a/b [x]]"
        let pytestOutput = "Exit code 1\nFAILED \(nodeID) - AssertionError\n1 failed, 1 passed in 0.10s"
        let failedTest = try requireValue(PytestRun.parse(pytestOutput))
        precondition(failedTest.failed == [nodeID])
        precondition(PytestRun.parse("FAILED tests/test_case.py::test_example\n1 failed in 0.10s")?.failed == ["tests/test_case.py::test_example"])
        let passedTest = try requireValue(PytestRun.parse("2 passed in 0.10s"))
        precondition(PytestRun.parse("Bash requires approval") == nil)
        precondition(PytestRun.parse("ERROR collecting tests\n1 error in 0.10s") == nil)
        precondition(PytestRun.parse("FAILED tests/test_case.py::test_example - AssertionError\n2 failed in 0.10s") == nil)
        precondition(PytestRun.repeatedFailure([failedTest, failedTest]) == failedTest)
        precondition(PytestRun.repeatedFailure([failedTest, passedTest, failedTest]) == nil)
        let pytestArgs = Engine.deepseek.arguments(model: "deepseek-flash", effort: "", mode: "accept-edits", catalog: false,
                                                   pytestCommand: pytest)
        let settingsIndex = pytestArgs.firstIndex(of: "--settings")!
        let parsed = try JSONSerialization.jsonObject(with: Data(pytestArgs[settingsIndex + 1].utf8)) as! [String: Any]
        precondition((parsed["permissions"] as? [String: [String]])?["allow"] == ["Edit(./**)", "Bash(\(pytest))"])
        precondition((parsed["sandbox"] as? [String: Bool])?["allowUnsandboxedCommands"] == false)
        precondition(pytestArgs.contains { $0.contains("`" + pytest + "`") })
        precondition(!Engine.deepseek.arguments(model: "", effort: "", mode: "plan", catalog: false,
                                               pytestCommand: pytest).contains { $0.contains("Bash(") })

        func toolRow(_ id: String, command: String) throws -> String {
            let row: [String: Any] = ["type": "assistant", "message": ["content": [
                ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": command]]]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        }
        func resultRow(_ id: String) throws -> String {
            let row: [String: Any] = ["type": "user", "message": ["content": [
                ["type": "tool_result", "tool_use_id": id, "content": pytestOutput, "is_error": true as Any]]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        }
        let testsCLI = try fixture("pytest-cli", """
            printf '%s\n' '\(try toolRow("test-one", command: pytest))' '\(try resultRow("test-one"))'
            printf '%s\n' '\(try toolRow("unrelated", command: "cat something"))' '\(try resultRow("unrelated"))'
            printf '%s\n' '\(try toolRow("test-two", command: pytest))' '\(try resultRow("test-two"))'
            printf '%s\n' '{"type":"result","is_error":false,"result":"Verified result"}'
            """)
        let pytestRunner = Runner()
        pytestRunner.start(engine: .deepseek, path: testsCLI, folder: folder.path, key: "fixture", model: "deepseek-flash",
                           effort: "", mode: "accept-edits", timeout: 8, prompt: "Run pytest")
        try await wait("read actual pytest tool result") { !pytestRunner.working }
        precondition(pytestRunner.completedEntry?.pytestRuns == [failedTest, failedTest])
        precondition(!pytestRunner.deniedCommands.contains(pytest))
        print("PASS exact sandboxed pytest permission and consecutive matching tool results")
        try checkRoutingJourney(runs: try requireValue(pytestRunner.completedEntry?.pytestRuns), passed: passedTest)

        let runner = Runner()
        let detachedOutput = try fixture("detached-output", """
            printf '%s\n' '{"type":"thread.started","thread_id":"\(id)"}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"reasoning","text":"A visible summary"}}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"First message"}}'
            /bin/sleep 1
            (/bin/sleep 6) &
            printf '%s' '{"type":"turn.completed"}'
            """)
        start(runner, at: detachedOutput)
        try await wait("live response") { runner.working && runner.response == "First message" }
        try await wait("completion with inherited stdout", seconds: 3) { !runner.working }
        precondition(runner.status == tr("Завершено", "Done"))
        precondition(runner.usage == nil)
        precondition(runner.finishedSession?.id == id)
        precondition(runner.thinking == "A visible summary")
        precondition(runner.completedEntry?.sessionID == id)
        precondition(runner.completedEntry?.thinking == "A visible summary")
        precondition(runner.lastDuration != nil)
        print("PASS live output, success without usage, final line without newline, inherited stdout")

        let catalog = try fixture("catalog", "printf '%s\\t%s\\n' 'gemini-test-low' 'Gemini Test (low)'")
        start(runner, at: catalog, engine: .gemini, prompt: nil)
        try await wait("catalog completion") { !runner.working }
        precondition(runner.models.first?.id == "gemini-test-low")
        precondition(runner.response == "First message")
        print("PASS refreshing models preserves the previous result")

        runner.clearResult(preserveModels: true)
        precondition(runner.response.isEmpty && runner.thinking.isEmpty && runner.activity.isEmpty)
        precondition(runner.models.first?.id == "gemini-test-low")
        runner.showConversation(.init(response: "Selected conversation", thinking: "Selected thinking"))
        precondition(runner.response == "Selected conversation" && runner.thinking == "Selected thinking")
        precondition(runner.models.first?.id == "gemini-test-low")
        print("PASS switching conversations clears the previous result and preserves the model catalog")

        let rejected = try fixture("rejected", #"""
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Partial \"secret\""}}'
            printf '%s\n' '{"type":"turn.failed","error":{"message":"Bad \"secret\""}}'
            """#)
        start(runner, at: rejected, key: "\"secret\"")
        try await wait("failed response") { !runner.working }
        precondition(runner.status.hasPrefix(tr("CLI завершился", "CLI exited")))
        precondition(runner.response.hasPrefix("Partial"))
        precondition(!runner.response.contains("secret") && !runner.diagnostics.contains("secret"))
        precondition(runner.finishedSession == nil)
        print("PASS failed runs keep the partial answer and redact decoded secrets")

        let quota = try fixture("quota", #"""
            printf '%s\n' '{"type":"result","is_error":true,"result":"API Error: 429"}'
            exit 1
            """#)
        start(runner, at: quota, engine: .deepseek, key: "fixture")
        try await wait("quota failure") { !runner.working }
        precondition(runner.canRetryWithAnotherProvider)

        let quotaAfterTool = try fixture("quota-after-tool", #"""
            printf '%s\n' '{"type":"item.started","item":{"type":"command_execution"}}'
            printf '%s\n' '{"type":"turn.failed","error":{"message":"insufficient_quota"}}'
            exit 1
            """#)
        start(runner, at: quotaAfterTool)
        try await wait("quota failure after tool") { !runner.working }
        precondition(!runner.canRetryWithAnotherProvider)
        print("PASS quota allows fallback only before tool activity")

        let editFile = folder.appendingPathComponent("total.py")
        try Data("def total(a, b): return a - b\n".utf8).write(to: editFile)
        let editEvent = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"edit-1","name":"Edit","input":{"file_path":"total.py","old_string":"a - b","new_string":"a + b"}}]}}"#
        let deniedEdit = try fixture("denied-edit", """
            printf '%s\n' '\(editEvent)'
            printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"edit-1","is_error":true,"content":"permission not granted"}]}}'
            printf '%s\n' '{"type":"result","is_error":false,"result":"Proposed diff"}'
            """)
        start(runner, at: deniedEdit, engine: .deepseek, key: "fixture")
        try await wait("rejected edit completion") { !runner.working }
        precondition(runner.fileChanges.first?.state == .rejected)
        precondition(runner.fileChanges.first?.reason == "permission not granted")
        precondition(runner.status == tr("Изменение не применено", "Change not applied"))
        let rejectedSource = try String(contentsOf: editFile, encoding: .utf8)
        precondition(rejectedSource.contains("a - b"))

        let acceptedEdit = try fixture("accepted-edit", """
            printf '%s\n' '\(editEvent)'
            printf '%s\n' 'def total(a, b): return a + b' > total.py
            /usr/bin/python3 -c 'from total import total; assert total(5, 2) == 7' || exit 1
            printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"edit-1","content":"updated"}]}}'
            printf '%s\n' '{"type":"result","is_error":false,"result":"Applied"}'
            """)
        start(runner, at: acceptedEdit, engine: .deepseek, key: "fixture")
        try await wait("accepted edit completion") { !runner.working }
        precondition(runner.fileChanges.count == 1 && runner.fileChanges.first?.state == .applied)
        precondition(runner.fileChanges.first?.changedLines == 1)
        precondition(runner.fileChanges.first?.diff?.hasPrefix("- ") == true)
        let appliedSource = try String(contentsOf: editFile, encoding: .utf8)
        precondition(appliedSource.contains("a + b"))
        print("PASS edit rejection, one confirmed changed line, and total(5, 2) == 7")

        let stuck = try fixture("stuck", """
            trap '' TERM
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Before timeout"}}'
            exec /bin/sleep 30
            """)
        start(runner, at: stuck, timeout: 3)
        try await wait("timeout with ignored SIGTERM", seconds: 12) { !runner.working }
        precondition(runner.status == tr("Запуск остановлен по лимиту времени.", "Stopped at the time limit."))
        precondition(runner.response == "Before timeout")
        print("PASS timeout escalates and preserves partial output")

        start(runner, at: "/usr/bin/true", prompt: String(repeating: "x", count: 1_048_576))
        try await wait("early CLI exit") { !runner.working }
        precondition(runner.status.hasPrefix(tr("CLI завершился", "CLI exited")))
        print("PASS early CLI exit with a large prompt does not interrupt Chernushka")

        let longLine = try fixture("long-line", """
            /bin/dd if=/dev/zero bs=1048576 count=9 2>/dev/null | /usr/bin/tr '\\000' x
            printf '\\n%s\\n' '{"type":"turn.completed"}'
            """)
        start(runner, at: longLine, timeout: 25)
        try await wait("oversized output recovery", seconds: 22) { !runner.working }
        precondition(runner.status == tr("Завершено", "Done"))
        precondition(runner.diagnostics.contains(tr("слишком длинная", "oversized")))
        print("PASS oversized output is bounded and later events still parse")

        let codexFolder = folder.appendingPathComponent("codex")
        let antigravityFolder = folder.appendingPathComponent("antigravity")
        try files.createDirectory(at: codexFolder, withIntermediateDirectories: false)
        try files.createDirectory(at: antigravityFolder, withIntermediateDirectories: false)
        let codex = Runner()
        let antigravity = Runner()
        let codexCLI = try fixture("parallel-codex", """
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Codex window"}}'
            exec /bin/sleep 30
            """)
        let antigravityCLI = try fixture("parallel-antigravity", """
            while [ ! -f continue ]; do /bin/sleep 0.1; done
            printf '%s\n' '{"event":"result","result":{"status":"SUCCESS","response":"Antigravity window"}}'
            """)
        codex.start(engine: .codex, path: codexCLI, folder: codexFolder.path, key: "",
                    model: "", effort: "", mode: "plan", timeout: 15, prompt: "One", account: true)
        antigravity.start(engine: .gemini, path: antigravityCLI, folder: antigravityFolder.path, key: "",
                          model: "", effort: "", mode: "plan", timeout: nil, prompt: "Two", account: true)
        try await wait("two concurrent runners") { codex.working && antigravity.working && codex.response == "Codex window" }
        codex.stop()
        try await wait("only Codex stops", seconds: 6) { !codex.working }
        try await Task.sleep(for: .milliseconds(1_200))
        precondition(antigravity.working && antigravity.response.isEmpty)
        try Data().write(to: antigravityFolder.appendingPathComponent("continue"))
        try await wait("Antigravity finishes independently") { !antigravity.working }
        precondition(codex.response == "Codex window")
        precondition(antigravity.response == "Antigravity window")
        precondition(antigravity.completedEntry.map { SavedSession.workspace($0.folder) } == SavedSession.workspace(antigravityFolder.path))
        print("PASS two concurrent runners keep separate folders and cancellation, including a run without a deadline")

        let historyFile = folder.appendingPathComponent("private/history.json")
        let store = HistoryStore(fileURL: historyFile)
        let firstEntry = HistoryEntry(id: UUID(), timestamp: Date(), engine: "Codex", model: "",
            folder: folder.path, sessionID: id, prompt: "Saved prompt", thinking: "", response: "Saved response",
            status: "Done", duration: 1)
        store.insert(firstEntry)
        let reopened = HistoryStore(fileURL: historyFile)
        precondition(reopened.entries == [firstEntry])
        let permissions = try files.attributesOfItem(atPath: historyFile.path)[.posixPermissions] as? NSNumber
        precondition(permissions?.intValue == 0o600)
        reopened.delete(firstEntry.id)
        precondition(HistoryStore(fileURL: historyFile).entries.isEmpty)
        let invalid = Data("corrupt data".utf8)
        try invalid.write(to: historyFile)
        let corrupt = HistoryStore(fileURL: historyFile)
        corrupt.insert(firstEntry)
        precondition(corrupt.error != nil)
        let retained = try Data(contentsOf: historyFile)
        precondition(retained == invalid)
        print("PASS history reload, deletion, private permissions, and damaged file preservation")

        let markdown = ResponseBlock.parse("> Quote\n> More\n\n````swift\nlet value = 1\n```\n````")
        precondition(markdown == [.quote("Quote\nMore"), .code("swift", "let value = 1\n```")])
        print("PASS rendered quotes and matching Markdown code fences")
    }

    @MainActor
    private static func checkRoutingJourney(runs: [PytestRun], passed: PytestRun) throws {
        typealias Route = (Engine, String, LocalRouting.Quality)
        func select(_ catalog: [(Engine, String)], decision: LocalRouting.TurnDecision,
                    current: Route?, repeatedTests: Bool = false) -> Route? {
            let minimum = LocalRouting.minimumQuality(decision, current: current?.2)
            let eligible: [Route] = catalog.compactMap { provider, model in
                let quality = provider == .codex && model.isEmpty
                    ? LocalRouting.Quality.standard : LocalRouting.quality(provider: provider, id: model)
                guard let quality, quality.rawValue >= minimum else { return nil }
                return (provider, model, quality)
            }
            return eligible.min { lhs, rhs in
                LocalRouting.prefers(lhs, over: rhs, for: decision.kind, current: current?.0 ?? .deepseek,
                                     escalating: decision.escalates, repeatedTests: repeatedTests)
            }
        }

        let catalog: [(Engine, String)] = [
            (.gemini, "gemini-4-carbon-medium"), (.gemini, "gemini-4-argon-medium"),
            (.gemini, "gemini-4-hydrogen-medium"), (.gemini, "gemini-4-neon-medium"),
            (.gemini, "gemini-3.8-flash-low"), (.deepseek, "deepseek-flash"), (.codex, "")
        ]
        let anchor = "Ограничь запросы до пяти в минуту на клиента. Проверь точную границу окна и независимость ключей."
        let start = LocalRouting.taskDecision(anchor, state: nil, previous: [])
        let first = try requireValue(select(catalog, decision: start, current: nil))
        precondition(start.kind == .simple && first.0 == .deepseek && first.1 == "deepseek-flash")
        let explanation = LocalRouting.taskDecision("Поясни, почему граница полуоткрытая", state: start.task, previous: [anchor])
        precondition(explanation.keepsRoute && explanation.task?.id == start.task?.id)
        let report = LocalRouting.taskDecision("Упал test_window_boundary", state: explanation.task, previous: [anchor])
        precondition(report.keepsRoute && !report.escalates)
        let quota = LocalRouting.taskDecision("429 quota exceeded while test_window_boundary failed", state: report.task, previous: [anchor])
        precondition(!quota.escalates)

        precondition(runs.count == 2 && PytestRun.repeatedFailure([runs[0], passed, runs[1]]) == nil)
        precondition(PytestRun.repeatedFailure(runs) != nil)
        let escalation = LocalRouting.TurnDecision(task: report.task, kind: report.kind, reason: "repeated_pytest_output")
        let standard = try requireValue(select(catalog, decision: escalation, current: first, repeatedTests: true))
        precondition(standard.0 == .codex && standard.1.isEmpty)
        precondition(LocalRouting.routeChanged(from: (first.0, first.1), to: standard.0, model: standard.1))
        let codexArgs = Engine.codex.arguments(model: standard.1, effort: "", mode: "plan", catalog: false, account: true)
        precondition(!codexArgs.contains("--model") && !codexArgs.contains("resume"))

        let continued = "Продолжай с проверкой граничного значения"
        let conversation = UUID()
        let entries = [anchor, "СТАРАЯ РЕПЛИКА", "Проверь независимость ключей", "Проверь границу окна"].map { prompt in
            HistoryEntry(id: UUID(), timestamp: Date(), engine: first.0.rawValue, model: first.1,
                         folder: "/tmp", sessionID: id, prompt: prompt, thinking: "ВНУТРЕННИЙ ТЕКСТ",
                         response: "Проверка выполнена", status: "Done", duration: nil,
                         routingTask: start.task, conversationID: conversation)
        }
        let handoff = ConversationHandoff.prompt(continued, turns: entries, originalTask: report.task?.anchor)
        precondition(handoff.contains(anchor) && handoff.contains("Проверь независимость ключей") && handoff.contains("Проверь границу окна"))
        precondition(!handoff.contains("ВНУТРЕННИЙ ТЕКСТ") && !handoff.contains("СТАРАЯ РЕПЛИКА"))
        precondition(handoff.hasSuffix(continued))
        precondition(ConversationHandoff.resumeID(id, previousModel: first.1, model: standard.1, share: true) == nil)
        precondition(ConversationHandoff.resumeID(id, previousModel: first.1, model: first.1, share: false) == nil)

        let failure = LocalRouting.taskDecision("Решение неверное", state: report.task, previous: [anchor])
        let premium = try requireValue(select(catalog, decision: failure, current: standard))
        precondition(premium.0 == .gemini && premium.1 == "gemini-4-neon-medium")
        precondition(select(catalog, decision: failure, current: premium) == nil)
        let separate = LocalRouting.taskDecision("Ок, новая задача: переведи hello\nИсправь файл",
                                                 state: failure.task, previous: [anchor])
        precondition(separate.resetsContext && separate.task?.id != start.task?.id)
        precondition(separate.kind == .working, "A new multiline task must retain its original line breaks")
        let restored = LocalRouting.taskDecision("Вернись к первой задаче: проверь границу окна",
                                                 state: separate.task, previous: [anchor], firstTask: failure.task)
        precondition(restored.keepsRoute && restored.task?.id == start.task?.id && restored.task?.anchor == anchor)
        precondition(ConversationHandoff.resumeID(id, previousModel: first.1, model: first.1, share: true) == id)
        print("PASS multi-turn routing: DeepSeek → Codex account default → Gemini Neon → separate task → restore")
    }

    @MainActor
    private static func requireValue<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    private static func wait(_ description: String, seconds: TimeInterval = 2,
                             until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        precondition(condition(), "Timed out waiting for \(description)")
    }
}
