using Avalonia;
using Avalonia.Controls;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

sealed partial class WorkspaceWindow
{
    private static async Task CheckNativeTools()
    {
        var root = Directory.CreateTempSubdirectory("cher-native-").FullName;
        try {
            const string structured="""<send_user_message_question_reply>[{"questionItemId":"internal","question":"Продолжить?","answer":"Да"}]</send_user_message_question_reply>""";
            if(!CodexSessions.VisiblePrompts("До\n"+structured+"\n"+structured+"\nПосле").SequenceEqual(new[]{"До","Продолжить?\n\nДа","Продолжить?\n\nДа","После"}) ||
               CodexSessions.VisiblePrompts("<send_user_message_question_reply>\n[broken").Length!=0)
                throw new Exception("Codex structured question history");
            if(!CodexSessions.VisiblePrompts("До"+structured+structured+"После").SequenceEqual(new[]{"До","Продолжить?\n\nДа","Продолжить?\n\nДа","После"}))
                throw new Exception("adjacent structured replies");
            var parsedLinks=Links("[wiki](https://example.com/a_(b)) **HTTPS://example.com/test** `https://example.com/hidden`").ToArray();
            if(parsedLinks.Length!=2 || parsedLinks[0].Url.AbsolutePath!="/a_(b)" || parsedLinks[1].Url.AbsolutePath!="/test")
                throw new Exception("link formatting");
            Console.WriteLine("PASS Codex adjacent replies, Markdown links and inline code");
            var crew=CodexTeam.From(["gpt-6.3-astra","gpt-6.2-sol","gpt-5.6-luna","gpt-6-luna","fake-luna"]);
            if(crew?.Luna!="gpt-6-luna" || CodexTeam.From(["gpt-6.3-astra"])!=null ||
                !crew.Request("test",true).Contains("Plan: inspect only") || !crew.Request("test",false).EndsWith("test") ||
                CodexTeam.Progress("spawn_agent",true,"completed")==null)throw new Exception("Codex team");
            Console.WriteLine("PASS Codex team catalog, plan, build and native progress");
            if(TeamBridge.Options("off").Length>0 || TeamBridge.Model(["gemini-helium","claude-opus-5"],false)!="gemini-helium")throw new Exception("external team");
            Console.WriteLine("PASS external team routes and model isolation");
            int reviews = 0;
            var tools = new DeepSeekTools(root, true, _ => { reviews++; return Task.FromResult(true); });
            var plan = new DeepSeekTools(root, false, _ => throw new Exception("plan requested an edit"));
            var group=Guid.NewGuid();
            var dir=Directory.CreateDirectory(Path.Combine(root,"projects","demo"));
            var raw=new object[]{
                new {cwd=root,sessionId=group,message=new {role="user",content="Hello"}},
                new {cwd=root,sessionId=group,message=new {role="assistant",content=new[]{new {type="thinking",text="private"},new {type="text",text="World"}}}}};
            File.WriteAllLines(Path.Combine(dir.FullName,group+".jsonl"),raw.Select(x=>System.Text.Json.JsonSerializer.Serialize(x)));
            if(ClaudeTranscript.Read(root,group.ToString(),root).Single().Answer!="World" || ClaudeTranscript.Read("other",group.ToString(),root).Length!=0)
                throw new Exception("Claude local transcript");
            string Event(string type,string text,string phase="")=>System.Text.Json.JsonSerializer.Serialize(new{type="event_msg",payload=new{type="item_completed",item=new{type,phase,content=new[]{new {type="Text",text}}}}});
            var metadata=System.Text.Json.JsonSerializer.Serialize(new{type="session_meta",payload=new{cwd=root,id=group}});
            File.WriteAllLines(Path.Combine(root,"rollout-demo-"+group+".jsonl"),new[]{metadata, Event("UserMessage","Hello"),
                new string('x',5*1024*1024), Event("AgentMessage","step","commentary"), Event("AgentMessage","ok","final_answer")});
            if(RolloutHistory.Read(root,group.ToString(),CancellationToken.None,root).Single().Answer!="ok" ||
               RolloutHistory.Read("other",group.ToString(),CancellationToken.None,root).Length>0)throw new Exception("rollout");
            Console.WriteLine("PASS oversized rollout, final answer, workspace scope");
            var neon=new LocalTurn(root,"OpenAI Compatible","gemini-4-neon","","Запомни код 931","Принято","private",ConversationId:group,ConnectionID:"A");
            var prior=ConversationMessages([neon],group,root,"A");
            if(prior.Count!=2 || ConversationMessages([neon],Guid.NewGuid(),root,"A").Count!=0 ||
               ConversationMessages([neon],group,root,"B").Count!=0 || ConversationMessages([neon],group,root+"2","A").Count!=0)
                throw new Exception("Neon conversation isolation");
            var tariff = new TokenRates(2,0.5,4);
            if(tariff.Estimate(1000,0,300)!=0.0032 || tariff.Estimate(12,8,5)!=0.000048 || tariff.Estimate(0,0,0)!=null)throw new Exception("tariff");
            if(FallbackQuality("unknown",null)!=1 || FallbackQuality("test-mini","premium")!=2)throw new Exception("tier");
            if(ConnectionStore.Presets().Length!=14)throw new Exception("presets");
            if(Environment.GetEnvironmentVariable("CHERNUSHKA_LOOPBACK") is string endpoint && endpoint.StartsWith("http://127.0.0.1:")) {
                File.WriteAllText(Path.Combine(root,"test.txt"),"on-disk-745");
                var req=new AgentRequest(Engine.All.First(e=>e.Compatible),"fixture-only",root,"gemini-4-neon","",true,new Settings(),"Код?",false,new Dictionary<(string,string),string>());
                foreach(var transport in new[]{"openai","anthropic"}) {
                    var c=new Connection("A","custom","fixture",transport,endpoint,"key",[req.Model],"manual",["tools","json","reasoning"],null,true,768);
                    string summary="";
                    var reply=transport=="openai" ? await Chat(endpoint,req,CancellationToken.None,plan,c,prior,line=>summary=line)
                        : await DirectDeepSeek(req,CancellationToken.None,plan,_=>{},c,prior);
                    if(transport=="openai" && summary!="Summary ***")throw new Exception("summary masking");
                    if(reply.Answer!="931 · on-disk-745 · ***")throw new Exception("HTTP context");
                    foreach (var (id,kind) in new[]{("401","auth"),("403","auth"),("429","quota"),("504","timeout"),("invalid","protocol"),("partial","partial")}) {
                        var probe=req with { Model="fixture-"+id };
                        try {
                            var result=transport=="openai" ? await Chat(endpoint,probe,CancellationToken.None,null,c,prior)
                                : await DirectDeepSeek(probe,CancellationToken.None,null,_=>{},c,prior);
                            if(kind!="partial" || result.Success || result.Answer!="partial") throw new Exception("HTTP fixture "+id);
                        } catch(GatewayException error) when(error.Code==kind) {}
                    }
                    Console.WriteLine("PASS HTTP "+transport+" Neon memory and tools");
                }
            }
            var a = Path.Combine(root, "alpha.txt");
            var b = Path.Combine(root, "beta.txt");
            File.WriteAllText(a,"before");
            static Task<string> Call(DeepSeekTools session, string name, string path, string old = "", string next = "") =>
                session.Perform(name, System.Text.Json.JsonSerializer.SerializeToElement(new { path, old_text = old, new_text = next }), CancellationToken.None);
            foreach (var path in new[] {"../other", "/etc/passwd", ".env", ".git/config", "C:/file", "file:stream"}) {
                try { await Call(tools,"read_file",path); throw new Exception("path accepted"); } catch (IOException) {}
            }
            if (plan.Schema().Any(t => t.GetProperty("name").GetString() is "edit_file" or "run_tests" or "run_command")) throw new Exception("plan tools");
            try { await Call(plan,"edit_file","beta.txt","","beta"); throw new Exception("plan edit"); } catch (IOException) {}
            await Call(tools,"read_file","alpha.txt");
            await Call(tools,"edit_file","alpha.txt","before","after");
            await Call(tools,"edit_file","beta.txt","","beta");
            if (reviews != 0 || File.Exists(b)) throw new Exception("premature write");
            await tools.Flush(CancellationToken.None);
            if (reviews != 1 || File.ReadAllText(a)!="after" || File.ReadAllText(b)!="beta") throw new Exception("batch");
            await Call(tools,"edit_file","alpha.txt","after","agent");
            File.WriteAllText(a,"external");
            try { await tools.Flush(CancellationToken.None); throw new Exception("missed conflict"); } catch (IOException) {}
            if (File.ReadAllText(a)!="external") throw new Exception("lost edit");
            var denied = new DeepSeekTools(root,true,_ => Task.FromResult(false));
            await Call(denied,"edit_file","no.txt","","x");
            try { await denied.Flush(CancellationToken.None); throw new Exception("ignored refusal"); } catch (OperationCanceledException) {}
            if (File.Exists(Path.Combine(root,"no.txt"))) throw new Exception("denied write");
            var prefix = new string('ю',30000);
            var big = Path.Combine(root,"large.txt");
            File.WriteAllText(big,prefix+"tail");
            var first = await Call(tools,"read_file","large.txt");
            var last = await tools.Perform("read_file",System.Text.Json.JsonSerializer.SerializeToElement(new { path="large.txt", offset=49152 }),CancellationToken.None);
            if (!first.EndsWith("[next_offset=24576]") || !last.EndsWith("tail")) throw new Exception("UTF-8 paging");
            var writer = new DeepSeekTools(root,true,_ => Task.FromResult(true));
            await Call(writer,"read_file","large.txt");
            await Call(writer,"edit_file","large.txt","tail","done");
            await writer.Flush(CancellationToken.None);
            if (File.ReadAllText(big)!=prefix+"done") throw new Exception("large edit");
            var command = System.Text.Json.JsonSerializer.SerializeToElement(new { program="git", arguments=new[]{"--version"} });
            try { await plan.Perform("run_command",command,CancellationToken.None); throw new Exception("plan command"); } catch (IOException) {}
            try { await denied.Perform("run_command",command,CancellationToken.None); throw new Exception("ignored refusal"); } catch (OperationCanceledException) {}
        } finally { Directory.Delete(root,true); }
    }

    private static void CheckRoutingJourney()
    {
        Task.Run(CheckNativeTools).GetAwaiter().GetResult();
        var shim=new System.Diagnostics.ProcessStartInfo("codex.cmd");
        shim.Environment["GITHUB_TOKEN"]="fixture";
        shim.ArgumentList.Add("app-server");
        Agent.PrepareCli(shim);
        Check(shim.FileName.EndsWith("cmd.exe") && !shim.Environment.ContainsKey("GITHUB_TOKEN") && shim.Arguments.Contains("app-server"),"shim + environment");
        var claudeArgs=Agent.ClaudeArguments(false,false);
        Check(claudeArgs.Contains("--setting-sources") && claudeArgs[claudeArgs.IndexOf("--setting-sources")+1]=="" &&
            claudeArgs.Contains("--strict-mcp-config") && claudeArgs.Contains("--mcp-config") &&
            claudeArgs[claudeArgs.IndexOf("--mcp-config")+1]=="{\"mcpServers\":{}}","Claude CLI isolation");
        Check(Settings.ResolveDeepSeekTransport(false,false,false)=="cli" &&
            Settings.ResolveDeepSeekTransport(false,false,true)=="api" &&
            Settings.ResolveDeepSeekTransport(true,false,false)=="api" &&
            Settings.ResolveDeepSeekTransport(true,true,true)=="cli","DeepSeek transport migration");
        foreach(var engine in Engine.All.Where(e=>e.SupportsAccount)) {
            var cli=new ModelChoice(engine,"same","same",Account:true);
            var api=cli with {Account=false};
            var mixed=RankCandidates([(api,0,0.00001),(cli,1,null)],TaskClass.Simple,0,false,false,engine);
            Check(mixed.Length==2 && mixed[0].Option==cli,"subscription before cheap API");
            var complex=RankCandidates([(api,2,0.001),(cli,0,null)],TaskClass.Complex,0,false,false,engine);
            Check(complex.Length==1 && complex[0].Option==api,"exclude underpowered subscription");
            Check(cli.Route!=api.Route && cli.ToString()!=api.ToString(),"independent account and API routes");
            Check(ConnectionStore.AuthMode(engine,cli.Source)==true && ConnectionStore.AuthMode(engine,api.Source)==false,"restore auth mode");
            Check(ConnectionStore.AuthMode(engine,null)==null,"legacy auth mode");
        }
        using(var usage=System.Text.Json.JsonDocument.Parse("""{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":35,"windowDurationMins":300},"secondary":{"usedPercent":100,"windowDurationMins":10080}}},"rateLimits":{"primary":{"usedPercent":1}}}""")) {
            var quotas=ServiceReport.Quotas(usage.RootElement);
            Check(quotas.Length==2 && quotas[0].Contains("65%") && quotas[1].Contains("0%"),"account quotas");
        }
        using(var missing=System.Text.Json.JsonDocument.Parse("""{"rateLimits":{"primary":{"usedPercent":-1}}}"""))
            Check(ServiceReport.Quotas(missing.RootElement).Length==0,"unknown quota is not zero");
        var authError=GatewayException.Http(401);
        Check(authError.Code=="auth" && GatewayException.Http(429).Code=="quota","HTTP errors");
        static void Check(bool condition, string step)
        {
            if (!condition) throw new InvalidOperationException($"Windows Auto routing journey: {step}");
        }

        (string Provider, string Model)[] catalog =
        [
            ("Antigravity", "gemini-4-carbon-medium"), ("Antigravity", "gemini-4-argon-medium"),
            ("Antigravity", "gemini-4-hydrogen-medium"), ("Antigravity", "gemini-4-neon-medium"),
            ("Antigravity", "gemini-3.8-flash-low"), ("DeepSeek", "deepseek-flash"), ("Codex", "")
        ];
        var candidates = catalog.Select(entry =>
        {
            var provider = Engine.All.Single(engine => engine.Name == entry.Provider);
            return (new ModelChoice(provider, entry.Model, entry.Model),
                provider.Codex && entry.Model.Length == 0 ? 1 : ModelQuality(entry.Provider, entry.Model),
                ReferenceCost(entry.Provider, entry.Model));
        }).ToArray();
        var deepSeek = Engine.All.Single(engine => engine.DeepSeek);
        Check(!AllowedInAuto("DeepSeek", "deepseek-v4-pro") &&
              !AllowedInAuto("OpenRouter", "deepseek/deepseek-v4-pro") &&
              AllowedInAuto("DeepSeek", "deepseek-flash") && !AllowedInAuto("Antigravity", "gemini-pro") && AllowedInAuto("Antigravity", "gemini-4-hydrogen"), "manual Pro only");
        string[] families = ["gpt-6-luna", "gpt-6.2-sol", "gpt-6.3-astra"];
        foreach (var (kind, id) in new[] { TaskClass.Simple, TaskClass.Working, TaskClass.Complex }.Zip(families))
        {
            var best = families.MinBy(model => AccountTier(kind, SubscriptionQuality(model)!.Value, false));
            Check(best == id && CodexModel(id, true, true, families) == id, "subscription " + id);
        }
        Check(SubscriptionQuality("other-sol") == null && CodexModel(families[2], true, true, []) == "", "absent model");
        const string region="User location is not supported for the API use.";
        Check(QuotaBeforeTools(new(3,"",region),true),"Gateway regional error");
        Check(!QuotaBeforeTools(new(3,"{\"step_update\":{}}",region),true),"No Gateway retry after tool");
        Check(IsGateway("https://script.google.com/macros/s/test-123/exec") && !IsGateway("https://script.google.com.bad.example/macros/s/test/exec"),"Gateway origin");
        Check(!AllowedInAuto("Antigravity","gemini-3.1-pro-high"),"Gemini Pro manual only");
        Check(GatewayQuality("gemini-3.8-flash-lite")==null && GatewayQuality("gemini-3.8-flash-low")==0 &&
            GatewayQuality("gemini-4-hydrogen")==1 && GatewayQuality("gemini-4-neon-medium")==2 &&
            GatewayQuality("gemini-3.8-pro")==null && GatewayQuality("gemini-3.8-flash-tts")==null,"gateway tiers");
        foreach (var writable in new[] { false, true })
        {
            var projectTools = new DeepSeekTools(Path.GetTempPath(), writable, _ => Task.FromResult(false));
            var names = projectTools.GatewaySchema().Select(item => item.GetProperty("name").GetString()).ToHashSet();
            Check(names.SetEquals(writable ? new[] {"list_files","read_file","edit_file","git_status","run_tests","run_command"}
                : new[] {"list_files","read_file"}), "Gateway permissions");
        }
        var quotaError = "{\"type\":\"turn.failed\",\"error\":{\"message\":\"usage_limit_reached\"}}";
        Check(QuotaBeforeTools(new(1, quotaError, "")), "subscription quota");
        Check(!QuotaBeforeTools(new(1, "{\"type\":\"item.started\",\"item\":{\"type\":\"command_execution\"}}\n" + quotaError, "")), "quota after tool");
        Check(!QuotaBeforeTools(new(1, "", "HTTP 401")), "auth error must not retry");
        using var intents = System.Text.Json.JsonDocument.Parse(File.ReadAllText("tests/routing-intent.json"));
        foreach (var item in intents.RootElement.EnumerateArray())
        {
            var text = item.GetProperty("text").GetString()!;
            Check(DirectText(text) == item.GetProperty("direct").GetBoolean() &&
                PrefersGemini(text) == item.GetProperty("visual").GetBoolean(), text);
        }
        Check(Agent.ApprovalOptions("automatic").Last().Contains("auto_review") &&
            Agent.ApprovalOptions("manual").Last().Contains("user") &&
            Agent.ApprovalOptions("never")[1].Contains("never"), "Codex approval options");
        foreach (var (id, tier) in new[] { ("gemini-3.8-flash-low",0), ("gemini-4-hydrogen-medium",1), ("gemini-4-neon-medium",2) })
            Check(ModelQuality("Antigravity", id) == tier, id);
        using var journey = System.Text.Json.JsonDocument.Parse(File.ReadAllText("tests/routing-journey.json"));
        RoutingTask? state = null, first = null;
        int step = 0;
        foreach (var item in journey.RootElement.EnumerateArray())
        {
            var decision = TaskDecision(item.GetProperty("prompt").GetString()!, state, [], first);
            Check(decision.Reason == item.GetProperty("reason").GetString() &&
                decision.Kind.ToString().ToLowerInvariant() == item.GetProperty("kind").GetString(),
                $"step {++step}: {decision.Reason}, {decision.Kind}");
            if (decision.ResetsContext) Check(decision.Task?.Id != state?.Id, "new task ID");
            if (decision.Reason == "return_to_task") Check(decision.Task?.Id == first?.Id, "first task ID");
            state = decision.Task;
            if (first is null || first.Id == state?.Id) first = state;
        }
        const string anchor = "Ограничь запросы до пяти в минуту на клиента. Проверь точную границу окна и независимость ключей.";
        var start = TaskDecision(anchor, null, []);
        var initial = RankCandidates(candidates, start.Kind, MinimumQuality(start, null), false, false, deepSeek).First();
        Check(start.Kind == TaskClass.Simple && initial.Option.Provider.DeepSeek && initial.Option.Id == "deepseek-flash",
            "simple task should start with DeepSeek Flash");

        const string boundary = "tests/test_limit.py::TestLimits::test_window[случай - 1 [x]]";
        const string independent = "tests/test_limit.py::TestLimits::test_keys[user/2]";
        const string report = "FAILED " + boundary + " - AssertionError\r\nFAILED " + independent + " - AssertionError\r\n2 failed in 0.1s";
        const string reversed = "\u001b[31mFAILED\u001b[0m " + independent + " - AssertionError\r\nFAILED " + boundary + " - AssertionError\r\n2 failed in 0.1s";
        var firstFailure = TaskDecision(report, start.Task, [anchor]);
        var explanation = TaskDecision("Поясни, почему граница полуоткрытая", firstFailure.Task, [anchor]);
        var changedParameter = TaskDecision(report.Replace("случай - 1", "случай - 2", StringComparison.Ordinal), explanation.Task, [anchor]);
        var quota = TaskDecision("429 quota exceeded while test_window failed", explanation.Task, [anchor]);
        var passed = TaskDecision("2 passed in 0.1s", explanation.Task, [anchor]);
        Check(firstFailure.KeepsRoute && explanation.KeepsRoute && explanation.Task?.Id == start.Task?.Id,
            "first test failure and follow-up should keep the active route");
        Check(changedParameter.KeepsRoute && !changedParameter.Escalates, "a different parameter is a different failure");
        Check(!quota.Escalates && !TaskDecision(report, passed.Task, [anchor]).Escalates,
            "a quota error must not escalate and a successful run must break the failure streak");

        var repeated = TaskDecision(reversed, explanation.Task, [anchor]);
        Check(repeated.Reason == "repeated_test_failure" && repeated.Escalates, "matching pytest reports should escalate");
        var standard = RankCandidates(candidates, repeated.Kind, MinimumQuality(repeated, initial.Quality),
            repeated.Escalates, true, initial.Option.Provider).First();
        Check(standard.Option.Provider.Codex && standard.Option.Id == "" &&
            CodexModel("gpt-5.4", true, true, ["gpt-5.4"]) == "" &&
            RouteChanged(initial.Option.Provider.Name, initial.Option.Id, standard.Option.Provider.Name, standard.Option.Id),
            "Codex account default should win at the next tier and require confirmation");
        var handoff = HandoffPrompt("Продолжай", [("Старая реплика", "Старый ответ"), ("Граница", "Проверена"),
            ("Ключи", "Проверены")], repeated.Task?.Anchor);
        Check(handoff.Contains(anchor) && handoff.Contains("Граница") && handoff.Contains("Ключи") &&
            !handoff.Contains("Старая реплика") && handoff.EndsWith("Current request:\nПродолжай") &&
            NativeSession("first-session", false, initial.Option.Id, standard.Option.Id) is null,
            "switching providers should send only the task and two recent turns, without the prior session ID");

        var failure = TaskDecision("Решение неверное", repeated.Task, [anchor]);
        var premium = RankCandidates(candidates, failure.Kind, MinimumQuality(failure, standard.Quality),
            failure.Escalates, false, standard.Option.Provider).First();
        Check(premium.Option.Id == "gemini-4-neon-medium" && RankCandidates(candidates, failure.Kind,
            MinimumQuality(failure, premium.Quality), true, false, premium.Option.Provider).Length == 0,
            "Neon should beat Carbon and escalation should stop at the highest tier");
        var separate = TaskDecision("Ок, новая задача: переведи hello\r\nИсправь файл", failure.Task, [anchor]);
        var restored = TaskDecision("Вернись к первой задаче: проверь границу окна", separate.Task, [anchor], failure.Task);
        Check(separate.ResetsContext && separate.Kind == TaskClass.Working && separate.Task?.Id != start.Task?.Id,
            "a new multiline task should retain its working classification");
        Check(restored.KeepsRoute && restored.Task?.Id == start.Task?.Id && restored.Task?.Anchor == anchor &&
            NativeSession("neon-session", true, premium.Option.Id, premium.Option.Id) == "neon-session",
            "returning to the first task should restore its ID, anchor and compatible session");
    }

    internal async Task CaptureVisualCheck(string directory)
    {
        if (!PrefersEconomy("Привет, как дела?", false) || PrefersEconomy("Исправь ошибку запуска", false))
            throw new InvalidOperationException("The routing examples selected the wrong complexity level.");

        if (RoutingOrder(economy: true, coding: false)[0] != "DeepSeek" ||
            RoutingOrder(economy: false, coding: true)[0] != "Codex" ||
            RoutingOrder(economy: false, coding: false)[1] != "Claude Code")
            throw new InvalidOperationException("Auto routing did not distinguish task types.");

        using (var fixtures = System.Text.Json.JsonDocument.Parse(File.ReadAllText("tests/auto-routing.json")))
        foreach (var fixture in fixtures.RootElement.EnumerateArray())
        {
            var actual = ClassifyTask(fixture.GetProperty("prompt").GetString() ?? "",
                fixture.GetProperty("historyBytes").GetInt32());
            if (!actual.ToString().Equals(fixture.GetProperty("classification").GetString(), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("An economy-routing fixture did not match.");
            if (fixture.TryGetProperty("greeting", out var greeting) &&
                IsGreeting(fixture.GetProperty("prompt").GetString() ?? "") != greeting.GetBoolean())
                throw new InvalidOperationException("A greeting fixture did not match.");
        }
        const string flash = "Gemini 3.8 Flash";
        var geminiCatalog = Agent.ParseGeminiCatalog("flash-low\tGemini 3.8 Flash (Low)\nflash-high\tGemini 3.8 Flash (High)\nGemini Test (XHigh)")
            .ToDictionary(entry => (entry.Name, entry.Effort), entry => entry.Id);
        if (!Agent.GeminiEfforts(flash, geminiCatalog).SequenceEqual(new[] { "low", "high" }) ||
            Agent.ResolveGeminiModel(flash, "high", geminiCatalog) != "flash-high" ||
            Agent.ResolveGeminiModel(flash, "xhigh", geminiCatalog) != "flash-low" ||
            Agent.ResolveGeminiModel("flash-high", "low", geminiCatalog) != "flash-high" ||
            Agent.ResolveGeminiModel(flash, "", new Dictionary<(string, string), string>()) != Agent.KnownFlashId ||
            Agent.ResolveGeminiModel("Gemini Test", "xhigh", geminiCatalog) != "Gemini Test (XHigh)")
            throw new InvalidOperationException("Antigravity model variants selected an unsupported level.");
        var catalogClaude = Agent.ParseGeminiCatalog("custom-sonnet\tClaude Sonnet 5.5 (thinking)").Single();
        if (ModelQuality("Antigravity", "gemini-4-neon-xhigh") != 2 ||
            ModelQuality("Antigravity", "Gemini 4 Carbon (Medium)") != 2 ||
            ModelQuality("Antigravity", "opaque-id", "Gemini 4 Hydrogen · high") != 1 ||
            ModelQuality("Antigravity", "gemini-4-argon-low") is not null ||
            Agent.ParseGeminiCatalog("opaque-argon\tGemini 4 Argon (Medium)").Any() ||
            ModelQuality("Antigravity", "Gemini 3.7 Flash (High)") != 0 ||
            ModelQuality("Antigravity", "gemini-4-neon-image") is not null ||
            ModelQuality("Antigravity", catalogClaude.Id, catalogClaude.Name) != 1 ||
            ModelQuality("Claude Code", "claude-haiku-4-5-20251001") != 0 ||
            ModelQuality("Claude Code", "sonnet") != 1 ||
            ModelQuality("OpenRouter", "anthropic/claude-opus-4.8") != 2 ||
            ModelQuality("Claude Code", "claude-fable-5-2") != 2)
            throw new InvalidOperationException("Gemini and Claude families did not receive the expected routing levels.");

        if (!(ReferenceCost("Claude Code", "haiku") < ReferenceCost("DeepSeek", "deepseek-flash")) ||
            !(ReferenceCost("DeepSeek", "deepseek-flash") < ReferenceCost("Antigravity", "gemini-3.8-flash")) ||
            !(ReferenceCost("DeepSeek", "deepseek-v4-pro") < ReferenceCost("Codex", "gpt-5.4")) ||
            RouteTier(TaskClass.Working, 1) >= RouteTier(TaskClass.Working, 0) ||
            RouteTier(TaskClass.Complex, 1) != RouteTier(TaskClass.Complex, 2) ||
            RouteTier(TaskClass.Complex, 1, escalating: true) >= RouteTier(TaskClass.Complex, 2, escalating: true) ||
            ReferenceCost("Antigravity", "gemini-4-neon-xhigh") != 0.0075 ||
            ReferenceCost("Antigravity", "Gemini 4 Carbon (High)") != 0.01 ||
            ClassifyTurn("Продолжай!", ["Проверь безопасность авторизации", "Продолжай"]) != TaskClass.Complex ||
            ClassifyTurn("Переведи слово security", ["Проверь безопасность авторизации"]) != TaskClass.Simple)
            throw new InvalidOperationException("Cost-aware model selection or follow-up classification is incorrect.");
        if (CodexModel("gpt-5.4", true, true, ["gpt-5.4"]) != "" ||
            CodexModel("gpt-5.4", true, false, ["gpt-6-sol"]) != "" ||
            CodexModel("gpt-5.4", false, true, []) != "gpt-5.4" ||
            RouteChanged("DeepSeek", "deepseek-flash", "DeepSeek", "deepseek-flash") ||
            !RouteChanged("DeepSeek", "deepseek-flash", "DeepSeek", "deepseek-v4-pro") ||
            !RouteChanged("DeepSeek", "deepseek-flash", "Codex", ""))
            throw new InvalidOperationException("Codex authentication or model-switch confirmation was incorrect.");
        if (NativeSession("session", true, "gemini-flash-low", "gemini-flash-low") != "session" ||
            NativeSession("session", true, "gemini-flash-low", "gemini-flash-high") is not null ||
            NativeSession("session", false, "shared-model", "shared-model") is not null)
            throw new InvalidOperationException("The native session was reused for an incompatible model or provider.");
        var exchanges = Enumerable.Range(1, 6).Select(index => ($"Question {index}", $"Answer {index}"));
        var handoff = HandoffPrompt("New request", exchanges);
        if (handoff.Contains("Question 1") || !handoff.Contains("User: Question 2") ||
            !handoff.Contains("Assistant: Answer 6") || !handoff.EndsWith("Current request:\nNew request") ||
            HandoffPrompt("New request", []) != "New request")
            throw new InvalidOperationException("Handoff did not send the latest conversation excerpt.");

        var puzzle = TaskDecision("Докажи решение задачи о монетах", null, []);
        var confused = TaskDecision("Во блин, ничего не понял", puzzle.Task, []);
        var failedTask = TaskDecision("Решение неверное", puzzle.Task, []);
        var closed = TaskDecision("Задача решена", puzzle.Task, []);
        var reopened = TaskDecision("Решение неверное", closed.Task, []);
        var freshTask = TaskDecision("Новая задача: переведи слово security", puzzle.Task, []);
        var oldChat = TaskDecision("А почему?", null, ["Проверь безопасность авторизации"]);
        var scopedHandoff = HandoffPrompt("Решение неверное", exchanges, "Original problem");
        if (!confused.KeepsRoute || confused.Kind != TaskClass.Complex || confused.Reason != "explanation" ||
            confused.Task?.Id != puzzle.Task?.Id || !failedTask.Escalates || MinimumQuality(failedTask, 1) != 2 ||
            closed.Task?.Active != false || reopened.Task?.Active != true || reopened.Task?.Id != puzzle.Task?.Id ||
            !freshTask.ResetsContext || freshTask.Kind != TaskClass.Simple || freshTask.Task?.Id == puzzle.Task?.Id ||
            !oldChat.KeepsRoute || oldChat.Kind != TaskClass.Complex ||
            !scopedHandoff.Contains("Original problem") || scopedHandoff.Contains("Question 4") ||
            !scopedHandoff.Contains("Question 5") || !scopedHandoff.Contains("Answer 6"))
            throw new InvalidOperationException("Active task routing or escalation handoff lost its context.");

        var firstTestReport = TaskDecision("Упали test_boundary_is_half_open и test_retry_after_exact. Вывод: AssertionError", puzzle.Task, []);
        var sameReport = TaskDecision("FAILED test_retry_after_exact and test_boundary_is_half_open", firstTestReport.Task, []);
        var differentReport = TaskDecision("Упал test_keys_are_independent", firstTestReport.Task, []);
        var readme = TaskDecision("Ок, новая задача: напиши README модуля, 20 строк", puzzle.Task, []);
        var restoredTask = TaskDecision("Вернись к первой задаче: добавь счётчик отказов", readme.Task, [], puzzle.Task);
        if (!firstTestReport.KeepsRoute || firstTestReport.Reason != "retry_same_agent" ||
            !sameReport.Escalates || sameReport.Reason != "repeated_test_failure" || sameReport.Task?.TestFailure is not null ||
            differentReport.Reason != "retry_same_agent" || TestFailureSignature("401 Unauthorized while test_boundary_is_half_open failed") is not null ||
            !readme.ResetsContext || readme.Task?.Id == puzzle.Task?.Id ||
            !restoredTask.KeepsRoute || restoredTask.Reason != "return_to_task" || restoredTask.Task?.Id != puzzle.Task?.Id ||
            TaskDecision("Вернись к первой задаче", null, []).Reason != "task_not_found")
            throw new InvalidOperationException("DeepSeek's repeated test, task boundary, or restore case did not pass.");

        CheckRoutingJourney();

        var conversation = Guid.NewGuid();
        var firstSegment = new SavedSession("claude-segment", "DeepSeek", directory, "One conversation", conversation);
        var latestSegment = new SavedSession("codex-segment", "Codex", directory, "One conversation", conversation);
        var independent = new SavedSession("unrelated", "Codex", directory, "Another chat");
        SavedSession[] segments = [latestSegment, firstSegment, independent];
        var segmentTurns = segments.Reverse().Select(item =>
            new LocalTurn(item.Folder, item.Engine, "", item.Id, item.Title, "Reply", ""));
        if (!SavedSession.ProjectRows(segments, directory, []).SequenceEqual([latestSegment, independent]) ||
            !SavedSession.ProjectRows(segments, directory, [latestSegment.ProjectKey]).SequenceEqual([independent]) ||
            !SavedSession.ConversationTurns(segmentTurns, latestSegment, segments).Select(turn => turn.Session)
                .SequenceEqual([firstSegment.Id, latestSegment.Id]))
            throw new InvalidOperationException("Switching providers split the project conversation.");

        var routeId = Guid.NewGuid();
        var logPath = Path.Combine(Path.GetTempPath(), routeId + ".jsonl");
        try
        {
            RoutingLog.Write(routeId, "classified", new { taskClass = "simple" }, logPath);
            RoutingLog.Write(routeId, "finished", new { durationSeconds = 1 }, logPath);
            var lines = File.ReadAllLines(logPath);
            if (lines.Length != 2 || lines.Any(line => !line.Contains(routeId.ToString())) ||
                RoutingLog.Model("sk-example-private") != "[redacted]")
                throw new InvalidOperationException("Auto routing log could not correlate its events.");
        }
        finally { File.Delete(logPath); }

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

        if (BlockedCommandLabel("python3 -c \"p.write_text('text')\"") != L10n.T("Команда не выполнена", "Command did not run") ||
            BlockedCommandLabel("python3 -m pytest") != L10n.T("Проверка не выполнена", "Verification did not run"))
            throw new InvalidOperationException("Command denials were mislabeled.");

        var png = Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC");
        ImageGeneration.Validate(png, "png");
        MustRejectImage(png, "jpg");
        MustRejectImage("invalid-image"u8.ToArray(), "png");

        var labels = new[] { 0, 1, 2, 5, 11, 21, 22 }.Select(LineCountLabel);
        string[] expected = L10n.IsEnglish
            ? ["0 lines", "1 line", "2 lines", "5 lines", "11 lines", "21 lines", "22 lines"]
            : ["0 строк", "1 строка", "2 строки", "5 строк", "11 строк", "21 строка", "22 строки"];
        if (!labels.SequenceEqual(expected))
            throw new InvalidOperationException("The line count labels did not match.");
        request.Text = string.Join("\n", Enumerable.Repeat("Многострочный запрос для проверки компактного окна", 8));
        Height = 722;
        directory = Path.GetFullPath(directory);
        Directory.CreateDirectory(directory);
        await Capture("ide-dark-blue", "dark", "blue", "projects", 900);
        await Capture("ide-dark-green", "dark", "green", "settings", 850);
        await Capture("ide-light-orange", "light", "orange", "", 850);
        await Capture("ide-light-gray", "light", "gray", "", 850);
        await Capture("ide-light-blue-wide", "light", "blue", "projects", 1280);
        await Capture("ide-dark-indigo", "dark", "indigo", "", 850);

        static void MustRejectImage(byte[] bytes, string extension)
        {
            try { ImageGeneration.Validate(bytes, extension); }
            catch (InvalidOperationException) { return; }
            throw new InvalidOperationException("Invalid or mislabeled image was accepted.");
        }

        async Task Capture(string name, string theme, string accent, string panel, int width)
        {
            settings = settings with { Theme = theme, Accent = accent };
            Width = width;
            sidebarPage = panel;
            send.IsVisible = name != "ide-dark-green";
            stop.IsVisible = !send.IsVisible;
            var diff = new Expander { IsExpanded = true, Header = "Diff", Content = new TextBlock { Text = "- old\n+ new" } };
            transcript.Children.Add(Card(diff));
            updateLayout?.Invoke();
            ApplyTheme();
            await Task.Delay(150);
            await Dispatcher.UIThread.InvokeAsync(() =>
            {
                var size = new PixelSize((int)Math.Ceiling(shell.Bounds.Width), (int)Math.Ceiling(shell.Bounds.Height));
                if (size.Width < 700 || size.Height < 400 || canvas.Bounds.Width <= 0 ||
                    (panel.Length > 0) != sidebarScroll.IsVisible || request.Bounds.Width <= 0)
                    throw new InvalidOperationException($"Unexpected layout in {name}.");
                var action = send.IsVisible ? send : stop;
                var position = action.TranslatePoint(new Point(0, 0), shell);
                if (position is null || position.Value.Y + action.Bounds.Height > size.Height + 1)
                    throw new InvalidOperationException($"Run controls are outside the window in {name}.");
                using var bitmap = new RenderTargetBitmap(size);
                bitmap.Render(shell);
                bitmap.Save(Path.Combine(directory, name + ".png"));
            }, DispatcherPriority.Background);
        }
    }
}
