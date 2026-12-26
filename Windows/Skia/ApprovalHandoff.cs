using Avalonia;
using Avalonia.Controls;
using Avalonia.Input.Platform;
using Avalonia.Media;
using static L10n;

sealed partial class WorkspaceWindow
{
    private async Task ManualCodex(string folder, string modelId, string? thread, bool readOnly, string prompt, bool team,string externalRoute)
    {
        static string Quote(string value) => "'" + value.Replace("'", "''") + "'";
        List<string> args = ["--cd", folder, "--sandbox", readOnly ? "read-only" : "workspace-write", .. Agent.ApprovalOptions("manual")];
        args.AddRange(["-c",settings.AllowWeb ? "web_search=\"live\"" : "web_search=\"disabled\""]);
        if(team){args.AddRange(CodexTeam.Options);args.AddRange(TeamBridge.Options(externalRoute));}
        if (modelId.Length > 0) args.AddRange(["--model", modelId]);
        if (thread is not null) args.AddRange(["resume", thread]);
        var command = "codex " + string.Join(" ", args.Select(Quote));
        var dialog = Dialog(T("Ручное подтверждение", "Manual review"), 510);
        dialog.Content = new StackPanel { Margin = new Thickness(18), Spacing = 10, Children = {
            new TextBlock { TextWrapping = TextWrapping.Wrap, Text = T("Запустите команду в PowerShell, затем вставьте запрос в Codex. Используется вход терминала.", "Run the command in PowerShell, then paste the request into Codex. Uses terminal credentials.") },
            new SelectableTextBlock { Text = command, TextWrapping = TextWrapping.Wrap },
            Action(T("Скопировать команду", "Copy command"), async () => { if (Clipboard is {} c) await c.SetTextAsync(command); }),
            Action(T("Скопировать запрос", "Copy request"), async () => { if (Clipboard is {} c) await c.SetTextAsync(prompt); }),
            Action(T("Закрыть", "Close"), () => dialog.Close())
        }};
        await dialog.ShowDialog(this);
    }
}
