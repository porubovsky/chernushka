using System.Security.Cryptography;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

sealed partial class WorkspaceWindow
{
    private static async Task CheckNativeTools()
    {
        if(OperatingSystem.IsWindows()) {
            var fake=Engine.All.First(e=>e.DeepSeek) with {Key="TEST_"+Guid.NewGuid().ToString("N")};
            var old=Path.Combine(Settings.DirectoryPath,fake.Key+".bin");
            var migrated=Path.Combine(Settings.DirectoryPath,"connections","legacy-"+fake.Key+".bin");
            Directory.CreateDirectory(Path.GetDirectoryName(migrated)!);
            try {
                File.WriteAllBytes(old,ProtectedData.Protect("old"u8.ToArray(),null,DataProtectionScope.CurrentUser));
                if(Settings.ReadKey(fake)!="old")throw new Exception("Legacy key");
                File.WriteAllBytes(migrated,ProtectedData.Protect("new"u8.ToArray(),null,DataProtectionScope.CurrentUser));
                if(Settings.ReadKey(fake)!="new")throw new Exception("New key precedence");
                File.Delete(migrated);
                if(Settings.ReadKey(fake)!="old")throw new Exception("Key rollback");
            } finally {File.Delete(migrated);File.Delete(old);}
        }
        var root = Directory.CreateTempSubdirectory("cher-native-").FullName;
        try {
            var pages=new DeepSeekTools(root,false,_=>Task.FromResult(false)){FilesEnabled=false,WebEnabled=true};
            using(var payload=System.Text.Json.JsonDocument.Parse("""{"url":"https://example.org/"}""")){
                if(pages.GatewaySchema().Single().GetProperty("name").GetString()!="fetch_page" ||
                   await pages.Perform("fetch_page",payload.RootElement,CancellationToken.None)!="User denied web access")
                    throw new Exception("Reviewed page isolation");
            }
            if(!Agent.ClaudeArguments(true,false,"full").Contains("Bash,PowerShell,Monitor,WebFetch,WebSearch") ||
                Agent.ClaudeArguments(false,true,"ask").Contains("--allowedTools") ||
                !Agent.ClaudeArguments(false,false,"full").Contains("--allowedTools"))throw new Exception("Access policy");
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
            foreach (var path in new[] {"../other", "./../other", "./.env", ".//etc/passwd", "/etc/passwd", ".env", ".git/config", "C:/file", "file:stream"}) {
                try { await Call(tools,"read_file",path); throw new Exception("path accepted"); } catch (IOException) {}
            }
            if (plan.Schema().Any(t => t.GetProperty("name").GetString() is "edit_file" or "git_status" or "run_tests" or "run_command")) throw new Exception("plan tools");
            try { await Call(plan,"git_status",""); throw new Exception("plan git"); } catch (IOException) {}
            try { await Call(plan,"edit_file","beta.txt","","beta"); throw new Exception("plan edit"); } catch (IOException) {}
            await Call(tools,"read_file","./alpha.txt");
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
        const string request = """{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"Write","input":{"file_path":"x"}}}""";
        Check(Agent.PermissionReply(request,true,false,"","",_=>throw new Exception()).Result!.Contains("deny"),"Plan denial");
        Check(Agent.PermissionReply(request,false,false,"","",_=>Task.FromResult(true)).Result!.Contains("updatedInput"),"Build approval");
        foreach(var plan in new[]{true,false})
        foreach(var web in new[]{true,false})
        foreach(var tool in new[]{"Write","Edit","Read","WebFetch","WebSearch","Bash","PowerShell","Unknown"}) {
            var input=request.Replace("Write",tool);
            bool offered=tool switch {
                "Read"=>true, "Write" or "Edit"=>!plan, "WebFetch" or "WebSearch"=>web, _=>false
            };
            foreach(var approve in new[]{true,false}) {
                int calls=0;
                var reply=Agent.PermissionReply(input,plan,web,"","",_=>{calls++;return Task.FromResult(approve);}).Result!;
                Check(calls==(offered?1:0) && reply.Contains(offered && approve ? "updatedInput":"deny"),"Approval matrix "+tool);
            }
        }
        foreach(var reason in new[]{"User location is not supported","models/flash:low is not found for API version v1beta"}) {
            var unavailable=Agent.Parse(Engine.All.First(e=>e.Gemini),new ProcessOutput(3,"",reason),"");
            Check(!unavailable.Success && unavailable.Answer.Contains("Gemini API") && unavailable.Diagnostics.Contains(reason),"Gemini diagnostics");
        }
        const string progressOnly = """{"step_update":{"step_type":"planner_response","text":"update","thinking":"private"}}""";
        Check(!Agent.IsToolEvent(progressOnly) && Agent.ReportedThinking(progressOnly).Count==0,"progress only");
        Check(Agent.ReportedThinking("""{"item":{"reasoning_summary":"public","text":"private"}}""").Single()=="public","summary only");
        Check(Agent.IsToolEvent("""{"item":{"type":"command_execution"}}"""),"tool activity");
        var directory=Directory.CreateTempSubdirectory("chernushka-settings-");
        try {
            var path=Path.Combine(directory.FullName,"settings.json");
            foreach(var bad in new[]{"{","null","[]"}) {
                File.WriteAllText(path,bad);
                var count=directory.GetFiles("*.bak").Length;
                Settings.ReadFile(path,out var notice,out var blocked);
                var copies=directory.GetFiles("*.bak");
                Check(!blocked && notice!=null && !File.Exists(path) && copies.Length==count+1 &&
                    copies.Any(f=>File.ReadAllText(f.FullName)==bad),"settings backup");
            }
            File.WriteAllText(path,"{\"deepSeekCli\":true}");
            Check(Settings.ReadFile(path,out _,out _).DeepSeekTransport=="cli" && File.Exists(path),"valid settings preserved");
        } finally { directory.Delete(true); }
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
            if (!condition) throw new InvalidOperationException($"Windows manual connections: {step}");
        }

        const string region="User location is not supported for the API use.";
        Check(QuotaBeforeTools(new(3,"",region),true),"Gateway regional error");
        Check(!QuotaBeforeTools(new(3,"{\"step_update\":{}}",region),true),"No Gateway retry after tool");
        Check(IsGateway("https://script.google.com/macros/s/test-123/exec") && !IsGateway("https://script.google.com.bad.example/macros/s/test/exec"),"Gateway origin");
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
            Check(DirectText(text) == item.GetProperty("direct").GetBoolean(), text);
        }
        Check(Agent.ApprovalOptions("automatic").Last().Contains("auto_review") &&
            Agent.ApprovalOptions("manual").Last().Contains("user") &&
            Agent.ApprovalOptions("never")[1].Contains("never"), "Codex approval options");
        foreach (var (id, tier) in new[] { ("gemini-3.8-flash-low",0), ("gemini-4-hydrogen-medium",1), ("gemini-4-neon-medium",2) })
            Check(ModelQuality("Antigravity", id) == tier, id);
    }

    internal async Task CaptureVisualCheck(string directory)
    {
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

        CheckRoutingJourney();

        var conversation = Guid.NewGuid();
        var firstSegment = new SavedSession("claude-segment", "DeepSeek", directory, "One conversation", conversation);
        var latestSegment = new SavedSession("codex-segment", "Codex", directory, "One conversation", conversation);
        var independent = new SavedSession("unrelated", "Codex", directory, "Another chat");
        SavedSession[] segments = [latestSegment, firstSegment, independent];
        var segmentTurns = segments.Reverse().Select(item =>
            new LocalTurn(item.Folder, item.Engine, "", item.Id, item.Title, "Reply", ""));
        if(!TestWorkspace(@"C:\work\deepseek-live.t1C9qG\nested") || !TestWorkspace("/work/pytest-output-live.SKM1SA") ||
            TestWorkspace("/work/test-project")) throw new Exception("Test folder classification");
        if (!SavedSession.ProjectRows(segments, directory, []).SequenceEqual([latestSegment, independent]) ||
            !SavedSession.ProjectRows(segments, directory, [latestSegment.ProjectKey]).SequenceEqual([independent]) ||
            !SavedSession.ConversationTurns(segmentTurns, latestSegment, segments).Select(turn => turn.Session)
                .SequenceEqual([firstSegment.Id, latestSegment.Id]))
            throw new InvalidOperationException("Switching providers split the project conversation.");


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
