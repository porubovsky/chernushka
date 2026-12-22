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
        engineChoice.ItemsSource = Engine.All.Where(e=>!e.Router).ToArray();
        engineChoice.SelectionChanged += (_, _) =>
        {
            if (updatingEngineChoice || engineChoice.SelectedIndex < 0) return;
            var selected = engineChoice.SelectedItem as Engine;
            updatingEngineChoice = true;
            try
            {
                automatic.IsChecked = false;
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
    private bool codexSignedIn;
    private bool codexChecked;
    private Task? codexLoad;
    private static readonly HttpClient publicCatalogClient = new() { Timeout = TimeSpan.FromSeconds(8) };
    private sealed record ModelChoice(Engine Provider, string Id, string Label, double? Price = null, string[]? Efforts = null, bool IsDefault = false, bool Direct = false,string? ConnectionID=null,bool? Account=null)
    {
        public string Source=>ConnectionID??(Account is bool cli ? ConnectionStore.NativeId(Provider,cli):Provider.Name);
        public Route Route=>new(Source,Id);
        public override string ToString() => ConnectionID==null?$"{Provider.Name} · {Label}"+(Account is bool cli ? (cli?" · CLI":" · API"):""):Label;
    }

    private string? Credential(Engine engine,bool? selectedAccount=null)
    {
        bool cli=!image && (selectedAccount??UsesCliAccount(engine));
        if(!image && !engine.Compatible && !engine.DeepSeek && engine.Find()==null)return null;
        if (engine.Codex && cli) return !codexChecked || codexSignedIn ? "" : null;
        if (engine == Engine) return cli ? "" : Present(key.Text);
        if (cli) return engine.Find() is not null ? "" : null;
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
        var external=connections.Available.SelectMany(row=>row.Models.Select(id=>new ModelChoice(
            Engine.All.First(e=>e.Compatible),id,row.Title+" · "+id,Price:row.Rates?.Estimate(1000,0,300),ConnectionID:row.Id)));
        return Engine.All.Where(e=>!e.Router).SelectMany(engine =>
            (engine.SupportsAccount ? new[]{true,false}:new[]{false})
            .Where(cli=>ConnectionEnabled(engine,cli) && (!cli || !engine.Codex || codexSignedIn) && Credential(engine,cli)!=null)
            .SelectMany(cli=>Options(engine,cli).Select(o=>o with {Account=engine.Compatible?null:cli})))
            .Where(option => !option.Provider.Gemini || !Agent.RetiredGeminiModel(option.Id, option.Label))
            .Concat(external).DistinctBy(option => option.Route).ToArray();

        IEnumerable<ModelChoice> Options(Engine engine,bool cli)
        {
            if(engine.Compatible && IsGateway(apiBase))
                return gatewayModels.DefaultIfEmpty(gatewayModel).Select(id=>new ModelChoice(engine,id,"Gateway · "+id));
            IEnumerable<ModelChoice> options = engine.Models.Select(id => new ModelChoice(engine, id, id));
            if (engine.Codex && cli)
                return codexCatalog.Append(new ModelChoice(engine, "", T("По умолчанию", "Default")));
            if (engine.Router) options = options.Concat(routerCatalog);
            if (engine.Gemini && modelCatalog.Count > 0)
                options = modelCatalog.Select(entry =>
                    new ModelChoice(engine, entry.Value, entry.Key.Item2.Length == 0
                        ? entry.Key.Item1 : $"{entry.Key.Item1} · {entry.Key.Item2}"));
            else if (engine.Gemini)
                options = options.Prepend(new ModelChoice(engine, Agent.KnownFlashId, "Gemini 3.8 Flash · Low"));
            if (engine == Engine && cli==UsesAccount && !string.IsNullOrWhiteSpace(model.Text))
                options = options.Append(new ModelChoice(engine, model.Text.Trim(), model.Text.Trim()));
            return options.Append(new ModelChoice(engine, "", T("По умолчанию", "Default")));
        }
    }

    internal static string CodexModel(string requested, bool account, bool automatic, IEnumerable<string> available) =>
        account && ((automatic && SubscriptionQuality(requested) is null) || !available.Contains(requested, StringComparer.Ordinal)) ? "" : requested;

    internal static bool RouteChanged(string? previousProvider, string? previousModel, string provider, string model) =>
        previousProvider is not null && (previousProvider != provider ||
            !string.Equals(previousModel, model, StringComparison.OrdinalIgnoreCase));

    internal static string? NativeSession(string? session, bool sameProvider, string priorModel, string model) =>
        sameProvider && priorModel.Equals(model, StringComparison.OrdinalIgnoreCase) ? session : null;

    internal static string HandoffPrompt(string text, IEnumerable<(string Question, string Answer)> history, string? originalTask = null)
    {
        static string Clip(string value, int limit) => value.Length <= limit ? value : value[..limit] + "…";
        var excerpt = string.Join("\n\n", history.Where(turn => turn.Question.Length > 0 || turn.Answer.Length > 0)
            .TakeLast(originalTask is null ? 5 : 2).Select(turn => string.Join("\n", new[]
            {
                turn.Question.Length == 0 || turn.Question == originalTask ? "" : $"User: {Clip(turn.Question, 1500)}",
                turn.Answer.Length == 0 ? "" : $"Assistant: {Clip(turn.Answer, 2000)}"
            }.Where(line => line.Length > 0))));
        var sections = new List<string>();
        if (!string.IsNullOrEmpty(originalTask)) sections.Add("Original task:\n" + originalTask);
        if (excerpt.Length > 0) sections.Add("Previous conversation for context. Do not repeat completed actions.\n\n" + excerpt);
        if (sections.Count == 0) return text;
        sections.Add("Current request:\n" + text);
        return string.Join("\n\n", sections);
    }

    internal enum TaskClass { Simple, Working, Complex, Unclear }
    internal static TaskClass ClassifyTask(string text, int historyBytes = 0)
    {
        var normalized = text.Trim().ToLowerInvariant();
        var words = Words(normalized);
        var intent = string.Join(' ', words);
        if (words.Length == 0 || historyBytes == 0 &&
            (intent is "почини" or "исправь" or "fix it" or "сделай как раньше")) return TaskClass.Unclear;
        if (IsGreeting(text) || (words.Length <= 5 && (words[0] is "переведи" or "translate") &&
            !normalized.Contains('\n') && !normalized.Contains("```"))) return TaskClass.Simple;
        string[] complex = ["аудит", "безопасност", "security", "audit", "миграц", "migrat", "архитектур", "architect", "нескольких файлов", "multiple files", "доказатель", "докажи", "взвешиван", "weighings"];
        if (complex.Any(normalized.Contains) || Encoding.UTF8.GetByteCount(normalized) > 8000) return TaskClass.Complex;
        string[] work = ["файл", "папк", "проект", "зависимост", "поиск", "источник", "file", "folder", "project", "search", "debug", "отлад", "исправ"];
        if (work.Any(prefix => words.Any(word => word.StartsWith(prefix, StringComparison.Ordinal))) ||
            normalized.Contains("```") || Encoding.UTF8.GetByteCount(normalized) > 1600) return TaskClass.Working;
        return TaskClass.Simple;
    }

    internal static TaskClass ClassifyTurn(string text, IEnumerable<string> previous)
    {
        string[] followUps = ["продолжай", "продолжи", "давай дальше", "доделай", "continue", "go on", "keep going"];
        if (!followUps.Contains(string.Join(' ', Words(text)))) return ClassifyTask(text, previous.Any() ? 1 : 0);
        var prior = previous.LastOrDefault(prompt => !followUps.Contains(string.Join(' ', Words(prompt))) && !IsGreeting(prompt));
        return prior is null ? TaskClass.Unclear : ClassifyTask(prior, 1);
    }

    private static string[] Words(string text) =>
        Regex.Matches(text.ToLowerInvariant(), @"[\p{L}\p{N}]+").Select(match => match.Value).ToArray();

    internal static bool IsGreeting(string text) => Encoding.UTF8.GetByteCount(text) <= 100 &&
        (string.Join(' ', Words(text)) is "привет" or "привет как дела" or "здравствуй" or "здравствуйте" or "добрый день"
            or "hi" or "hello" or "hey" or "hi how are you" or "hello how are you" or "hey how are you");

    internal static int? GatewayQuality(string id)
    {
        return Agent.GeminiFamily(id) switch
        {
            "gemini-3.8-flash" => 0,
            "gemini-4-hydrogen" => 1,
            "gemini-4-neon" => 2,
            _ => null
        };
    }

    static int FallbackQuality(string id,string? tier) => tier switch {
        "premium"=>2,"economical"=>0,"standard"=>1,
        _=>Regex.IsMatch(id,"mini|nano|flash|haiku|-lite",RegexOptions.IgnoreCase)?0:
            Regex.IsMatch(id,"-pro|opus|large",RegexOptions.IgnoreCase)?2:1 };
    private static int? ModelQuality(string provider, string id, string label = "")
    {
        if (provider == "Codex" && SubscriptionQuality(id) is int level) return level;
        if (provider == "Antigravity")
        {
            if (Agent.RetiredGeminiModel(id, label)) return null;
            foreach (var name in new[] { id, label })
            {
                switch (Agent.GeminiFamily(name))
                {
                    case "gemini-3.6-flash" or "gemini-3.7-flash" or "gemini-3.8-flash": return 0;
                    case "gemini-4-hydrogen": return 1;
                    case "gemini-4-neon" or "gemini-4-carbon" or "gemini-3.1-pro": return 2;
                }
            }
        }
        if (provider is "Claude Code" or "OpenRouter" or "Antigravity")
        {
            foreach (var name in new[] { id, label })
            {
                var selector = name.ToLowerInvariant().Replace(" (thinking)", "").Replace(' ', '-');
                var line = Regex.Match(selector, @"^(?:~?anthropic/)?(?:claude-)?(haiku|sonnet|opus|fable|mythos)(?:-(?:latest|[0-9]+(?:[.-][0-9]+)*))?$");
                if (line.Success) return line.Groups[1].Value switch { "haiku" => 0, "sonnet" => 1, _ => 2 };
            }
        }
        return (provider, id.ToLowerInvariant()) switch
        {
            ("DeepSeek", "deepseek-flash") or ("Codex", "gpt-5.4-mini") or ("OpenRouter", "openai/gpt-5.4-mini") => 0,
            ("Codex", "gpt-5.4") or ("OpenRouter", "openai/gpt-5.4") => 1,
            ("DeepSeek", "deepseek-v4-pro") => 2,
            _ => null
        };
    }

    private static int? SubscriptionQuality(string id) =>
        Regex.IsMatch(id, @"^gpt-[0-9]+(?:\.[0-9]+)?-(luna|sol|astra)$") ?
            id.EndsWith("-luna") ? 0 : id.EndsWith("-sol") ? 1 : 2 : null;

    private static bool QuotaBeforeTools(ProcessOutput output, bool gatewayFailure=false)
    {
        var errors = new StringBuilder(output.Stderr);
        foreach (var line in output.Stdout.Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            try {
                using var json = JsonDocument.Parse(line);
                var root = json.RootElement;
                if (root.ValueKind != JsonValueKind.Object) return false;
                var type = root.TryGetProperty("type", out var t) ? t.ToString() : "";
                if (root.TryGetProperty("step_update", out _) || root.TryGetProperty("tool", out _) ||
                    type.StartsWith("item.") || type is "assistant" or "user" or "tool_use" or "turn.completed") return false;
                if (type is "turn.failed" or "error" or "result" || root.TryGetProperty("error", out _)) errors.AppendLine(line);
                else if (type is not ("system" or "thread.started" or "turn.started" or "init")) return false;
            } catch (JsonException) { return false; }
        }
        if(gatewayFailure) return Regex.IsMatch(errors.ToString(), @"User location is not supported for the API use|service unavailable|network is unreachable|could not resolve host|connection refused",RegexOptions.IgnoreCase);
        return Regex.IsMatch(errors.ToString(), @"insufficient_quota|usage_limit_reached|usage limit|quota exceeded|exceeded your quota|rate limit exceeded|resource_exhausted|api error: 429|http 429|лимит запросов исчерпан", RegexOptions.IgnoreCase);
    }

    internal static bool DirectText(string text)
    {
        var value = text.Trim().ToLowerInvariant();
        return value.Length <= 600 && !Regex.IsMatch(value, @"\b(файл\w*|проект\w*|папк\w*|files?|folders?|projects?|readme)\b|[/\\]") && !Regex.IsMatch(value, @"[\r\n\u0085\u2028\u2029]") && ClassifyTurn(value, []) == TaskClass.Simple &&
            (IsGreeting(value) || Regex.IsMatch(value, @"^(переведи|translate|резюмируй|summarize)\s+\S|^(сколько будет |вычисли |calculate )?[0-9][0-9., +×÷*/()−-]*\??$"));
    }

    private void SelectModel(ModelChoice choice)
    {
        if(choice.Provider.Compatible) {selectedAPI=choice.ConnectionID;Save();}
        if(choice.ConnectionID==null && choice.Provider.Compatible && IsGateway(apiBase)) { gatewayModel=choice.Id; Save(); }
        if(choice.Provider.SupportsAccount && choice.Account is bool cli) {
            if(!connections.Rows.Any(row=>row.Id==ConnectionStore.NativeId(choice.Provider,true))) {
                try {connections.Enable(choice.Provider,true,UsesCliAccount(choice.Provider));}
                catch(Exception ex) when(ex is IOException or UnauthorizedAccessException) {status.Text="Проверьте connections.json";}
            }
            var modes=new Dictionary<string,bool>(settings.AccountModes??[]){[choice.Provider.Name]=cli};
            settings=settings with {AccountModes=modes};
            if(Engine==choice.Provider && account.IsChecked!=cli) ChangeProvider();
            Save();
        }
        selectingRoute=true;
        try { provider.SelectedItem = choice.Provider; }
        finally { selectingRoute=false; }
        model.SelectedIndex = -1;
        model.Text = choice.Id;
        effort.SelectedIndex = 0;
    }

    private async Task PickModel()
    {
        if (running is not null) return;
        var scopedId=selectedAPI;
        ModelChoice[] Rows() => AvailableModels().Where(o=>o.Provider==Engine &&
            (!Engine.Compatible || o.ConnectionID==scopedId)).ToArray();
        var choices = Rows();
        var search = new TextBox { PlaceholderText = T("Найти модель", "Find model") };
        var list = new ListBox { ItemsSource = choices, MinHeight = 250, MaxHeight = 420, SelectedIndex = 0 };
        var dialog = Dialog(Engine.Name+" · "+T("Модели", "Models"), 510);
        void Filter()
        {
            list.ItemsSource = choices.Where(option => option.ToString().Contains(search.Text ?? "", StringComparison.OrdinalIgnoreCase)).ToArray();
            list.SelectedIndex = 0;
        }
        var sources=connections.Available.ToArray();
        var scopePicker=new ComboBox { IsVisible=Engine.Compatible,
            ItemsSource=new[]{"Gateway / API"}.Concat(sources.Select(c=>c.Title)).ToArray(),
            SelectedIndex=1+Array.FindIndex(sources,c=>c.Id==scopedId) };
        scopePicker.SelectionChanged+=(_,_)=>{
            scopedId=scopePicker.SelectedIndex>0?sources[scopePicker.SelectedIndex-1].Id:null;
            choices=Rows();search.Text="";Filter();
        };
        search.TextChanged += (_, _) => Filter();
        dialog.Opened += async (_, _) =>
        {
            var loads = new List<Task>();
            if (Engine.Codex && Engine.All.FirstOrDefault(engine => engine.Codex) is { } codex &&
                ConnectionEnabled(codex,true) && codex.Find() is { } executable)
                loads.Add(RefreshCodex(codex, executable));
            await Task.WhenAll(loads);
            if (dialog.IsVisible) { choices = Rows(); Filter(); }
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
            Children = { scopePicker, search, list, Row(Action(T("Выбрать", "Choose"), Choose), Action(T("Закрыть", "Close"), () => dialog.Close())) }
        };
        await dialog.ShowDialog(this);
        focused?.Focus();
    }

    private Task RefreshCodex(Engine engine,string executable) =>
        codexLoad is {IsCompleted:false} ? codexLoad : codexLoad=LoadSubscription(engine,executable);

    private async Task LoadSubscription(Engine engine,string executable)
    {
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
            var catalog = await CodexSessions.Models(executable, timeout.Token);
            codexSignedIn = catalog.SignedIn; codexChecked = true;
            codexCatalog = catalog.Models.Select(model => new ModelChoice(engine, model.Id, model.Name, Efforts: model.Efforts, IsDefault: model.IsDefault)).ToArray();
            if (Engine.Codex && UsesAccount)
            {
                var previous = ModelId;
                model.ItemsSource = new[] { "" }.Concat(codexCatalog.Select(option => option.Id)).ToArray();
                model.Text = CodexModel(previous, true, false, codexCatalog.Select(option => option.Id));
                UpdateThinkingChoices();
            }
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or JsonException or
            InvalidOperationException or System.ComponentModel.Win32Exception) { /* keep the last known state during network failures */ }

    }

    private void RefreshRoutingCatalog()
    {
        var codex = Engine.All.First(engine => engine.Codex);
        if ((automatic.IsChecked == true || Engine.Codex) &&
            ConnectionEnabled(codex,true) && !codexSignedIn && codex.Find() is { } executable)
            _ = RefreshCodex(codex, executable);

        if (automatic.IsChecked == true && modelCatalog.Count == 0)
            _ = RefreshGeminiRoutingCatalog();
    }

    private bool refreshingGemini;

    private async Task RefreshGeminiRoutingCatalog()
    {
        var gemini = Engine.All.First(engine => engine.Gemini);
        if (refreshingGemini || gemini.Find() is null || Credential(gemini) is not { } secret) return;
        refreshingGemini = true;
        var account = UsesCliAccount(gemini);
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(25));
        try
        {
            var request = new AgentRequest(gemini, secret, settings.Folder, "", "", false,
                settings, "", true, new Dictionary<(string, string), string>(), null, account);
            var output = await Agent.Run(request, _ => { }, deadline.Token);
            if (output.Code == 0 && modelCatalog.Count == 0 && UsesCliAccount(gemini) == account && Credential(gemini) == secret)
                foreach (var entry in Agent.ParseGeminiCatalog(output.Stdout))
                    modelCatalog[(entry.Name, entry.Effort)] = entry.Id;
        }
        catch (Exception error) when (error is IOException or InvalidOperationException or OperationCanceledException or System.ComponentModel.Win32Exception) { }
        finally { refreshingGemini = false; }
    }

    private bool refreshingRouter;

    private async Task RefreshOpenRouter()
    {
        if (refreshingRouter) return;
        refreshingRouter = true;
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
            routerCatalog = results.OrderBy(option => option.Id, StringComparer.Ordinal).ToArray();
        }
        catch (Exception error) when (error is HttpRequestException or JsonException or OperationCanceledException or
            InvalidOperationException or KeyNotFoundException or IOException) { }
        finally { refreshingRouter = false; }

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
        var dialog = Dialog(T("Подтверждения Codex", "Codex approvals"), 430);
        var panel = new StackPanel { Margin = new Thickness(18), Spacing = 8 };
        var approvals = new ComboBox {
            ItemsSource = new[] { T("Автопроверка", "Auto review"), T("Вручную в терминале", "Manual in terminal"), T("Без запросов", "Never ask") },
            SelectedIndex = settings.CodexApproval switch { "manual" => 1, "never" => 2, _ => 0 }
        };
        approvals.SelectionChanged += (_, _) => {
            settings = settings with { CodexApproval = approvals.SelectedIndex switch { 1 => "manual", 2 => "never", _ => "automatic" } };
            Save();
        };
        panel.Children.AddRange([approvals,Action(T("Готово", "Done"), () => dialog.Close())]);
        dialog.Content = panel;
        await dialog.ShowDialog(this);
    }

    private Window Dialog(string title, double width) => new()
    {
        Title = title, Width = width, SizeToContent = SizeToContent.Height, CanResize = false,
        RequestedThemeVariant = RequestedThemeVariant, WindowStartupLocation = WindowStartupLocation.CenterOwner
    };

}
