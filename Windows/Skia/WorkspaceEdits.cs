using Avalonia.Controls;
using Avalonia.Media;
using System.Text.Json;
using static L10n;

sealed partial class WorkspaceWindow
{
    internal sealed record EditOutcome(string Path, string? Diff, int? Lines, string State = "proposed", string? Reason = null, bool IsCommand = false);

    internal static IReadOnlyList<EditOutcome> ReadEdits(string output, string folder, string secret)
    {
        var edits = new Dictionary<string, EditOutcome>();
        foreach (var line in output.Split('\n'))
        {
            if (!line.TrimStart().StartsWith('{')) continue;
            try
            {
                using var json = JsonDocument.Parse(line);
                var row = json.RootElement;
                if (Text(row, "type") == "result")
                    foreach (var denial in ArrayOf(row, "permission_denials"))
                    {
                        var id = Text(denial, "tool_use_id");
                        if (denial.TryGetProperty("tool_input", out var input))
                            Propose(id, Text(denial, "tool_name"), input);
                        Finish(id, true, T("Инструменту отказано в записи.", "The tool was denied write access."));
                    }
                if (!row.TryGetProperty("message", out var message)) continue;
                foreach (var block in ArrayOf(message, "content"))
                {
                    if (Text(block, "type") == "tool_use" && block.TryGetProperty("input", out var input))
                        Propose(Text(block, "id"), Text(block, "name"), input);
                    if (Text(block, "type") == "tool_result")
                    {
                        var failed = block.TryGetProperty("is_error", out var error) && error.ValueKind == JsonValueKind.True;
                        var reason = Text(block, "content");
                        if (reason.Length == 0) reason = string.Join(" ", ArrayOf(block, "content").Select(item => Text(item, "text")));
                        Finish(Text(block, "tool_use_id"), failed, reason);
                    }
                }
            }
            catch (Exception error) when (error is JsonException or InvalidOperationException or ArgumentException or NotSupportedException) { }
        }
        return edits.Values.ToArray();

        void Propose(string id, string tool, JsonElement input)
        {
            if (id.Length == 0 || edits.Count >= 100) return;
            if (tool is "Bash" or "PowerShell")
            {
                var command = Text(input, "command");
                if (command.Length > 0) edits.TryAdd(id, new EditOutcome(Clean(command, 2000), null, null, IsCommand: true));
                return;
            }
            if (tool is not ("Edit" or "Write" or "MultiEdit" or "NotebookEdit")) return;
            var path = Text(input, "file_path");
            if (path.Length == 0) path = Text(input, "notebook_path");
            if (path.Length == 0) return;
            var before = Text(input, "old_string");
            var after = Text(input, "new_string");
            string? diff = null;
            int? lines = null;
            if (before.Length + after.Length > 0)
            {
                lines = Math.Max(before.Split('\n').Length, after.Split('\n').Length);
                diff = Clean(string.Join('\n', before.Split('\n').Select(value => "- " + value)
                    .Concat(after.Split('\n').Select(value => "+ " + value))), 16_384);
            }
            edits.TryAdd(id, new EditOutcome(Clean(System.IO.Path.GetFullPath(path, folder), 4096), diff, lines));
        }

        void Finish(string id, bool failed, string reason)
        {
            if (edits.TryGetValue(id, out var edit))
                edits[id] = edit with { State = failed ? "rejected" : "applied", Reason = failed ? Clean(reason, 500) : null };
        }

        string Clean(string value, int limit)
        {
            if (secret.Length > 0) value = value.Replace(secret, "[•••]");
            return value[..Math.Min(value.Length, limit)];
        }
        static string Text(JsonElement element, string key) =>
            element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String
                ? value.GetString() ?? "" : "";
        static IEnumerable<JsonElement> ArrayOf(JsonElement element, string key) =>
            element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Array
                ? value.EnumerateArray() : [];
    }

    private void ShowEdits(StackPanel result, IReadOnlyList<EditOutcome> edits, string original, string sourceFolder)
    {
        foreach (var edit in edits.Where(edit => !edit.IsCommand))
        {
            var label = edit.State switch
            {
                "applied" => T("Применено", "Applied"),
                "rejected" => T("Не применено", "Not applied"),
                _ => T("Предложено", "Proposed")
            };
            var panel = new StackPanel { Spacing = 5 };
            panel.Children.Add(Heading(label + (edit.Lines is { } lines ? " · " + LineCountLabel(lines) : "")));
            panel.Children.Add(new SelectableTextBlock { Text = edit.Path, TextWrapping = TextWrapping.Wrap });
            if (!string.IsNullOrEmpty(edit.Reason))
                panel.Children.Add(new TextBlock { Text = edit.Reason, TextWrapping = TextWrapping.Wrap });
            if (edit.Diff is not null)
                panel.Children.Add(new Expander { Header = T("Показать diff", "Show diff"),
                    Content = new SelectableTextBlock { Text = edit.Diff, FontFamily = FontFamily.Parse("Consolas"),
                        TextWrapping = TextWrapping.Wrap } });

            var directory = edit.Path.Contains("[•••]") ? null : Path.GetDirectoryName(edit.Path);
            var relative = directory is null ? "" : Path.GetRelativePath(sourceFolder, edit.Path);
            if (edit.State == "rejected" && !edit.Path.Contains("[•••]") && directory is not null &&
                Directory.Exists(directory) && (Path.IsPathRooted(relative) || relative.StartsWith(".." + Path.DirectorySeparatorChar)))
            {
                panel.Children.Add(Action(T("Открыть папку как проект", "Open folder as project"), () =>
                {
                    if (running is not null) return;
                    SetFolder(directory);
                    request.Text = original;
                    promptOverride = original;
                    UpdatePromptLabel();
                    scopedRetry = true;
                    status.Text = T("Проект открыт. Исходный запрос готов к запуску.",
                        "Project opened. The original request is ready to run.");
                }));
            }
            result.Children.Add(Card(panel));
        }
    }

    internal static string LineCountLabel(int count)
    {
        string noun = (count % 100) is >= 11 and <= 14 ? "строк" : (count % 10) switch
        { 1 => "строка", 2 or 3 or 4 => "строки", _ => "строк" };
        return T($"{count} {noun}", count == 1 ? "1 line" : $"{count} lines");
    }

    internal static string BlockedCommandLabel(string command)
    {
        var normalized = string.Join(' ', command.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        bool verification = normalized is "pytest" or "python -m pytest" or "python3 -m pytest" or
            "python -m unittest" or "python3 -m unittest" or "dotnet test" or "npm test" or "swift test" or "cargo test";
        return verification ? T("Проверка не выполнена", "Verification did not run")
            : T("Команда не выполнена", "Command did not run");
    }

    private void ShowBlockedCommands(StackPanel result, IReadOnlyList<EditOutcome> edits, string original, string folder)
    {
        foreach (var edit in edits.Where(edit => edit.IsCommand && edit.State == "rejected"))
        {
            var panel = new StackPanel { Spacing = 5, Children =
            {
                Heading(BlockedCommandLabel(edit.Path)),
                new SelectableTextBlock { Text = edit.Path, TextWrapping = TextWrapping.Wrap },
                new TextBlock { Text = T("В этом режиме Chernushka запускает Claude Code с отключёнными Bash и PowerShell. Если команда нужна, проверьте её и выполните в терминале в папке проекта.",
                    "In this mode Chernushka launches Claude Code with Bash and PowerShell disabled. Review the command and run it in a terminal in the project folder if needed."), TextWrapping = TextWrapping.Wrap },
                Action(T("Повторить исходный запрос", "Retry original request"), async () =>
                {
                    if (settings.Folder.Equals(folder, StringComparison.OrdinalIgnoreCase)) await Run(original);
                })
            }};
            result.Children.Add(Card(panel));
        }
    }

    private bool scopedRetry;
}
