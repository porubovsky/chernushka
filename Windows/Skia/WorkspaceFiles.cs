using Avalonia;
using Avalonia.Controls;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using System.Text;
using static L10n;

sealed partial class WorkspaceWindow
{
    private async Task EditProjectFile()
    {
        if (running is not null) return;
        var root = settings.Folder;
        if (!Directory.Exists(root))
        {
            status.Text = T("Сначала откройте папку проекта", "Open a project folder first");
            return;
        }
        var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
        {
            Title = T("Открыть файл проекта", "Open project file"),
            SuggestedStartLocation = await StorageProvider.TryGetFolderFromPathAsync(root)
        });
        if (files.FirstOrDefault()?.TryGetLocalPath() is not { } path) return;
        var relative = Path.GetRelativePath(root, path);
        if (Path.IsPathRooted(relative) || relative == ".." || relative.StartsWith(".." + Path.DirectorySeparatorChar))
        {
            status.Text = T("Выберите файл внутри проекта", "Choose a file inside the project");
            return;
        }

        try
        {
            if (new FileInfo(path).Length > 1_048_576)
                throw new IOException(T("Редактор открывает текстовые файлы до 1 МБ.", "The editor opens text files up to 1 MB."));
            byte[] original = await File.ReadAllBytesAsync(path);
            bool bom = original.AsSpan().StartsWith(Encoding.UTF8.Preamble);
            var contents = new UTF8Encoding(false, true).GetString(original, bom ? 3 : 0, original.Length - (bom ? 3 : 0));
            if (contents.Contains('\0')) throw new IOException(T("Файл не является текстом", "The file is not text"));
            var dialog = new Window
            {
                Title = relative, Width = 740, Height = 560,
                RequestedThemeVariant = RequestedThemeVariant, WindowStartupLocation = WindowStartupLocation.CenterOwner
            };
            var editor = new TextBox { Text = contents, AcceptsReturn = true, TextWrapping = TextWrapping.NoWrap,
                FontFamily = FontFamily.Parse("Consolas, monospace") };
            var info = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = .8 };
            var save = new Button { Content = T("Сохранить", "Save"), IsEnabled = false };
            bool saved = false;
            dialog.Closing += (_, args) =>
            {
                if (saved || editor.Text == contents) return;
                args.Cancel = true;
                info.Text = T("Сохраните или сбросьте изменения перед закрытием.", "Save or discard this file before closing.");
            };
            editor.TextChanged += (_, _) =>
            {
                save.IsEnabled = editor.Text != contents;
                info.Text = save.IsEnabled ? T("Несохранённые изменения", "Unsaved changes") + $" · {relative}" : "";
            };
            save.Click += async (_, _) =>
            {
                save.IsEnabled = false;
                try
                {
                    if (!(await File.ReadAllBytesAsync(path)).AsSpan().SequenceEqual(original))
                    {
                        info.Text = T("Файл изменился на диске. Откройте его заново.", "The file changed on disk. Reopen it before saving.");
                        return;
                    }
                    var temporary = Path.Combine(Path.GetDirectoryName(path)!, $".chernushka-{Guid.NewGuid():N}.tmp");
                    try
                    {
                        await File.WriteAllTextAsync(temporary, editor.Text ?? "", new UTF8Encoding(bom));
                        File.Move(temporary, path, overwrite: true);
                    }
                    finally
                    {
                        if (File.Exists(temporary)) File.Delete(temporary);
                    }
                    saved = true;
                    dialog.Close();
                    status.Text = T("Файл сохранён", "File saved");
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    info.Text = error.Message;
                    save.IsEnabled = true;
                }
            };
            var layout = new Grid { RowDefinitions = new("*,Auto"), RowSpacing = 10, Margin = new Thickness(14) };
            var actions = Row(save, Action(T("Сбросить", "Reset"), () => editor.Text = contents), Action(T("Закрыть", "Close"), () => dialog.Close()));
            var footer = new StackPanel { Spacing = 5, Children = { info, actions } };
            Grid.SetRow(footer, 1);
            layout.Children.AddRange([editor, footer]);
            dialog.Content = layout;
            await dialog.ShowDialog(this);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or DecoderFallbackException)
        { status.Text = error.Message; }
    }
}
