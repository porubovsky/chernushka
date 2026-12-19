using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

record Provider(string Id,string Name,string Protocol,string BaseURL) {
    public override string ToString()=>Name;
}
record TokenRates(double Input,double Cached,double Output) {
    public double? Estimate(int fresh,int hit,int generated) =>
        Input is >=0 and <=1e9 && Cached is >=0 and <=1e9 && Output is >=0 and <=1e9 &&
        (fresh>0 || hit>0 || generated>0) ? (fresh*Input+hit*Cached+generated*Output)/1e6 : null;
}
record Route(string ConnectionID,string ModelID);
record Connection(string Id,string Provider,string Title,string Protocol,string BaseURL,string Auth,
    string[] Models,string ModelSource,string[] Capabilities,string? TierOverride,bool Enabled,int MaxTokens=4096,string? DeviceID=null,TokenRates? Rates=null)
{
    public bool Local => Uri.TryCreate(BaseURL,UriKind.Absolute,out var uri) && uri.Host is "localhost" or "127.0.0.1" or "[::1]";
    public string Scope=>Id+":"+Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Endpoint+"\n"+Protocol)));
    public string Endpoint => Provider=="openrouter" && Protocol=="anthropic" && BaseURL.EndsWith("/api") ? BaseURL+"/v1":BaseURL;
    public bool Valid => Protocol is "openai" or "anthropic" or "gateway" && Auth=="key" &&
        Uri.TryCreate(BaseURL,UriKind.Absolute,out var uri) && (uri.Scheme=="https" || uri.Scheme=="http" && Local) &&
        uri.UserInfo=="" && uri.Query=="" && uri.Fragment=="" &&
        (Protocol=="gateway" ? Regex.IsMatch(BaseURL,@"^https://script\.google\.com/macros/s/[a-zA-Z0-9_-]+/exec$"):uri.Host!="script.google.com");
    public bool Accepts(string key)=>Valid && !key.Any(char.IsWhiteSpace) && (Local || key.Length>0) && (Protocol!="gateway" || key.Length>=32);
    public override string ToString()=>Title+" · "+(!Enabled?"выключено":!Valid?"проверьте протокол и URL":Models.Length+" моделей");
}

sealed class ConnectionStore
{
    record Registry(int Version,Connection[] Connections);
    static readonly JsonSerializerOptions Options=new(JsonSerializerDefaults.Web);
    static string FileName=>Path.Combine(Settings.DirectoryPath,"connections.json");
    static string SecretFile(string id)=>Regex.IsMatch(id,@"^[a-zA-Z0-9_-]{1,120}\z") ?
        Path.Combine(Settings.DirectoryPath,"connections",id+".bin"):throw new InvalidDataException();
    public static readonly ConnectionStore Shared=new();
    public Connection[] Rows {get;private set;}=[];
    public string Notice="";
    bool blocked;
    readonly Dictionary<string,string> keys=new();
    public string Key(Connection c)=>keys.GetValueOrDefault(c.Id)??"";
    public IEnumerable<Connection> Available=>Rows.Where(c=>c.Enabled && c.Accepts(Key(c)));
    public static Provider[] Presets() {
        using var stream=typeof(ConnectionStore).Assembly.GetManifestResourceStream("providers.json")!;
        return JsonSerializer.Deserialize<Provider[]>(stream,Options)!;
    }
    ConnectionStore() {
        if(!OperatingSystem.IsWindows()) return;
        try {
            if(File.Exists(FileName)) {
                var data=JsonSerializer.Deserialize<Registry>(File.ReadAllBytes(FileName),Options);
                if(data?.Version!=2 || data.Connections==null || data.Connections.Any(c=>c==null || c.Id==null || c.Models==null || c.Capabilities==null || c.BaseURL==null)
                    || data.Connections.DistinctBy(c=>c.Id).Count()!=data.Connections.Length) throw new InvalidDataException();
                Rows=data.Connections;
                foreach(var c in Rows) {
                    var path=SecretFile(c.Id);
                    try {if(File.Exists(path)) keys[c.Id]=Encoding.UTF8.GetString(ProtectedData.Unprotect(File.ReadAllBytes(path),null,DataProtectionScope.CurrentUser));}
                    catch(CryptographicException){Notice="Не удалось прочитать ключ";}
                }
            } else {
                foreach(var e in Engine.All.Where(e=>!e.Compatible)) {
                    if(Settings.ReadLegacyKey(e) is not string key) continue;
                    var row=new Connection("legacy-"+e.Key,e.Router?"openrouter":e.Name,e.Name,e.Router?"anthropic":"native",
                        e.Router?"https://openrouter.ai/api":"","key",e.Router ? []:e.Models,e.Router?"catalog":"presets",[],null,true);
                    StoreKey(row,key);
                    Rows=[..Rows,row];
                }
                Write(Rows);
            }
        } catch(JsonException) {
            try { File.Move(FileName,FileName+"."+Guid.NewGuid()+".bak"); } catch {blocked=true;}
            Notice="Повреждён connections.json. Проверьте резервную копию.";
        } catch(Exception) {blocked=true;Notice="Не удалось загрузить подключения";}
    }
    public static string NativeId(Engine engine,bool account) => (account?"cli-":"legacy-")+engine.Key;
    public static bool? AuthMode(Engine e,string? scope) =>
        !e.SupportsAccount ? null : scope==NativeId(e,true) ? true : scope==NativeId(e,false) ? false : null;
    public bool Enabled(Engine engine,bool account,bool legacy) =>
        Rows.FirstOrDefault(row=>row.Id==NativeId(engine,account))?.Enabled ?? (!account || legacy);
    public void Enable(Engine engine,bool account,bool enabled) {
        if(blocked) throw new IOException();
        var id=NativeId(engine,account);
        var row=Rows.FirstOrDefault(c=>c.Id==id) ?? new Connection(id,engine.Name,engine.Name,"native","",
            account?"account":"key",account?[]:engine.Models,account?"cli":"presets",[],null,true);
        Write([..Rows.Where(c=>c.Id!=id),row with {Enabled=enabled}]);
    }
    public void SaveNative(Engine e,string key) {
        if(blocked) throw new IOException();
        var c=new Connection("legacy-"+e.Key,e.Name,e.Name,"native","","key",e.Models,"presets",[],null,true);
        StoreKey(c,key);
        if(!Rows.Any(x=>x.Id==c.Id))Write([..Rows,c]);
    }
    void StoreKey(Connection c,string key) {
        var path=SecretFile(c.Id);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        if(key.Length>0) {
            var temp=path+"."+Guid.NewGuid();
            File.WriteAllBytes(temp,ProtectedData.Protect(Encoding.UTF8.GetBytes(key),null,DataProtectionScope.CurrentUser));
            File.Move(temp,path,true);
        } else File.Delete(path);
        keys[c.Id]=key;
    }
    void Write(Connection[] next) {
        Directory.CreateDirectory(Settings.DirectoryPath);
        var temp=FileName+"."+Guid.NewGuid();
        File.WriteAllBytes(temp,JsonSerializer.SerializeToUtf8Bytes(new Registry(2,next),Options));
        File.Move(temp,FileName,true);
        Rows=next;
    }
    public void Save(Connection c,string key,bool delete=false) {
        if(blocked || !delete && (string.IsNullOrWhiteSpace(c.Title) || c.DeviceID is {Length:>0} && !Regex.IsMatch(c.DeviceID,@"^[a-zA-Z0-9_-]{1,48}\z") || !c.Accepts(key) || key.Length>0 && (c.BaseURL+c.Title+c.DeviceID+string.Join(",",c.Models)).Contains(key))) throw new GatewayException("config");
        var old=Key(c);
        StoreKey(c,delete?"":key);
        var next=Rows.Where(x=>x.Id!=c.Id).ToArray();
        try { Write(delete ? next:[..next,c]); } catch {StoreKey(c,old);throw;}
    }
}

sealed class GatewayException(string code,int status=0,string detail="") : InvalidOperationException(code switch {
    "auth"=>"Ключ отклонён (401/403). Проверьте ключ, права и время устройства.",
    "quota"=>"Квота или лимит частоты (429).","budget"=>"Дневной бюджет исчерпан.",
    "region"=>"Регион отклонён. Проверьте настройки Gateway и условия провайдера.",
    "model"=>"Модель недоступна для этого ключа.","network"=>"Нет соединения или TLS.",
    "timeout"=>"Превышено время ожидания.","config"=>"Проверьте адрес, ключ и модель.",
    "size"=>"Запрос превышает лимит 420000 символов.","messages"=>"Проверьте историю вызовов инструментов.",
    _=>"Неожиданный формат ответа."})
{
    public string Code=>code;
    public int Status=>status;
    public string Detail=>detail;
    public static GatewayException Http(int n)=>new(n switch{401 or 403=>"auth",429=>"quota",404=>"model",408 or 504=>"timeout",>=500=>"network",_=>"protocol"},n);
}

sealed partial class WorkspaceWindow {
    readonly ConnectionStore connections=ConnectionStore.Shared;
    string? selectedAPI;
    async Task Providers() {
        var dialog=Dialog("Провайдеры · Сторонние API",650);
        dialog.MaxHeight=720;
        var presets=ConnectionStore.Presets();
        var list=new ComboBox{ItemsSource=connections.Rows.Where(c=>c.Protocol!="native").ToArray()};
        var preset=new ComboBox{ItemsSource=presets};
        var protocol=new ComboBox{ItemsSource=new[]{"openai","anthropic","gateway"}};
        var title=new TextBox{PlaceholderText="Название"};
        var url=new TextBox{PlaceholderText="Base URL"};
        var keyBox=new TextBox{PasswordChar='●',PlaceholderText="Ключ"};
        var models=new TextBox{PlaceholderText="Модели через запятую"};
        var device=new TextBox{PlaceholderText="ID устройства Gateway (необязательно)"};
        var limit=new NumericUpDown{Minimum=256,Maximum=16384,Value=4096,Increment=256};
        var prices=new[]{"Ввод","Кэш","Вывод"}.Select(label=>new TextBox{Watermark=label,Width=95}).ToArray();
        TokenRates? Rates() {
            if(prices.All(p=>string.IsNullOrWhiteSpace(p.Text)))return null;
            var numbers=prices.Select(p=>double.Parse((p.Text??"").Replace(',','.'),System.Globalization.CultureInfo.InvariantCulture)).ToArray();
            var rates=new TokenRates(numbers[0],numbers[1],numbers[2]);
            return rates.Estimate(1,1,1)==null ? throw new FormatException() : rates;
        }
        var tier=new ComboBox{ItemsSource=new[]{"Авто","Экономный","Стандартный","Премиум"},SelectedIndex=0};
        string?[] tiers=[null,"economical","standard","premium"];
        var enabled=new CheckBox{Content="Включено",IsChecked=true};
        bool loading=false;
        var jsonMode=new CheckBox{Content="Ответ в JSON"};
        var reasoning=new CheckBox{Content="Усиленные рассуждения"};
        protocol.SelectionChanged+=(_,_)=> {
            jsonMode.IsEnabled=reasoning.IsEnabled=protocol.SelectedItem as string=="openai";
            if(!loading)jsonMode.IsChecked=reasoning.IsChecked=false;
        };
        var tools=new CheckBox{Content="Инструменты проекта с подтверждением команд"};
        var note=new TextBlock{Text=connections.Notice,TextWrapping=TextWrapping.Wrap};
        var warn=new TextBlock{Text="Владелец шлюза и Google видят запросы, ответы и файлы. Обход региональных ограничений может нарушать условия Google.",TextWrapping=TextWrapping.Wrap};
        var id=Guid.NewGuid().ToString();
        string source="manual";
        url.TextChanging+=(_,_)=>{if(!loading){keyBox.Text="";tools.IsChecked=jsonMode.IsChecked=reasoning.IsChecked=false;}};
        protocol.SelectionChanged+=(_,_)=>warn.IsVisible=device.IsVisible=protocol.SelectedItem as string=="gateway";
        preset.SelectionChanged+=(_,_)=>{
            if(loading || preset.SelectedItem is not Provider p)return;
            id=Guid.NewGuid().ToString();list.SelectedIndex=-1;source="manual";
            protocol.SelectedItem=p.Protocol;title.Text=p.Name;url.Text=p.BaseURL;keyBox.Text=models.Text=device.Text="";
            foreach(var field in prices)field.Text="";tools.IsChecked=jsonMode.IsChecked=reasoning.IsChecked=false;enabled.IsChecked=true;tier.SelectedIndex=0;limit.Value=4096;
        };
        list.SelectionChanged+=(_,_)=>{
            if(list.SelectedItem is not Connection c)return;
            loading=true;id=c.Id;source=c.ModelSource;
            preset.SelectedItem=presets.FirstOrDefault(p=>p.Id==c.Provider)??presets.Last();
            protocol.SelectedItem=c.Protocol;title.Text=c.Title;url.Text=c.BaseURL;keyBox.Text=connections.Key(c);
            prices[0].Text=c.Rates?.Input.ToString();prices[1].Text=c.Rates?.Cached.ToString();prices[2].Text=c.Rates?.Output.ToString();
            jsonMode.IsChecked=c.Capabilities.Contains("json");reasoning.IsChecked=c.Capabilities.Contains("reasoning");
            device.Text=c.DeviceID;models.Text=string.Join(", ",c.Models);tools.IsChecked=c.Capabilities.Contains("tools");
            tier.SelectedIndex=Math.Max(0,Array.IndexOf(tiers,c.TierOverride));enabled.IsChecked=c.Enabled;limit.Value=c.MaxTokens;loading=false;
        };
        preset.SelectedIndex=0;
        Connection Draft()=>new(id,((Provider)preset.SelectedItem!).Id,title.Text??"",protocol.SelectedItem as string??"",url.Text?.TrimEnd('/')??"","key",
            (models.Text??"").Split([',',' ','\n'],StringSplitOptions.RemoveEmptyEntries|StringSplitOptions.TrimEntries).Distinct().ToArray(),
            source,new[]{"tools","json","reasoning"}.Where(name=>name switch {
                "tools"=>tools.IsChecked==true,"json"=>jsonMode.IsEnabled && jsonMode.IsChecked==true,
                _=>reasoning.IsEnabled && reasoning.IsChecked==true}).ToArray(),tiers[Math.Max(0,tier.SelectedIndex)],enabled.IsChecked==true,(int)(limit.Value??4096),device.Text);
        async Task Check() {
            try {
                var c=Draft();var secret=keyBox.Text??"";
                if(!c.Accepts(secret))throw new GatewayException("config");
                using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(30));
                string[] ids;
                string warnings="";
                if(c.Protocol=="gateway") {
                    var data=await SendChat(c.Endpoint,secret,new {action="models"},timeout.Token,c.DeviceID);
                    ids=data.GetProperty("models").Deserialize<string[]>()!;
                    if(data.TryGetProperty("warnings",out var w)) warnings=string.Join(", ",w.Deserialize<string[]>()??[]);
                } else {
                    using var get=new HttpRequestMessage(HttpMethod.Get,c.Endpoint.TrimEnd('/')+"/models");
                    if(c.Protocol=="anthropic" && c.Provider!="openrouter") {
                        get.Headers.Add("x-api-key",secret);get.Headers.Add("anthropic-version","2023-06-01");
                    } else if(secret!="")get.Headers.Authorization=new("Bearer",secret);
                    using var response=await ChatClient.SendAsync(get,timeout.Token);
                    if(!response.IsSuccessStatusCode)throw GatewayException.Http((int)response.StatusCode);
                    using var doc=JsonDocument.Parse(await response.Content.ReadAsStringAsync(timeout.Token));
                    ids=doc.RootElement.GetProperty("data").EnumerateArray().Select(x=>x.GetProperty("id").GetString()).OfType<string>().Distinct().Order().ToArray();
                }
                if(id!=c.Id || keyBox.Text!=secret || url.Text?.TrimEnd('/')!=c.BaseURL)return;
                if(ids.Length>0){models.Text=Mask(string.Join(", ",ids),secret);source="catalog";}
                note.Text=Mask($"OK · {ids.Length} моделей "+warnings,secret);
            } catch(GatewayException ex){note.Text=ex.Message;}
              catch(OperationCanceledException){note.Text="Таймаут";}
              catch(HttpRequestException ex){note.Text=ex.HttpRequestError==HttpRequestError.NameResolutionError?"DNS":"Нет соединения или TLS";}
              catch {note.Text="Неожиданный формат ответа";}
        }
        async Task Remove() {
            if(list.SelectedItem is not Connection c)return;
            var confirm=Dialog("Удалить подключение и ключ?",380);
            confirm.Content=Row(Action("Удалить",()=>confirm.Close(true)),Action("Отмена",()=>confirm.Close(false)));
            if(!await confirm.ShowDialog<bool>(dialog))return;
            try {connections.Save(c,"",true);dialog.Close();} catch {note.Text="Ошибка удаления";}
        }
        void Store() {
            try {
                var c=Draft() with {Rates=Rates()};connections.Save(c,keyBox.Text??"");
                if(c.Enabled && c.Models.Length>0) {automatic.IsChecked=false;SelectModel(new(Engine.All.First(e=>e.Compatible),c.Models[0],c.Title,ConnectionID:c.Id));}
                dialog.Close();
            } catch(FormatException){note.Text="Введите три неотрицательные цены или оставьте все поля пустыми";} catch {note.Text="Проверьте ключ, адрес и настройки";}
        }
        dialog.Content=new ScrollViewer{Content=new StackPanel{Margin=new Thickness(16),Spacing=8,Children={
            Row(list,Action("+ Добавить",()=>{preset.SelectedIndex=-1;preset.SelectedIndex=0;})),
            Row(preset,protocol),title,url,device,warn,keyBox,
            Action("Показать ключ на 5 с",async ()=>{keyBox.PasswordChar='\0';await Task.Delay(5000);keyBox.PasswordChar='●';}),
            models,Row(tier,new TextBlock{Text="Макс. токенов"},limit),
            Row(new TextBlock{Text="USD за 1 млн токенов"},prices[0],prices[1],prices[2]),enabled,tools,Row(jsonMode,reasoning),note,
            Row(Action("Проверить и загрузить",Check),Action("Сохранить",Store),Action("Удалить",Remove))
        }}};
        await dialog.ShowDialog(this);
    }
}
