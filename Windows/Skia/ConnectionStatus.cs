using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using System.Text.Json;
using static L10n;

record ServiceReport(string State,string[] Models,string[] Limits,bool Preset=false,bool AllowCache=true,bool Cached=false)
{
    public static string[] Quotas(JsonElement root)
    {
        var lines=new List<string>();
        if(root.ValueKind!=JsonValueKind.Object) return [];
        void Add(JsonElement bucket,string prefix) {
            if(bucket.ValueKind!=JsonValueKind.Object) return;
            foreach(var key in new[]{"primary","secondary"}) {
                if(!bucket.TryGetProperty(key,out var w) || w.ValueKind!=JsonValueKind.Object ||
                    !w.TryGetProperty("usedPercent",out var u) || u.ValueKind!=JsonValueKind.Number ||
                    !u.TryGetDouble(out double used) || used is <0 or >100) continue;
                var label=key;
                if(w.TryGetProperty("windowDurationMins",out var d) && d.ValueKind==JsonValueKind.Number && d.TryGetInt32(out var m))
                    label=m switch {300=>T("5 часов","5 hours"),10080=>T("Неделя","Week"),_=>m+T(" мин"," min")};
                var line=prefix+label+T(" · осталось "," · remaining ")+(100-used).ToString("0.##")+"%";
                if(w.TryGetProperty("resetsAt",out var r) && r.ValueKind==JsonValueKind.Number && r.TryGetInt64(out long ts) &&
                    ts is >0 and <253402300800)
                    line+=T(" · сброс "," · resets ")+DateTimeOffset.FromUnixTimeSeconds(ts).LocalDateTime.ToString("g");
                lines.Add(line);
            }
        }
        if(root.TryGetProperty("rateLimitsByLimitId",out var groups) && groups.ValueKind==JsonValueKind.Object)
            foreach(var group in groups.EnumerateObject()) Add(group.Value,group.Name+" · ");
        if(lines.Count==0) Add(root.TryGetProperty("rateLimits",out var single)?single:root,"");
        if(root.TryGetProperty("ordinaryUsageAllowed",out var allowed) && allowed.ValueKind==JsonValueKind.False)
            lines.Add(T("Обычные запросы недоступны","Ordinary usage unavailable"));
        return lines.ToArray();
    }

    public static async Task<ServiceReport> Inspect(Engine e,string path,CancellationToken token)
    {
        var unknown=new ServiceReport(T("Проверка не удалась","Check failed"),[],[]);
        try {
            if(e.Codex) return await CodexSessions.Report(path,token);
            Task<ProcessOutput> Run(params string[] args)=>Agent.Child(path,args,
                Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),"",new(),token);
            var login=T("Вход выполнен","Signed in");
            var logout=T("Вход не выполнен","Signed out");
            if(!e.Gemini) {
                var status=await Run("auth","status","--json");
                using var doc=JsonDocument.Parse(status.Stdout);
                if(!doc.RootElement.TryGetProperty("loggedIn",out var flag)) return unknown;
                return new(flag.ValueKind switch {JsonValueKind.True=>login,JsonValueKind.False=>logout,_=>unknown.State},e.Models,[],true);
            }
            const string options="{\"modelProvider\":\"\"}";
            var usage=await Run("--settings",options,"usage","--json");
            var error=(usage.Stderr+usage.Stdout).ToLowerInvariant();
            if(usage.Code!=0 && (error.Contains("not currently available in your location") || error.Contains("user location is not supported")))
                return new(T("Аккаунт недоступен в этом регионе","Account unavailable in this region"),[],[],AllowCache:false);
            if(usage.Code!=0 && new[]{"not signed in","not logged in","unauthenticated","please sign in","please log in","run agy login"}.Any(error.Contains))
                return new(logout,[],[],AllowCache:false);
            string[] limits=[];
            var state=T("Вход не подтверждён","Login unconfirmed");
            if(usage.Code==0) {
                try {
                    using var doc=JsonDocument.Parse(usage.Stdout);
                    if(doc.RootElement.ValueKind==JsonValueKind.Object) {limits=Quotas(doc.RootElement);state=login;}
                } catch(JsonException) {}
            }
            var catalog=await Run("--settings",options,"models");
            return new(state,catalog.Code==0?Agent.ParseGeminiCatalog(catalog.Stdout).Select(m=>m.Id).Distinct().ToArray():[],limits);
        } catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception or
            InvalidOperationException or OperationCanceledException or JsonException) {return unknown;}
    }

    public ServiceReport WithCache(Engine engine)
    {
        if(Preset) return this;
        var file=Path.Combine(Settings.DirectoryPath,"catalog-"+engine.Binary+".json");
        try {
            if(!AllowCache) File.Delete(file);
            else if(Models.Length>0) {
                Directory.CreateDirectory(Settings.DirectoryPath);
                var temp=file+"."+Guid.NewGuid();
                File.WriteAllText(temp,JsonSerializer.Serialize(Models));
                File.Move(temp,file,true);
            } else if(File.Exists(file) && JsonSerializer.Deserialize<string[]>(File.ReadAllText(file)) is {Length:>0} saved)
                return this with {Models=saved,Cached=true};
        } catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or JsonException) {}
        return this;
    }
}

sealed partial class WorkspaceWindow
{
    private async Task ConnectionStatus()
    {
        var dialog=Dialog(T("Состояние подключений","Connection status"),610);
        dialog.CanResize=true;
        dialog.SizeToContent=SizeToContent.Manual;
        dialog.Height=590;
        var cards=new StackPanel{Spacing=10};
        var timestamp=new TextBlock{VerticalAlignment=VerticalAlignment.Center};
        var refresh=new Button{Content=T("Обновить","Refresh")};
        using var closed=new CancellationTokenSource();
        dialog.Closed+=(_,_)=>closed.Cancel();
        static SelectableTextBlock Line(string text)=>new(){Text=text,TextWrapping=TextWrapping.Wrap};
        Control Item(string name,string detail,ServiceReport info) {
            var body=new StackPanel{Spacing=6};
            body.Children.AddRange([Heading(name),Line(detail)]);
            if(info.State.Length>0) body.Children.Add(Line(info.State));
            foreach(var line in info.Limits) body.Children.Add(Line(line));
            if(info.Limits.Length==0) body.Children.Add(Line(T("Остаток лимита неизвестен","Remaining quota unknown")));
            if(info.Models.Length>0) {
                var title=info.Cached?T("Каталог из кэша","Cached catalog"):info.Preset?T("Настроенные модели","Configured models"):T("Каталог CLI","CLI catalog");
                body.Children.Add(new Expander{Header=title+" · "+info.Models.Length,Content=Line(string.Join("\n",info.Models)),HorizontalAlignment=HorizontalAlignment.Stretch});
            } else body.Children.Add(Line(T("Нет данных о моделях","No model data")));
            return Card(body);
        }
        async Task Load() {
            refresh.IsEnabled=false;
            timestamp.Text=T("Проверяю…","Checking…");
            cards.Children.Clear();
            var checks=new List<Task>();
            foreach(var e in Engine.All.Where(e=>e.SupportsAccount)) {
                var holder=new ContentControl{HorizontalContentAlignment=HorizontalAlignment.Stretch};
                cards.Children.Add(holder);
                var path=e.Find();
                var detail=e.Binary+" · "+(path==null?T("CLI не найден","CLI missing"):T("CLI установлен","CLI installed"));
                holder.Content=Item(e.Name,detail,new(path==null?"":timestamp.Text,[],[]));
                if(path!=null) checks.Add(Check(e,path,holder,detail));
            }
            async Task Check(Engine e,string path,ContentControl holder,string detail) {
                using var timeout=CancellationTokenSource.CreateLinkedTokenSource(closed.Token);
                timeout.CancelAfter(TimeSpan.FromSeconds(18));
                var report=await ServiceReport.Inspect(e,path,timeout.Token);
                if(!closed.IsCancellationRequested) holder.Content=Item(e.Name,detail,report.WithCache(e));
            }
            cards.Children.Add(Heading(T("Ключи и сторонние API","Keys and external APIs")));
            cards.Children.Add(Line(T("Ключи не отправляются на проверку.","Keys are not sent for validation.")));
            foreach(var e in Engine.All.Where(e=>!e.Compatible && !e.Router)) {
                var present=e==Engine?!string.IsNullOrWhiteSpace(key.Text):!string.IsNullOrWhiteSpace(keys.GetValueOrDefault(e));
                if(!present && e!=Engine) {
                    try {present=!string.IsNullOrWhiteSpace(Settings.ReadKey(e)??Environment.GetEnvironmentVariable(e.Key));}
                    catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException) {}
                }
                var transport = !e.DeepSeek ? "API" : !DeepSeekUsesClaude ? T("Прямой API","Direct API")
                    : e.Find() is null ? T("Claude Code · CLI не найден","Claude Code · CLI missing") : "Claude Code CLI";
                cards.Children.Add(Item(e.Name+" · "+transport,present?T("Ключ задан","Key configured"):T("Ключ не загружен","Key not loaded"),
                    new("",e.Gemini && modelCatalog.Count>0?modelCatalog.Values.Distinct().ToArray():e.Models,[],true)));
            }
            if(!string.IsNullOrEmpty(apiBase) && Credential(Engine.All.First(e=>e.Compatible))!=null)
                cards.Children.Add(Item("Gateway / OpenAI Compatible",T("Ключ задан","Key configured"),new("",gatewayModels,[],true)));
            foreach(var row in connections.Rows.Where(c=>c.Protocol!="native"))
                cards.Children.Add(Item(row.Title,!row.Enabled?T("Отключено","Disabled"):row.Accepts(connections.Key(row))?
                    T("Настроено","Configured"):T("Проверьте настройки","Check configuration"),new("",row.Models,[],true)));
            await Task.WhenAll(checks);
            if(closed.IsCancellationRequested) return;
            timestamp.Text=DateTime.Now.ToString("T");
            refresh.IsEnabled=true;
        }
        var panel=new DockPanel{Margin=new Thickness(16)};
        var top=Row(refresh,Action(T("Готово","Done"),()=>dialog.Close()),timestamp);
        top.Margin=new Thickness(0,0,0,12);
        DockPanel.SetDock(top,Dock.Top);
        panel.Children.AddRange([top,new ScrollViewer{Content=cards}]);
        dialog.Content=panel;
        refresh.Click+=async (_,_)=>await Load();
        dialog.Opened+=async (_,_)=>await Load();
        await dialog.ShowDialog(this);
    }
}
