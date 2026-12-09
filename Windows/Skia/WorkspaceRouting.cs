using Avalonia;
using Avalonia.Controls;
using Avalonia.Styling;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Text.Json;
using System.Globalization;
using static L10n;

sealed partial class WorkspaceWindow
{
    private readonly ToggleSwitch automatic = new();
    private readonly ComboBox engineChoice = new() { MinWidth = 125 };
    private bool updatingEngineChoice;

    private void ConfigureEngineChoice()
    {
        engineChoice.ItemsSource = new object[] { T("Авто", "Auto") }.Concat(Engine.All);
        engineChoice.SelectionChanged += (_, _) =>
        {
            if (updatingEngineChoice || engineChoice.SelectedIndex < 0) return;
            var selected = engineChoice.SelectedItem as Engine;
            updatingEngineChoice = true;
            try
            {
                automatic.IsChecked = selected is null;
                if (selected is not null) provider.SelectedItem = selected;
            }
            finally { updatingEngineChoice = false; }
            SynchronizeEngineChoice();
        };
        SynchronizeEngineChoice();
    }

    private void SynchronizeEngineChoice()
    {
        if (updatingEngineChoice) return;
        updatingEngineChoice = true;
        try
        {
            if (automatic.IsChecked == true) engineChoice.SelectedIndex = 0;
            else engineChoice.SelectedItem = provider.SelectedItem;
        }
        finally { updatingEngineChoice = false; }
    }
    private ModelChoice[] routerCatalog = [];
    private ModelChoice[] codexCatalog = [];
    private static readonly HttpClient publicCatalogClient = new() { Timeout = TimeSpan.FromSeconds(8) };
    private sealed record ModelChoice(Engine Provider, string Id, string Label, double? Price = null)
    {
        public override string ToString() => $"{Provider.Name} · {Label}";
    }

    private string? Credential(Engine engine)
    {
        if (engine == Engine) return UsesAccount ? "" : Present(key.Text);
        if (UsesCliAccount(engine)) return engine.Find() is not null ? "" : null;
        if (keys.TryGetValue(engine, out var cached)) return Present(cached);
        try
        {
            return Present((OperatingSystem.IsWindows() ? Settings.ReadKey(engine) : null)
                ?? Environment.GetEnvironmentVariable(engine.Key));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or CryptographicException)
        { return null; }

        static string? Present(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
    }

    private ModelChoice[] AvailableModels()
    {
        return Engine.All.Where(engine => Credential(engine) is not null).SelectMany(engine =>
        {
            IEnumerable<ModelChoice> options = engine.Models.Select(id => new ModelChoice(engine, id, id));
            if (engine.Codex) options = codexCatalog.Concat(options);
            if (engine.Router) options = routerCatalog.Concat(options);
            if (engine.Gemini)
                options = options.Concat(modelCatalog.Select(entry =>
                    new ModelChoice(engine, entry.Value, $"{entry.Key.Item1} · {entry.Key.Item2}")));
            if (engine == Engine && !string.IsNullOrWhiteSpace(model.Text))
                options = options.Append(new ModelChoice(engine, model.Text.Trim(), model.Text.Trim()));
            return options.Append(new ModelChoice(engine, "", T("По умолчанию", "Default")));
        }).DistinctBy(option => (option.Provider, option.Id)).ToArray();
    }

    private static bool Economy(ModelChoice choice) =>
        Regex.IsMatch(choice.Id, "flash|mini|haiku", RegexOptions.IgnoreCase);

    internal static bool PrefersEconomy(string prompt, bool coding)
    {
        var words = Regex.Matches(prompt.ToLowerInvariant(), @"\p{L}+").Select(match => match.Value).ToArray();
        if (coding || Encoding.UTF8.GetByteCount(prompt) > 1600 || words.Length > 110 || prompt.Contains("```")) return false;
        string[] demanding = ["рефактор", "отлад", "исправ", "реализ", "архитектур", "миграц", "докаж", "аудит", "проанализ",
            "refactor", "debug", "fix", "implement", "architect", "migrat", "prove", "audit", "analyz", "analys"];
        if (words.Any(word => demanding.Any(prefix => word.StartsWith(prefix, StringComparison.Ordinal)))) return false;
        return words.Length <= 18 || words[0] is "translate" or "summarize" or "explain" or "переведи" or "объясни" or "резюмируй";
    }

    internal static string[] RoutingOrder(bool economy, bool coding) =>
        economy ? ["Antigravity", "DeepSeek", "Codex", "Claude Code", "OpenRouter"]
        : coding ? ["Codex", "Claude Code", "Antigravity", "DeepSeek", "OpenRouter"]
        : ["Antigravity", "Claude Code", "Codex", "DeepSeek", "OpenRouter"];

    private ModelChoice? AutomaticModel(string prompt)
    {
        bool coding = profile.SelectedIndex == 1 || Regex.IsMatch(prompt,
            @"\b(код|рефактор|отлад|реализ|скрипт|тест|приложен|code|refactor|debug|implement|script|test|app)",
            RegexOptions.IgnoreCase);
        bool easy = PrefersEconomy(prompt, coding);
        var choices = AvailableModels().Where(option => option.Id.Length > 0).ToArray();
        if (easy && choices.FirstOrDefault(option => option.Provider.Router && option.Id.EndsWith(":free", StringComparison.Ordinal)) is { } free)
            return free;
        var preferred = choices.Where(option => easy ? Economy(option) : !Economy(option)).ToArray();
        foreach (var candidates in new[] { preferred, choices })
            foreach (var name in RoutingOrder(easy, coding))
                if (candidates.FirstOrDefault(option => option.Provider.Name == name) is { } match)
                    return match.Provider.Gemini && match.Provider.Models.Contains(match.Id)
                        ? match with { Id = match.Id + "-low" } : match;
        return null;
    }

    private void SelectModel(ModelChoice choice)
    {
        provider.SelectedItem = choice.Provider;
        model.SelectedIndex = -1;
        model.Text = choice.Id;
        effort.SelectedIndex = 0;
    }

    private async Task PickModel()
    {
        if (running is not null) return;
        var choices = AvailableModels();
        var search = new TextBox { PlaceholderText = T("Название модели или провайдера", "Model or provider name") };
        var list = new ListBox { ItemsSource = choices, MinHeight = 250, MaxHeight = 420, SelectedIndex = 0 };
        var dialog = Dialog(T("Выбрать модель", "Choose model"), 510);
        void Filter()
        {
            list.ItemsSource = choices.Where(option => option.ToString().Contains(search.Text ?? "", StringComparison.OrdinalIgnoreCase)).ToArray();
            list.SelectedIndex = 0;
        }
        search.TextChanged += (_, _) => Filter();
        dialog.Opened += async (_, _) =>
        {
            var loads = new List<Task>();
            if (routerCatalog.Length == 0 && Engine.All.Any(engine => engine.Router && Credential(engine) is not null))
                loads.Add(RefreshOpenRouter());
            if (codexCatalog.Length == 0 && Engine.All.FirstOrDefault(engine => engine.Codex) is { } codex &&
                Credential(codex) is not null && codex.Find() is { } executable)
                loads.Add(RefreshCodex(codex, executable));
            await Task.WhenAll(loads);
            if (dialog.IsVisible) { choices = AvailableModels(); Filter(); }
        };
        void Choose()
        {
            if (list.SelectedItem is not ModelChoice selected) return;
            automatic.IsChecked = false;
            SelectModel(selected);
            dialog.Close();
        }
        list.DoubleTapped += (_, _) => Choose();
        dialog.AddHandler(KeyDownEvent, (_, args) =>
        {
            if (args.Key == Avalonia.Input.Key.Escape) { args.Handled = true; dialog.Close(); }
            if (args.Key == Avalonia.Input.Key.Enter && (search.IsFocused || list.IsFocused))
            { args.Handled = true; Choose(); }
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        var focused = FocusManager?.GetFocusedElement() as Control;
        dialog.Content = new StackPanel
        {
            Margin = new Thickness(18), Spacing = 8,
            Children = { search, list, Row(Action(T("Выбрать", "Choose"), Choose), Action(T("Закрыть", "Close"), () => dialog.Close())) }
        };
        await dialog.ShowDialog(this);
        focused?.Focus();
    }

    private async Task RefreshCodex(Engine engine, string executable)
    {
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
            var choices = await CodexSessions.Models(executable, timeout.Token);
            codexCatalog = choices.Select(model => new ModelChoice(engine, model.Id, model.Name)).ToArray();
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or JsonException or
            InvalidOperationException or System.ComponentModel.Win32Exception) { }
    }

    private async Task RefreshOpenRouter()
    {
        var router = Engine.All.First(engine => engine.Router);
        try
        {
            await using var response = await publicCatalogClient.GetStreamAsync("https://openrouter.ai/api/v1/models");
            using var json = await JsonDocument.ParseAsync(response);
            var results = new List<ModelChoice>();
            foreach (var item in json.RootElement.GetProperty("data").EnumerateArray())
            {
                var id = item.GetProperty("id").GetString();
                if (string.IsNullOrWhiteSpace(id)) continue;
                double? price = null;
                if (item.TryGetProperty("pricing", out var pricing) &&
                    Price(pricing, "prompt", out var input) && Price(pricing, "completion", out var output))
                    price = input * 1000 + output * 300;
                results.Add(new ModelChoice(router, id, id, price));
            }
            routerCatalog = results.ToArray();
        }
        catch (Exception error) when (error is HttpRequestException or JsonException or OperationCanceledException or
            InvalidOperationException or KeyNotFoundException or IOException) { }

        static bool Price(JsonElement pricing, string field, out double amount)
        {
            amount = 0;
            return pricing.ValueKind == JsonValueKind.Object && pricing.TryGetProperty(field, out var value) &&
                double.TryParse(value.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out amount) &&
                amount >= 0 && double.IsFinite(amount);
        }
    }

    private async Task ConfigureRouting()
    {
        if (running is not null) return;
        var dialog = Dialog(T("Резервные провайдеры", "Fallback providers"), 430);
        var panel = new StackPanel { Margin = new Thickness(18), Spacing = 8 };
        panel.Children.Add(new TextBlock
        {
            Text = T("В режиме «Авто» можно повторить запрос у другого провайдера при ошибке подключения.",
                "Auto can retry a request with another provider after a connection failure."),
            TextWrapping = Avalonia.Media.TextWrapping.Wrap
        });
        var enabled = (settings.FallbackProviders ?? []).ToHashSet(StringComparer.Ordinal);
        foreach (var engine in Engine.All)
        {
            var choice = new CheckBox { Content = engine.Name, IsChecked = enabled.Contains(engine.Name) };
            choice.IsCheckedChanged += (_, _) =>
            {
                if (choice.IsChecked == true) enabled.Add(engine.Name);
                else enabled.Remove(engine.Name);
                settings = settings with { FallbackProviders = enabled.Order().ToArray() };
                Save();
            };
            panel.Children.Add(choice);
        }
        var contextToggle = new ToggleSwitch
        {
            Content = T("Передавать контекст", "Share conversation context"),
            IsChecked = settings.ShareFallbackContext
        };
        contextToggle.IsCheckedChanged += (_, _) =>
        {
            settings = settings with { ShareFallbackContext = contextToggle.IsChecked == true };
            Save();
        };
        panel.Children.AddRange([contextToggle, Action(T("Готово", "Done"), () => dialog.Close())]);
        dialog.Content = panel;
        await dialog.ShowDialog(this);
    }

    private Window Dialog(string title, double width) => new()
    {
        Title = title, Width = width, SizeToContent = SizeToContent.Height, CanResize = false,
        RequestedThemeVariant = RequestedThemeVariant, WindowStartupLocation = WindowStartupLocation.CenterOwner
    };

    private static bool FailedToConnect(AgentResult reply) =>
        !reply.Success && string.IsNullOrWhiteSpace(reply.Answer) &&
        Regex.IsMatch(reply.Diagnostics, @"\b(401|403|429|502|503|504)\b|rate.limit|quota|connection refused|ENOTFOUND|ECONNREFUSED|ETIMEDOUT|network error",
            RegexOptions.IgnoreCase);
}
