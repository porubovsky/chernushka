using Avalonia;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

sealed partial class WorkspaceWindow
{
    internal async Task CaptureVisualCheck(string directory)
    {
        if (!PrefersEconomy("Привет, как дела?", false) || PrefersEconomy("Исправь ошибку запуска", false))
            throw new InvalidOperationException("The routing examples selected the wrong complexity level.");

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

        directory = Path.GetFullPath(directory);
        Directory.CreateDirectory(directory);
        await Capture("classic-light", "light", "blue", false, "settings", 900);
        await Capture("ide-dark-blue", "dark", "blue", true, "projects", 900);
        await Capture("ide-dark-green", "dark", "green", true, "settings", 850);
        await Capture("ide-light-orange", "light", "orange", true, "", 850);
        await Capture("ide-light-gray", "light", "gray", true, "", 850);
        await Capture("ide-dark-indigo", "dark", "indigo", true, "", 850);

        async Task Capture(string name, string theme, string accent, bool chatView, string panel, int width)
        {
            settings = settings with { Theme = theme, Accent = accent };
            Width = width;
            ide = chatView;
            updateViewControls?.Invoke(ide);
            sidebarPage = panel;
            updateLayout?.Invoke();
            ApplyTheme();
            await Task.Delay(150);
            await Dispatcher.UIThread.InvokeAsync(() =>
            {
                var size = new PixelSize((int)Math.Ceiling(shell.Bounds.Width), (int)Math.Ceiling(shell.Bounds.Height));
                if (size.Width < 700 || size.Height < 400 || canvas.Bounds.Width <= 0 ||
                    (panel.Length > 0) != sidebarScroll.IsVisible || request.Bounds.Width <= 0)
                    throw new InvalidOperationException($"Unexpected layout in {name}.");
                using var bitmap = new RenderTargetBitmap(size);
                bitmap.Render(shell);
                bitmap.Save(Path.Combine(directory, name + ".png"));
            }, DispatcherPriority.Background);
        }
    }
}
