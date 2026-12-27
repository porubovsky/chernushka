import Foundation

@main
struct RunnerChecks {
    private static let id = "00000000-0000-0000-0000-000000000001"

    @MainActor
    static func main() async throws {
        do {
            let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            let dir=root.appendingPathComponent("projects/demo")
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            let previous=getenv("CLAUDE_CONFIG_DIR").map {String(cString:$0)}
            setenv("CLAUDE_CONFIG_DIR",root.path,1)
            defer {
                if let previous {setenv("CLAUDE_CONFIG_DIR",previous,1)} else {unsetenv("CLAUDE_CONFIG_DIR")}
                try? FileManager.default.removeItem(at:root)
            }
            let rows = """
            {"cwd":"\(root.path)","sessionId":"\(id)","message":{"role":"user","content":"Hello"}}
            {"cwd":"\(root.path)","sessionId":"\(id)","message":{"role":"assistant","content":[{"type":"thinking","text":"private"},{"type":"text","text":"World"}]}}
            """
            try rows.write(to:dir.appendingPathComponent(id+".jsonl"),atomically:true,encoding:.utf8)
            precondition(ClaudeTranscript.read(id:id,workspace:root.path)?.response=="World")
            precondition(ClaudeTranscript.read(id:id,workspace:"/other")==nil)
            print("PASS Claude local transcript, workspace isolation and public text")
        }
        let reply = #"<send_user_message_question_reply>[{"questionItemId":"internal","question":"Продолжить?","answer":"Да"}]</send_user_message_question_reply>"#
        precondition(CodexConnection.visiblePrompts("Текст\n"+reply+"\n"+reply+"\nЕщё") == ["Текст","Продолжить?\n\nДа","Продолжить?\n\nДа","Ещё"])
        precondition(CodexConnection.visiblePrompts("До\n<send_user_message_question_reply>\n[broken") == ["До"])
        let combined = "До"+reply+reply+"После"
        precondition(CodexConnection.visiblePrompts(combined)==["До","Продолжить?\n\nДа","Продолжить?\n\nДа","После"])
        let codeBlock = "```\n"+reply+"\n```"
        precondition(CodexConnection.visiblePrompts(codeBlock)==[codeBlock])
        let links = AgentResponseView.linkedText("HTTPS://example.com [wiki](https://example.com/a_(b)) `https://example.com/hidden`")?.runs.compactMap{$0.link}
        precondition(links?.count==2 && links?.last?.path=="/a_(b)")
        print("PASS links with parentheses, uppercase scheme and inline code")
        print("PASS Codex structured replies and truncated history")
        precondition(TeamBridge.model(["claude-opus-4","claude-opus-5-5","gemini-helium"],claude:true)=="claude-opus-5-5")
        precondition(TeamBridge.options("off").isEmpty && TeamBridge.model(["gemini-pro"],claude:false)==nil)
        let externalFlags=TeamBridge.options("teamo").joined()
        precondition(externalFlags.contains("consult_claude") && externalFlags.contains("consult_gemini") && !externalFlags.contains("approval_policy"))
        let counters = ["prompt_tokens":52,"completion_tokens":512]
        let header = "gemini-helium · ↑ 52 ↓ 512"
        for reason in ["length","stop"] {
            let empty:[String:Any]=["usage":counters,"choices":[["message":["content":"  "],"finish_reason":reason] as [String:Any]]]
            do {
                _ = try TeamBridge.render(empty,id:"gemini-helium",claude:false)
                preconditionFailure("Accepted empty completion")
            } catch let failure as TeamBridge.Failure {
                precondition(failure.code == header+"\n"+(reason=="length" ? "output_limit":"empty_response"))
                let data=try JSONSerialization.data(withJSONObject:["item":["result":["content":[["text":failure.code]]]]])
                precondition(TeamBridge.receipt(data)==header)
            }
        }
        let parts=[["type":"thinking","text":"hidden"],["type":"text","text":"module"]]
        let rendered=try TeamBridge.render(["choices":[["message":["content":parts]]],"usage":counters],id:"gemini-helium",claude:false)
        precondition(rendered==header+"\nmodule")
        let longSource=String(repeating:"x",count:6500)
        let full=try TeamBridge.render(["content":[["type":"text","text":longSource]]],id:"opus",claude:true)
        precondition(full.hasSuffix(longSource))
        do {
            let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
            defer {try? FileManager.default.removeItem(at:root)}
            for bad in ["","..",".env","../q","a/b","a\n","/abs","a\\b"] {
                precondition(!TeamBridge.validName(bad))
            }
            let source=header+"\n```py\nprint(123)\n```"
            let first=try TeamBridge.stage(source,name:"module.py",root:root)
            let second=try TeamBridge.stage(source,name:"module.py",root:root)
            precondition(first != second && first.hasPrefix(header) && !first.contains("print(123)"))
            let folders=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
            precondition(folders.count==2)
            for dir in folders {
                let content=try String(contentsOf:dir.appendingPathComponent("module.py"),encoding:.utf8)
                precondition(content=="print(123)\n")
            }
            precondition(TeamBridge.options("teamo",build:true).joined().contains("--team-build"))
            precondition(!TeamBridge.options("teamo").joined().contains("--team-build"))
        }
        do {
            let pair=TeamBridge.Pair()
            let entered=DispatchSemaphore(value:0),release=DispatchSemaphore(value:0)
            for name in ["gemini","claude"] {
                pair.launch(name) { start in
                    start()
                    entered.signal()
                    guard release.wait(timeout:.now()+8) == .success else {throw TeamBridge.Failure("serial")}
                    if name=="claude" {throw TeamBridge.Failure("simulated_failure")}
                    return "successful_module"
                }
            }
            for _ in 0..<2 {precondition(entered.wait(timeout:.now()+4) == .success)}
            release.signal();release.signal()
            let answer=pair.collect()
            precondition(answer.contains("successful_module") && answer.contains("simulated_failure"))
            let counters="gemini · ↑ 1 ↓ 2\nfile\nclaude · ↑ 3 ↓ 4"
            let bytes=try JSONSerialization.data(withJSONObject:["item":["result":["content":[["text":counters]]]]])
            precondition(TeamBridge.pairReceipts(bytes).count==2)
            precondition(!TeamBridge.options("teamo").joined().contains("start_pair"))
            print("PASS simultaneous team workers, partial failure, two receipts and plan isolation")
        }
        print("PASS external team routes and model isolation")
        do {
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            defer {try? FileManager.default.removeItem(at:folder)}
            let file=folder.appendingPathComponent("rollout-sample-"+id+".jsonl")
            let workspace=SavedSession.workspace(folder.path)
            let meta="{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(workspace)\",\"id\":\"\(id)\"}}"
            func event(_ type:String,_ text:String,_ phase:String="") -> String {
                "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"\(type)\",\"phase\":\"\(phase)\",\"content\":[{\"type\":\"Text\",\"text\":\"\(text)\"}]}}}"
            }
            let rows=[meta,event("UserMessage","Hello"),String(repeating:"x",count:5*1024*1024),event("AgentMessage","step","commentary"),event("AgentMessage","ok","final_answer")]
            try rows.joined(separator:"\n").write(to:file,atomically:true,encoding:.utf8)
            precondition(RolloutHistory.read(id:id,workspace:workspace,root:folder)?.response=="ok")
            precondition(RolloutHistory.read(id:id,workspace:"/other",root:folder)==nil)
            print("PASS oversized rollout, final answer, workspace scope")
        }
        let crew=CodexTeam(["gpt-6.3-astra","gpt-6.2-sol","gpt-6-luna","gpt-5.6-luna","fake-luna"])!
        precondition(crew.luna=="gpt-6-luna" && CodexTeam(["gpt-6.3-astra"]) != nil && CodexTeam(["gpt-6-luna"])==nil)
        precondition(crew.request("test",plan:true).contains("Plan: inspect only") && crew.request("test",plan:false).hasSuffix("test"))
        precondition(CodexTeam.progress(tool:"spawn_agent",completed:true,status:"completed") != nil)
        let single=CodexTeam(["gpt-6.3-astra"])!
        precondition(single.request("Привет!",plan:false,route:"teamo")=="Привет!")
        precondition(crew.request("Без субагентов, проверь проект",plan:false,route:"cli")=="Без субагентов, проверь проект")
        precondition(!single.request("inspect",plan:true,route:"teamo").contains("start_pair"))
        precondition(!single.request("edit",plan:false).contains("Native read-only"))
        precondition(!crew.request("edit",plan:false).contains("Paid MCP"))
        precondition(crew.request("edit",plan:false,route:"teamo").contains("start_pair"))
        precondition(crew.request("edit",plan:false).contains("Default solo"))
        print("PASS adaptive team, solo override, partial catalog and external opt-in")
        print("PASS Codex team catalog, plan, build and native progress")
        let windows:[String:Any]=["primary":["usedPercent":35,"windowDurationMins":300,"resetsAt":1797261940],
                                  "secondary":["usedPercent":100,"windowDurationMins":10080]]
        let limits=ServiceReport.quotas(["rateLimitsByLimitId":["codex":windows],"rateLimits":windows])
        precondition(limits.count==2 && limits[0].contains("65%") && limits[1].contains("0%"))
        precondition(ServiceReport.quotas(["rateLimits":windows])==limits)
        precondition(ServiceReport.quotas(["primary":["usedPercent":-1]]).isEmpty)
        precondition(ServiceReport.quotas([:]).isEmpty)
        precondition(ServiceReport.quotas(["primary":["usedPercent":true]]).isEmpty)
        let decoded=try JSONSerialization.jsonObject(with:JSONSerialization.data(withJSONObject:["rateLimits":windows])) as! [String:Any]
        precondition(ServiceReport.quotas(decoded)==limits)
        print("PASS status quotas: grouped, flat, exhausted, unknown and malformed")
        if ProcessInfo.processInfo.environment["CHERNUSHKA_TEST_LOCAL_STATUS"]=="1" {
            for engine in [Engine.codex,.claude,.gemini] {
                guard let path=engine.resolve("") else {continue}
                let report=await Task.detached {ServiceReport.inspect(engine,path:path)}.value
                print("LOCAL",engine.rawValue,report.state,report.models.count,report.limits.count)
            }
        }
        do {
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            defer {try? FileManager.default.removeItem(at:folder)}
            let url=folder.appendingPathComponent("connections.json")
            for engine in [Engine.codex,.gemini,.claude] {
                let cli=Connection(id:engine.nativeID(true),protocol:"native",auth:"account")
                var api=Connection(id:engine.nativeID(false),protocol:"native")
                let rows=[cli,api]
                precondition(cli.entry != api.entry && engine.authMode(for:cli.id)==true && engine.authMode(for:api.id)==false)
                precondition(Set(rows.map{Route(connectionID:$0.id,modelID:"same")}).count==2)
                precondition(ConnectionStore.enabled(rows,engine,account:true,legacy:false))
                precondition(ConnectionStore.enabled(rows,engine,account:false,legacy:true))
                api.enabled=false
                precondition(!ConnectionStore.enabled([cli,api],engine,account:false,legacy:false))
                precondition(ConnectionStore.enabled([cli,api],engine,account:true,legacy:false))
                precondition(engine.environment(key:"fixture-only",account:true)[engine.keyName]==nil)
                precondition(engine.environment(key:"fixture-only",account:false)[engine.keyName]=="fixture-only")
            }
            print("PASS dual native routes, independent toggles and isolated CLI credentials")
            let one=Connection(models:["first"])
            let two=Connection(models:["second"])
            let unknown=Connection(protocol:"future-protocol")
            precondition(one.entry != two.entry && !unknown.valid && Provider.presets.count==14)
            let json=try JSONEncoder().encode(RegistryFile.Contents(connections:[one,two,unknown]))
            try json.write(to:url)
            let restored=try RegistryFile.read(url)
            precondition(restored==[one,two,unknown])
            precondition(!String(decoding:json,as:UTF8.self).contains("fixture-only"))
            try Data("{".utf8).write(to:url)
            do {_ = try RegistryFile.read(url);fatalError("corrupt registry accepted")} catch {}
            let backups=try FileManager.default.contentsOfDirectory(atPath:folder.path)
            precondition(backups.count==1 && backups[0].hasSuffix(".bak"))
            print("PASS registry v2, preset resource, account isolation and damaged JSON backup")
        }
        let group=UUID()
        let neonTurn=HistoryEntry(id:UUID(),timestamp:Date(),engine:Engine.compatible.rawValue,model:"gemini-4-neon",folder:"/tmp",sessionID:nil,prompt:"Запомни код 931",thinking:"private",response:"Принято",status:"ok",duration:1,conversationID:group,connectionID:"A")
        var oldNeon=neonTurn
        oldNeon.connectionID=nil
        precondition(Connection.context([oldNeon],group:group,folder:"/tmp",id:"A").isEmpty)
        let explicitlyShared=Connection.legacyTurns([oldNeon,neonTurn],group:group,folder:"/tmp",model:"gemini-4-neon",scope:"A")
        precondition(explicitlyShared.count==1 && explicitlyShared.first?.connectionID=="A")
        precondition(Connection.legacyTurns([oldNeon],group:UUID(),folder:"/tmp",model:"gemini-4-neon",scope:"B").isEmpty)
        let past=Connection.context([neonTurn,neonTurn],group:group,folder:"/tmp",id:"A")
        precondition(past.count==2 && past[0]["content"] as? String=="Запомни код 931" && past[1]["role"] as? String=="assistant")
        precondition(Connection.context([neonTurn],group:UUID(),folder:"/tmp",id:"A").isEmpty)
        precondition(Connection.context([neonTurn],group:group,folder:"/tmp",id:"B").isEmpty)
        precondition(Connection.context([neonTurn],group:group,folder:"/var",id:"A").isEmpty)
        let tariff = Connection.TokenRates(input:2,cached:0.5,output:4)
        precondition(tariff.reference == 0.0032 && tariff.estimate(Usage()) == nil)
        precondition(tariff.estimate(Usage(input_tokens:10,output_tokens:5,cache_read_input_tokens:8,cache_creation_input_tokens:2)) == 0.000048)
        precondition(Connection.tier("unknown-991",nil) == .standard)
        precondition(Connection.tier("test-mini","premium") == .premium)
        precondition(Connection(baseURL:"http://localhost:1234/v1").accepts(""))
        precondition(!Connection(baseURL:"https://person:pass@host/").valid)
        precondition(!Connection(baseURL:"https://host/?key=value").valid)
        precondition(!Connection(baseURL:"http://example.org").valid)
        let env=Engine.codex.environment(key:"fake")
        precondition(env["OPENAI_API_KEY"]=="fake" && env["CODEX_API_KEY"]=="fake" && env["GITHUB_TOKEN"]==nil)
        print("PASS Neon conversation memory, route isolation, URL validation and Codex environment")
        precondition(APIProblem.describe(URLError(.cannotFindHost))=="DNS")
        precondition(APIProblem.describe(URLError(.timedOut))==APIProblem("timeout").localizedDescription)
        if let base=ProcessInfo.processInfo.environment["CHERNUSHKA_LOOPBACK"],base.hasPrefix("http://127.0.0.1:") {
            let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
            defer {try? FileManager.default.removeItem(at:tmp)}
            try Data("on-disk-745".utf8).write(to:tmp.appendingPathComponent("test.txt"))
            func member(_ model:String,_ transport:String)->TeamEndpoint {
                let row=Connection(protocol:transport,baseURL:base,models:[model])
                return TeamEndpoint(title:model,engine:.compatible,model:model,account:false,executable:"",
                                    base:base,connection:row,key:"fixture-only")
            }
            let leadRunner=Runner()
            var report=""
            leadRunner.coordinate(lead:member("role-planner","openai"),workers:[member("role-worker","anthropic")],
                                  request:"private-input",plan:false,timeout:10) { brief,_ in report=brief }
            try await wait("API team",seconds:12){!leadRunner.working}
            precondition(report.contains("validated"),leadRunner.teamReport.joined(separator:" | "))
            print("PASS OpenAI-compatible coordinator and Anthropic worker over loopback")
            for transport in ["openai","anthropic"] {
                let row=Connection(protocol:transport,baseURL:base,capabilities:["tools","json","reasoning"],maxTokens:768)
                for scenario in ["fixture-live","fixture-live-tools","fixture-broken"] {
                    let stream = Runner()
                    stream.chat(base:base,key:"fixture-only",model:scenario,prompt:"Live",original:"Live",folder:tmp.path,
                                timeout:10,connection:row,tools:DeepSeekTools(folder:tmp.path,writable:false){_,_ in false})
                    if scenario != "fixture-broken" {
                        try await wait("live " + transport + scenario) { stream.response == "First" && stream.working }
                        if transport == "openai" { precondition(stream.thinking.hasSuffix("Visible summary")) }
                    }
                    try await wait("stream completion") { !stream.working }
                    if scenario == "fixture-broken" {
                        precondition(stream.completedEntry == nil)
                    } else {
                        precondition(stream.completedEntry?.response == "First answer",stream.status)
                        precondition(stream.usage?.output_tokens == (scenario == "fixture-live-tools" ? 2 : 1))
                        if scenario == "fixture-live-tools" { precondition(stream.activity.contains { $0.message.contains("test.txt") }) }
                    }
                    print("PASS SSE",transport,scenario)
                }
                let helper = Runner()
                var files = row
                files.capabilities = ["files"]
                let endpoint = TeamEndpoint(title:"helper",engine:.compatible,model:"fixture-live-tools",account:false,
                                            executable:"",base:base,connection:files,key:"fixture-only")
                endpoint.submit("inspect",to:helper,folder:"",timeout:10,projectFolder:tmp.path)
                try await wait("read-only API helper",seconds:8) { !helper.working }
                precondition(helper.progressUpdate.contains("Checking files"))
                precondition(!helper.thinking.contains("Checking files"))
                if transport == "anthropic" { precondition(helper.thinking.isEmpty) }
                precondition(helper.response == "First answer" && helper.activity.contains { $0.message.contains("test.txt") })
                files.capabilities = []
                precondition(!files.projectFiles)
                print("PASS read-only API helper",transport)
                let api=Runner()
                api.chat(base:base,key:"fixture-only",model:"gemini-4-neon",prompt:"Код?",original:"Код?",folder:tmp.path,timeout:10,connection:row,prior:past,scope:"A",tools:DeepSeekTools(folder:tmp.path,writable:false){_,_ in false})
                while api.working {try await Task.sleep(nanoseconds:10_000_000)}
                if transport=="openai" {precondition(api.thinking=="Summary ***" && api.completedEntry?.thinking==api.thinking)}
                precondition(api.activity.contains { $0.message.contains("test.txt") })
                precondition(!api.activity.contains { $0.message.contains("fixture-only") || $0.message.contains("on-disk-745") })
                precondition(!api.activity.contains { $0.message == api.status })
                precondition(api.response=="931 · on-disk-745 · ***",api.status)
                for (id,kind) in [("401","auth"),("403","auth"),("429","quota"),("504","timeout"),("invalid","protocol"),("partial","partial")] {
                    let check=Runner()
                    check.chat(base:base,key:"fixture-only",model:"fixture-"+id,prompt:"Код?",original:"Код?",folder:tmp.path,timeout:10,connection:row,prior:past,scope:"A",tools:nil)
                    while check.working {try await Task.sleep(nanoseconds:10_000_000)}
                    if kind=="partial" {
                        precondition(check.response=="partial" && check.thinking.isEmpty && ["Ответ обрезан","Response truncated"].contains(check.status),check.status)
                    } else {
                        precondition(check.completedEntry==nil && check.status.hasSuffix(APIProblem(kind).localizedDescription),id+" "+check.status)
                    }
                }
                print("PASS HTTP errors, truncation and summary isolation")
                print("PASS HTTP \(transport) Neon memory, tool result and key masking")
            }
        }
        precondition(AppsGateway.valid("https://script.google.com/macros/s/test-123/exec"))
        precondition(!AppsGateway.valid("https://script.google.com.bad.example/macros/s/test/exec"))
        let totals = AppsGateway.accumulate(["prompt_tokens": 15,"completion_tokens":2,"prompt_tokens_details":["cached_tokens":5]],prior: AppsGateway.accumulate(["prompt_tokens":10,"completion_tokens":3],prior:nil))
        precondition(totals.input_tokens == 20 && totals.cache_read_input_tokens == 5 && totals.output_tokens == 5 && totals.total_tokens == 30)
        let cost = AppsGateway.estimate("gemini-3.8-flash", totals,date:Date(timeIntervalSince1970:1798761599))
        precondition(cost == 0.000034125 && AppsGateway.estimate("unknown",totals) == nil)
        print("PASS Gateway URL, multi-turn totals, cached input and paid rate")
        precondition(LocalRouting.gatewayQuality("gemini-3.8-flash-lite") == nil)
        precondition(LocalRouting.gatewayQuality("gemini-3.8-flash") == .economical)
        precondition(LocalRouting.gatewayQuality("gemini-4-hydrogen-medium") == .standard)
        precondition(LocalRouting.gatewayQuality("gemini-4-neon") == .premium)
        precondition(LocalRouting.gatewayQuality("gemini-3.8-pro") == nil)
        precondition(LocalRouting.gatewayQuality("gemini-3.8-flash-tts") == nil)
        precondition(LocalRouting.gatewayMatch("gemini-3.8-flash-low", catalog: ["gemini-3.8-flash"]) == "gemini-3.8-flash")
        precondition(LocalRouting.gatewayMatch("gemini-3.8-pro", catalog: ["gemini-3.8-flash"]) == nil)
        precondition(Runner.needsRecovery(text: " \n", hasCalls: false, truncated: false))
        precondition(Runner.needsRecovery(text: "draft", hasCalls: true, truncated: true))
        precondition(!Runner.needsRecovery(text: "", hasCalls: true, truncated: false))
        precondition(!Runner.needsRecovery(text: "done", hasCalls: false, truncated: false))
        UserDefaults.standard.register(defaults: ["UseMacAX": true])
        precondition(Engine.codexHostOptions == ["--disable", "computer_use"])
        precondition(Engine.gemini.environment(key: "fixture")["GEMINI_API_KEY"] == "fixture")
        precondition(Engine.gemini.environment(key: "fixture")["CHERNUSHKA_MACAX"] == "1")
        for engine in [Engine.claude, .router, .deepseek] {
            let active = engine.arguments(model: "", effort: "", mode: "accept-edits", catalog: false)
            let plan = engine.arguments(model: "", effort: "", mode: "plan", catalog: false)
            for args in [active, plan] {
                precondition(args.contains("--setting-sources") && args.contains("--strict-mcp-config") && args.contains("--mcp-config"))
                let settingIndex = args.firstIndex(of: "--setting-sources")!
                precondition(settingIndex + 1 < args.count && args[settingIndex + 1] == "")
                let mcpIndex = args.firstIndex(of: "--mcp-config")!
                let config = try JSONSerialization.jsonObject(with: Data(args[mcpIndex + 1].utf8)) as? [String: Any]
                precondition(config?["mcpServers"] is [String: Any])
            }
            let planMcp = plan[plan.firstIndex(of: "--mcp-config")! + 1]
            precondition(!planMcp.contains("macax"))
        }
        if Engine.macAXInstalled {
            let active = Engine.claude.arguments(model: "", effort: "", mode: "accept-edits", catalog: false)
            let activeMcp = active[active.firstIndex(of: "--mcp-config")! + 1]
            precondition(activeMcp.contains("macax"))
            if ProcessInfo.processInfo.environment["CHERNUSHKA_TEST_MACAX"] != nil {
                let schema = try await DesktopBridge.schema()
                let names = schema.compactMap { $0["name"] as? String }
                precondition(names.contains("macax_read_text") && !names.contains("macax_shot"))
                let status = try await DesktopBridge.send("macax_status")
                precondition(String(decoding: status, as: UTF8.self).contains("Accessibility OK"))
                print("PASS shared MacAX API adapter")
            }
        }
        if let executable = ProcessInfo.processInfo.environment["CHERNUSHKA_TEST_MACAX"] {
            let ready = try CodexConnection.checkMacAX(executable: executable)
            precondition(ready)
            print("PASS macax via Codex app-server · Accessibility OK")
        }
        UserDefaults.standard.register(defaults: ["UseMacAX": false])
        precondition(Engine.codexHostOptions.contains(#"mcp_servers.macax={command="/usr/bin/false",enabled=false}"#))
        if let executable = ProcessInfo.processInfo.environment["CHERNUSHKA_TEST_MACAX"] {
            let ready = try CodexConnection.checkMacAX(executable: executable)
            precondition(!ready)
            print("PASS macax disabled for Chernushka")
        }
        precondition(blockedCommandLabel("python3 -c \"p.write_text('text')\"") == tr("Команда не выполнена", "Command did not run"))
        precondition(blockedCommandLabel("python3 -m pytest") == tr("Проверка не выполнена", "Verification did not run"))
        let geminiCatalog = ModelChoice.catalog(
            "flash-low\tGemini 3.8 Flash (Low)\nflash-high\tGemini 3.8 Flash (High)\nGemini Test (XHigh)\n"
        )
        let flash = "Gemini 3.8 Flash"
        precondition(ModelChoice.variants(for: flash, in: geminiCatalog).map(\.effort) == ["low", "high"])
        precondition(ModelChoice.resolve(flash, effort: "high", in: geminiCatalog) == "flash-high")
        precondition(ModelChoice.resolve(flash, effort: "xhigh", in: geminiCatalog) == "flash-low")
        precondition(ModelChoice.resolve("flash-high", effort: "low", in: geminiCatalog) == "flash-high")
        precondition(ModelChoice.resolve(flash, effort: "", in: []) == "gemini-3.8-flash-low")
        precondition(ModelChoice.resolve("Gemini Test", effort: "xhigh", in: geminiCatalog) == "Gemini Test (XHigh)")
        precondition(LocalRouting.quality(provider: .gemini, id: "gemini-4-neon-xhigh") == .premium)
        precondition(LocalRouting.quality(provider: .gemini, id: "Gemini 4 Carbon (Medium)") == .premium)
        precondition(LocalRouting.quality(provider: .gemini, id: "opaque-id", label: "Gemini 4 Hydrogen · high") == .standard)
        precondition(LocalRouting.quality(provider: .gemini, id: "gemini-4-argon-low") == nil)
        precondition(ModelChoice.catalog("opaque-argon\tGemini 4 Argon (Medium)\ngemini-4-neon-medium\tGemini 4 Neon (Medium)").map(\.selector) == ["gemini-4-neon-medium"])
        precondition(LocalRouting.quality(provider: .gemini, id: "Gemini 3.7 Flash (High)") == .economical)
        precondition(LocalRouting.quality(provider: .gemini, id: "gemini-4-neon-image") == nil)
        precondition(LocalRouting.quality(provider: .claude, id: "claude-haiku-4-5-20251001") == .economical)
        precondition(LocalRouting.quality(provider: .claude, id: "sonnet") == .standard)
        precondition(LocalRouting.quality(provider: .router, id: "anthropic/claude-opus-4.8") == .premium)
        precondition(LocalRouting.quality(provider: .claude, id: "claude-fable-5-2") == .premium)
        let claudeCatalog = ModelChoice.catalog("custom-sonnet\tClaude Sonnet 5.5 (thinking)")
        precondition(claudeCatalog.count == 1 && LocalRouting.quality(provider: .gemini, id: claudeCatalog[0].selector, label: claudeCatalog[0].label) == .standard)
        for effort in ["", "low"] {
            let args = Engine.gemini.arguments(model: flash, effort: effort, mode: "plan", catalog: false)
            precondition(!args.contains("--effort"))
        }
        precondition(ConversationHandoff.resumeID(id, previousModel: "gemini-3.8-flash-low", model: "gemini-3.8-flash-low", share: true) == id)
        precondition(ConversationHandoff.resumeID(id, previousModel: "gemini-3.8-flash-low", model: "gemini-3.8-flash-high", share: true) == nil)
        precondition(ConversationHandoff.resumeID(id, previousModel: "gemini-3.8-flash-low", model: "gemini-3.8-flash-low", share: false) == nil)
        let exchanges = (1...6).map { index in
            HistoryEntry(id: UUID(), timestamp: Date(), engine: Engine.gemini.rawValue, model: "gemini-3.8-flash-low",
                         folder: "/tmp", sessionID: id, prompt: "Question \(index)", thinking: "Internal detail",
                         response: "Answer \(index)", status: "Done", duration: nil)
        }
        let handoff = ConversationHandoff.prompt("New request", turns: exchanges)
        precondition(!handoff.contains("Question 1") && handoff.contains("User: Question 2"))
        precondition(handoff.contains("Assistant: Answer 6") && !handoff.contains("Internal detail"))
        precondition(handoff.hasSuffix("Current request:\nNew request"))
        precondition(ConversationHandoff.prompt("New request", turns: []) == "New request")
        precondition(LocalRouting.codexModel("gpt-5.4", account: true, automatic: true, available: ["gpt-5.4"]) == "")
        precondition(LocalRouting.codexModel("gpt-5.4", account: true, automatic: false, available: ["gpt-6-sol"]) == "")
        precondition(LocalRouting.codexModel("gpt-5.4", account: false, automatic: true, available: []) == "gpt-5.4")
        precondition(!LocalRouting.routeChanged(from: (.deepseek, "deepseek-flash"), to: .deepseek, model: "deepseek-flash"))
        precondition(LocalRouting.routeChanged(from: (.deepseek, "deepseek-flash"), to: .deepseek, model: "deepseek-v4-pro"))
        precondition(LocalRouting.routeChanged(from: (.deepseek, "deepseek-flash"), to: .codex, model: ""))
        let families = ["gpt-6-luna", "gpt-6.2-sol", "gpt-6.3-astra"]
        for disabled in [false, true] {
            UserDefaults.standard.register(defaults: ["DisableCodexComputerUse": disabled])
            precondition(Engine.codex.arguments(model: families[1], effort: "", mode: "accept-edits", catalog: false, account: true).contains("computer_use") == disabled)
        }
        UserDefaults.standard.register(defaults: ["DisableCodexComputerUse": false])
        struct Intent: Decodable { let text: String; let direct: Bool }
        let intents = try Data(contentsOf: URL(fileURLWithPath: "tests/routing-intent.json"))
        for item in try JSONDecoder().decode([Intent].self, from: intents) {
            precondition(LocalRouting.directText(item.text) == item.direct, item.text)
        }
        for approval in CodexApproval.allCases {
            for session in [nil, Self.id] {
                let args = Engine.codex.arguments(model: "", effort: "", mode: "plan", catalog: false,
                                                  sessionID: session, account: true, approval: approval)
                precondition(args.contains(#"mcp_servers.macax={command="/usr/bin/false",enabled=false}"#) && args.contains("computer_use"))
                precondition(args.contains("read-only") && args.contains("resume") == (session != nil))
                precondition(args.contains(approval == .never ? #"approval_policy="never""# : #"approval_policy="on-request""#))
                precondition(args.contains(approval == .automatic ? #"approvals_reviewer="auto_review""# : #"approvals_reviewer="user""#))
            }
        }
        for (index, id) in ["gemini-3.8-flash-low","gemini-4-hydrogen-medium","gemini-4-neon-medium"].enumerated() {
            precondition(LocalRouting.quality(provider: .gemini, id: id)?.rawValue == index)
        }
        print("PASS routing intent, Gemini tiers and Codex approvals")
        precondition(LocalRouting.savedModels([
            ("Codex.account.agent", ""), ("Claude Code.key.agent", "opus"),
            ("Claude Code.key.image", "sonnet"), ("Antigravity.key.agent", "opus")
        ]) == ["opus", "sonnet"])
        precondition(LocalRouting.savedModels([("OpenAI Compatible.key.agent", "")]).isEmpty)
        let router = [RouterModelIndex.Model(id: "z/model", pricing: nil, supported_parameters: nil),
                      RouterModelIndex.Model(id: "a/model", pricing: nil, supported_parameters: nil)]
            .sorted { $0.id < $1.id }.map(\.id)
        precondition(router == ["a/model", "z/model"])
        print("PASS model picker rows: empty saved models dropped, order stable")
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("porubot-tests-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }

        try await checkNativeTools(folder)
        let conversation = UUID()
        let workspace = SavedSession.workspace(folder.path)
        let firstSegment = SavedSession(id: "claude-segment", engine: Engine.deepseek.rawValue, folder: workspace,
                                        title: "One conversation", conversationID: conversation)
        let latestSegment = SavedSession(id: "codex-segment", engine: Engine.codex.rawValue, folder: workspace,
                                         title: "One conversation", conversationID: conversation)
        let independent = SavedSession(id: "unrelated", engine: Engine.codex.rawValue, folder: workspace, title: "Another chat")
        let segments = [latestSegment, firstSegment, independent]
        precondition(SavedSession.testWorkspace("/private/var/folders/xx/T/00000000-0000-0000-0000-000000000001"))
        precondition(SavedSession.testWorkspace("/demo/work/deepseek-live.t1C9qG/nested"))
        precondition(SavedSession.testWorkspace("/demo/work/pytest-gemini-live.ZaIN84"))
        precondition(!SavedSession.testWorkspace("/demo/work/test-project"))
        precondition(SavedSession.projectRows(segments, workspace: workspace, hidden: []) == [latestSegment, independent])
        precondition(SavedSession.projectRows(segments, workspace: workspace, hidden: [latestSegment.projectKey]) == [independent])
        let rows = segments.map { session in
            HistoryEntry(id: UUID(), timestamp: Date(), engine: session.engine, model: "", folder: session.folder,
                         sessionID: session.id, prompt: session.title, thinking: "", response: "Reply", status: "Done", duration: nil)
        }
        precondition(HistoryEntry.conversationTurns(rows, id: conversation, workspace: workspace,
            segmentKeys: [latestSegment.nativeKey, firstSegment.nativeKey]).map(\.sessionID) == [latestSegment.id, firstSegment.id])
        let validPNG = folder.appendingPathComponent("valid.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!.write(to: validPNG)
        let reference = try ImageGeneration.readReference(validPNG)
        precondition(reference.mime == "image/png")
        let mismatched = folder.appendingPathComponent("wrong.jpg")
        try reference.bytes.write(to: mismatched)
        let renamed = folder.appendingPathComponent("renamed.png")
        try Data("invalid image".utf8).write(to: renamed)
        precondition((try? ImageGeneration.readReference(mismatched)) == nil)
        precondition((try? ImageGeneration.readReference(renamed)) == nil)
        precondition((try? ImageGeneration.saveCodexImage(Data("invalid".utf8), in: folder)) == nil)
        print("PASS image decoding and declared-format validation")

        func fixture(_ name: String, _ script: String) throws -> String {
            let file = folder.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + script).utf8).write(to: file)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file.path
        }
        do {
            let allocation = #"{"tasks":[{"slot":1,"task":"check graph"},{"slot":2,"task":"check dates"}]}"#
            let invalid = #"{"tasks":[{"slot":1,"task":"a"},{"slot":1,"task":"b"},{"slot":0,"task":"zero"},{"slot":3,"task":"c"},{"slot":2,"task":" "}]}"#
            precondition(TeamPlan.parse(invalid,count:2)==[TeamPlan.Job(slot:1,task:"a")])
            precondition(TeamPlan.parse("not json",count:2).isEmpty)
            precondition(CodexTeam(["gpt-6-luna"],leader:"gpt-6-luna")?.leader=="gpt-6-luna")
            precondition(CodexTeam(["gpt-6-luna"],leader:"gpt-6-luna")?.luna=="")
            let json=try JSONSerialization.data(withJSONObject:["type":"result","is_error":false,"result":allocation])
            let leadPath=try fixture("lead", """
                cat >/dev/null
                case "$*" in *"--model lead-x"*) ;; *) exit 2 ;; esac
                printf '%s\\n' '\(String(decoding:json,as:UTF8.self))'
                """)
            let workerPath=try fixture("member", #"""
                case "$*" in *"--model helper-a"*|*"--model helper-b"*) ;; *) exit 2 ;; esac
                case "$(cat)" in *"private-input"*) exit 3 ;; *"check graph"*) label=GRAPH ;; *"check dates"*) label=DATES ;; *) exit 4 ;; esac
                printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$label"
                printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}'
                """#)
            func endpoint(_ m:String,_ path:String,_ engine:Engine)->TeamEndpoint {
                TeamEndpoint(title:m,engine:engine,model:m,account:true,executable:path,base:"",connection:nil,key:"")
            }
            let lead=endpoint("lead-x",leadPath,.claude)
            let members=["helper-a","helper-b"].map{endpoint($0,workerPath,.codex)}
            let manager=Runner()
            var brief=""
            manager.coordinate(lead:lead,workers:members,request:"private-input",plan:false,timeout:10) { text,_ in brief=text }
            try await wait("custom team",seconds:12){!manager.working}
            precondition(brief.contains("GRAPH") && brief.contains("DATES") && manager.teamReport.count==3,manager.teamReport.joined(separator:" | "))
            precondition(manager.completedEntry==nil)
            manager.coordinate(lead:lead,workers:members,request:"private-input",plan:true,timeout:10) { _,_ in preconditionFailure("cancelled team resumed") }
            manager.stop()
            try await wait("team stop",seconds:5){!manager.working}
            print("PASS custom non-Astra lead, selected worker models, task isolation, cancellation")
        }

        func start(_ runner: Runner, at path: String, engine: Engine = .codex,
                   prompt: String? = "Test task", key: String = "", timeout: Int = 8) {
            runner.start(engine: engine, path: path, folder: folder.path, key: key,
                         model: "", effort: "", mode: "plan", timeout: timeout,
                         prompt: prompt, account: key.isEmpty)
        }

        try files.createDirectory(at: folder.appendingPathComponent("tests"), withIntermediateDirectories: false)
        let pytest = try requireValue(PytestRun.command(in: folder.path))
        let nodeID = "tests/test_case.py::TestExamples::test_example[случай - 1: a/b [x]]"
        let pytestOutput = "Exit code 1\nFAILED \(nodeID) - AssertionError\n1 failed, 1 passed in 0.10s"
        let failedTest = try requireValue(PytestRun.parse(pytestOutput))
        precondition(failedTest.failed == [nodeID])
        precondition(PytestRun.parse("FAILED tests/test_case.py::test_example\n1 failed in 0.10s")?.failed == ["tests/test_case.py::test_example"])
        let passedTest = try requireValue(PytestRun.parse("2 passed in 0.10s"))
        precondition(PytestRun.parse("Bash requires approval") == nil)
        precondition(PytestRun.parse("ERROR collecting tests\n1 error in 0.10s") == nil)
        precondition(PytestRun.parse("FAILED tests/test_case.py::test_example - AssertionError\n2 failed in 0.10s") == nil)
        precondition(PytestRun.repeatedFailure([failedTest, failedTest]) == failedTest)
        precondition(PytestRun.repeatedFailure([failedTest, passedTest, failedTest]) == nil)
        func accessArgs(_ access: DeepSeekAccess, plan: Bool = false) -> [String] {
            Engine.deepseek.arguments(model:"deepseek-flash",effort:"",mode:plan ? "plan":"accept-edits",
                                      catalog:false,allFolders:true,allowWeb:true,pytestCommand:pytest,access:access)
        }
        func accessSettings(_ args: [String]) throws -> [String:Any] {
            try JSONSerialization.jsonObject(with:Data(args[args.firstIndex(of:"--settings")!+1].utf8)) as! [String:Any]
        }
        for engine in [Engine.deepseek,.claude,.router,.codex] {
            for mode in ["plan","accept-edits"] {
                for enabled in [false,true] {
                    let args=engine.arguments(model:"",effort:"",mode:mode,catalog:false,allowWeb:enabled)
                    if engine == .codex {
                        precondition(args.contains(enabled ? #"web_search="live""# : #"web_search="disabled""#))
                    } else {
                        precondition(args.contains(enabled ? "--allowedTools" : "--disallowedTools"))
                    }
                }
            }
        }
        for raw in ["http://example.com","https://127.0.0.1","https://localhost","https://foo.local","https://user:pass@example.com"] {
            precondition(PublicPage.url(raw)==nil)
        }
        precondition(PublicPage.url("https://example.com") != nil)
        let pages=DeepSeekTools(folder:folder.path,writable:false){_,_ in false}
        pages.filesEnabled=false
        pages.reviewWeb={_ in false}
        let webNames=try pages.gatewaySchema().compactMap{$0["name"] as? String}
        precondition(webNames==["fetch_page"])
        let deniedPage=try await pages.perform("fetch_page",["url":"https://example.com"])
        precondition(deniedPage.contains("denied"))
        do { _ = try await pages.perform("read_file",["path":"test.txt"]); fatalError() } catch is DeepSeekTools.Failure {}
        print("PASS web policies in Plan and Build, API approval and file isolation")
        let askArgs = accessArgs(.ask)
        let askSettings = try accessSettings(askArgs)
        let askRules = (askSettings["permissions"] as! [String:[String]])["ask"]!
        precondition(askRules.contains("Edit") && askRules.contains("WebFetch") && !askArgs.contains("--allowedTools"))
        precondition(!askArgs.contains("--add-dir") && !accessArgs(.automatic).contains("--add-dir"))
        let fullArgs = accessArgs(.full)
        let fullSettings = try accessSettings(fullArgs)
        precondition(fullArgs.contains("--add-dir") && fullArgs.contains("--allowedTools"))
        precondition((fullSettings["sandbox"] as! [String:Bool])["enabled"] == false)
        let planArgs = accessArgs(.full,plan:true)
        let planSettings = try accessSettings(planArgs)
        precondition(!planArgs.contains("--add-dir") && (planSettings["sandbox"] as! [String:Bool])["enabled"] == true)
        precondition((planSettings["permissions"] as! [String:[String]])["allow"] == [])
        print("PASS DeepSeek approval modes and Plan isolation")
        let pytestArgs = Engine.deepseek.arguments(model: "deepseek-flash", effort: "", mode: "accept-edits", catalog: false,
                                                   pytestCommand: pytest)
        let settingsIndex = pytestArgs.firstIndex(of: "--settings")!
        let parsed = try JSONSerialization.jsonObject(with: Data(pytestArgs[settingsIndex + 1].utf8)) as! [String: Any]
        precondition((parsed["permissions"] as? [String: [String]])?["allow"] == ["Edit(./**)", "Bash(\(pytest))"])
        precondition((parsed["sandbox"] as? [String: Bool])?["autoAllowBashIfSandboxed"] == false)
        precondition((parsed["sandbox"] as? [String: Bool])?["allowUnsandboxedCommands"] == false)
        precondition(pytestArgs.contains { $0.contains("`" + pytest + "`") })
        precondition(!Engine.deepseek.arguments(model: "", effort: "", mode: "plan", catalog: false,
                                               pytestCommand: pytest).contains { $0.contains("Bash(") })
        let suite = "deepseek-transport-\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suite) {
            defer { defaults.removePersistentDomain(forName: suite) }
            precondition(DeepSeekTransport.resolve(defaults: defaults, profileExists: false) == "cli")
            precondition(DeepSeekTransport.resolve(defaults: defaults, profileExists: true) == "api")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            precondition(DeepSeekTransport.bootstrap(defaults: defaults, directory: dir) == "cli")
            try! Data("[]".utf8).write(to: dir.appendingPathComponent("connections.json"))
            precondition(DeepSeekTransport.bootstrap(defaults: defaults, directory: dir) == "cli")
            defaults.removeObject(forKey: DeepSeekTransport.key)
            precondition(DeepSeekTransport.bootstrap(defaults: defaults, directory: dir) == "api")
            defaults.removeObject(forKey: DeepSeekTransport.key)
            let env = Engine.deepseek.environment(key: "test", model: "deepseek-pro")
            precondition(env["ANTHROPIC_MODEL"] == "deepseek-pro" && env["CLAUDE_CODE_SUBAGENT_MODEL"] == "deepseek-pro")
            defaults.set(false, forKey: DeepSeekTransport.legacyKey)
            precondition(DeepSeekTransport.resolve(defaults: defaults, profileExists: false) == "api")
            defaults.set(true, forKey: DeepSeekTransport.legacyKey)
            precondition(DeepSeekTransport.resolve(defaults: defaults, profileExists: true) == "cli")
            defaults.set("api", forKey: DeepSeekTransport.key)
            precondition(DeepSeekTransport.resolve(defaults: defaults, profileExists: false) == "api")
            precondition(DeepSeekTransport.migrate(defaults: defaults, profileExists: false) == "api")
            defaults.removeObject(forKey: DeepSeekTransport.key)
            defaults.removeObject(forKey: DeepSeekTransport.legacyKey)
            precondition(DeepSeekTransport.migrate(defaults: defaults, profileExists: false) == "cli")
            precondition(defaults.string(forKey: DeepSeekTransport.key) == "cli")
            print("PASS DeepSeek transport migration and Claude CLI isolation")
        }

        func toolRow(_ id: String, command: String) throws -> String {
            let row: [String: Any] = ["type": "assistant", "message": ["content": [
                ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": command]]]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        }
        func resultRow(_ id: String) throws -> String {
            let row: [String: Any] = ["type": "user", "message": ["content": [
                ["type": "tool_result", "tool_use_id": id, "content": pytestOutput, "is_error": true as Any]]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        }
        let approvalCLI = try fixture("approval-cli", """
            read -r line || exit 1
            echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Read","input":{"file_path":"test.txt"}}}'
            read -r reply || exit 2
            case "$reply" in *allow*) ;; *) exit 3;; esac
            echo '{"type":"control_request","request_id":"r2","request":{"subtype":"can_use_tool","tool_name":"Write","input":{}}}'
            read -r reply || exit 4
            case "$reply" in *deny*) ;; *) exit 5;; esac
            echo '{"type":"result","is_error":false,"result":"permission-ok"}'
            """)
        let bridge = Runner()
        var requests = 0
        bridge.start(engine:.deepseek,path:approvalCLI,folder:folder.path,key:"fixture",model:"deepseek-flash",effort:"",mode:"plan",timeout:8,prompt:"check",reviewTool:{ detail in
            requests += 1
            return detail.contains("test.txt")
        })
        try await wait("Claude permission bridge") { !bridge.working }
        precondition(requests == 1 && bridge.response.contains("permission-ok"))
        print("PASS Claude permission bridge and Plan write denial")
        for plan in [true,false] {
            for web in [true,false] {
                var script="read -r line || exit 1\n"
                var expected=[String]()
                for tool in ["Read","Write","Edit","Bash","WebFetch","WebSearch","Unknown"] {
                    let offered = tool == "Read" || (web && ["WebFetch","WebSearch"].contains(tool)) || (!plan && ["Write","Edit","Bash"].contains(tool))
                    for approve in [true,false] {
                        let tag=tool+(approve ? "-yes":"-no")
                        if offered {expected.append(tag)}
                        script += """
                        echo '{"type":"control_request","request_id":"\(tag)","request":{"subtype":"can_use_tool","tool_name":"\(tool)","input":{"test":"\(tag)"}}}'
                        read -r reply || exit 2
                        case "$reply" in *\(offered && approve ? "allow":"deny")*) ;; *) exit 3;; esac

                        """
                    }
                }
                script += #"echo '{"type":"result","is_error":false,"result":"matrix-ok"}'"#
                let path=try fixture("matrix-\(plan)-\(web)",script)
                let check=Runner()
                var observed=[String]()
                check.start(engine:.deepseek,path:path,folder:folder.path,key:"fixture",model:"deepseek-flash",effort:"",mode:plan ? "plan":"accept-edits",timeout:10,prompt:"check",allowWeb:web,access:.ask,reviewTool:{detail in
                    let tool=String(detail.prefix(while:{$0 != " "}))
                    let yes=detail.contains("-yes")
                    observed.append(tool+(yes ? "-yes":"-no"))
                    return yes
                })
                try await wait("approval matrix") { !check.working }
                precondition(observed==expected && check.response.contains("matrix-ok"))
            }
        }
        print("PASS Plan and Build permission callbacks, explicit denial and unknown tools")
        let testsCLI = try fixture("pytest-cli", """
            printf '%s\n' '\(try toolRow("test-one", command: pytest))' '\(try resultRow("test-one"))'
            printf '%s\n' '\(try toolRow("unrelated", command: "cat something"))' '\(try resultRow("unrelated"))'
            printf '%s\n' '\(try toolRow("test-two", command: pytest))' '\(try resultRow("test-two"))'
            printf '%s\n' '{"type":"result","is_error":false,"result":"Verified result"}'
            """)
        let pytestRunner = Runner()
        pytestRunner.start(engine: .deepseek, path: testsCLI, folder: folder.path, key: "fixture", model: "deepseek-flash",
                           effort: "", mode: "accept-edits", timeout: 8, prompt: "Run pytest")
        try await wait("read actual pytest tool result") { !pytestRunner.working }
        precondition(pytestRunner.completedEntry?.pytestRuns == [failedTest, failedTest])
        precondition(!pytestRunner.deniedCommands.contains(pytest))
        print("PASS exact sandboxed pytest permission and consecutive matching tool results")

        let runner = Runner()
        let detachedOutput = try fixture("detached-output", """
            printf '%s\n' '{"type":"thread.started","thread_id":"\(id)"}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"reasoning","text":"not a summary","reasoning_summary":"A visible summary"}}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","phase":"commentary","text":"Checking changes"}}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Inspecting project"}}'
            printf '%s\n' '{"type":"item.started","item":{"type":"command_execution","command":"/bin/zsh -lc \\"git diff -- private-arg\\""}}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"command_execution","command":"git diff -- private-arg","exit_code":0}}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"file_change","changes":[{"path":"/tmp/project/Example.swift"}]}}'
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"First message"}}'
            /bin/sleep 1
            (/bin/sleep 6) &
            printf '%s' '{"type":"turn.completed"}'
            """)
        start(runner, at: detachedOutput)
        try await wait("live response") { runner.working && runner.response == "First message" }
        let liveEvents = runner.activity.map { $0.message }
        precondition(!liveEvents.contains("Checking changes") && !liveEvents.contains("Inspecting project"))
        precondition(liveEvents.contains { $0.contains("git diff") && $0.contains("exit 0") })
        precondition(liveEvents.contains { $0.contains("Example.swift") })
        precondition(!liveEvents.contains { $0.contains("private-arg") || $0.contains("/tmp/project") })
        try await wait("completion with inherited stdout", seconds: 3) { !runner.working }
        precondition(runner.status == tr("Завершено", "Done"))
        precondition(runner.usage == nil)
        precondition(runner.finishedSession?.id == id)
        precondition(runner.thinking == "A visible summary")
        precondition(runner.completedEntry?.sessionID == id)
        precondition(runner.completedEntry?.thinking == "A visible summary")
        precondition(runner.lastDuration != nil)
        print("PASS live output, success without usage, final line without newline, inherited stdout")

        let catalog = try fixture("catalog", "printf '%s\\t%s\\n' 'gemini-test-low' 'Gemini Test (low)'")
        start(runner, at: catalog, engine: .gemini, prompt: nil)
        try await wait("catalog completion") { !runner.working }
        precondition(runner.models.first?.id == "gemini-test-low")
        precondition(runner.response == "First message")
        print("PASS refreshing models preserves the previous result")

        runner.clearResult(preserveModels: true)
        precondition(runner.completedEntry == nil, "A new chat must not inherit the previous answer")
        precondition(runner.response.isEmpty && runner.thinking.isEmpty && runner.activity.isEmpty)
        precondition(runner.models.first?.id == "gemini-test-low")
        runner.showConversation(.init(response: "Selected conversation", thinking: "Selected thinking"))
        precondition(runner.response == "Selected conversation" && runner.thinking == "Selected thinking")
        precondition(runner.models.first?.id == "gemini-test-low")
        print("PASS switching conversations clears the previous result and preserves the model catalog")

        let rejected = try fixture("rejected", #"""
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Partial \"secret\""}}'
            printf '%s\n' '{"type":"turn.failed","error":{"message":"Bad \"secret\""}}'
            """#)
        start(runner, at: rejected, key: "\"secret\"")
        try await wait("failed response") { !runner.working }
        precondition(runner.status.hasPrefix(tr("CLI завершился", "CLI exited")))
        precondition(runner.response.hasPrefix("Partial"))
        precondition(!runner.response.contains("secret") && !runner.diagnostics.contains("secret"))
        precondition(runner.finishedSession == nil)
        print("PASS failed runs keep the partial answer and redact decoded secrets")

        let unavailable = try fixture("unavailable", """
            echo 'Error 404, Message: models/gemini-3.8-flash:low is not found for API version v1beta' >&2
            exit 3
            """)
        start(runner, at:unavailable,engine:.gemini,key:"fixture")
        try await wait("Gemini missing API model") { !runner.working }
        precondition(!runner.regionBlocked && runner.response.contains("Gemini API"))
        print("PASS Gemini unavailable catalog model")
        let region = try fixture("region", #"""
            echo 'agent executor error: Error 400, Message: User location is not supported for the API use., Status: FAILED_PRECONDITION' >&2
            exit 3
            """#)
        start(runner, at: region, engine: .gemini, key: "fixture")
        try await wait("Gemini region") { !runner.working }
        precondition(runner.regionBlocked && !runner.quotaBlocked)
        print("PASS Gemini regional error with API key")
        let quota = try fixture("quota", #"""
            printf '%s\n' '{"type":"result","is_error":true,"result":"API Error: 429"}'
            exit 1
            """#)
        start(runner, at: quota, engine: .deepseek, key: "fixture")
        try await wait("quota failure") { !runner.working }
        precondition(runner.canRetryWithAnotherProvider && !runner.regionBlocked)

        precondition(!runner.quotaBlocked)
        let accountQuota = try fixture("subscription-quota", #"""
            printf '%s\n' '{"type":"turn.failed","error":{"message":"usage_limit_reached"}}'
            exit 1
            """#)
        start(runner, at: accountQuota)
        try await wait("subscription quota") { !runner.working }
        precondition(runner.quotaBlocked)
        let quotaAfterTool = try fixture("quota-after-tool", #"""
            printf '%s\n' '{"type":"item.started","item":{"type":"command_execution"}}'
            printf '%s\n' '{"type":"turn.failed","error":{"message":"insufficient_quota"}}'
            exit 1
            """#)
        start(runner, at: quotaAfterTool)
        try await wait("quota failure after tool") { !runner.working }
        precondition(!runner.canRetryWithAnotherProvider && !runner.quotaBlocked)
        print("PASS quota allows fallback only before tool activity")

        let editFile = folder.appendingPathComponent("total.py")
        try Data("def total(a, b): return a - b\n".utf8).write(to: editFile)
        let editEvent = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"edit-1","name":"Edit","input":{"file_path":"total.py","old_string":"a - b","new_string":"a + b"}}]}}"#
        let deniedEdit = try fixture("denied-edit", """
            printf '%s\n' '\(editEvent)'
            printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"edit-1","is_error":true,"content":"permission not granted"}]}}'
            printf '%s\n' '{"type":"result","is_error":false,"result":"Proposed diff"}'
            """)
        start(runner, at: deniedEdit, engine: .deepseek, key: "fixture")
        try await wait("rejected edit completion") { !runner.working }
        precondition(runner.fileChanges.first?.state == .rejected)
        precondition(runner.fileChanges.first?.reason == "permission not granted")
        precondition(runner.status == tr("Изменение не применено", "Change not applied"))
        let rejectedSource = try String(contentsOf: editFile, encoding: .utf8)
        precondition(rejectedSource.contains("a - b"))

        let acceptedEdit = try fixture("accepted-edit", """
            printf '%s\n' '\(editEvent)'
            printf '%s\n' 'def total(a, b): return a + b' > total.py
            /usr/bin/python3 -c 'from total import total; assert total(5, 2) == 7' || exit 1
            printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"edit-1","content":"updated"}]}}'
            printf '%s\n' '{"type":"result","is_error":false,"result":"Applied"}'
            """)
        start(runner, at: acceptedEdit, engine: .deepseek, key: "fixture")
        try await wait("accepted edit completion", seconds:10) { !runner.working }
        precondition(runner.fileChanges.count == 1 && runner.fileChanges.first?.state == .applied)
        precondition(runner.fileChanges.first?.changedLines == 1)
        precondition(runner.fileChanges.first?.diff?.hasPrefix("- ") == true)
        let appliedSource = try String(contentsOf: editFile, encoding: .utf8)
        precondition(appliedSource.contains("a + b"))
        print("PASS edit rejection, one confirmed changed line, and total(5, 2) == 7")

        let stuck = try fixture("stuck", """
            trap '' TERM
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Before timeout"}}'
            exec /bin/sleep 30
            """)
        start(runner, at: stuck, timeout: 3)
        try await wait("timeout with ignored SIGTERM", seconds: 12) { !runner.working }
        precondition(runner.status == tr("Запуск остановлен по лимиту времени.", "Stopped at the time limit."))
        precondition(runner.response == "Before timeout")
        print("PASS timeout escalates and preserves partial output")

        start(runner, at: "/usr/bin/true", prompt: String(repeating: "x", count: 1_048_576))
        try await wait("early CLI exit") { !runner.working }
        precondition(runner.status.hasPrefix(tr("CLI завершился", "CLI exited")))
        print("PASS early CLI exit with a large prompt does not interrupt Chernushka")

        let longLine = try fixture("long-line", """
            /bin/dd if=/dev/zero bs=1048576 count=9 2>/dev/null | /usr/bin/tr '\\000' x
            printf '\\n%s\\n' '{"type":"turn.completed"}'
            """)
        start(runner, at: longLine, timeout: 25)
        try await wait("oversized output recovery", seconds: 22) { !runner.working }
        precondition(runner.status == tr("Завершено", "Done"))
        precondition(runner.diagnostics.contains(tr("слишком длинная", "oversized")))
        print("PASS oversized output is bounded and later events still parse")

        let codexFolder = folder.appendingPathComponent("codex")
        let antigravityFolder = folder.appendingPathComponent("antigravity")
        try files.createDirectory(at: codexFolder, withIntermediateDirectories: false)
        try files.createDirectory(at: antigravityFolder, withIntermediateDirectories: false)
        let codex = Runner()
        let antigravity = Runner()
        let codexCLI = try fixture("parallel-codex", """
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Codex window"}}'
            exec /bin/sleep 30
            """)
        let antigravityCLI = try fixture("parallel-antigravity", """
            while [ ! -f continue ]; do /bin/sleep 0.1; done
            printf '%s\n' '{"event":"result","result":{"status":"SUCCESS","response":"Antigravity window"}}'
            """)
        codex.start(engine: .codex, path: codexCLI, folder: codexFolder.path, key: "",
                    model: "", effort: "", mode: "plan", timeout: 15, prompt: "One", account: true)
        antigravity.start(engine: .gemini, path: antigravityCLI, folder: antigravityFolder.path, key: "",
                          model: "", effort: "", mode: "plan", timeout: nil, prompt: "Two", account: true)
        try await wait("two concurrent runners") { codex.working && antigravity.working && codex.response == "Codex window" }
        codex.stop()
        try await wait("only Codex stops", seconds: 6) { !codex.working }
        try await Task.sleep(for: .milliseconds(1_200))
        precondition(antigravity.working && antigravity.response.isEmpty)
        try Data().write(to: antigravityFolder.appendingPathComponent("continue"))
        try await wait("Antigravity finishes independently") { !antigravity.working }
        precondition(codex.response == "Codex window")
        precondition(antigravity.response == "Antigravity window")
        precondition(antigravity.completedEntry.map { SavedSession.workspace($0.folder) } == SavedSession.workspace(antigravityFolder.path))
        print("PASS two concurrent runners keep separate folders and cancellation, including a run without a deadline")

        let historyFile = folder.appendingPathComponent("private/history.json")
        let store = HistoryStore(fileURL: historyFile)
        let firstEntry = HistoryEntry(id: UUID(), timestamp: Date(), engine: "Codex", model: "",
            folder: folder.path, sessionID: id, prompt: "Saved prompt", thinking: "", response: "Saved response",
            status: "Done", duration: 1)
        store.insert(firstEntry)
        let reopened = HistoryStore(fileURL: historyFile)
        precondition(reopened.entries == [firstEntry])
        let permissions = try files.attributesOfItem(atPath: historyFile.path)[.posixPermissions] as? NSNumber
        precondition(permissions?.intValue == 0o600)
        reopened.delete(firstEntry.id)
        precondition(HistoryStore(fileURL: historyFile).entries.isEmpty)
        let invalid = Data("corrupt data".utf8)
        try invalid.write(to: historyFile)
        let corrupt = HistoryStore(fileURL: historyFile)
        corrupt.insert(firstEntry)
        precondition(corrupt.error != nil)
        let retained = try Data(contentsOf: historyFile)
        precondition(retained == invalid)
        print("PASS history reload, deletion, private permissions, and damaged file preservation")

        do {
            let blocks = ResponseBlock.parse("""
            Текст
            | Метрика | Соло | Последовательно | Параллельно |
            |---|---:|:---:|---:|
            | Время | **92,8 с** | 162,5 с | 118,9 с |
            | Токены | 63 217 | 171 502 | 143 324 |
            После
            """)
             guard blocks.count == 3, case let .table(cols, rows) = blocks[1] else { fatalError() }
             precondition(cols == [.left,.right,.center,.right] && rows.count == 3)
             precondition(String(AgentResponseView.linkedText(rows[1][1])!.characters) == "92,8 с")
             precondition(ResponseBlock.parse("A|B\r\n:-|-:\r\na\\|b|`c|d`") == [.table([.left,.right],[["A","B"],["a|b","`c|d`"]])])
             precondition(ResponseBlock.parse("```\na|b\n---|---\n```") == [.code("","a|b\n---|---")])
        }
        print("PASS benchmark Markdown tables and literal pipes")
        let markdown = ResponseBlock.parse("> Quote\n> More\n\n````swift\nlet value = 1\n```\n````")
        precondition(markdown == [.quote("Quote\nMore"), .code("swift", "let value = 1\n```")])
        print("PASS rendered quotes and matching Markdown code fences")
    }

    @MainActor
    private static func checkNativeTools(_ folder: URL) async throws {
        var reviews = 0
        let tools = DeepSeekTools(folder: folder.path, writable: true) { _,_ in reviews += 1; return true }
        let plan = DeepSeekTools(folder: folder.path, writable: false) { _,_ in fatalError() }
        let names = try plan.schema().compactMap { $0["name"] as? String }
        precondition(Set(names) == ["list_files", "read_file"])
        do { _ = try await plan.perform("git_status", [:]); fatalError() } catch is DeepSeekTools.Failure {}
        let readOnly = try plan.gatewaySchema().compactMap { $0["name"] as? String }
        let enabled = try tools.gatewaySchema().compactMap { $0["name"] as? String }
        precondition(Set(readOnly) == ["list_files","read_file"])
        precondition(Set(enabled) == ["list_files","read_file","edit_file","run_command","run_tests","git_status"])
        var asked = false
        let refused = DeepSeekTools(folder: folder.path, writable:true) { root, preview in
            asked = root == folder.resolvingSymlinksInPath().path && preview.contains("printf")
            return false
        }
        do {
            _ = try await refused.perform("run_command", ["program":"printf","arguments":["hello"]])
            fatalError("Command ran despite refusal")
        } catch is CancellationError { precondition(asked) }
        print("PASS Gateway command schema, plan isolation and refusal")
        let a = folder.appendingPathComponent("alpha.txt")
        let b = folder.appendingPathComponent("beta.txt")
        try Data("before".utf8).write(to:a)
        let link = folder.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        for name in ["../other","/etc/passwd",".env","alias",".git/config"] {
            precondition((try? tools.resolve(name)) == nil)
        }
        let edit = ["path":"alpha.txt","old_text":"before","new_text":"after"]
        do { _ = try await plan.perform("edit_file",edit); fatalError() } catch {}
        for unsafe in ["./../other","./.env","./alias",".//etc/passwd"] {
            do { _ = try await tools.perform("read_file",["path":unsafe]); fatalError() } catch is DeepSeekTools.Failure {}
        }
        _ = try await tools.perform("read_file",["path":"./alpha.txt"])
        _ = try await tools.perform("edit_file",edit)
        _ = try await tools.perform("edit_file",["path":"beta.txt","old_text":"","new_text":"beta"])
        precondition(!FileManager.default.fileExists(atPath:b.path) && reviews == 0)
        try tools.flush()
        precondition(reviews == 1 && tools.changes.count == 2)
        precondition((try? Data(contentsOf:a)) == Data("after".utf8))
        _ = try await tools.perform("edit_file",["path":"alpha.txt","old_text":"after","new_text":"agent"])
        try Data("external".utf8).write(to:a)
        do { try tools.flush(); fatalError() } catch {}
        precondition((try? Data(contentsOf:a)) == Data("external".utf8))
        let denied = DeepSeekTools(folder: folder.path, writable: true) { _,_ in false }
        _ = try await denied.perform("edit_file",["path":"no.txt","old_text":"","new_text":"x"])
        do { try denied.flush(); fatalError() } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath:folder.appendingPathComponent("no.txt").path))
        let writer = DeepSeekTools(folder: folder.path, writable: true) { _,_ in true }
        let big = folder.appendingPathComponent("large.txt")
        let prefix = String(repeating:"ю", count: 30000)
        try Data((prefix+"tail").utf8).write(to:big)
        let first = try await writer.perform("read_file",["path":"large.txt"])
        let last = try await writer.perform("read_file",["path":"large.txt","offset":49152])
        precondition(first.hasSuffix("[next_offset=24576]") && last.hasSuffix("tail"))
        _ = try await writer.perform("edit_file",["path":"large.txt","old_text":"tail","new_text":"done"])
        try writer.flush()
        precondition((try? Data(contentsOf:big)) == Data((prefix+"done").utf8))
        precondition(!names.contains("run_command"))
        let cmd = try await writer.perform("run_command",["program":"printf","arguments":["%s","literal *"]])
        precondition(cmd.contains("literal *"))
        var prompts = [Bool]()
        let reviewed = DeepSeekTools(folder: folder.path, writable: true, review: { _,_,command in
            prompts.append(command)
            return command ? .commandsForTask : .deny
        })
        let commandArgs: [String:Any] = ["program":"printf","arguments":["ok"]]
        for _ in 0..<2 { _ = try await reviewed.perform("run_command",commandArgs) }
        precondition(prompts == [true])
        _ = try await reviewed.perform("run_command", ["program":"printf","arguments":["changed"]])
        precondition(prompts == [true,true])
        _ = try await reviewed.perform("edit_file",["path":"not-written.txt","old_text":"","new_text":"x"])
        do { try reviewed.flush(); fatalError() } catch is CancellationError {}
        precondition(prompts == [true,true,false])
        let fresh = DeepSeekTools(folder: folder.path,writable:true,review:{ _,_,_ in .deny })
        do { _ = try await fresh.perform("run_command",commandArgs); fatalError() } catch is CancellationError {}
        print("PASS per-task command approval, edit review and reset")
        print("PASS DeepSeek large UTF-8 files and literal arguments")
        print("PASS native DeepSeek batch, read-only, path protection, refusal and conflict")
    }


    @MainActor
    private static func requireValue<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    private static func wait(_ description: String, seconds: TimeInterval = 2,
                             until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        precondition(condition(), "Timed out waiting for \(description)")
    }
}
