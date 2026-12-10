using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using static L10n;

sealed partial class WorkspaceWindow
{
    private bool stopRequested;

    private bool UsesCliAccount(Engine engine) => engine.SupportsAccount &&
        (settings.AccountModes?.GetValueOrDefault(engine.Name, settings.UseCliAccount) ?? settings.UseCliAccount);

    private async Task ConnectionSettings()
    {
        if (running is not null) return;
        var dialog = Dialog(T("Настройки подключения", "Connection settings"), 450);
        var panel = new StackPanel { Margin = new Thickness(18), Spacing = 10 };
        var help = new SelectableTextBlock { TextWrapping = TextWrapping.Wrap, Opacity = .8 };
        var save = Action(T("Сохранить ключ", "Save key"), () =>
        {
            SaveKey();
            help.Text = status.Text;
        });
        void Update()
        {
            key.IsVisible = save.IsVisible = !UsesAccount;
            help.Text = UsesAccount
                ? T("В терминале для входа выполни", "To sign in, run in a terminal") + $"\n{Engine.AccountCommand}"
                : Engine.Key;
        }
        account.IsCheckedChanged += AccountChanged;
        void AccountChanged(object? sender, Avalonia.Interactivity.RoutedEventArgs args) => Update();
        key.HorizontalAlignment = HorizontalAlignment.Stretch;
        panel.Children.AddRange([Heading(Engine.Name), account, key, save, help,
            Action(T("Готово", "Done"), () => dialog.Close())]);
        Update();
        dialog.Content = panel;
        try { await dialog.ShowDialog(this); }
        finally
        {
            account.IsCheckedChanged -= AccountChanged;
            panel.Children.Clear();
        }
    }

    private Control TimeoutPicker()
    {
        var durations = new[] { 0, 30, 60, 120, 180, 300, 600, 900 };
        var picker = new ComboBox
        {
            ItemsSource = durations.Select(value => value == 0 ? T("Без ограничения", "Unlimited") : $"{value} {T("с", "s")}").ToArray(),
            SelectedIndex = Math.Max(0, Array.IndexOf(durations, settings.TimeoutSeconds ?? 0)),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        picker.SelectionChanged += (_, _) =>
        {
            if (picker.SelectedIndex < 0) return;
            int value = durations[picker.SelectedIndex];
            settings = settings with { TimeoutSeconds = value == 0 ? null : value };
            Save();
        };
        return new StackPanel
        {
            Spacing = 5, Children = { new TextBlock { Text = T("Лимит времени", "Time limit") }, picker }
        };
    }

    private async Task ImportGemini()
    {
        var found = await Task.Run(AntigravityHistory.Sessions);
        if (found.Count == 0)
        {
            status.Text = T("Локальная история Antigravity не найдена", "No local Antigravity history found");
            return;
        }
        settings = settings with { Sessions = (settings.Sessions ?? []).Concat(found)
            .DistinctBy(item => (item.Engine, item.Folder.ToUpperInvariant(), item.Id)).ToArray() };
        Save();
        RefreshHistory();
        if (sidebarPage == "projects") RefreshSidebar();
        status.Text = T("История Antigravity обновлена", "Antigravity history refreshed");
    }

    private async Task LoadImportedTranscript(Engine engine, Guid conversation, string folder, string id)
    {
        LocalTurn[] entries;
        loadingConversation = conversation;
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            if (engine.Gemini) entries = await Task.Run(() => AntigravityHistory.Transcript(folder, id));
            else if (engine.Codex && engine.Find() is { } executable)
                entries = await CodexSessions.Transcript(executable, engine.Name, folder, id, timeout.Token);
            else return;
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or System.Text.Json.JsonException or
            InvalidOperationException or System.ComponentModel.Win32Exception) { return; }
        finally { if (loadingConversation == conversation) loadingConversation = null; }
        if (entries.Length == 0 || conversation != chatId || running is not null) return;
        chats[(engine.Name, folder.ToUpperInvariant(), id)] = conversation;
        turns[conversation] = entries.Select(turn => (Control)StoredTurn(turn)).ToList();
        context[conversation] = entries.TakeLast(5).Select(turn => (turn.Question, turn.Answer)).ToList();
        settings = settings with { Transcript = (settings.Transcript ?? []).Concat(entries.Select(entry =>
            entry with { ConversationId = conversation })).TakeLast(120).ToArray() };
        Save();
        RefreshHistory();
        ShowConversation();
    }

    private void HideConversation()
    {
        var row = history.SelectedItem as SavedSession;
        if (row is null) return;
        settings = settings with { HiddenSessions = (settings.HiddenSessions ?? []).Append(row.ProjectKey).Distinct().ToArray() };
        session = null;
        chatId = Guid.NewGuid();
        lastPrompt = null;
        repeat.IsEnabled = false;
        Save();
        RefreshHistory();
        RefreshSidebar();
        ShowConversation();
    }
}
