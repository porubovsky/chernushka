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
        engineChoice.ItemsSource = new object[] { T("Авто", "Auto") }.Concat(Engine.All.Where(e=>!e.Router));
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
        if(!image && !engine.Compatible && (!engine.DeepSeek || settings.DeepSeekCli) && engine.Find()==null)return null;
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
            Engine.All.First(e=>e.Compatible),id,row.Title+" · "+id,ConnectionID:row.Id)));
        return Engine.All.Where(e=>!e.Router).SelectMany(engine =>
            (engine.SupportsAccount ? new[]{true,false}:new[]{false})
            .Where(cli=>EnabledForAuto(engine,cli) && (!cli || !engine.Codex || codexSignedIn) && Credential(engine,cli)!=null)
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

    private static readonly string[] EconomyProviderOrder = ["DeepSeek", "Antigravity", "Codex", "Claude Code", "OpenRouter"];

    // Standard public USD per million tokens. See AUTO-ROUTING.md for the tariff sources.
    internal static double? ReferenceCost(string provider, string model, DateTimeOffset? date = null)
    {
        var id = provider == "Antigravity" ? Agent.GeminiFamily(model) : model.ToLowerInvariant();
        (double Input, double Output)? rates = (provider, id) switch
        {
            ("DeepSeek", "deepseek-flash") => (0.30, 1.20),
            ("DeepSeek", "deepseek-v4-pro") => (1.32, 3.96),
            ("Codex", "gpt-5.4-mini") => (0.75, 4.50),
            ("Codex", "gpt-5.4") => (2.50, 15.00),
            ("Claude Code", "haiku" or "claude-haiku-5-5") => (0.10, 0.50),
            ("Claude Code", "sonnet" or "claude-sonnet-5-5") => (2.00, 10.00),
            ("Claude Code", "opus" or "claude-opus-5-5") => (4.00, 20.00),
            ("Antigravity", "gemini-4-neon") => (3.00, 15.00),
            ("Antigravity", "gemini-4-carbon") => (4.00, 20.00),
            ("Antigravity", "gemini-3.8-flash") =>
                (date ?? DateTimeOffset.UtcNow).UtcDateTime.Year < 2027 ? (0.75, 3.75) : (1.50, 7.50),
            _ => null
        };
        return rates is { } value ? (1000 * value.Input + 300 * value.Output) / 1_000_000 : null;
    }

    internal static int RouteTier(TaskClass kind, int quality, bool escalating = false) => escalating ? quality : kind switch
    {
        TaskClass.Working => quality == 1 ? 0 : quality == 0 ? 1 : 2,
        TaskClass.Complex => quality == 0 ? 1 : 0,
        _ => quality
    };

    private double? RoutingPrice(Engine provider, string id) => provider.Router
        ? routerCatalog.FirstOrDefault(item => item.Id == id)?.Price : ReferenceCost(provider.Name, id);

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

    internal static string[] RoutingOrder(bool economy, bool coding) =>
        economy ? EconomyProviderOrder
        : coding ? ["Codex", "Claude Code", "Antigravity", "DeepSeek", "OpenRouter"]
        : ["Antigravity", "Claude Code", "Codex", "DeepSeek", "OpenRouter"];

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

    internal sealed record TurnDecision(RoutingTask? Task, TaskClass Kind, string Reason)
    {
        public bool ResetsContext => Reason == "new_task";
        public bool Escalates => Reason is "reported_failure" or "repeated_test_failure" or "increased_complexity";
        public bool KeepsRoute => Reason is "active_task" or "explanation" or "task_closed" or "retry_same_agent" or "return_to_task";
    }

    private static string RoutingWords(string text)
    {
        var words = Words(text);
        return string.Join(' ', words.Length > 0 && IsRoutingAcknowledgement(words[0]) ? words[1..] : words);
    }

    private static bool IsRoutingAcknowledgement(string word) => word is "ок" or "окей" or "хорошо" or "okay" or "ok";

    private static string TaskContent(string text, string boundary)
    {
        var tokens = Regex.Matches(text, @"[\p{L}\p{N}]+");
        int prefixLength = boundary.Split(' ').Length +
            (IsRoutingAcknowledgement(tokens[0].Value.ToLowerInvariant()) ? 1 : 0);
        var lastPrefixWord = tokens[prefixLength - 1];
        int start = lastPrefixWord.Index + lastPrefixWord.Length;
        while (start < text.Length && (char.IsWhiteSpace(text[start]) || ":,.–—-".Contains(text[start]))) start++;
        return text[start..];
    }

    internal static bool ReturnsToFirstTask(string text)
    {
        var normalized = RoutingWords(text);
        string[] phrases = ["вернись к первой задаче", "вернемся к первой задаче", "вернёмся к первой задаче",
            "return to the first task", "go back to the first task"];
        return phrases.Any(phrase => normalized == phrase || normalized.StartsWith(phrase + " ", StringComparison.Ordinal));
    }

    internal static string? TestFailureSignature(string text)
    {
        var lower = text.ToLowerInvariant();
        if (Regex.IsMatch(lower, @"\b(401|403|429|unauthorized|quota|timeout|rate limit|invalid api key)\b|неверный ключ|таймаут|квота") ||
            !Regex.IsMatch(lower, "упал|провал|failed|failure|assertionerror")) return null;
        var output = Regex.Replace(text, @"\x1B\[[0-9;]*m", "");
        var nodes = Regex.Matches(output, @"^FAILED[ \t]+([^\[\r\n]+?::[^\[\s]+?(?:\[[^\r\n]*?\])?)(?:[ \t]+-[ \t]+|\r?$)",
                RegexOptions.Multiline | RegexOptions.CultureInvariant)
            .Select(match => match.Groups[1].Value).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray();
        if (nodes.Length > 0) return "pytest:" + JsonSerializer.Serialize(nodes);
        var names = Regex.Matches(lower, @"\btest_[a-z0-9_]+\b(?!\.py)").Select(match => match.Value)
            .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray();
        return names.Length == 0 ? null : string.Join(',', names);
    }

    internal static TurnDecision TaskDecision(string text, RoutingTask? existing, IEnumerable<string> previous, RoutingTask? firstTask = null)
    {
        var normalized = RoutingWords(text);
        if (ReturnsToFirstTask(text))
            return firstTask is null ? new(null, TaskClass.Unclear, "task_not_found") :
                new(firstTask with { Active = true }, (TaskClass)firstTask.Kind, "return_to_task");
        string[] boundaries = ["новая задача", "другая задача", "давай про другое", "сменим тему", "new task", "new topic"];
        var boundary = boundaries.FirstOrDefault(StartsWith);
        string[] explanations = ["ничего не понял", "не понял", "не поняла", "объясни проще", "поясни", "почему",
            "а почему", "а если", "переформулируй", "explain again", "explain more simply", "i don t understand", "why", "what if"];
        string[] failures = ["не работает", "решение неверное", "ответ неверный", "ошибка осталась", "снова ошибка",
            "модель мощнее", "возьми модель мощнее", "это неверно", "попробуй сильнее", "still broken", "wrong answer",
            "use a stronger model", "that did not work"];
        string[] closing = ["задача решена", "задача закрыта", "задача выполнена", "task done", "task solved"];

        bool StartsWith(string phrase) => normalized == phrase || normalized.StartsWith(phrase + " ", StringComparison.Ordinal);
        static string Clip(string value) => value[..Math.Min(value.Length, 1500)];
        var anchor = existing is null
            ? previous.LastOrDefault(prompt => ClassifyTask(prompt) is TaskClass.Working or TaskClass.Complex)
            : null;
        var inherited = existing ?? (anchor is null ? null : new RoutingTask(Guid.NewGuid(), (int)ClassifyTask(anchor), Clip(anchor), true));
        bool explanation = explanations.Any(StartsWith) || normalized is "во блин ничего не понял" or "блин ничего не понял";
        string? testFailure = TestFailureSignature(text);
        bool reportedFailure = failures.Any(StartsWith);
        if (boundary is null && inherited is { } task && (task.Active || explanation || reportedFailure || testFailure is not null))
        {
            var raw = ClassifyTask(text, 1);
            var reason = closing.Contains(normalized) ? "task_closed"
                : explanation ? "explanation"
                : testFailure is not null ? (testFailure == task.TestFailure ? "repeated_test_failure" : "retry_same_agent")
                : reportedFailure ? "reported_failure"
                : raw != TaskClass.Unclear && (int)raw > task.Kind ? "increased_complexity"
                : "active_task";
            var kind = reason == "increased_complexity" ? raw : (TaskClass)task.Kind;
            var pendingFailure = reason == "retry_same_agent" ? testFailure : explanation ? task.TestFailure : null;
            return new(task with { Kind = (int)kind, Active = reportedFailure || testFailure is not null ||
                (task.Active && reason != "task_closed"), TestFailure = pendingFailure }, kind, reason);
        }

        var content = boundary is null ? text : TaskContent(text, boundary);
        var classification = boundary is null ? ClassifyTurn(content, previous) : ClassifyTask(content);
        var fresh = boundary is null && inherited is null ? "initial_task" : "new_task";
        bool greeting = IsGreeting(content);
        if (classification == TaskClass.Unclear || (greeting && fresh == "initial_task"))
            return new(null, classification, fresh);
        return new(new RoutingTask(Guid.NewGuid(), (int)classification, Clip(text), !greeting), classification, fresh);
    }

    internal static int MinimumQuality(TurnDecision decision, int? currentQuality) =>
        decision.Escalates ? (currentQuality ?? 0) + 1 : 0;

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

    private static bool NeedsTools(string text) => Regex.IsMatch(text,@"файл|команд|проект|код\b|тест|сборк|папк|\b(file|build|code|test|git|command)s?\b",RegexOptions.IgnoreCase);
    private bool GatewayEligible(string id,string text) =>
        IsGateway(apiBase) && gatewayModels.Contains(id) && GatewayQuality(id)!=null &&
        (gatewayFiles || !NeedsTools(text) && !Regex.IsMatch(text,@"файл|проект|репозитор|папк|код\b|\b(files?|projects?|code|repo|readme|git)\b|[/\\]",RegexOptions.IgnoreCase));

    static int FallbackQuality(string id,string? tier) => tier switch {
        "premium"=>2,"economical"=>0,"standard"=>1,
        _=>Regex.IsMatch(id,"mini|nano|flash|haiku|-lite",RegexOptions.IgnoreCase)?0:
            Regex.IsMatch(id,"-pro|opus|large",RegexOptions.IgnoreCase)?2:1 };
    private int? Quality(ModelChoice choice)
    {
        if(choice.ConnectionID!=null) {
            var c=connections.Available.FirstOrDefault(c=>c.Id==choice.ConnectionID);
            return c==null?null:GatewayQuality(choice.Id)??ModelQuality("Codex",choice.Id)??ModelQuality("Claude Code",choice.Id)??ModelQuality("DeepSeek",choice.Id)??FallbackQuality(choice.Id,c.TierOverride);
        }
        if(choice.Provider.Compatible || choice.Provider.Gemini && gatewayModels.Contains(Agent.GeminiFamily(choice.Id))) return GatewayQuality(choice.Id);
        var label = choice.Provider.Gemini && choice.Label == choice.Id
            ? modelCatalog.FirstOrDefault(entry => entry.Value == choice.Id).Key.Item1 ?? choice.Label
            : choice.Label;
        return ModelQuality(choice.Provider.Name, choice.Id, label);
    }

    private static bool AllowedInAuto(string provider, string id) =>
        !((provider == "Antigravity" || id.StartsWith("gemini-", StringComparison.OrdinalIgnoreCase)) &&
          Agent.GeminiFamily(id).Split('-').Contains("pro")) &&
        (!(provider == "DeepSeek" || id.Contains("deepseek", StringComparison.OrdinalIgnoreCase)) ||
         !id.Contains("pro", StringComparison.OrdinalIgnoreCase));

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

    private static (ModelChoice Option, int Quality, double? Price)[] RankCandidates(
        IEnumerable<(ModelChoice Option, int? Quality, double? Price)> candidates, TaskClass kind, int minimumQuality,
        bool escalating, bool repeatedTests, Engine current)
    {
        return candidates.Where(candidate => AllowedInAuto(candidate.Option.Provider.Name, candidate.Option.Id) && candidate.Quality >= minimumQuality &&
                (kind != TaskClass.Complex || candidate.Quality > 0))
            .OrderByDescending(candidate=>candidate.Option.Account==true)
            .ThenBy(candidate => RouteTier(kind, candidate.Quality!.Value, escalating))
            .ThenBy(candidate => candidate.Price ?? double.PositiveInfinity)
            .ThenBy(candidate => repeatedTests && candidate.Option.Provider.Codex ? 0 : 1)
            .ThenBy(candidate => candidate.Option.Provider == current ? 0 : 1)
            .ThenBy(candidate => $"{candidate.Option.Provider.Name}/{candidate.Option.Id}", StringComparer.Ordinal)
            .Select(candidate => (candidate.Option, candidate.Quality!.Value, candidate.Price))
            .ToArray();
    }

    private readonly Dictionary<Engine, DateTime> quotaUntil = new();
    private bool Cooling(Engine engine) => UsesCliAccount(engine) && quotaUntil.GetValueOrDefault(engine) > DateTime.UtcNow;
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

    private static int AccountTier(TaskClass kind, int level, bool escalating) => escalating ? level : kind switch {
        TaskClass.Complex => 2 - level,
        TaskClass.Working => level == 1 ? 0 : level == 2 ? 1 : 2,
        _ => level
    };

    internal static bool DirectText(string text)
    {
        var value = text.Trim().ToLowerInvariant();
        return value.Length <= 600 && !Regex.IsMatch(value, @"\b(файл\w*|проект\w*|папк\w*|files?|folders?|projects?|readme)\b|[/\\]") && !Regex.IsMatch(value, @"[\r\n\u0085\u2028\u2029]") && ClassifyTurn(value, []) == TaskClass.Simple &&
            (IsGreeting(value) || Regex.IsMatch(value, @"^(переведи|translate|резюмируй|summarize)\s+\S|^(сколько будет |вычисли |calculate )?[0-9][0-9., +×÷*/()−-]*\??$"));
    }

    internal static bool PrefersGemini(string text) => Regex.IsMatch(text, @"\b(UI|UX)\b") || Regex.IsMatch(text.ToLowerInvariant(),
        @"\b(интерфейс\w*|дизайн\w*|вёрстк\w*|верстк\w*|макет\w*|frontend|css|layout|design|ui/ux)\b");

    private ModelChoice? AutomaticModel(TaskClass kind, Guid? routingId, int minimumQuality, bool escalating, bool repeatedTests, bool reserve = false, string text = "")
    {
        var excluded = new Dictionary<string, int>();
        void Exclude(string reason) => excluded[reason] = excluded.GetValueOrDefault(reason) + 1;

        var rejected = new List<object>();
        var candidates = AvailableModels().Where(o => (!o.Provider.Compatible || (o.ConnectionID==null ? GatewayEligible(o.Id,text) :
            connections.Available.Any(row=>row.Id==o.ConnectionID && (row.Protocol!="gateway" || GatewayQuality(o.Id)!=null) &&
              (row.Capabilities.Contains("tools") || !NeedsTools(text))))) && !(o.Account==true && quotaUntil.GetValueOrDefault(o.Provider)>DateTime.UtcNow) && (!reserve || o.Account==true ||
            settings.FallbackProviders is not { Length: > 0 } || settings.FallbackProviders.Contains(o.Provider.Name))).Select(option => option.Provider.Gemini
                ? option with { Id = Agent.ResolveGeminiModel(option.Id, "", modelCatalog) } : option)
            .Select(option =>
            {
                bool codexAccount = option.Provider.Codex && option.Account==true;
                int? quality = codexAccount ? (option.Id.Length == 0 && !codexCatalog.Any(o => SubscriptionQuality(o.Id) != null) ? 1 : SubscriptionQuality(option.Id)) : Quality(option);
                if(!codexAccount && option.Id.Length>0 && !Regex.IsMatch(option.Id,"embedding|-image|-video|-audio|-tts|-realtime",RegexOptions.IgnoreCase))
                    quality??=FallbackQuality(option.Id,null);
                if (option.Provider.Gemini && quality is not null)
                {
                    var variant = modelCatalog.FirstOrDefault(entry => entry.Value == option.Id);
                    if (variant.Key.Item2 is { Length: > 0 } &&
                        option.Id != Agent.ResolveGeminiModel(variant.Key.Item1, quality == 0 ? "low" : "medium", modelCatalog))
                        return (Option: option, Quality: (int?)null, Price: (double?)null);
                }
                var price = quality is null ? null : option.Price ?? RoutingPrice(option.Provider, option.Id);
                if (quality is null)
                    Exclude(codexAccount ? "codex_account_uses_default" : $"{option.Provider.Name}:unclassified");
                if (quality < minimumQuality || (kind == TaskClass.Complex && quality == 0))
                    rejected.Add(new { provider = option.Provider.Name, model = RoutingLog.Model(option.Id),
                        reason = quality < minimumQuality ? "below_escalation_tier" : "economical_excluded_for_complex", referenceUSD = price });
                return (Option: option, Quality: quality, Price: price);
            });
        bool visual = settings.PreferGemini || PrefersGemini(text);
        bool shortText = !escalating && kind == TaskClass.Simple && minimumQuality == 0 && DirectText(text);
        var choices = RankCandidates(candidates, kind, minimumQuality, escalating, repeatedTests, Engine)
            .OrderByDescending(c=>c.Option.Account==true)
            .ThenBy(c => c.Option.Account==true ? AccountTier(kind, c.Quality, escalating) :
                !escalating && (c.Option.Provider.Gemini || c.Option.Provider.Compatible) &&
                GatewayQuality(c.Option.Id)==(kind==TaskClass.Simple ? 0 : kind==TaskClass.Complex ? 2 : 1)
                    ? (c.Option.Provider.Gemini ? 5 : 6) :
                shortText && settings.DirectShortText && c.Option.Provider.DeepSeek && c.Option.Id == "deepseek-flash" ? 9 : 10)
            .ThenBy(c => visual && c.Option.Account==true && c.Option.Provider.Gemini ? 0 : 1)
            .ThenBy(c => c.Option.Account==true && c.Option.Provider.Codex && SubscriptionQuality(c.Option.Id) != null ? 0 : 1)
            .ThenByDescending(c => c.Option.Account==true && c.Option.Provider.Codex && SubscriptionQuality(c.Option.Id) != null
                ? Version.Parse(c.Option.Id.Split('-')[1] + (c.Option.Id.Contains('.') ? "" : ".0")) : null).ToArray();
        var ranked = choices.Select(candidate => new
        {
            connectionID=candidate.Option.Source,reason=ModelQuality(candidate.Option.Provider.Name,candidate.Option.Id)==null ? "unknown-model-fallback":"known-model",
            provider = candidate.Option.Provider.Name, model = RoutingLog.Model(candidate.Option.Id),
            quality = candidate.Quality switch { 0 => "economical", 1 => "standard", _ => "premium" },
            tier = RouteTier(kind, candidate.Quality, escalating), referenceUSD = candidate.Price
        });
        RoutingLog.Write(routingId, "ranking", new { ranked, excluded, rejected,
            unavailableProviders = Engine.All.Where(provider => Credential(provider) is null).Select(provider => provider.Name),
            currentProvider = Engine.Name });
        var winner = choices.FirstOrDefault().Option;
        return shortText && winner is { Provider.DeepSeek: true, Id: "deepseek-flash" } ? winner with { Direct = true } : winner;
    }

    private async Task<bool> ConfirmPaid(ModelChoice target)
    {
        var dialog=Dialog(T("Перейти на платный API?", "Switch to a paid API?"),460);
        dialog.Content=new StackPanel{Margin=new Thickness(18),Spacing=10,Children={
            Heading(target.ToString()),Row(Action(T("Отмена","Cancel"),()=>dialog.Close(false)),
            Action(T("Продолжить","Continue"),()=>dialog.Close(true)))}};
        confirmingEconomyRun=true;
        try {return await dialog.ShowDialog<bool>(this);}
        finally {confirmingEconomyRun=false;}
    }

    private bool confirmingEconomyRun;

    private enum RouteDecision { CurrentRequest, WithContext, KeepCurrent }

    private async Task<RouteDecision?> ConfirmEconomyRun(Engine provider, string modelId, bool upgrade, bool canShare,
                                                         string current, bool restoreTask = false, bool repeatedFailure = false)
    {
        confirmingEconomyRun = true;
        var dialog = Dialog(T("Авто · подбор модели", "Auto · model selection"), 475);
        var start = new Button { Content = restoreTask ? T("Возобновить первую задачу", "Resume first task") :
            canShare ? T("Только запрос", "Current request only") : T("Запустить задачу", "Run task") };
        start.Click += (_, _) => dialog.Close(restoreTask ? RouteDecision.WithContext : RouteDecision.CurrentRequest);
        var cancel = new Button { Content = T("Отмена", "Cancel") };
        cancel.Click += (_, _) => dialog.Close();
        var keep = new Button { Content = T("Остаться на текущей модели", "Keep current model") };
        ToolTip.SetTip(keep, current);
        keep.Click += (_, _) => dialog.Close(RouteDecision.KeepCurrent);
        var actions = new StackPanel { Spacing = 6 };
        actions.Children.AddRange([start, keep, cancel]);
        if (canShare && !restoreTask)
        {
            var share = new Button { Content = T("Запустить с контекстом", "Run with context") };
            share.Click += (_, _) => dialog.Close(RouteDecision.WithContext);
            actions.Children.Insert(1, share);
        }
        var estimate = RoutingPrice(provider, modelId) is { } price
            ? T($"Ориентир за 1 000 входных и 300 выходных токенов: ${price:0.000000}.\n",
                $"Reference for 1,000 input and 300 output tokens: ${price:0.000000}.\n") : "";
        dialog.Content = new StackPanel { Margin = new Thickness(18), Spacing = 9,
            Children = { Heading(provider.Name + " · " + (modelId.Length == 0 ? T("По умолчанию", "Default") : modelId)),
                new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap, Text =
                    (repeatedFailure ? T("Те же тесты упали повторно. Предлагаю более сильную модель.\n\n",
                                         "The same tests failed again. A stronger model is available.\n\n") : "") +
                    (upgrade && !repeatedFailure && !restoreTask ? T("Экономичная модель недоступна. Выбрана модель более высокого класса.\n\n",
                                 "An economy model is unavailable. A higher-tier model was selected.\n\n") : "") + estimate +
                    T("Стоимость задачи неизвестна. За один запуск CLI может обратиться к модели несколько раз.",
                      "The task cost is unknown. The CLI may call the model more than once during a task.") +
                    (canShare ? "\n" + T("Выберите, приложить ли контекст разговора.",
                                          "Choose whether to include conversation context.") : ""),
                }, actions } };
        try { return await dialog.ShowDialog<RouteDecision?>(this); }
        finally { confirmingEconomyRun = false; }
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
        var variants=new Dictionary<ModelChoice,ModelChoice[]>();
        ModelChoice[] Rows()
        {
            variants.Clear();
            var routes=AvailableModels();
            if(!IsGateway(apiBase)) return routes;
            var rows=new List<ModelChoice>();
            foreach(var group in routes.GroupBy(o=>o.ConnectionID==null && (o.Provider.Gemini || o.Provider.Compatible) && gatewayModels.Contains(Agent.GeminiFamily(o.Id))
                ? Agent.GeminiFamily(o.Id) : null))
            {
                if(group.Key==null || !group.Any(o=>o.Provider.Gemini) || !group.Any(o=>o.Provider.Compatible)) { rows.AddRange(group); continue; }
                var row=group.First(o=>o.Provider.Gemini) with {Label=group.Key+" · Antigravity / Gateway"};
                variants[row]=group.ToArray();
                rows.Add(row);
            }
            return rows.ToArray();
        }
        var choices = Rows();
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
            if (Engine.All.FirstOrDefault(engine => engine.Codex) is { } codex &&
                EnabledForAuto(codex,true) && codex.Find() is { } executable)
                loads.Add(RefreshCodex(codex, executable));
            await Task.WhenAll(loads);
            if (dialog.IsVisible) { choices = Rows(); Filter(); }
        };
        void Choose()
        {
            if (list.SelectedItem is not ModelChoice selected) return;
            if(variants.TryGetValue(selected,out var options)) { list.ItemsSource=options; list.SelectedIndex=0; return; }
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
            EnabledForAuto(codex,true) && !codexSignedIn && codex.Find() is { } executable)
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
        var dialog = Dialog(T("Маршрутизация и подтверждения", "Routing and approvals"), 430);
        var panel = new StackPanel { Margin = new Thickness(18), Spacing = 8 };
        var priority = new ComboBox {
            ItemsSource = new[] { T("Авто · сначала подписки", "Auto · subscriptions first"), "Gemini", T("DeepSeek для коротких текстов · платно", "DeepSeek for short text · paid") },
            SelectedIndex = settings.DirectShortText ? 2 : settings.PreferGemini ? 1 : 0
        };
        priority.SelectionChanged += (_, _) => {
            settings = settings with { DirectShortText = priority.SelectedIndex == 2, PreferGemini = priority.SelectedIndex == 1 };
            Save();
        };
        var advanced = new StackPanel { Spacing = 6 };
        advanced.Children.Add(new TextBlock
        {
            Text = T("Сначала подписки, затем платные API. Без отметок доступны все подходящие API. Повтор только до запуска инструментов.",
                "Subscriptions first, then paid APIs. Leave unchecked to allow all eligible APIs. Retry only before tool use."),
            TextWrapping = Avalonia.Media.TextWrapping.Wrap
        });
        var approvals = new ComboBox {
            ItemsSource = new[] { T("Автопроверка", "Auto review"), T("Вручную в терминале", "Manual in terminal"), T("Без запросов", "Never ask") },
            SelectedIndex = settings.CodexApproval switch { "manual" => 1, "never" => 2, _ => 0 }
        };
        approvals.SelectionChanged += (_, _) => {
            settings = settings with { CodexApproval = approvals.SelectedIndex switch { 1 => "manual", 2 => "never", _ => "automatic" } };
            Save();
        };
        advanced.Children.AddRange([Heading(T("Подтверждения Codex", "Codex approvals")), approvals]);
        var retry = new CheckBox { Content = T("Резерв при исчерпании подписки", "Retry on subscription quota"), IsChecked = settings.AutomaticQuotaRetry };
        retry.IsCheckedChanged += (_, _) => { settings = settings with { AutomaticQuotaRetry = retry.IsChecked == true }; Save(); };
        advanced.Children.Add(retry);
        var enabled = (settings.FallbackProviders ?? []).ToHashSet(StringComparer.Ordinal);
        foreach (var engine in Engine.All.Where(e => !e.Router && !e.Compatible))
        {
            var choice = new CheckBox { Content = engine.Name, IsChecked = enabled.Contains(engine.Name) };
            choice.IsCheckedChanged += (_, _) =>
            {
                if (choice.IsChecked == true) enabled.Add(engine.Name);
                else enabled.Remove(engine.Name);
                settings = settings with { FallbackProviders = enabled.Order().ToArray() };
                Save();
            };
            advanced.Children.Add(choice);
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
        advanced.Children.Add(contextToggle);
        panel.Children.AddRange([Heading(T("Приоритет", "Preference")), priority,
            new Expander { Header = T("Дополнительно", "Advanced"), Content = advanced }, Action(T("Готово", "Done"), () => dialog.Close())]);
        dialog.Content = panel;
        await dialog.ShowDialog(this);
    }

    private Window Dialog(string title, double width) => new()
    {
        Title = title, Width = width, SizeToContent = SizeToContent.Height, CanResize = false,
        RequestedThemeVariant = RequestedThemeVariant, WindowStartupLocation = WindowStartupLocation.CenterOwner
    };

}


static class RoutingLog
{
    internal static readonly string PathToLog = Path.Combine(
        Settings.DirectoryPath, "routing.jsonl");
    private const long SizeLimit = 2 * 1024 * 1024;
    private static readonly object gate = new();

    internal static string Model(string? id)
    {
        if (string.IsNullOrEmpty(id)) return "default";
        return id.Length <= 120 && !id.StartsWith("sk-", StringComparison.OrdinalIgnoreCase) &&
            !id.StartsWith("AIza", StringComparison.Ordinal) &&
            Regex.IsMatch(id, @"^[~a-zA-Z0-9][a-zA-Z0-9 ._~:/()\[\]-]*$") ? id : "[redacted]";
    }

    internal static void Write(Guid? id, string kind, object? fields = null, string? file = null)
    {
        if (id is null) return;
        file ??= PathToLog;
        var row = new Dictionary<string, object?>
        {
            ["id"] = id, ["event"] = kind, ["time"] = DateTimeOffset.UtcNow
        };
        if (fields is not null)
            foreach (var property in JsonSerializer.SerializeToElement(fields).EnumerateObject())
                row[property.Name] = property.Value;
        var line = JsonSerializer.Serialize(row) + "\n";
        lock (gate)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(file)!);
                var info = new FileInfo(file);
                if (info.Exists && info.Length + Encoding.UTF8.GetByteCount(line) > SizeLimit)
                    File.Move(file, Path.ChangeExtension(file, "previous.jsonl"), overwrite: true);
                File.AppendAllText(file, line, Encoding.UTF8);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }
}
