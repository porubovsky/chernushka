using Avalonia;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

sealed partial class WorkspaceWindow
{
    internal async Task CaptureVisualCheck(string directory)
    {
        if (!PrefersEconomy("Привет, как дела?", false) || PrefersEconomy("Исправь ошибку запуска", false))
            throw new InvalidOperationException("The routing examples selected the wrong complexity level.");

        Directory.CreateDirectory(directory);
        await Capture("classic-light", "light", "blue", false, "settings", 980);
        await Capture("ide-dark-blue", "dark", "blue", true, "projects", 980);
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
