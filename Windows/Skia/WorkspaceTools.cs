using Avalonia.Input.Platform;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using System.Diagnostics;
using System.Text;
using static L10n;

sealed partial class WorkspaceWindow
{
    private readonly TextBox chatFilter = new() { PlaceholderText = T("Поиск по диалогу", "Find in conversation"), IsVisible = false };
    private readonly TextBox projectFilter = new() { PlaceholderText = T("Найти диалог", "Find a conversation") };
    private readonly StackPanel projectRows = new() { Spacing = 4 };

    private void RefreshProjects()
    {
        projectRows.Children.Clear();
        var query = projectFilter.Text?.Trim() ?? "";
        foreach (var item in SavedSession.ProjectRows(ConversationSessions(), settings.Folder, settings.HiddenSessions ?? []))
        {
            if (!item.Title.Contains(query, StringComparison.OrdinalIgnoreCase) &&
                !item.Engine.Contains(query, StringComparison.OrdinalIgnoreCase)) continue;
            var button = Action(item.Title, () => OpenSession(item));
            button.HorizontalAlignment = HorizontalAlignment.Stretch;
            button.HorizontalContentAlignment = HorizontalAlignment.Left;
            button.Content = new StackPanel { Children = {
                new TextBlock { Text = item.Title, FontWeight = FontWeight.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 198 },
                new TextBlock { Text = item.Engine, Foreground = hintText, FontSize = 11 }
            }};
            button.Classes.Set("accent", item.ConversationId == chatId);
            ToolTip.SetTip(button, item.Title);
            projectRows.Children.Add(button);
        }
    }

    private async Task NewConversation()
    {
        if (running is not null || image) return;
        request.Text = scope.Text = "";
        await OpenSession(null);
        request.Focus();
    }

    private void FindInChat()
    {
        chatFilter.IsVisible = true;
        chatFilter.Focus();
        chatFilter.SelectAll();
    }

    private void FilterTranscript()
    {
        var term = chatFilter.Text?.Trim() ?? "";
        foreach (var control in transcript.Children)
            control.IsVisible = term.Length == 0 || control.Tag is LocalTurn turn &&
                (turn.Question.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                 turn.Answer.Contains(term, StringComparison.OrdinalIgnoreCase));
    }

    private void ResetFilter()
    {
        chatFilter.Text = "";
        chatFilter.IsVisible = false;
        FilterTranscript();
    }

    private async Task BranchAt(Control card)
    {
        if (running is not null || image || !turns.TryGetValue(chatId, out var list)) return;
        var index = list.IndexOf(card);
        if (index < 0) return;
        var excerpt = list.Take(index + 1).Select(item => item.Tag).OfType<LocalTurn>().TakeLast(5).ToArray();
        if (excerpt.Length == 0) return;
        await OpenSession(null);
        context[chatId] = excerpt.Select(item => (item.Question, item.Answer)).ToList();
        turns[chatId] = excerpt.Select(item => (Control)StoredTurn(item)).ToList();
        ShowConversation();
        status.Text = T("Новая ветка · контекст скопирован", "New branch · context copied");
        request.Focus();
    }

    private Control ReplyActions(Border card, LocalTurn turn)
    {
        card.Tag = turn;
        return Row(Action(T("Копировать", "Copy"), async () =>
        {
            if (Clipboard is { } clipboard) await clipboard.SetTextAsync(turn.Answer);
        }), Action(T("Ответвить", "Branch"), () => BranchAt(card)));
    }

    private async Task ExportConversation()
    {
        if (!turns.TryGetValue(chatId, out var list)) return;
        var entries = list.Select(item => item.Tag).OfType<LocalTurn>().ToArray();
        if (entries.Length == 0) return;
        var target = await StorageProvider.SaveFilePickerAsync(new FilePickerSaveOptions
        {
            SuggestedFileName = "Chernushka.md", DefaultExtension = "md"
        });
        if (target?.TryGetLocalPath() is not { } path) return;
        var markdown = string.Join("\n\n---\n\n", entries.Select(item =>
            "## " + T("Запрос", "Request") + "\n\n" + item.Question + "\n\n## " + item.Provider + "\n\n" + item.Answer));
        try { await File.WriteAllTextAsync(path, markdown); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { status.Text = error.Message; }
    }

    private async Task CommandPalette()
    {
        var dialog = Dialog(T("Команды", "Commands"), 480);
        var search = new TextBox { PlaceholderText = T("Найти команду", "Find a command") };
        var list = new ListBox { Height = 340 };
        var commands = new Dictionary<string, Func<Task>>();
        if (running is null)
        {
            commands.Add(T("Открыть папку", "Open folder"), ChooseFolder);
            commands.Add(T("История запусков", "Run history"), RunHistory);
            commands.Add(T("Настройки подключения", "Connection settings"), ConnectionSettings);
            if (!image)
            {
                commands.Add(T("Новый разговор", "New conversation"), NewConversation);
                commands.Add(T("Выбрать модель", "Choose model"), PickModel);
                commands.Add(T("Предпросмотр Авто", "Preview Auto routing"), () => Run(previewOnly: true));
                commands.Add(T("Файлы проекта", "Project files"), EditProjectFile);
                commands.Add(T("Маршрутизация и подтверждения", "Routing and approvals"), ConfigureRouting);
            }
        }
        commands.Add(T("Новое окно", "New window"), () => { new WorkspaceWindow(Settings.Read()).Show(); return Task.CompletedTask; });
        commands.Add(T("Изменения Git", "Git changes"), ShowChanges);
        if (!image && turns.ContainsKey(chatId))
        {
            commands.Add(T("Поиск по диалогу", "Find in conversation"), () => { FindInChat(); return Task.CompletedTask; });
            commands.Add(T("Сохранить диалог в Markdown", "Export conversation to Markdown"), ExportConversation);
        }
        void Filter()
        {
            list.ItemsSource = commands.Keys.Where(label => label.Contains(search.Text?.Trim() ?? "", StringComparison.OrdinalIgnoreCase)).ToArray();
            list.SelectedIndex = 0;
        }
        Filter();
        search.TextChanged += (_, _) => Filter();
        dialog.Opened += (_, _) => search.Focus();
        void Choose() { if (list.SelectedItem is string label) dialog.Close(label); }
        list.DoubleTapped += (_, _) => Choose();
        dialog.AddHandler(KeyDownEvent, (_, e) =>
        {
            if (e.Key == Key.Escape) dialog.Close();
            else if (e.Key == Key.Enter) Choose();
            else if (e.Key == Key.Down && list.SelectedIndex + 1 < list.ItemCount) list.SelectedIndex++;
            else if (e.Key == Key.Up && list.SelectedIndex > 0) list.SelectedIndex--;
            else return;
            e.Handled = true;
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        dialog.Content = new StackPanel { Margin = new Thickness(16), Spacing = 8, Children = { search, list } };
        if (await dialog.ShowDialog<string?>(this) is { } selected) await commands[selected]();
    }

    private async Task ShowChanges()
    {
        var folder = settings.Folder;
        if (!Directory.Exists(folder)) { status.Text = T("Выберите проект", "Choose a project"); return; }
        var dialog = Dialog(T("Изменения Git", "Git changes"), Math.Min(790, Width - 30));
        var staged = new CheckBox { Content = T("В индексе", "Staged") };
        var output = new TextBox { IsReadOnly = true, AcceptsReturn = true, Height = 380, FontFamily = FontFamily.Parse("Consolas") };
        int revision = 0;
        async Task Refresh()
        {
            var current = ++revision;
            output.Text = T("Читаю изменения…", "Reading changes…");
            try
            {
                var diff = await ReadProjectDiff(folder, staged.IsChecked == true);
                if (current == revision) output.Text = diff.Length == 0 ? T("Изменений нет", "No changes") : diff;
            }
            catch (Exception ex) when (ex is IOException or System.ComponentModel.Win32Exception or OperationCanceledException or InvalidOperationException)
            {
                if (current == revision) output.Text = T("Не удалось получить изменения. Проверьте Git и папку проекта.", "Could not read changes. Check Git and the project folder.");
            }
        }
        staged.IsCheckedChanged += async (_, _) => await Refresh();
        dialog.Opened += async (_, _) => await Refresh();
        dialog.Content = new StackPanel { Margin = new Thickness(16), Spacing = 10, Children = {
            new TextBlock { Text = folder, TextTrimming = TextTrimming.CharacterEllipsis },
            Row(staged, Action(T("Обновить", "Refresh"), Refresh)), output,
            new TextBlock { Text = T("Все отслеживаемые изменения проекта, включая ручные.", "All tracked changes, including manual edits.") }
        }};
        await dialog.ShowDialog(this);
    }

    private static async Task<string> ReadProjectDiff(string folder, bool staged)
    {
        var git = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator)
            .Select(path => path.Trim().Trim('"')).Where(Path.IsPathFullyQualified)
            .Select(path => Path.Combine(path, "git.exe")).FirstOrDefault(File.Exists) ?? throw new IOException();
        var start = new ProcessStartInfo(git) { WorkingDirectory = folder, UseShellExecute = false,
            CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8 };
        foreach (var arg in new[] { "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false",
            "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--stat", "--patch" }) start.ArgumentList.Add(arg);
        if (staged) start.ArgumentList.Add("--cached");
        start.ArgumentList.Add("--");
        start.ArgumentList.Add(".");
        start.Environment["GIT_TERMINAL_PROMPT"] = "0";
        start.Environment["GIT_OPTIONAL_LOCKS"] = "0";
        using var process = Process.Start(start) ?? throw new IOException();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        try
        {
            var errors = process.StandardError.BaseStream.CopyToAsync(Stream.Null, timeout.Token);
            var buffer = new char[524289];
            var count = await process.StandardOutput.ReadBlockAsync(buffer.AsMemory(), timeout.Token);
            if (count == buffer.Length) return new string(buffer, 0, count - 1) + T("\n… Вывод сокращён", "\n… Output truncated");
            await process.WaitForExitAsync(timeout.Token);
            await errors;
            if (process.ExitCode != 0) throw new IOException();
            return new string(buffer, 0, count);
        }
        finally { if (!process.HasExited) process.Kill(true); }
    }
}
