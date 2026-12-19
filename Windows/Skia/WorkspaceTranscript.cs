using Avalonia.Controls;
using Avalonia.Media;
using System.Text.RegularExpressions;
using static L10n;

sealed partial class WorkspaceWindow
{
    private Border PromptBubble(string prompt) => new() {
        HorizontalAlignment=Avalonia.Layout.HorizontalAlignment.Right, MaxWidth=550,
        Padding=new Avalonia.Thickness(14,10), CornerRadius=new Avalonia.CornerRadius(16),
        Background=buttonBackground,
        Child=new SelectableTextBlock {Text=prompt,TextWrapping=TextWrapping.Wrap,FontSize=14}
    };

    private Border StoredTurn(LocalTurn turn)
    {
        var thoughts = new Expander
        {
            Header = T("Размышления", "Thinking"),
            IsVisible = !string.IsNullOrWhiteSpace(turn.Thinking),
            Content = new SelectableTextBlock { Text = turn.Thinking, TextWrapping = TextWrapping.Wrap }
        };
        var prompts=new StackPanel {Spacing=8};
        foreach(var text in CodexSessions.VisiblePrompts(turn.Question)) prompts.Children.Add(PromptBubble(text));
        if(turn.Answer.Length==0 && string.IsNullOrEmpty(turn.Thinking)) {
            var promptOnly=Card(prompts);
            promptOnly.Tag=turn;
            return promptOnly;
        }
        var panel = new StackPanel
        {
            Spacing = 8,
            Children = { prompts,
                Heading(turn.Provider + (turn.Model.Length > 0 ? " · " + turn.Model : "")), thoughts,
                AnswerView(turn.Answer) }
        };
        var card = Card(panel);
        panel.Children.Add(ReplyActions(card, turn));
        return card;
    }

    // Keep Markdown delimiters outside the URL. Allow balanced parentheses in links.
    private static IEnumerable<(int Index,int Length,Uri Url,string Label)> Links(string raw)
    {
        const string address=@"https?://(?:[^\s<>()`*]|\([^()\s]*\))+";
        const string pattern=@"(?m)^[ \t]*```[^`\n]*|`[^`\n]+`|\[([^\]\n]+)\]\(("+address+@")\)|\*\*("+address+@")\*\*|"+address;
        bool fenced=false;
        foreach(Match m in Regex.Matches(raw,pattern,RegexOptions.IgnoreCase)) {
            if(m.Value.TrimStart().StartsWith("```")) {fenced=!fenced;continue;}
            if(fenced || m.Value.StartsWith('`'))continue;
            var target=m.Groups[2].Success?m.Groups[2].Value:m.Groups[3].Success?m.Groups[3].Value:m.Value.TrimEnd('.',',','!',':',';');
            if(!Uri.TryCreate(target,UriKind.Absolute,out var url) || url.Scheme is not ("http" or "https") || url.Host.Length==0)continue;
            yield return (m.Index,m.Groups[2].Success || m.Groups[3].Success?m.Length:target.Length,url,m.Groups[1].Success?m.Groups[1].Value:target);
        }
    }

    private static SelectableTextBlock AnswerView(string raw)
    {
        var block = new SelectableTextBlock { TextWrapping=TextWrapping.Wrap };
        if (!raw.Contains("http",StringComparison.OrdinalIgnoreCase)) {
            block.Text=ReadableResponse(raw);
            return block;
        }
        var parts = block.Inlines!;
        int offset=0;
        foreach(var (index,length,url,label) in Links(raw)) {
            parts.Add(ReadableResponse(raw[offset..index]));
            var link=new HyperlinkButton {
                Content=label, NavigateUri=url,
                Foreground=new SolidColorBrush(Color.Parse("#4898F5")), Padding=new Avalonia.Thickness(0),
                MinHeight=0, MaxWidth=440
            };
            ToolTip.SetTip(link,url.AbsoluteUri);
            parts.Add(link);
            offset=index+length;
        }
        parts.Add(ReadableResponse(raw[offset..]));
        return block;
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
