using Avalonia;
using Avalonia.Controls;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

sealed partial class WorkspaceWindow
{
    private static void CheckRoutingJourney()
    {
        static void Check(bool condition, string step)
        {
            if (!condition) throw new InvalidOperationException($"Windows Auto routing journey: {step}");
        }

        (string Provider, string Model)[] catalog =
        [
            ("Antigravity", "gemini-4-carbon-medium"), ("Antigravity", "gemini-4-argon-medium"),
            ("Antigravity", "gemini-4-hydrogen-medium"), ("Antigravity", "gemini-4-neon-medium"),
            ("Antigravity", "gemini-3.8-flash-low"), ("DeepSeek", "deepseek-flash"), ("Codex", "")
        ];
        var candidates = catalog.Select(entry =>
        {
            var provider = Engine.All.Single(engine => engine.Name == entry.Provider);
            return (new ModelChoice(provider, entry.Model, entry.Model),
                provider.Codex && entry.Model.Length == 0 ? 1 : ModelQuality(entry.Provider, entry.Model),
                ReferenceCost(entry.Provider, entry.Model));
        }).ToArray();
        var deepSeek = Engine.All.Single(engine => engine.DeepSeek);
        const string anchor = "Ограничь запросы до пяти в минуту на клиента. Проверь точную границу окна и независимость ключей.";
        var start = TaskDecision(anchor, null, []);
        var initial = RankCandidates(candidates, start.Kind, MinimumQuality(start, null), false, false, deepSeek).First();
        Check(start.Kind == TaskClass.Simple && initial.Option.Provider.DeepSeek && initial.Option.Id == "deepseek-flash",
            "simple task should start with DeepSeek Flash");

        const string boundary = "tests/test_limit.py::TestLimits::test_window[случай - 1 [x]]";
        const string independent = "tests/test_limit.py::TestLimits::test_keys[user/2]";
        const string report = "FAILED " + boundary + " - AssertionError\r\nFAILED " + independent + " - AssertionError\r\n2 failed in 0.1s";
        const string reversed = "\u001b[31mFAILED\u001b[0m " + independent + " - AssertionError\r\nFAILED " + boundary + " - AssertionError\r\n2 failed in 0.1s";
        var firstFailure = TaskDecision(report, start.Task, [anchor]);
        var explanation = TaskDecision("Поясни, почему граница полуоткрытая", firstFailure.Task, [anchor]);
        var changedParameter = TaskDecision(report.Replace("случай - 1", "случай - 2", StringComparison.Ordinal), explanation.Task, [anchor]);
        var quota = TaskDecision("429 quota exceeded while test_window failed", explanation.Task, [anchor]);
        var passed = TaskDecision("2 passed in 0.1s", explanation.Task, [anchor]);
        Check(firstFailure.KeepsRoute && explanation.KeepsRoute && explanation.Task?.Id == start.Task?.Id,
            "first test failure and follow-up should keep the active route");
        Check(changedParameter.KeepsRoute && !changedParameter.Escalates, "a different parameter is a different failure");
        Check(!quota.Escalates && !TaskDecision(report, passed.Task, [anchor]).Escalates,
            "a quota error must not escalate and a successful run must break the failure streak");

        var repeated = TaskDecision(reversed, explanation.Task, [anchor]);
        Check(repeated.Reason == "repeated_test_failure" && repeated.Escalates, "matching pytest reports should escalate");
        var standard = RankCandidates(candidates, repeated.Kind, MinimumQuality(repeated, initial.Quality),
            repeated.Escalates, true, initial.Option.Provider).First();
        Check(standard.Option.Provider.Codex && standard.Option.Id == "" &&
            CodexModel("gpt-5.4", true, true, ["gpt-5.4"]) == "" &&
            RouteChanged(initial.Option.Provider.Name, initial.Option.Id, standard.Option.Provider.Name, standard.Option.Id),
            "Codex account default should win at the next tier and require confirmation");
        var handoff = HandoffPrompt("Продолжай", [("Старая реплика", "Старый ответ"), ("Граница", "Проверена"),
            ("Ключи", "Проверены")], repeated.Task?.Anchor);
        Check(handoff.Contains(anchor) && handoff.Contains("Граница") && handoff.Contains("Ключи") &&
            !handoff.Contains("Старая реплика") && handoff.EndsWith("Current request:\nПродолжай") &&
            NativeSession("first-session", false, initial.Option.Id, standard.Option.Id) is null,
            "switching providers should send only the task and two recent turns, without the prior session ID");

        var failure = TaskDecision("Решение неверное", repeated.Task, [anchor]);
        var premium = RankCandidates(candidates, failure.Kind, MinimumQuality(failure, standard.Quality),
            failure.Escalates, false, standard.Option.Provider).First();
        Check(premium.Option.Id == "gemini-4-neon-medium" && RankCandidates(candidates, failure.Kind,
            MinimumQuality(failure, premium.Quality), true, false, premium.Option.Provider).Length == 0,
            "Neon should beat Carbon and escalation should stop at the highest tier");
        var separate = TaskDecision("Ок, новая задача: переведи hello\r\nИсправь файл", failure.Task, [anchor]);
        var restored = TaskDecision("Вернись к первой задаче: проверь границу окна", separate.Task, [anchor], failure.Task);
        Check(separate.ResetsContext && separate.Kind == TaskClass.Working && separate.Task?.Id != start.Task?.Id,
            "a new multiline task should retain its working classification");
        Check(restored.KeepsRoute && restored.Task?.Id == start.Task?.Id && restored.Task?.Anchor == anchor &&
            NativeSession("neon-session", true, premium.Option.Id, premium.Option.Id) == "neon-session",
            "returning to the first task should restore its ID, anchor and compatible session");
    }

    internal async Task CaptureVisualCheck(string directory)
    {
        if (!PrefersEconomy("Привет, как дела?", false) || PrefersEconomy("Исправь ошибку запуска", false))
            throw new InvalidOperationException("The routing examples selected the wrong complexity level.");

        if (RoutingOrder(economy: true, coding: false)[0] != "DeepSeek" ||
            RoutingOrder(economy: false, coding: true)[0] != "Codex" ||
            RoutingOrder(economy: false, coding: false)[1] != "Claude Code")
            throw new InvalidOperationException("Auto routing did not distinguish task types.");

        using (var fixtures = System.Text.Json.JsonDocument.Parse(File.ReadAllText("tests/auto-routing.json")))
        foreach (var fixture in fixtures.RootElement.EnumerateArray())
        {
            var actual = ClassifyTask(fixture.GetProperty("prompt").GetString() ?? "",
                fixture.GetProperty("historyBytes").GetInt32());
            if (!actual.ToString().Equals(fixture.GetProperty("classification").GetString(), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("An economy-routing fixture did not match.");
            if (fixture.TryGetProperty("greeting", out var greeting) &&
                IsGreeting(fixture.GetProperty("prompt").GetString() ?? "") != greeting.GetBoolean())
                throw new InvalidOperationException("A greeting fixture did not match.");
        }
        const string flash = "Gemini 3.8 Flash";
        var geminiCatalog = Agent.ParseGeminiCatalog("flash-low\tGemini 3.8 Flash (Low)\nflash-high\tGemini 3.8 Flash (High)\nGemini Test (XHigh)")
            .ToDictionary(entry => (entry.Name, entry.Effort), entry => entry.Id);
        if (!Agent.GeminiEfforts(flash, geminiCatalog).SequenceEqual(new[] { "low", "high" }) ||
            Agent.ResolveGeminiModel(flash, "high", geminiCatalog) != "flash-high" ||
            Agent.ResolveGeminiModel(flash, "xhigh", geminiCatalog) != "flash-low" ||
            Agent.ResolveGeminiModel("flash-high", "low", geminiCatalog) != "flash-high" ||
            Agent.ResolveGeminiModel(flash, "", new Dictionary<(string, string), string>()) != Agent.KnownFlashId ||
            Agent.ResolveGeminiModel("Gemini Test", "xhigh", geminiCatalog) != "Gemini Test (XHigh)")
            throw new InvalidOperationException("Antigravity model variants selected an unsupported level.");
        var catalogClaude = Agent.ParseGeminiCatalog("custom-sonnet\tClaude Sonnet 5.5 (thinking)").Single();
        if (ModelQuality("Antigravity", "gemini-4-neon-xhigh") != 2 ||
            ModelQuality("Antigravity", "Gemini 4 Carbon (Medium)") != 2 ||
            ModelQuality("Antigravity", "opaque-id", "Gemini 4 Hydrogen · high") != 1 ||
            ModelQuality("Antigravity", "gemini-4-argon-low") is not null ||
            Agent.ParseGeminiCatalog("opaque-argon\tGemini 4 Argon (Medium)").Any() ||
            ModelQuality("Antigravity", "Gemini 3.7 Flash (High)") != 0 ||
            ModelQuality("Antigravity", "gemini-4-neon-image") is not null ||
            ModelQuality("Antigravity", catalogClaude.Id, catalogClaude.Name) != 1 ||
            ModelQuality("Claude Code", "claude-haiku-4-5-20251001") != 0 ||
            ModelQuality("Claude Code", "sonnet") != 1 ||
            ModelQuality("OpenRouter", "anthropic/claude-opus-4.8") != 2 ||
            ModelQuality("Claude Code", "claude-fable-5-2") != 2)
            throw new InvalidOperationException("Gemini and Claude families did not receive the expected routing levels.");

        if (!(ReferenceCost("Claude Code", "haiku") < ReferenceCost("DeepSeek", "deepseek-flash")) ||
            !(ReferenceCost("DeepSeek", "deepseek-flash") < ReferenceCost("Antigravity", "gemini-3.8-flash")) ||
            !(ReferenceCost("DeepSeek", "deepseek-v4-pro") < ReferenceCost("Codex", "gpt-5.4")) ||
            RouteTier(TaskClass.Working, 1) >= RouteTier(TaskClass.Working, 0) ||
            RouteTier(TaskClass.Complex, 1) != RouteTier(TaskClass.Complex, 2) ||
            RouteTier(TaskClass.Complex, 1, escalating: true) >= RouteTier(TaskClass.Complex, 2, escalating: true) ||
            ReferenceCost("Antigravity", "gemini-4-neon-xhigh") != 0.0075 ||
            ReferenceCost("Antigravity", "Gemini 4 Carbon (High)") != 0.01 ||
            ClassifyTurn("Продолжай!", ["Проверь безопасность авторизации", "Продолжай"]) != TaskClass.Complex ||
            ClassifyTurn("Переведи слово security", ["Проверь безопасность авторизации"]) != TaskClass.Simple)
            throw new InvalidOperationException("Cost-aware model selection or follow-up classification is incorrect.");
        if (CodexModel("gpt-5.4", true, true, ["gpt-5.4"]) != "" ||
            CodexModel("gpt-5.4", true, false, ["gpt-6-sol"]) != "" ||
            CodexModel("gpt-5.4", false, true, []) != "gpt-5.4" ||
            RouteChanged("DeepSeek", "deepseek-flash", "DeepSeek", "deepseek-flash") ||
            !RouteChanged("DeepSeek", "deepseek-flash", "DeepSeek", "deepseek-v4-pro") ||
            !RouteChanged("DeepSeek", "deepseek-flash", "Codex", ""))
            throw new InvalidOperationException("Codex authentication or model-switch confirmation was incorrect.");
        if (NativeSession("session", true, "gemini-flash-low", "gemini-flash-low") != "session" ||
            NativeSession("session", true, "gemini-flash-low", "gemini-flash-high") is not null ||
            NativeSession("session", false, "shared-model", "shared-model") is not null)
            throw new InvalidOperationException("The native session was reused for an incompatible model or provider.");
        var exchanges = Enumerable.Range(1, 6).Select(index => ($"Question {index}", $"Answer {index}"));
        var handoff = HandoffPrompt("New request", exchanges);
        if (handoff.Contains("Question 1") || !handoff.Contains("User: Question 2") ||
            !handoff.Contains("Assistant: Answer 6") || !handoff.EndsWith("Current request:\nNew request") ||
            HandoffPrompt("New request", []) != "New request")
            throw new InvalidOperationException("Handoff did not send the latest conversation excerpt.");

        var puzzle = TaskDecision("Докажи решение задачи о монетах", null, []);
        var confused = TaskDecision("Во блин, ничего не понял", puzzle.Task, []);
        var failedTask = TaskDecision("Решение неверное", puzzle.Task, []);
        var closed = TaskDecision("Задача решена", puzzle.Task, []);
        var reopened = TaskDecision("Решение неверное", closed.Task, []);
        var freshTask = TaskDecision("Новая задача: переведи слово security", puzzle.Task, []);
        var oldChat = TaskDecision("А почему?", null, ["Проверь безопасность авторизации"]);
        var scopedHandoff = HandoffPrompt("Решение неверное", exchanges, "Original problem");
        if (!confused.KeepsRoute || confused.Kind != TaskClass.Complex || confused.Reason != "explanation" ||
            confused.Task?.Id != puzzle.Task?.Id || !failedTask.Escalates || MinimumQuality(failedTask, 1) != 2 ||
            closed.Task?.Active != false || reopened.Task?.Active != true || reopened.Task?.Id != puzzle.Task?.Id ||
            !freshTask.ResetsContext || freshTask.Kind != TaskClass.Simple || freshTask.Task?.Id == puzzle.Task?.Id ||
            !oldChat.KeepsRoute || oldChat.Kind != TaskClass.Complex ||
            !scopedHandoff.Contains("Original problem") || scopedHandoff.Contains("Question 4") ||
            !scopedHandoff.Contains("Question 5") || !scopedHandoff.Contains("Answer 6"))
            throw new InvalidOperationException("Active task routing or escalation handoff lost its context.");

        var firstTestReport = TaskDecision("Упали test_boundary_is_half_open и test_retry_after_exact. Вывод: AssertionError", puzzle.Task, []);
        var sameReport = TaskDecision("FAILED test_retry_after_exact and test_boundary_is_half_open", firstTestReport.Task, []);
        var differentReport = TaskDecision("Упал test_keys_are_independent", firstTestReport.Task, []);
        var readme = TaskDecision("Ок, новая задача: напиши README модуля, 20 строк", puzzle.Task, []);
        var restoredTask = TaskDecision("Вернись к первой задаче: добавь счётчик отказов", readme.Task, [], puzzle.Task);
        if (!firstTestReport.KeepsRoute || firstTestReport.Reason != "retry_same_agent" ||
            !sameReport.Escalates || sameReport.Reason != "repeated_test_failure" || sameReport.Task?.TestFailure is not null ||
            differentReport.Reason != "retry_same_agent" || TestFailureSignature("401 Unauthorized while test_boundary_is_half_open failed") is not null ||
            !readme.ResetsContext || readme.Task?.Id == puzzle.Task?.Id ||
            !restoredTask.KeepsRoute || restoredTask.Reason != "return_to_task" || restoredTask.Task?.Id != puzzle.Task?.Id ||
            TaskDecision("Вернись к первой задаче", null, []).Reason != "task_not_found")
            throw new InvalidOperationException("DeepSeek's repeated test, task boundary, or restore case did not pass.");

        CheckRoutingJourney();

        var conversation = Guid.NewGuid();
        var firstSegment = new SavedSession("claude-segment", "DeepSeek", directory, "One conversation", conversation);
        var latestSegment = new SavedSession("codex-segment", "Codex", directory, "One conversation", conversation);
        var independent = new SavedSession("unrelated", "Codex", directory, "Another chat");
        SavedSession[] segments = [latestSegment, firstSegment, independent];
        var segmentTurns = segments.Reverse().Select(item =>
            new LocalTurn(item.Folder, item.Engine, "", item.Id, item.Title, "Reply", ""));
        if (!SavedSession.ProjectRows(segments, directory, []).SequenceEqual([latestSegment, independent]) ||
            !SavedSession.ProjectRows(segments, directory, [latestSegment.ProjectKey]).SequenceEqual([independent]) ||
            !SavedSession.ConversationTurns(segmentTurns, latestSegment, segments).Select(turn => turn.Session)
                .SequenceEqual([firstSegment.Id, latestSegment.Id]))
            throw new InvalidOperationException("Switching providers split the project conversation.");

        var routeId = Guid.NewGuid();
        var logPath = Path.Combine(Path.GetTempPath(), routeId + ".jsonl");
        try
        {
            RoutingLog.Write(routeId, "classified", new { taskClass = "simple" }, logPath);
            RoutingLog.Write(routeId, "finished", new { durationSeconds = 1 }, logPath);
            var lines = File.ReadAllLines(logPath);
            if (lines.Length != 2 || lines.Any(line => !line.Contains(routeId.ToString())) ||
                RoutingLog.Model("sk-example-private") != "[redacted]")
                throw new InvalidOperationException("Auto routing log could not correlate its events.");
        }
        finally { File.Delete(logPath); }

        const string proposal = """
            {"type":"assistant","message":{"content":[{"type":"tool_use","id":"e1","name":"Edit","input":{"file_path":"calculator.py","old_string":"return a - b","new_string":"return a + b"}}]}}
            """;
        const string confirm = """
            {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"e1","content":"Edit completed"}]}}
            """;
        const string denial = """
            {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"e1","is_error":true,"content":"permission not granted"}]}}
            """;
        if (ReadEdits(proposal, Path.GetFullPath(directory), "").Single().State != "proposed" ||
            ReadEdits(proposal + "\n" + confirm, Path.GetFullPath(directory), "").Single() is not { State: "applied", Lines: 1, Diff: "- return a - b\n+ return a + b" } ||
            ReadEdits(proposal + "\n" + denial, Path.GetFullPath(directory), "").Single() is not { State: "rejected", Reason: "permission not granted" })
            throw new InvalidOperationException("The edit outcome fixtures did not match.");

        if (BlockedCommandLabel("python3 -c \"p.write_text('text')\"") != L10n.T("Команда не выполнена", "Command did not run") ||
            BlockedCommandLabel("python3 -m pytest") != L10n.T("Проверка не выполнена", "Verification did not run"))
            throw new InvalidOperationException("Command denials were mislabeled.");

        var png = Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC");
        ImageGeneration.Validate(png, "png");
        MustRejectImage(png, "jpg");
        MustRejectImage("invalid-image"u8.ToArray(), "png");

        var labels = new[] { 0, 1, 2, 5, 11, 21, 22 }.Select(LineCountLabel);
        string[] expected = L10n.IsEnglish
            ? ["0 lines", "1 line", "2 lines", "5 lines", "11 lines", "21 lines", "22 lines"]
            : ["0 строк", "1 строка", "2 строки", "5 строк", "11 строк", "21 строка", "22 строки"];
        if (!labels.SequenceEqual(expected))
            throw new InvalidOperationException("The line count labels did not match.");
        request.Text = string.Join("\n", Enumerable.Repeat("Многострочный запрос для проверки компактного окна", 8));
        Height = 722;
        directory = Path.GetFullPath(directory);
        Directory.CreateDirectory(directory);
        await Capture("classic-light", "light", "blue", false, "settings", 900);
        await Capture("ide-dark-blue", "dark", "blue", true, "projects", 900);
        await Capture("ide-dark-green", "dark", "green", true, "settings", 850);
        await Capture("ide-light-orange", "light", "orange", true, "", 850);
        await Capture("ide-light-gray", "light", "gray", true, "", 850);
        await Capture("ide-dark-indigo", "dark", "indigo", true, "", 850);

        static void MustRejectImage(byte[] bytes, string extension)
        {
            try { ImageGeneration.Validate(bytes, extension); }
            catch (InvalidOperationException) { return; }
            throw new InvalidOperationException("Invalid or mislabeled image was accepted.");
        }

        async Task Capture(string name, string theme, string accent, bool chatView, string panel, int width)
        {
            settings = settings with { Theme = theme, Accent = accent };
            Width = width;
            ide = chatView;
            updateViewControls?.Invoke(ide);
            sidebarPage = panel;
            send.IsVisible = name != "ide-dark-green";
            stop.IsVisible = !send.IsVisible;
            var diff = new Expander { IsExpanded = true, Header = "Diff", Content = new TextBlock { Text = "- old\n+ new" } };
            transcript.Children.Add(Card(diff));
            updateLayout?.Invoke();
            ApplyTheme();
            await Task.Delay(150);
            await Dispatcher.UIThread.InvokeAsync(() =>
            {
                var size = new PixelSize((int)Math.Ceiling(shell.Bounds.Width), (int)Math.Ceiling(shell.Bounds.Height));
                if (size.Width < 700 || size.Height < 400 || canvas.Bounds.Width <= 0 ||
                    (panel.Length > 0) != sidebarScroll.IsVisible || request.Bounds.Width <= 0)
                    throw new InvalidOperationException($"Unexpected layout in {name}.");
                var action = send.IsVisible ? send : stop;
                var position = action.TranslatePoint(new Point(0, 0), shell);
                if (position is null || position.Value.Y + action.Bounds.Height > size.Height + 1)
                    throw new InvalidOperationException($"Run controls are outside the window in {name}.");
                using var bitmap = new RenderTargetBitmap(size);
                bitmap.Render(shell);
                bitmap.Save(Path.Combine(directory, name + ".png"));
            }, DispatcherPriority.Background);
        }
    }
}
