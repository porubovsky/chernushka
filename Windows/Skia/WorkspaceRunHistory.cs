using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using static L10n;

sealed partial class WorkspaceWindow
{
    private async Task RunHistory()
    {
        if (running is not null) return;
        var dialog = Dialog(T("История запусков", "Run history"), 620);
        var list = new ListBox { Height = 220 };
        var detail = new SelectableTextBlock { TextWrapping = TextWrapping.Wrap };
        var state = new TextBlock();
        var open = Action(T("Открыть в окне", "Open in window"), async () =>
        {
            var entries = settings.RunLog ?? [];
            int index = entries.Length - 1 - list.SelectedIndex;
            if (list.SelectedIndex < 0 || index < 0 || index >= entries.Length) return;
            var entry = entries[index];
            dialog.Close();
            changeMode?.Invoke(entry.IsImage);
            if (!entry.Folder.Equals(settings.Folder, StringComparison.OrdinalIgnoreCase)) SetFolder(entry.Folder);
            if (!entry.IsImage)
            {
                var sessions = ConversationSessions();
                var saved = entry.ConversationId is { } group
                    ? sessions.FirstOrDefault(session => session.ConversationId == group &&
                        session.Folder.Equals(entry.Folder, StringComparison.OrdinalIgnoreCase))
                    : sessions.FirstOrDefault(session => session.Id == entry.Session && session.Engine == entry.Provider &&
                        session.Folder.Equals(entry.Folder, StringComparison.OrdinalIgnoreCase));
                await OpenSession(saved);
            }
            request.Text = entry.Question;
        });
        var remove = new Button { Content = T("Удалить запись…", "Delete entry…") };
        var clear = new Button { Content = T("Очистить записи запусков…", "Clear run history…") };
        remove.Click += async (_, _) =>
        {
            var selected = list.SelectedIndex;
            if (selected < 0 || !await Confirm(T("Удалить запись запуска?", "Delete this run entry?"))) return;
            var old = settings.RunLog ?? [];
            settings = settings with { RunLog = old.Where((_, index) => index != old.Length - 1 - selected).ToArray() };
            Save();
            Refresh(false);
        };
        clear.Click += async (_, _) =>
        {
            if (!await Confirm(T("Удалить записи запусков? Переписки проектов сохранятся.",
                "Delete run history entries? Project conversations are kept."))) return;
            settings = settings with { RunLog = [] };
            Save();
            Refresh(true);
        };
        list.SelectionChanged += (_, _) =>
        {
            var old = settings.RunLog ?? [];
            int index = old.Length - 1 - list.SelectedIndex;
            open.IsEnabled = remove.IsEnabled = list.SelectedIndex >= 0;
            detail.Text = index >= 0 && index < old.Length ? string.Join("\n\n", new[] { old[index].Status, old[index].Question, old[index].Answer }.Where(value => !string.IsNullOrEmpty(value))) : "";
        };
        var showRouting = Action(T("Показать журнал «Авто»", "Show Auto routing log"), () =>
        {
            try
            {
                System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe")
                {
                    ArgumentList = { "/select," + RoutingLog.PathToLog }
                });
            }
            catch (System.ComponentModel.Win32Exception)
            { state.Text = T("Не удалось открыть журнал.", "Could not open the log."); }
        });
        showRouting.IsEnabled = File.Exists(RoutingLog.PathToLog);
        dialog.Content = new StackPanel { Margin = new Thickness(18), Spacing = 8,
            Children = { state, showRouting, list, new ScrollViewer { Content = detail, MaxHeight = 210 },
                Row(open, remove, clear, Action(T("Закрыть", "Close"), () => dialog.Close())) } };
        Refresh(false);
        await dialog.ShowDialog(this);

        void Refresh(bool cleared)
        {
            var old = settings.RunLog ?? [];
            list.ItemsSource = old.Reverse().Select(entry => $"{entry.Provider} · {entry.Question.Split('\n')[0]}").ToArray();
            list.SelectedIndex = old.Length > 0 ? 0 : -1;
            state.Text = cleared ? T("История запусков очищена.", "Run history cleared.") :
                old.Length == 0 ? T("Записей запусков пока нет.", "No run history yet.") : "";
            open.IsEnabled = remove.IsEnabled = clear.IsEnabled = old.Length > 0;
        }

        async Task<bool> Confirm(string text)
        {
            var confirmation = Dialog(T("Подтверждение", "Confirmation"), 440);
            var yes = new Button { Content = T("Удалить", "Delete") };
            yes.Click += (_, _) => confirmation.Close(true);
            var cancel = new Button { Content = T("Отмена", "Cancel") };
            cancel.Click += (_, _) => confirmation.Close(false);
            confirmation.Content = new StackPanel { Margin = new Thickness(18), Spacing = 10,
                Children = { new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap }, Row(yes, cancel) } };
            return await confirmation.ShowDialog<bool>(dialog);
        }
    }
}
