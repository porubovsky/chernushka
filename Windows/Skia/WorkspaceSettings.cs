using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using static L10n;

sealed partial class WorkspaceWindow
{
    private bool stopRequested;
    private string[] gatewayModels = [];
    private int catalogRevision;
    private bool gatewayFiles;
    private bool gatewayRetry;
    private string gatewayModel="gemini-3.8-flash";

    private bool UsesCliAccount(Engine engine) => engine.SupportsAccount &&
        (settings.AccountModes?.GetValueOrDefault(engine.Name, settings.UseCliAccount) ?? settings.UseCliAccount);

    private bool DeepSeekUsesClaude => settings.DeepSeekTransport != "api";

    private enum MissingCliChoice { Cancel, Install, Api }

    private async Task<MissingCliChoice> MissingDeepSeekCli()
    {
        var dialog=Dialog(T("DeepSeek через Claude недоступен","DeepSeek via Claude is unavailable"),520);
        dialog.Content=new StackPanel{Margin=new Thickness(18),Spacing=10,Children={
            new TextBlock{TextWrapping=Avalonia.Media.TextWrapping.Wrap,Text=T(
                "Для DeepSeek через Claude Code нужен CLI claude. Установите Claude Code или переключите DeepSeek на прямой API.",
                "DeepSeek via Claude Code needs the claude CLI. Install Claude Code or switch DeepSeek to the direct API.")},
            Action(T("Установить Claude Code","Install Claude Code"),()=>dialog.Close(MissingCliChoice.Install)),
                Action(T("Использовать DeepSeek API","Use DeepSeek API"),()=>dialog.Close(MissingCliChoice.Api)),
                Action(T("Отмена","Cancel"),()=>dialog.Close(MissingCliChoice.Cancel))}};
        return await dialog.ShowDialog<MissingCliChoice>(this);
    }

    private bool ConnectionEnabled(Engine engine,bool account) =>
        connections.Enabled(engine,account,UsesCliAccount(engine));

    private async Task ConnectionSettings()
    {
        if (running is not null) return;
        var dialog = Dialog(T("Настройки подключения", "Connection settings"), 450);
        var panel = new StackPanel { Margin = new Thickness(18), Spacing = 10 };
        var help = new SelectableTextBlock { TextWrapping = TextWrapping.Wrap, Opacity = .8 };
        var save = Action(T("Сохранить ключ", "Save key"), () =>
        {
            SaveKey();
            help.Text = status.Text;
        });
        void Update()
        {
            key.IsVisible = save.IsVisible = !UsesAccount;
            help.Text = UsesAccount
                ? T("В терминале для входа выполни", "To sign in, run in a terminal") + $"\n{Engine.AccountCommand}"
                : Engine.Key;
        }
        if(Engine.SupportsAccount) {
            if(!connections.Rows.Any(c=>c.Id==ConnectionStore.NativeId(Engine,true))) {
                try { connections.Enable(Engine,true,UsesCliAccount(Engine)); }
                catch(Exception ex) when(ex is IOException or UnauthorizedAccessException) {status.Text="Проверьте connections.json";}
            }
            foreach(bool cli in new[]{true,false}) {
                var toggle=new CheckBox{Content=cli?T("подписка CLI","CLI subscription"):T("ключ API","API key"),
                    IsChecked=ConnectionEnabled(Engine,cli)};
                toggle.Click+=(_,_)=>{
                    try {connections.Enable(Engine,cli,toggle.IsChecked==true);RefreshRoutingCatalog();}
                    catch(Exception ex) when(ex is IOException or UnauthorizedAccessException) {
                        toggle.IsChecked=ConnectionEnabled(Engine,cli);help.Text="Проверьте connections.json";
                    }
                };
                panel.Children.Add(toggle);
            }
        }
        account.IsCheckedChanged += AccountChanged;
        void AccountChanged(object? sender, Avalonia.Interactivity.RoutedEventArgs args) => Update();
        key.HorizontalAlignment = HorizontalAlignment.Stretch;
        panel.Children.AddRange([Heading(Engine.Name), account, key, save, help,
            Action(T("Готово", "Done"), () => dialog.Close())]);
        if (Engine.Compatible && selectedAPI!=null) {
            var active=connections.Available.FirstOrDefault(c=>c.Id==selectedAPI);
            panel.Children.Add(new TextBlock{Text=active?.Title??"Подключение отключено"});
            panel.Children.Add(Action("Перейти к разовому подключению",()=>{selectedAPI=null;model.Text=gatewayModel;Save();dialog.Close();}));
        } else if (Engine.Compatible)
        {
            var address = new TextBox { Text = apiBase, PlaceholderText = "https://api.example.com/v1" };
            var id = new TextBox { Text = ModelId, PlaceholderText = T("ID модели", "Model ID") };
            address.TextChanged += (_, _) => {
                if (apiBase == address.Text) return;
                apiBase = address.Text ?? "";
                key.Text = "";
                keys.Remove(Engine);
            };
            id.TextChanged += (_, _) => model.Text = id.Text;
            panel.Children.Insert(1, address);
            panel.Children.Insert(2, id);
            var menu = new TextBlock();
            var files = new CheckBox { Content=T("Gateway · файлы и команды с подтверждением", "Gateway · files and reviewed commands"), IsChecked=gatewayFiles };
            address.TextChanged += (_,_)=>{ files.IsChecked=false; if(IsGateway(apiBase) && string.IsNullOrEmpty(id.Text)) id.Text=gatewayModel; };
            var retry = new CheckBox { Content=T("Резерв для Antigravity API", "Antigravity API fallback"), IsChecked=gatewayRetry };
            files.IsCheckedChanged += (_,_)=>gatewayFiles=files.IsChecked==true;
            retry.IsCheckedChanged += (_,_)=>gatewayRetry=retry.IsChecked==true;

            id.TextChanged += (_,_)=>{ if(IsGateway(apiBase) && id.Text?.StartsWith("gemini-")==true) gatewayModel=id.Text; };

            async void Refresh(object? sender,TextChangedEventArgs? evt) {
                int stamp=++catalogRevision;
                gatewayModels=[]; menu.Text="";
                if(!IsGateway(apiBase)||key.Text is not {Length:>=32} secret) return;
                try {
                    await Task.Delay(750);
                    if(stamp!=catalogRevision) return;
                    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                    var data=await SendChat(apiBase,secret,new {action="models"},timeout.Token);
                    if(stamp!=catalogRevision) return;
                    gatewayModels=data.GetProperty("models").EnumerateArray().Select(x=>x.GetString()).OfType<string>().Where(x=>x.Length>0).Distinct().Order().ToArray();
                    menu.Text=T("В общем списке моделей: ", "In model picker: ")+gatewayModels.Length;
                    if(data.TryGetProperty("warnings",out var warnings))
                        menu.Text+=" "+Mask(string.Join(", ",warnings.EnumerateArray().Select(x=>x.GetString())),secret);
                    if(!gatewayModels.Contains(gatewayModel) && gatewayModels.Length>0) {
                        gatewayModel=gatewayModels.FirstOrDefault(x=>GatewayQuality(x)==0) ?? gatewayModels[0];
                        if(Engine.Compatible) id.Text=gatewayModel;
                        Save();
                    }
                } catch(GatewayException ex) {if(stamp==catalogRevision)help.Text=ex.Message;} catch { if(stamp==catalogRevision) help.Text=T("Проверьте секрет и обновите Code.gs для каталога.", "Check secret and update Code.gs for catalog."); }
            }
            key.TextChanged+=Refresh;
            dialog.Closed+=(_,_)=>{key.TextChanged-=Refresh; Save();};
            Refresh(null,null);
            panel.Children.Insert(3,menu);
            panel.Children.Insert(4,files);
            panel.Children.Insert(5,retry);
        }
        Update();
        if (Engine.Compatible) {
            save.IsVisible = false;
            if(selectedAPI!=null) key.IsVisible=false;
            help.Text = T("Владелец шлюза и Google видят запросы, ответы и файлы. Обход региональных ограничений может нарушать условия Google.", "Google and the gateway owner see requests, files and responses. Bypassing regional restrictions may violate provider terms.");
        }
        panel.Children.Insert(0,Action("Провайдеры · Сторонние API",()=>{dialog.Close();_ = Providers();}));
        panel.Children.Insert(0,Action(T("Состояние подключений","Connection status"),async ()=>{dialog.Close();await ConnectionStatus();}));
        if(Engine.DeepSeek) {
            var limit=new NumericUpDown{Minimum=256,Maximum=16384,Value=settings.DeepSeekMaxTokens,Increment=256};
            var cli=new CheckBox{Content=T("Через Claude Code CLI","Via Claude Code CLI"),IsChecked=DeepSeekUsesClaude};
            var hint=new TextBlock{TextWrapping=Avalonia.Media.TextWrapping.Wrap,Opacity=.8};
            void RefreshHint() => hint.Text=cli.IsChecked==true
                ? (Engine.Find() is null
                    ? T("Claude Code CLI не найден. При запуске можно установить его или переключиться на прямой API.",
                        "Claude Code CLI not found. On launch you can install it or switch to the direct API.")
                    : T("DeepSeek работает через Claude Code CLI. Прямой API — снимите галочку.",
                        "DeepSeek runs through Claude Code CLI. Clear the checkbox for the direct API."))
                : T("DeepSeek работает через прямой API.","DeepSeek uses the direct API.");
            cli.IsCheckedChanged += (_,_) => RefreshHint();
            RefreshHint();
            panel.Children.Add(Row(new TextBlock{Text="Макс. токенов"},limit,cli));
            panel.Children.Add(hint);
            dialog.Closed+=(_,_)=>{settings=settings with {DeepSeekMaxTokens=(int)(limit.Value??16384),DeepSeekTransport=cli.IsChecked==true?"cli":"api"};Save();RefreshCliNotice();};
        }
        dialog.Content = panel;
        try { await dialog.ShowDialog(this); }
        finally
        {
            account.IsCheckedChanged -= AccountChanged;
            panel.Children.Clear();
        }
    }

    private Control TimeoutPicker()
    {
        var durations = new[] { 0, 30, 60, 120, 180, 300, 600, 900 };
        var picker = new ComboBox
        {
            ItemsSource = durations.Select(value => value == 0 ? T("Без ограничения", "Unlimited") : $"{value} {T("с", "s")}").ToArray(),
            SelectedIndex = Math.Max(0, Array.IndexOf(durations, settings.TimeoutSeconds ?? 0)),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        picker.SelectionChanged += (_, _) =>
        {
            if (picker.SelectedIndex < 0) return;
            int value = durations[picker.SelectedIndex];
            settings = settings with { TimeoutSeconds = value == 0 ? null : value };
            Save();
        };
        return new StackPanel
        {
            Spacing = 5, Children = { new TextBlock { Text = T("Лимит времени", "Time limit") }, picker }
        };
    }

    private async Task ImportGemini()
    {
        var found = await Task.Run(AntigravityHistory.Sessions);
        if (found.Count == 0)
        {
            status.Text = T("Локальная история Antigravity не найдена", "No local Antigravity history found");
            return;
        }
        settings = settings with { Sessions = (settings.Sessions ?? []).Concat(found)
            .DistinctBy(item => (item.Engine, item.Folder.ToUpperInvariant(), item.Id)).ToArray() };
        Save();
        RefreshHistory();
        if (sidebarPage == "projects") RefreshSidebar();
        status.Text = T("История Antigravity обновлена", "Antigravity history refreshed");
    }

    private async Task LoadImportedTranscript(Engine engine, Guid conversation, string folder, string id)
    {
        LocalTurn[] entries;
        loadingConversation = conversation;
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            if (engine.Name=="Claude Code") entries=await Task.Run(()=>ClaudeTranscript.Read(folder,id));
            else if (engine.Gemini) entries = await Task.Run(() => AntigravityHistory.Transcript(folder, id));
            else if(engine.Codex) {
                entries=await Task.Run(()=>RolloutHistory.Read(folder,id,timeout.Token));
                if(entries.Length==0 && engine.Find() is { } executable)
                    entries=await CodexSessions.Transcript(executable,engine.Name,folder,id,timeout.Token);
            }
            else return;
        }
        catch (Exception error) when (error is UnauthorizedAccessException or IOException or OperationCanceledException or System.Text.Json.JsonException or
            InvalidOperationException or System.ComponentModel.Win32Exception) { return; }
        finally { if (loadingConversation == conversation) loadingConversation = null; }
        if (entries.Length == 0 || conversation != chatId || running is not null) return;
        chats[(engine.Name, folder.ToUpperInvariant(), id)] = conversation;
        turns[conversation] = entries.Select(turn => (Control)StoredTurn(turn)).ToList();
        context[conversation] = entries.TakeLast(5).Select(turn => (turn.Question, turn.Answer)).ToList();
        if(engine.Name!="Claude Code") settings = settings with { Transcript = (settings.Transcript ?? []).Concat(entries.Select(entry =>
            entry with { ConversationId = conversation })).TakeLast(120).ToArray() };
        Save();
        RefreshHistory();
        ShowConversation();
    }

    private void HideConversation()
    {
        var row = history.SelectedItem as SavedSession;
        if (row is null) return;
        settings = settings with { HiddenSessions = (settings.HiddenSessions ?? []).Append(row.ProjectKey).Distinct().ToArray() };
        session = null;
        chatId = Guid.NewGuid();
        lastPrompt = null;
        repeat.IsEnabled = false;
        Save();
        RefreshHistory();
        RefreshSidebar();
        ShowConversation();
    }
}
