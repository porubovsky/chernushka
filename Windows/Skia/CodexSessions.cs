using System.Diagnostics;
using System.Text.Json;

static class CodexSessions
{
    private static async Task<TResult> Connect<TResult>(string executable, CancellationToken token,
        Func<Func<string, object, Task<JsonElement>>, Task<TResult>> operation)
    {
        var start = new ProcessStartInfo(executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            WorkingDirectory = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)
        };
        start.ArgumentList.Add("app-server");
        start.ArgumentList.Add("-c");
        start.ArgumentList.Add("model_provider=\"openai\"");
        Agent.PrepareCli(start);
        using var process = Process.Start(start) ?? throw new IOException("Could not launch Codex CLI.");
        var stderr = process.StandardError.ReadToEndAsync(token);
        int requestId = 0;
        async Task Send(object message)
        {
            await process.StandardInput.WriteLineAsync(JsonSerializer.Serialize(message).AsMemory(), token);
            await process.StandardInput.FlushAsync(token);
        }
        async Task<JsonElement> Call(string method, object parameters)
        {
            var id = ++requestId;
            await Send(new { id, method, @params = parameters });
            while (await process.StandardOutput.ReadLineAsync(token) is { } line)
            {
                using var json = JsonDocument.Parse(line);
                if (!json.RootElement.TryGetProperty("id", out var replyId) ||
                    replyId.ValueKind != JsonValueKind.Number || replyId.GetInt32() != id) continue;
                if (json.RootElement.TryGetProperty("result", out var result)) return result.Clone();
                throw new IOException("Codex could not read its local conversations.");
            }
            throw new IOException("Codex CLI closed before returning its local conversations.");
        }

        try
        {
            await Call("initialize", new { clientInfo = new { name = "porubot_agent", title = "Chernushka", version = "3.0.1" } });
            await Send(new { method = "initialized" });
            return await operation(Call);
        }
        finally
        {
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
            catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception) { }
            try { await stderr; }
            catch (Exception error) when (error is IOException or OperationCanceledException) { }
        }
    }

    public static Task<IReadOnlyList<SavedSession>> List(string executable, string provider, CancellationToken token) =>
        Connect<IReadOnlyList<SavedSession>>(executable, token, async call =>
        {
            var sessions = new List<SavedSession>();
            var ids = new HashSet<Guid>();
            var cursors = new HashSet<string>();
            string? cursor = null;
            do
            {
                var page = await call("thread/list", new
                {
                    cursor, limit = 50, sortKey = "updated_at", modelProviders = Array.Empty<string>(),
                    sourceKinds = new[] { "cli", "vscode", "exec", "appServer", "unknown" }
                });
                foreach (var row in page.GetProperty("data").EnumerateArray())
                {
                    var id = Text(row, "id");
                    var folder = Text(row, "cwd");
                    if (!Guid.TryParse(id, out var uuid) || !ids.Add(uuid) || !Path.IsPathFullyQualified(folder)) continue;
                    var title = Text(row, "name");
                    if (string.IsNullOrWhiteSpace(title)) title = Text(row, "preview");
                    title = title.Split('\n', 2)[0].Trim();
                    if (title.Length > 120) title = title[..120];
                    if (title.Length == 0) title = id;
                    sessions.Add(new SavedSession(id, provider, folder, title));
                }
                cursor = Text(page, "nextCursor");
                if (cursor.Length == 0) return sessions;
            } while (cursors.Add(cursor));
            throw new IOException("Codex returned a duplicate history cursor.");
        });

    internal static Task<(bool SignedIn, (string Id, string Name, string[] Efforts, bool IsDefault)[] Models)> Models(string executable, CancellationToken token) =>
        Connect(executable, token, async call =>
        {
            var account = await call("account/read", new { refreshToken = false });
            bool signedIn = account.TryGetProperty("account", out var info) &&
                Text(info, "type") is "chatgpt" or "chatgptAuthTokens";
            if (!signedIn) return (SignedIn: false, Models: Array.Empty<(string Id, string Name, string[] Efforts, bool IsDefault)>());
            var result = await call("model/list", new { includeHidden = false, limit = 100 });
            var models = ArrayOf(result, "data").Select(model =>
            {
                var id = Text(model, "model");
                if (id.Length == 0) id = Text(model, "id");
                var name = Text(model, "displayName");
                var efforts = ArrayOf(model, "supportedReasoningEfforts").Select(level => Text(level, "reasoningEffort"))
                    .Where(level => level.Length > 0).Distinct().ToArray();
                bool isDefault = model.TryGetProperty("isDefault", out var flag) && flag.ValueKind == JsonValueKind.True;
                return (Id: id, Name: name.Length == 0 ? id : name, Efforts: efforts, IsDefault: isDefault);
            }).Where(model => model.Id.Length > 0).ToArray();
            return (SignedIn: true, Models: models);
        });

    internal static Task<ServiceReport> Report(string executable,CancellationToken token) =>
        Connect<ServiceReport>(executable,token,async call=>{
            var account=await call("account/read",new {refreshToken=false});
            if(!account.TryGetProperty("account",out var info) || Text(info,"type") is not ("chatgpt" or "chatgptAuthTokens"))
                return new ServiceReport(L10n.T("Нет входа через ChatGPT","ChatGPT not signed in"),[],[],AllowCache:false);
            var models=new List<string>();
            string[] limits=[];
            try {
                var seen=new HashSet<string>();
                string? cursor=null;
                do {
                    var page=await call("model/list",new {includeHidden=false,limit=100,cursor});
                    foreach(var m in ArrayOf(page,"data")) {
                        var id=Text(m,"model");
                        if(id.Length==0) id=Text(m,"id");
                        if(id.Length>0) models.Add(id);
                    }
                    cursor=Text(page,"nextCursor");
                } while(cursor.Length>0 && seen.Add(cursor));
            } catch(IOException) {models.Clear();}
            try {limits=ServiceReport.Quotas(await call("account/rateLimits/read",new {}));}
            catch(IOException) {}
            return new ServiceReport(L10n.T("Вход выполнен","Signed in")+" · ChatGPT",models.Distinct().ToArray(),limits);
        });

    internal static string[] VisiblePrompts(string raw)
    {
        const string start="<send_user_message_question_reply>", end="</send_user_message_question_reply>";
        if (!raw.Contains(start)) return raw.Length==0 ? [] : [raw];
        var result=new List<string>();
        var buffer=new System.Text.StringBuilder();
        bool inside=false, fenced=false;
        void Flush() {
            var text=buffer.ToString().Trim('\r','\n');
            if(!string.IsNullOrWhiteSpace(text)) result.Add(text);
            buffer.Clear();
        }
        foreach(var line in raw.Split('\n')) {
            if(!inside && line.TrimStart().StartsWith("```",StringComparison.Ordinal)) fenced=!fenced;
            int pos=0;
            while(!fenced) {
                var tag=inside?end:start;
                int index=line.IndexOf(tag,pos,StringComparison.Ordinal);
                if(index<0)break;
                buffer.Append(line,pos,index-pos);
                pos=index+tag.Length;
                if(!inside)Flush();
                else {
                    try {
                        using var data=JsonDocument.Parse(buffer.ToString());
                        if(data.RootElement.ValueKind==JsonValueKind.Array)
                            foreach(var row in data.RootElement.EnumerateArray()) {
                                var answer=Text(row,"answer");
                                var question=Text(row,"question");
                                if(answer.Length>0)result.Add(question.Length==0?answer:question+"\n\n"+answer);
                            }
                    } catch(JsonException) {}
                    buffer.Clear();
                }
                inside=!inside;
            }
            buffer.Append(line,pos,line.Length-pos).Append('\n');
        }
        if(!inside)Flush();
        return result.ToArray();
    }

    internal static Task<LocalTurn[]> Transcript(string executable, string provider, string folder, string id, CancellationToken token) =>
        Connect<LocalTurn[]>(executable, token, async call =>
        {
            var result = await call("thread/read", new { threadId = id, includeTurns = true });
            if (!result.TryGetProperty("thread", out var thread)) return [];
            return ArrayOf(thread, "turns").TakeLast(20).SelectMany(turn =>
            {
                var items = ArrayOf(turn, "items").ToArray();
                var questions = items.Where(item => Text(item, "type") == "userMessage")
                    .SelectMany(item => ArrayOf(item, "content")).Select(content => Text(content, "text")).SelectMany(VisiblePrompts).ToArray();
                var messages = items.Where(item => Text(item,"type")=="agentMessage").ToArray();
                var final = messages.Where(item=>Text(item,"phase")=="final_answer").ToArray();
                var answer = string.Join("\n\n",(final.Length>0?final:messages).Select(item=>Text(item,"text")));
                var thinking = string.Join("\n", items.Where(item => Text(item, "type") == "reasoning")
                    .SelectMany(item => ArrayOf(item, "summary")).Where(item => item.ValueKind == JsonValueKind.String)
                    .Select(item => item.GetString()));
                return questions.SkipLast(1).Select(q=>new LocalTurn(folder,provider,"",id,q,"",""))
                    .Append(new LocalTurn(folder,provider,"",id,questions.LastOrDefault()??"",answer,thinking));
            }).Where(turn => turn.Question.Length + turn.Answer.Length + turn.Thinking.Length > 0).ToArray();
        });

    private static IEnumerable<JsonElement> ArrayOf(JsonElement value, string name) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var array) &&
        array.ValueKind == JsonValueKind.Array ? array.EnumerateArray() : [];

    private static string Text(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() ?? "" : "";
}
