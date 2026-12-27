using static L10n;
using System.Globalization;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

record Engine(string Name, string Binary, string Key, string Installer, string[] Models)
{
    public static readonly Engine[] All =
    [
        new("Antigravity", "agy", "GEMINI_API_KEY", "https://antigravity.google/cli/install.cmd",
            ["gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.6-flash"]),
        new("Claude Code", "claude", "ANTHROPIC_API_KEY", "https://claude.ai/install.cmd", ["sonnet", "haiku", "opus"]),
        new("Codex", "codex", "CODEX_API_KEY", "https://chatgpt.com/codex/install.ps1", ["gpt-5.4-mini", "gpt-5.4"]),
        new("DeepSeek", "claude", "DEEPSEEK_API_KEY", "https://claude.ai/install.cmd", ["deepseek-flash", "deepseek-v4-pro"]),
        new("OpenRouter", "claude", "OPENROUTER_API_KEY", "https://claude.ai/install.cmd",
            ["~anthropic/claude-sonnet-latest", "~anthropic/claude-haiku-latest", "~anthropic/claude-opus-latest"]),
#if WORKSPACE_PREVIEW
        new("OpenAI Compatible", "", "CHERNUSHKA_CUSTOM_KEY", "", []),
#endif
    ];
    public bool Gemini => Binary == "agy";
    public bool Codex => Binary == "codex";
    public string AccountCommand => Gemini ? "agy" : Codex ? "codex login" : "claude auth login";
    public bool DeepSeek => Name == "DeepSeek";
    public bool Compatible => Name == "OpenAI Compatible";
    public bool SupportsAccount => !Compatible && !Router && !DeepSeek;
    public bool Router => Name == "OpenRouter";
    public override string ToString() => Compatible ? T("Сторонние API","External APIs") : Name;

    public string? Find()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var path = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator);
        IEnumerable<string> roots = [
            Path.Combine(home, ".local", "bin"),
            Path.Combine(home, ".local", "bin", "agy"),
            Path.Combine(appData, "Programs", "OpenAI", "Codex", "bin")
        ];
        var extensions = new[]{".exe"}.Concat((Environment.GetEnvironmentVariable("PATHEXT")??"").ToLowerInvariant().Split(';'))
            .Concat([".cmd",".bat",".ps1"]).Where(x=>x is ".exe" or ".cmd" or ".bat" or ".ps1").Distinct();
        return roots.Concat(path).Select(p=>p.Trim().Trim('"')).Where(Path.IsPathFullyQualified)
            .SelectMany(p=>extensions.Select(ext=>Path.Combine(p,Binary+ext))).FirstOrDefault(File.Exists);
    }
}

record SavedSession(string Id, string Engine, string Folder, string Title, Guid? ConversationId = null)
{
    public string ProjectKey => ConversationId is { } id ? "conversation/" + id : Engine + "/" + Folder + "/" + Id;
    public override string ToString() => Title;

    internal static SavedSession[] ProjectRows(IEnumerable<SavedSession> sessions, string folder, IEnumerable<string> hidden)
    {
        var hiddenKeys = hidden.ToHashSet(StringComparer.OrdinalIgnoreCase);
        return sessions.Where(item => item.Folder.Equals(folder, StringComparison.OrdinalIgnoreCase) &&
            !hiddenKeys.Contains(item.Id) && !hiddenKeys.Contains(item.ProjectKey))
            .DistinctBy(item => item.ProjectKey).ToArray();
    }

    internal static LocalTurn[] ConversationTurns(IEnumerable<LocalTurn> transcript, SavedSession picked,
        IEnumerable<SavedSession> sessions)
    {
        bool InProject(string folder) => folder.Equals(picked.Folder, StringComparison.OrdinalIgnoreCase);
        var members = sessions.Where(item => InProject(item.Folder) && item.ProjectKey == picked.ProjectKey)
            .Select(item => (item.Engine, item.Id)).ToHashSet();
        return transcript.Where(turn => InProject(turn.Folder) && !turn.IsImage &&
            (picked.ConversationId is { } group && turn.ConversationId is not null
                ? turn.ConversationId == group : members.Contains((turn.Provider, turn.Session)))).ToArray();
    }

}
record RoutingTask(Guid Id, int Kind, string Anchor, bool Active, string? TestFailure = null);
record LocalTurn(string Folder, string Provider, string Model, string Session, string Question, string Answer, string Thinking, bool IsImage = false, string? Status = null, RoutingTask? Task = null, Guid? ConversationId = null, string? ConnectionID=null);

record Settings(bool AllCommands = false, bool AllFolders = false, bool OutsideSandbox = false, string Folder = "", string Theme = "system",
    SavedSession[]? Sessions = null, string Language = "ru", bool UseCliAccount = false, Dictionary<string, string>? PromptTemplates = null, bool IdeLayout = true, string Accent = "blue", bool AllowWeb = false, LocalTurn[]? Transcript = null, int? TimeoutSeconds = null, Dictionary<string, bool>? AccountModes = null, string[]? HiddenSessions = null, LocalTurn[]? RunLog = null, string? GoogleImageModelId = null, string CodexApproval = "automatic", string? GatewayUrl=null, string? GatewayModel=null, bool GatewayRetry=false, int DeepSeekMaxTokens=16384, bool DeepSeekCli=false,string? SelectedAPI=null,string DeepSeekTransport="", Dictionary<string,string>? AccessLevels=null,string[]? ChosenProjects=null,string[]? ExcludedProjects=null)
{
    internal static readonly string DirectoryPath = DataDirectory();
    private static string DataDirectory()
    {
        var root=Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var target=Path.Combine(root,"Chernushka");
        var old=Path.Combine(root,"Chernushka 4 Preview");
        if (!Directory.Exists(target) && Directory.Exists(old)) {
            try { Directory.Move(old,target); } catch(IOException) { if(!Directory.Exists(target)) return old; }
            catch(UnauthorizedAccessException) { return old; }
        }
        return target;
    }
    private static string Config => Path.Combine(DirectoryPath, "settings.json");
    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
    // Absent setting is not the same as an explicit choice. Existing profiles
    // without either key keep the direct API; fresh profiles default to Claude CLI.
    internal static string ResolveDeepSeekTransport(bool legacyPresent,bool legacyValue,bool existingProfile) =>
        legacyPresent ? (legacyValue ? "cli" : "api") : existingProfile ? "api" : "cli";
    public static string? RecoveryNotice { get; private set; }
    private static bool saveBlocked;
    public static Settings Read()
    {
        var settings=ReadFile(Config,out var notice,out saveBlocked);
        RecoveryNotice=notice;
        return settings;
    }
    internal static Settings ReadFile(string path,out string? notice,out bool blocked)
    {
        notice=null;
        blocked=false;
        try
        {
            var text = File.ReadAllText(path);
            var legacyPresent = false;
            try
            {
                using var document = JsonDocument.Parse(text);
                legacyPresent = document.RootElement.ValueKind == JsonValueKind.Object &&
                    document.RootElement.EnumerateObject().Any(property => string.Equals(property.Name, "deepSeekCli", StringComparison.OrdinalIgnoreCase));
            }
            catch (JsonException) { }
            var settings = JsonSerializer.Deserialize<Settings>(text, JsonOptions) ?? throw new JsonException();
            if (string.IsNullOrEmpty(settings.DeepSeekTransport))
                settings = settings with { DeepSeekTransport = ResolveDeepSeekTransport(legacyPresent, settings.DeepSeekCli, existingProfile: true) };
            return settings;
        }
        catch (FileNotFoundException) { return new Settings(DeepSeekTransport: ResolveDeepSeekTransport(false, false, existingProfile: false)); }
        catch (DirectoryNotFoundException) { return new Settings(DeepSeekTransport: ResolveDeepSeekTransport(false, false, existingProfile: false)); }
        catch (JsonException) {
            var backup=path+"."+Guid.NewGuid().ToString("N")+".bak";
            try {
                File.Move(path,backup);
                notice=T("Настройки повреждены. Копия сохранена в ","Damaged settings saved to ")+backup;
                return new();
            } catch(Exception e) when(e is IOException or UnauthorizedAccessException) {}
        }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException) {}
        blocked=true;
        notice=T("Настройки недоступны. Сохранение отключено до перезапуска.","Cannot read settings. Saving disabled until restart.");
        return new();
    }
    public void Save()
    {
        if(saveBlocked) return;
        Directory.CreateDirectory(DirectoryPath);
        var temporary = Config + "." + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllText(temporary, JsonSerializer.Serialize(this, JsonOptions));
            File.Move(temporary, Config, true);
        }
        finally { File.Delete(temporary); }
    }
    public static string? ReadKey(Engine engine)
    {
        var path=Path.Combine(DirectoryPath,"connections","legacy-"+engine.Key+".bin");
        if(File.Exists(path))return Encoding.UTF8.GetString(ProtectedData.Unprotect(File.ReadAllBytes(path),null,DataProtectionScope.CurrentUser));
        return ReadLegacyKey(engine);
    }
    public static string? ReadLegacyKey(Engine engine)
    {
        var file = Path.Combine(DirectoryPath, engine.Key + ".bin");
        return File.Exists(file) ? Encoding.UTF8.GetString(ProtectedData.Unprotect(
            File.ReadAllBytes(file), null, DataProtectionScope.CurrentUser)) : null;
    }
    public static void SaveKey(Engine engine, string key)
    {
        ConnectionStore.Shared.SaveNative(engine,key);
    }
}

record AgentRequest(Engine Engine, string Key, string Folder, string Model, string Effort, bool Plan,
    Settings Access, string Prompt, bool Catalog, IReadOnlyDictionary<(string, string), string> Models, string? SessionId = null, bool Account = false, bool Team = false,string ExternalRoute="off", string AccessLevel="automatic");
record AgentResult(string Answer, string Diagnostics, bool Success, string Usage, string? SessionId, double? Cost, JsonElement ModelUsage);
record ProcessOutput(int Code, string Stdout, string Stderr);

static class Agent
{
    internal static string[] ApprovalOptions(string mode) =>
        ["-c", mode == "never" ? "approval_policy=\"never\"" : "approval_policy=\"on-request\"",
         "-c", mode is "manual" or "never" ? "approvals_reviewer=\"user\"" : "approvals_reviewer=\"auto_review\""];

    // Isolate from user and project Claude settings. Only the explicit empty
    // MCP configuration is loaded; project rules, hooks and env cannot leak in.
    internal static List<string> ClaudeArguments(bool plan,bool allowWeb,string level="automatic") {
        bool full=!plan && level=="full";
        List<string> args=["-p","--verbose","--output-format","stream-json",
            "--setting-sources","","--strict-mcp-config","--mcp-config","{\"mcpServers\":{}}",
            "--permission-mode",plan ? "plan" : level=="ask" ? "default" : "acceptEdits",
            "--disallowedTools","Bash,PowerShell,Monitor"];
        if(full) {
            args[^1]="Monitor";
            args.AddRange(["--allowedTools","Read,Glob,Grep,Write,Edit,MultiEdit,NotebookEdit,Bash,PowerShell,WebFetch,WebSearch"]);
            return args;
        }
        if(level=="ask") args.AddRange(["--settings",JsonSerializer.Serialize(new {permissions=new {ask=new[]{"Write","Edit","MultiEdit","NotebookEdit","WebFetch","WebSearch"}}})]);
        else if(allowWeb) args.AddRange(["--allowedTools","WebFetch,WebSearch"]);
        if(!allowWeb) args[args.IndexOf("--disallowedTools")+1] += ",WebFetch,WebSearch";
        return args;
    }

    internal static void PrepareCli(ProcessStartInfo start)
    {
        var safe = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
            "HOME","USERPROFILE","PATH","PATHEXT","SYSTEMROOT","WINDIR","COMSPEC","APPDATA","LOCALAPPDATA",
            "TEMP","TMP","TMPDIR","LANG","HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","NO_PROXY"
        };
        foreach (var name in start.Environment.Keys.ToArray())
            if (!safe.Contains(name) && !name.StartsWith("LC_",StringComparison.OrdinalIgnoreCase))
                start.Environment.Remove(name);
        string file=start.FileName;
        string ext=Path.GetExtension(file).ToLowerInvariant();
        if (ext is ".cmd" or ".bat")
        {
            // cmd expands metacharacters even in some quoted arguments. Never interpolate user input.
            var words=new[]{file}.Concat(start.ArgumentList).ToArray();
            if (words.Any(v=>v.IndexOfAny(['%','!', '\r','\n'])>=0 || v.Contains('"') && v.IndexOfAny(['&','|','<','>','^'])>=0))
                throw new InvalidOperationException("Unsupported shell argument. Use the native CLI executable.");
            start.ArgumentList.Clear();
            start.FileName=Path.Combine(Environment.SystemDirectory,"cmd.exe");
            start.Arguments="/d /v:off /s /c \"" + string.Join(" ",words.Select(v=>"\"" + v.Replace("\"","\\\"") + "\"")) + "\"";
        }
        else if (ext==".ps1")
        {
            start.FileName=Path.Combine(Environment.SystemDirectory,"WindowsPowerShell","v1.0","powershell.exe");
            foreach(var arg in new[]{file,"-File","-NonInteractive","-NoProfile"}) start.ArgumentList.Insert(0,arg);
        }
    }

    public static async Task<ProcessOutput> Run(AgentRequest r, Action<string> status, CancellationToken token, Action<string>? thought = null, Func<string,Task<bool>>? review = null, Action<string>? toolEvent = null)
    {
        if (r.Engine.Compatible) throw new InvalidOperationException("Chat Completions only");
        string executable = r.Engine.Find() ?? (r.Engine.DeepSeek
            ? throw new InvalidOperationException("Claude Code CLI unavailable")
            : await Install(r.Engine, status, token));
        var environment = new Dictionary<string, string>();
        if (!r.Account) environment[r.Engine.Key] = r.Key;
        if (!r.Account && r.Engine.Codex) environment["OPENAI_API_KEY"] = r.Key;
        if (r.Engine.Router || r.Engine.DeepSeek)
        {
            environment.Clear();
            environment["ANTHROPIC_BASE_URL"] = r.Engine.DeepSeek ? "https://api.deepseek.com/anthropic" : "https://openrouter.ai/api";
            if (r.Engine.DeepSeek)
            {
                foreach (var variable in new[] { "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL" })
                    environment[variable] = string.IsNullOrWhiteSpace(r.Model) ? "deepseek-flash" : r.Model;
            }
            environment["ANTHROPIC_AUTH_TOKEN"] = r.Key;
            environment["ANTHROPIC_API_KEY"] = "";
        }

        List<string> args = [];
        var payload = r.Catalog ? "" : r.Prompt;
        List<string> folders = [];
        if ((r.Engine.Binary=="claude" ? r.AccessLevel=="full" : r.Access.AllFolders) && !r.Plan && !r.Catalog)
        {
            foreach (var drive in DriveInfo.GetDrives().Where(d => d.IsReady && d.DriveType is DriveType.Fixed or DriveType.Removable))
                folders.AddRange(["--add-dir", drive.RootDirectory.FullName]);
        }
        string model = r.Model;
        string effort = r.Effort;
        if (r.Engine.Gemini)
        {
            var options = new Dictionary<string, object> { ["modelProvider"] = r.Account ? "" : "gemini" };
            bool sandbox = r.Catalog || r.Plan || !r.Access.OutsideSandbox;
            if (!sandbox) options["enableTerminalSandbox"] = false;
            if (r.Access.AllCommands && !r.Catalog && !r.Plan)
                options["permissions"] = new { allow = new[] { "command(*)" } };
            args.AddRange(["--settings", JsonSerializer.Serialize(options)]);
            if (r.Catalog)
            {
                status(T("Читаю каталог моделей…", "Reading the model catalog…"));
                args.Add("models");
                return await Child(executable, args, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "", environment, token);
            }
            if (r.SessionId is { } conversation) args.AddRange(["--conversation", conversation]);
            args.AddRange(["--input-format", "stream-json", "--output-format", "stream-json", "--disable-slash-commands",
                sandbox ? "--sandbox" : "--sandbox=false", "--mode", r.Plan ? "plan" : "accept-edits"]);
            model = ResolveGeminiModel(model, effort, r.Models);
            effort = "";
            payload = JsonSerializer.Serialize(new { @event = "user", message = new { content = payload } }) + "\n";
        }
        else if (r.Engine.Codex)
        {
            if(r.Team && r.Account && !r.Catalog) {args.AddRange(CodexTeam.Options);args.AddRange(TeamBridge.Options(r.ExternalRoute));}
            args.AddRange(["exec", "--json", "--skip-git-repo-check", "--sandbox",
                r.Plan ? "read-only" : "workspace-write", "-c", """model_provider="openai" """.TrimEnd(),
                "-c", """shell_environment_policy.exclude=["CODEX_API_KEY","OPENAI_API_KEY"]"""]);
            args.AddRange(["-c", r.Access.AllowWeb ? "web_search=\"live\"" : "web_search=\"disabled\""]);
            args.AddRange(ApprovalOptions(r.Access.CodexApproval));
        }
        else
        {
            args.AddRange(ClaudeArguments(r.Plan, r.Access.AllowWeb,r.AccessLevel));
            if (review != null) {
                args.AddRange(["--input-format","stream-json","--permission-prompt-tool","stdio"]);
                payload = JsonSerializer.Serialize(new { type="user", message=new { role="user", content=payload } }) + "\n";
            }
            if (r.SessionId is { } claudeSession) args.AddRange(["--resume", claudeSession]);
        }

        args.AddRange(folders);
        if (model.Length > 0) args.AddRange(["--model", model]);
        if (effort.Length > 0)
            args.AddRange(r.Engine.Codex ? ["-c", $"model_reasoning_effort=\"{effort}\""] : ["--effort", effort]);
        if (r.Engine.Codex)
        {
            if (r.SessionId is { } thread) args.AddRange(["resume", thread]);
            args.Add("-");
        }
        status(T($"Работает {r.Engine.Name}…", $"Running {r.Engine.Name}…"));
        string? previous = null;
        return await Child(executable, args, r.Folder, payload, environment, token, line =>
        {
            if (thought is not null)
                foreach (string value in ReportedThinking(line))
                    thought(r.Key.Length == 0 ? value : value.Replace(r.Key, "[•••]"));
            if (DescribeProgress(r.Engine, line) is not { } phase || phase == previous) return;
            previous = phase;
            if (IsToolEvent(line)) toolEvent?.Invoke(phase); else status(phase);
        }, r.Engine.Binary=="claude" && review != null ? line => PermissionReply(line,r.Plan,r.Access.AllowWeb,r.Folder,r.Key,review) : null);
    }

    internal static async Task<string?> PermissionReply(string line,bool plan,bool web,string folder,string key,Func<string,Task<bool>> review)
    {
        if (!line.Contains("control_request")) return null;
        try {
            using var doc=JsonDocument.Parse(line);
            var obj=doc.RootElement;
            if (Text(obj,"type")!="control_request" || !obj.TryGetProperty("request",out var req) || req.ValueKind!=JsonValueKind.Object) return null;
            var id=Text(obj,"request_id");
            var tool=Text(req,"tool_name");
            bool allowed=tool is "Read" or "Glob" or "Grep" or "LS" ||
                web && tool is ("WebFetch" or "WebSearch") || !plan && tool is ("Write" or "Edit" or "MultiEdit" or "NotebookEdit");
            object answer=new {behavior="deny",message="Permission denied"};
            if (allowed && Text(req,"subtype")=="can_use_tool" && req.TryGetProperty("input",out var data) && data.ValueKind==JsonValueKind.Object) {
                var detail=tool+" · "+folder+"\n\n"+data.GetRawText();
                if (await review(key.Length==0?detail:detail.Replace(key,"[•••]"))) answer=new {behavior="allow",updatedInput=data};
            }
            return JsonSerializer.Serialize(new {type="control_response",response=new {subtype="success",request_id=id,response=answer}});
        } catch(JsonException) { return null; }
    }

    internal static bool IsToolEvent(string line)
    {
        try {
            using var doc=JsonDocument.Parse(line);
            var row=doc.RootElement;
            if(row.ValueKind!=JsonValueKind.Object)return false;
            if(row.TryGetProperty("step_update",out var step))return Text(step,"tool_name").Length>0;
            if(row.TryGetProperty("item",out var item))return Text(item,"type") is "file_change" or "command_execution" or "mcp_tool_call" or "collab_tool_call" or "web_search";
            return row.TryGetProperty("message",out var msg) && msg.ValueKind==JsonValueKind.Object &&
                msg.TryGetProperty("content",out var parts) && parts.ValueKind==JsonValueKind.Array &&
                parts.EnumerateArray().Any(part=>Text(part,"type")=="tool_use");
        } catch(JsonException) { return false; }
    }

    internal static IReadOnlyList<string> ReportedThinking(string line)
    {
        if (!line.TrimStart().StartsWith('{')) return [];
        try {
            using var doc=JsonDocument.Parse(line);
            var row=doc.RootElement;
            if(row.ValueKind!=JsonValueKind.Object)return [];
            foreach(var field in new[]{"item","step_update","message"})
                if(row.TryGetProperty(field,out var part) && part.ValueKind==JsonValueKind.Object &&
                    Summary(part) is {Length:>0} child)return [child];
            if(Summary(row) is {Length:>0} summary)return [summary];
        } catch(JsonException) {}
        return [];

        static string Summary(JsonElement obj) => Text(obj,"thought_summary") is {Length:>0} value ? value : Text(obj,"reasoning_summary");
    }

    internal const string KnownFlashId = "gemini-3.8-flash-low";
    private static readonly Dictionary<(string, string), string> KnownGeminiModels =
        new() { [("Gemini 3.8 Flash", "low")] = KnownFlashId };
    internal static readonly string[] GeminiEffortOrder = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];

    internal static string GeminiFamily(string model)
    {
        var name = model.ToLowerInvariant().Split('·', 2)[0].Trim().Replace(' ', '-');
        return System.Text.RegularExpressions.Regex.Replace(name, @"-?\(?(?:none|minimal|low|medium|high|xhigh|max|extra)\)?$", "");
    }

    internal static bool RetiredGeminiModel(string id, string label = "") =>
        GeminiFamily(id) == "gemini-4-argon" || GeminiFamily(label) == "gemini-4-argon";

    private static KeyValuePair<(string, string), string>[] GeminiVariants(string model,
        IReadOnlyDictionary<(string, string), string> catalog)
    {
        var entries = catalog.Count == 0 ? KnownGeminiModels : catalog;
        var exact = entries.Where(entry => entry.Key.Item2.Length > 0 &&
            entry.Value.Equals(model, StringComparison.OrdinalIgnoreCase)).ToArray();
        if (exact.Length > 0) return exact;
        return entries.Where(entry => entry.Key.Item1.Equals(model, StringComparison.OrdinalIgnoreCase) ||
            entry.Key.Item1.Replace(' ', '-').Equals(model, StringComparison.OrdinalIgnoreCase)).ToArray();
    }

    internal static string[] GeminiEfforts(string model, IReadOnlyDictionary<(string, string), string> catalog)
    {
        var variants = GeminiVariants(model, catalog);
        return GeminiEffortOrder.Where(level => variants.Any(entry => entry.Key.Item2 == level)).ToArray();
    }

    internal static string ResolveGeminiModel(string model, string effort, IReadOnlyDictionary<(string, string), string> catalog)
    {
        var variants = GeminiVariants(model, catalog);
        return variants.FirstOrDefault(entry => entry.Key.Item2 == effort).Value ??
            variants.FirstOrDefault(entry => entry.Key.Item2 == "low").Value ??
            variants.FirstOrDefault().Value ?? model;
    }

    internal static IEnumerable<(string Id, string Name, string Effort)> ParseGeminiCatalog(string output)
    {
        foreach (var line in output.Split('\n'))
        {
            var columns = line.Trim().Split('\t', 2);
            var label = System.Text.RegularExpressions.Regex.Replace(columns[^1].Trim(), @"^[-*•]\s+", "");
            if (RetiredGeminiModel(columns[0].Trim(), label)) continue;
            var match = System.Text.RegularExpressions.Regex.Match(label, @"^(.+)\s+\((None|Minimal|Low|Medium|High|XHigh|Max)\)$",
                System.Text.RegularExpressions.RegexOptions.IgnoreCase);
            if (match.Success)
                yield return (columns.Length == 2 ? columns[0].Trim() : label,
                    match.Groups[1].Value.TrimEnd(), match.Groups[2].Value.ToLowerInvariant());
            else if (label.StartsWith("Gemini ", StringComparison.OrdinalIgnoreCase) ||
                     label.StartsWith("gemini-", StringComparison.OrdinalIgnoreCase) ||
                     label.StartsWith("Claude ", StringComparison.OrdinalIgnoreCase))
                yield return (columns.Length == 2 ? columns[0].Trim() : label, label, "");
        }
    }

    internal static async Task<string> Install(Engine engine, Action<string> status, CancellationToken token)
    {
        var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var extension = engine.Codex ? ".ps1" : ".cmd";
        var temporary = Directory.CreateTempSubdirectory("porubot-");
        var filename = "install" + extension;
        try
        {
            status(T($"Загружаю официальный установщик {engine.Binary}…", $"Downloading the official {engine.Binary} installer…"));
            var download = await Child(Path.Combine(system, "curl.exe"),
                ["-fsSL", "--proto", "=https", "--proto-redir", "=https", engine.Installer, "-o", filename],
                temporary.FullName, "", [], token);
            token.ThrowIfCancellationRequested();
            if (download.Code != 0) throw new InvalidOperationException(download.Stderr);
            using (var reader = File.OpenText(Path.Combine(temporary.FullName, filename)))
            {
                var prefix = new char[512];
                var count = await reader.ReadAsync(prefix.AsMemory(), token);
                if (count == 0 || new string(prefix, 0, count).TrimStart().StartsWith('<'))
                    throw new InvalidOperationException(T(
                        "Сайт вернул веб-страницу вместо установщика. Для Claude Code можно использовать официальный пакет WinGet: winget install Anthropic.ClaudeCode",
                        "The download returned a web page instead of the installer. For Claude Code, use the official WinGet package: winget install Anthropic.ClaudeCode"));
            }
            status(T($"Устанавливаю {engine.Binary}…", $"Installing {engine.Binary}…"));
            var install = engine.Codex
                ? await Child(Path.Combine(system, "WindowsPowerShell", "v1.0", "powershell.exe"),
                    ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", filename],
                    temporary.FullName, "", new() { ["CODEX_NON_INTERACTIVE"] = "1" }, token)
                : await Child(Path.Combine(system, "cmd.exe"), ["/d", "/c", filename],
                    temporary.FullName, "", [], token);
            token.ThrowIfCancellationRequested();
            if (install.Code != 0)
            {
                var details = install.Stderr + "\n" + install.Stdout;
                if (details.Contains("App unavailable in region", StringComparison.OrdinalIgnoreCase) ||
                    details.Contains("<!DOCTYPE html", StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException(T(
                        "Установщик Claude Code получил страницу ограничения доступа. Попробуйте официальный пакет WinGet: winget install Anthropic.ClaudeCode",
                        "The Claude Code installer received an access restriction page. Try the official WinGet package: winget install Anthropic.ClaudeCode"));
                throw new InvalidOperationException(details);
            }
            return engine.Find() ?? throw new InvalidOperationException(T("CLI не найден после установки.", "CLI not found after installation."));
        }
        finally { try { temporary.Delete(true); } catch (IOException) { } }
    }

    internal static async Task<ProcessOutput> Child(string executable, IEnumerable<string> args, string folder,
        string input, Dictionary<string, string> environment, CancellationToken token, Action<string>? onLine = null, Func<string,Task<string?>>? respond = null)
    {
        var start = new ProcessStartInfo(executable)
        {
            WorkingDirectory = folder, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (var arg in args) start.ArgumentList.Add(arg);
        PrepareCli(start);
        foreach (var item in environment) start.Environment[item.Key] = item.Value;
        token.ThrowIfCancellationRequested();
        using var process = Process.Start(start) ?? throw new InvalidOperationException(T("Не удалось запустить CLI.", "Could not start the CLI."));
        using var stop = token.Register(() =>
        {
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        });
        var stdout = onLine is null ? process.StandardOutput.ReadToEndAsync() : Task.Run(async () =>
        {
            var output = new StringBuilder();
            while (await process.StandardOutput.ReadLineAsync() is { } line)
            {
                if (respond != null && !token.IsCancellationRequested && await respond(line) is string reply) {
                    try { await process.StandardInput.WriteLineAsync(reply); } catch(IOException) {}
                    continue;
                }
                if (respond != null && line.TrimStart().StartsWith('{')) {
                    try {
                        using var doc=JsonDocument.Parse(line);
                        if (Text(doc.RootElement,"type")=="result") process.StandardInput.Close();
                    } catch(JsonException) {} catch(IOException) {}
                }
                output.AppendLine(line);
                onLine(line);
            }
            return output.ToString();
        });
        var stderr = process.StandardError.ReadToEndAsync();
        try { if (input.Length > 0) await process.StandardInput.WriteAsync(input.AsMemory(), token); }
        catch (IOException) { }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        finally { if (respond == null) try { process.StandardInput.Close(); } catch (IOException) { } }
        await process.WaitForExitAsync();
        return new(process.ExitCode, await stdout, await stderr);
    }

    static string Text(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
        ? value.GetString() ?? "" : "";

    internal static string? DescribeProgress(Engine engine, string line)
    {
        if (!line.TrimStart().StartsWith('{')) return null;
        try
        {
            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            if (engine.Gemini)
            {
                if (Text(root, "event") == "init") return T("Сессия запущена…", "Session started…");
                if (Text(root, "event") != "step_update" || !root.TryGetProperty("step_update", out var step)) return null;
                var tool = Text(step, "tool_name");
                var type = Text(step, "step_type");
                return Activity(tool.Length > 0 ? tool : type);
            }
            if (engine.Codex)
            {
                var type = Text(root, "type");
                if (type == "turn.started") return T("Изучаю задачу…", "Reviewing the task…");
                if (type is "item.started" or "item.completed" && root.TryGetProperty("item", out var item)) {
                    if(Text(item,"server")=="chernushka_team")return (Text(item,"tool")=="consult_claude"?"Claude":"Gemini")+(type=="item.started"?" · …":Text(item,"status")=="failed"?" · ошибка":" · вызов завершён");
                    if(Text(item,"type")=="collab_tool_call")
                        return CodexTeam.Progress(Text(item,"tool"),type=="item.completed",Text(item,"status"));
                    if(type=="item.started")return Activity(Text(item, "type"));
                }
                return null;
            }
            if (Text(root, "type") == "system" && Text(root, "subtype") == "init") return T("Сессия запущена…", "Session started…");
            if (Text(root, "type") != "assistant" || !root.TryGetProperty("message", out var message)
                || !message.TryGetProperty("content", out var content) || content.ValueKind != JsonValueKind.Array) return null;
            foreach (var block in content.EnumerateArray())
            {
                var type = Text(block, "type");
                if (type == "tool_use" && Activity(Text(block, "name")) is { } phase) return phase;

            }
        }
        catch (JsonException) { }
        return null;
    }

    private static string? Activity(string value) => value.ToLowerInvariant() switch
    {
        "read" or "view_file" or "view_file_outline" or "list_dir" or "glob" or "grep" or "grep_search" or "find_by_name"
            => T("Читаю файлы…", "Reading files…"),
        "edit" or "write" or "multiedit" or "file_change" or "write_to_file" or "replace_file_content" or
            "multi_replace_file_content" => T("Обновляю файлы…", "Updating files…"),
        "bash" or "powershell" or "run_command" or "command_execution" or "command_status" => T("Выполняю команду…", "Running a command…"),
        "websearch" or "web_search" or "search_web" or "webfetch" or "read_url_content" => T("Ищу информацию…", "Searching…"),
        "mcp_tool_call" or "call_mcp_tool" or "tool_call" => T("Использую инструмент…", "Using a tool…"),
        "reasoning" or "thinking" or "planner_response" => T("Анализирую задачу…", "Analyzing the task…"),
        "agent_message" or "agent_response" or "text" => T("Готовлю ответ…", "Preparing the answer…"),
        _ => null
    };

    private static readonly HttpClient PricingClient = new() { Timeout = TimeSpan.FromSeconds(5) };

    public static async Task<double?> EstimateRouter(JsonElement usage, CancellationToken token)
    {
        if (usage.ValueKind != JsonValueKind.Object) return null;
        var models = usage.EnumerateObject().ToArray();
        if (models.Length == 0 || models.Any(model => !model.Name.Contains('/') || model.Name.Contains('~'))) return null;
        try
        {
            using var response = await PricingClient.GetAsync("https://openrouter.ai/api/v1/models", token);
            response.EnsureSuccessStatusCode();
            using var catalog = JsonDocument.Parse(await response.Content.ReadAsStringAsync(token));
            var entries = catalog.RootElement.GetProperty("data").EnumerateArray().ToArray();
            double total = 0;
            foreach (var model in models)
            {
                var entry = entries.FirstOrDefault(entry => Text(entry, "id") == model.Name);
                if (entry.ValueKind == JsonValueKind.Undefined || !entry.TryGetProperty("pricing", out var pricing)) return null;
                foreach (var (field, category) in new[] { ("inputTokens", "prompt"), ("outputTokens", "completion"),
                    ("cacheReadInputTokens", "input_cache_read"), ("cacheCreationInputTokens", "input_cache_write") })
                {
                    if (!model.Value.TryGetProperty(field, out var value) || !value.TryGetInt64(out var count) || count < 0) return null;
                    if (count == 0) continue;
                    if (!double.TryParse(Text(pricing, category), NumberStyles.Float, CultureInfo.InvariantCulture, out var rate)
                        || !double.IsFinite(rate) || rate < 0) return null;
                    total += count * rate;
                }
            }
            return total;
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or JsonException
            or InvalidOperationException or KeyNotFoundException) { return null; }
    }

    public static AgentResult Parse(Engine engine, ProcessOutput output, string key)
    {
        var answer = "";
        var notes = new List<string>();
        var usage = "";
        var success = false;
        string? session = null;
        double? cost = null;
        JsonElement modelUsage = default;
        string Redact(string value) => key.Length == 0 ? value : value.Replace(key, T("[ключ скрыт]", "[key redacted]"));
        var stderr = Redact(output.Stderr).Trim();
        if (stderr.Length > 0) notes.Add(stderr);
        foreach (var line in Redact(output.Stdout).Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            if (!line.TrimStart().StartsWith('{')) { notes.Add(line.Trim()); continue; }
            try
            {
                using var document = JsonDocument.Parse(line);
                var row = document.RootElement;
                var type = Text(row, "type");
                var result = row;
                if (engine.Gemini)
                {
                    if (Text(row, "conversation_id") is { Length: > 0 } eventId) session = eventId;
                    if (Text(row, "event") != "result" || !row.TryGetProperty("result", out result)) continue;
                    if (Text(result, "conversation_id") is { Length: > 0 } resultId) session = resultId;
                    answer = Text(result, "response");
                    success = Text(result, "status") == "SUCCESS";
                }
                else if (engine.Codex)
                {
                    if (type == "thread.started" && Text(row, "thread_id") is { Length: > 0 } threadId) session = threadId;
                    if (type == "item.completed" && row.TryGetProperty("item", out var item) &&
                        Text(item, "type") == "agent_message") answer = Text(item, "text");
                    if (type == "turn.completed") success = true;
                    else if (type is "turn.failed" or "error")
                    {
                        var error = row.TryGetProperty("error", out var failure) ? Text(failure, "message") : Text(row, "message");
                        if (error.Length > 0) notes.Add(error);
                        if (type == "turn.failed") success = false;
                    }
                }
                else
                {
                    if (Text(row, "session_id") is { Length: > 0 } claudeSession) session = claudeSession;
                    if (type == "assistant" && row.TryGetProperty("message", out var chat) &&
                        chat.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
                    {
                        var partial = string.Join("\n", content.EnumerateArray()
                            .Where(block => Text(block, "type") == "text").Select(block => Text(block, "text")));
                        if (partial.Length > 0) answer = partial;
                    }
                    if (type != "result") continue;
                    var final = Text(row, "result");
                    if (final.Length > 0) answer = final;
                    success = row.TryGetProperty("is_error", out var isError) && isError.ValueKind == JsonValueKind.False;
                    if (engine.Router && row.TryGetProperty("modelUsage", out var breakdown)) modelUsage = breakdown.Clone();
                    if (engine.SupportsAccount && row.TryGetProperty("total_cost_usd", out var amount)
                        && amount.ValueKind == JsonValueKind.Number && amount.TryGetDouble(out double reported)) cost = reported;
                    if (row.TryGetProperty("errors", out var errors) && errors.ValueKind == JsonValueKind.Array)
                        notes.AddRange(errors.EnumerateArray().Select(value => value.ToString()));
                }
                var message = Text(result, "error");
                if (message.Length > 0) notes.Add(message);
                if (!result.TryGetProperty("usage", out var counts) || counts.ValueKind != JsonValueKind.Object) continue;
                string Count(params string[] names)
                {
                    foreach (var name in names)
                        if (counts.TryGetProperty(name, out var value) && value.TryGetInt64(out long number)) return number.ToString("N0");
                    return "—";
                }
                usage = (L10n.IsEnglish ? $"Input {Count("input_tokens")}    Output {Count("output_tokens")}    Thinking {Count("thinking_tokens")}    Cache {Count("cache_read_tokens", "cached_input_tokens", "cache_read_input_tokens")}"
                    : $"Вход {Count("input_tokens")}    Выход {Count("output_tokens")}    Thinking {Count("thinking_tokens")}    Кэш {Count("cache_read_tokens", "cached_input_tokens", "cache_read_input_tokens")}");
            }
            catch (JsonException) { notes.Add(line.Trim()); }
        }
        if(engine.Gemini && output.Code!=0 && string.IsNullOrWhiteSpace(answer)) {
            if(notes.Any(n=>n.Contains("user location is not supported",StringComparison.OrdinalIgnoreCase)))
                answer=T("Gemini API недоступен в текущем регионе.", "Gemini API is unavailable in this region.");
            else if(notes.Any(n=>n.Contains("is not found for API version",StringComparison.OrdinalIgnoreCase)))
                answer=T("Модель из списка Antigravity недоступна в Gemini API. Выберите другую модель.", "This Antigravity model is unavailable in the Gemini API. Choose another model.");
        }
        return new(answer, string.Join("\n\n", notes.Distinct()), success && output.Code == 0, usage, Guid.TryParse(session, out _) ? session : null, cost, modelUsage);
    }
}
