using Avalonia.Controls;
using Avalonia.Media;
using System.Text.RegularExpressions;
using static L10n;

sealed partial class WorkspaceWindow
{
    private Border StoredTurn(LocalTurn turn)
    {
        var thoughts = new Expander
        {
            Header = T("Размышления агента", "Agent reasoning"),
            IsVisible = !string.IsNullOrWhiteSpace(turn.Thinking),
            Content = new SelectableTextBlock { Text = turn.Thinking, TextWrapping = TextWrapping.Wrap }
        };
        var panel = new StackPanel
        {
            Spacing = 8,
            Children = { Heading(T("Вы", "You")),
                new SelectableTextBlock { Text = turn.Question, TextWrapping = TextWrapping.Wrap },
                Heading(turn.Provider + (turn.Model.Length > 0 ? " · " + turn.Model : "")), thoughts,
                new SelectableTextBlock { Text = ReadableResponse(turn.Answer), TextWrapping = TextWrapping.Wrap } }
        };
        var card = Card(panel);
        panel.Children.Add(ReplyActions(card, turn));
        return card;
    }

    private static string ReadableResponse(string text)
    {
        // Keep code untouched while cleaning up markup in regular paragraphs.
        string[] lines = text.Replace("\r\n", "\n").Split('\n');
        bool fenced = false;
        for (int i = 0; i < lines.Length; i++)
        {
            var line = lines[i];
            if (line.TrimStart().StartsWith("```", StringComparison.Ordinal))
            {
                fenced = !fenced;
                lines[i] = "";
                continue;
            }
            if (fenced) continue;
            line = Regex.Replace(line, @"\\([#*_`\[\]().-])", "$1");
            line = Regex.Replace(line, @"^#{1,6}\s+", "");
            line = Regex.Replace(line, @"^(\s*)[-*+]\s+", "$1• ");
            lines[i] = Regex.Replace(line, @"\*\*(.+?)\*\*|`([^`]+)`|\[([^\]]+)\]\([^)]+\)", match =>
                match.Groups.Cast<Group>().Skip(1).First(group => group.Success).Value);
        }
        return string.Join('\n', lines);
    }
}
