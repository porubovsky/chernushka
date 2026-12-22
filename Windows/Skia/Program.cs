using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Controls.Primitives;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Styling;
using Avalonia.Themes.Fluent;
using static L10n;

static class L10n
{
    public static bool IsEnglish { get; set; }
    public static string T(string ru, string en) => IsEnglish ? en : ru;
}

sealed class DesktopApp : Application
{
    internal const string InterfaceFont = "Segoe UI";

    [STAThread]
    public static void Main(string[] args) {
        if(args.Length==2 && args[0]=="--team-mcp" && args[1] is ("cli" or "teamo")) {
            TeamBridge.Serve(args[1]).GetAwaiter().GetResult();return;
        }
        AppBuilder.Configure<DesktopApp>()
        .UsePlatformDetect().With(new FontManagerOptions { DefaultFamilyName = InterfaceFont })
        .StartWithClassicDesktopLifetime(args);
    }

    public override void Initialize()
    {
        Styles.Add(new FluentTheme());
        Styles.Add(new Style(selector => selector.OfType<Button>())
        {
            Setters = { new Setter(Button.CornerRadiusProperty, new CornerRadius(8)),
                new Setter(Button.PaddingProperty, new Thickness(12, 7)),
                new Setter(Button.FontWeightProperty, FontWeight.Medium) }
        });
        Styles.Add(new Style(selector => selector.OfType<ComboBox>())
        {
            Setters = { new Setter(ComboBox.CornerRadiusProperty, new CornerRadius(8)),
                new Setter(ComboBox.MinHeightProperty, 34d),
                new Setter(ComboBox.FontWeightProperty, FontWeight.Medium) }
        });
        Styles.Add(new Style(selector => selector.OfType<TextBox>())
        {
            Setters = { new Setter(TextBox.CornerRadiusProperty, new CornerRadius(9)),
                new Setter(TextBox.PaddingProperty, new Thickness(11, 8)) }
        });
    }

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
        {
            var settings = Settings.Read();
            IsEnglish = settings.Language == "en";
            var check = Environment.GetCommandLineArgs();
            if (check.Length == 3 && check[1] == "--capture-visual-check")
            {
                var window = new WorkspaceWindow(new Settings(Language: "ru"));
                desktop.MainWindow = window;
                window.Opened += async (_, _) =>
                {
                    try { await window.CaptureVisualCheck(check[2]); desktop.Shutdown(); }
                    catch (Exception error)
                    {
                        Directory.CreateDirectory(check[2]);
                        File.WriteAllText(Path.Combine(check[2], "error.txt"), error.ToString());
                        desktop.Shutdown(1);
                    }
                };
            }
            else desktop.MainWindow = new WorkspaceWindow(settings);
        }
        base.OnFrameworkInitializationCompleted();
    }
}

sealed partial class WorkspaceWindow : Window
{
    private static readonly FontFamily DisplayFont = new("Segoe UI");
    private readonly ProgressBar busy = new() { Width = 46, Height = 3, IsVisible = false, VerticalAlignment = VerticalAlignment.Center };
    private Settings settings;
    private readonly Grid shell = new() { ClipToBounds = true, RowDefinitions = new("Auto,*"), RowSpacing = 14, Margin = new(16) };
    private readonly Grid body = new() { ColumnDefinitions = new("Auto,*"), ColumnSpacing = 15 };
    private readonly Grid canvas = new() { RowDefinitions = new("Auto,*,Auto"), RowSpacing = 12 };
    private readonly ScrollViewer sidebarScroll = new() { HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
    private readonly StackPanel sidebar = new() { Width = 248, Spacing = 10 };
    private readonly WrapPanel toolbar = new();
    private readonly StackPanel transcript = new() { Spacing = 12 };
    private readonly ScrollViewer scroll = new() { HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
    private readonly TextBlock status = new() { FontSize = 12, FontWeight = FontWeight.SemiBold, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock elapsed = new() { FontSize = 12, FontFamily = FontFamily.Parse("Consolas") };
    private readonly Avalonia.Threading.DispatcherTimer clock = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly System.Diagnostics.Stopwatch stopwatch = new();
    private readonly TextBlock project = new() { FontWeight = FontWeight.Bold, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock referenceLabel = new() { TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBox key = new() { PasswordChar = '●' };
    private readonly TextBox request = new() { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 58, MaxHeight = 110 };
    private readonly TextBox scope = new();
    private readonly ComboBox provider = new() { ItemsSource = Engine.All, SelectedIndex = 0 };
    private readonly ComboBox googleImageModel = new() { IsEditable = true };
    private readonly (string Name, string Id)[] imageModels = [
        ("Nano Banana 3", ImageGeneration.GoogleModel),
        ("Nano Banana 2.1", "gemini-nano-banana-2.1"),
        ("Nano Banana 2", "gemini-3.1-flash-image")
    ];
    private (string Name, string Id)[] discoveredImageModels = [];
    private readonly TextBlock selectedImageId = new() { FontSize = 12 };
    private readonly TextBlock imageCatalogStatus = new() { TextWrapping = TextWrapping.Wrap, IsVisible = false, FontSize = 12 };
    private string GoogleImageSelection => imageModels.Concat(discoveredImageModels).FirstOrDefault(item =>
        item.Name == googleImageModel.Text).Id ?? googleImageModel.Text?.Trim() ?? "";
    private readonly ComboBox model = new() { IsEditable = true };
    private readonly Dictionary<(string, string), string> modelCatalog = new();
    private readonly ComboBox effort = new() { ItemsSource = new[] { "" }, SelectedIndex = 0 };
    private string ModelId => (!string.IsNullOrWhiteSpace(model.Text) ? model.Text : model.SelectedItem as string ?? "").Trim();
    private readonly ComboBox profile = new() { SelectedIndex = 0 };
    private readonly ComboBox history = new();
    private readonly ToggleSwitch allCommands = new();
    private readonly ToggleSwitch allFolders = new();
    private readonly ToggleSwitch outsideSandbox = new();
    private readonly ToggleSwitch web = new();
    private Guid? loadingConversation;
    private readonly Dictionary<Guid, List<(string Question, string Answer)>> context = new();
    private readonly Dictionary<(string Provider, string Folder, string Session), Guid> chats = new();
    private readonly Dictionary<Guid, RoutingTask> routingTasks = new();
    private readonly Dictionary<Guid, (string Provider, string Model, string? Session)> routes = new();
    private Guid chatId = Guid.NewGuid();
    private readonly ToggleSwitch account = new();
    private readonly ComboBox reviewers=new(){ItemsSource=new[]{"Codex","+ Claude Code / Antigravity","+ TeamoRouter · Opus / Helium ($)"},SelectedIndex=0,IsVisible=false};
    private readonly CheckBox teamMode = new() { Content=T("Команда","Team"), IsVisible=false };
    private bool Planning => !image && profile.SelectedIndex != 1;
    private readonly Button send = new();
    private readonly Button stop = new() { IsVisible = false };
    private readonly Button repeat = new() { IsEnabled = false };
    private readonly Dictionary<Guid, List<Control>> turns = new();
    private readonly Dictionary<Engine, string> keys = new();
    private Engine? lastEngine;
    private bool changingProvider;
    private string? session;
    private string? reference;
    private string? promptOverride;
    private string agentDraft = "", imageDraft = "";
    private string? agentPromptOverride, imagePromptOverride, agentPrevious, imagePrevious;
    private string? draftSession;
    private Engine? draftAgentEngine, draftImageEngine;
    private string? draftAgentEffort;
    private Action<bool>? changeMode;
    private string? draftAgentModel;
    private Guid agentChat;
    private Guid imageChat = Guid.NewGuid();
    private bool changingMode;
    private readonly TextBlock activeOverride = new() { TextWrapping = TextWrapping.Wrap, FontSize = 12 };
    private Button? resetOverride;
    private void UpdatePromptLabel()
    {
        activeOverride.Text = promptOverride is null ? "" : T(
            "Следующий запуск отправит изменённый текст. «Повторить» отправит прежний запрос.",
            "The next run will send the edited text. Repeat resends the previous request.");
        activeOverride.IsVisible = promptOverride is not null;
        if (resetOverride is not null) resetOverride.IsVisible = promptOverride is not null;
    }
    private void ClearPromptOverride() { promptOverride = null; UpdatePromptLabel(); }

    private string? lastPrompt;
    private CancellationTokenSource? running;
    private string apiBase = "";
    private bool image;
    private bool updatingHistory;
    private StackPanel? sidebarItems;
    private Action? updateLayout;

    private string sidebarPage = "projects";
    private Engine Engine => (Engine)provider.SelectedItem!;
    private bool UsesAccount => !image && UsesCliAccount(Engine);
    private (string, string, string) SessionKey => (Engine.Name, settings.Folder.ToUpperInvariant(), session ?? "");

    public WorkspaceWindow(Settings settings)
    {
        settings = settings with { AutomaticModel=false };
        this.settings = settings;
        if(settings.GatewayUrl is string url && IsGateway(url)) apiBase=url;
        gatewayModel=settings.GatewayModel ?? gatewayModel;
        selectedAPI=settings.SelectedAPI;
        gatewayRetry=settings.GatewayRetry;
        InstallWorkspaceStyles();

        Title = "Chernushka 4.2.1";
        Width = 1160;
        Height = 800;
        MinWidth = 800;
        MinHeight = 620;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        FontFamily = new FontFamily(DesktopApp.InterfaceFont);
        FontSize = 14;
        try { Icon = new WindowIcon(Avalonia.Platform.AssetLoader.Open(new Uri("avares://Chernushka/PoruBot.ico"))); }
        catch (IOException) { }

        profile.ItemsSource = new[] { "Plan", "Build" };
        ToolTip.SetTip(profile,T("Plan — анализ без правок. Build — выполнение задачи с разрешёнными правками.","Plan inspects without edits. Build can make permitted changes."));
        profile.SelectedIndex = 0;
        request.PlaceholderText = T("Опишите, что нужно сделать", "Describe what you need done");
        scope.PlaceholderText = T("Файлы, границы и критерий готовности", "Files, scope, and completion criteria");
        send.Content = T("▶  Запустить", "▶  Run");
        send.Classes.Add("accent");
        stop.Content = T("■  Остановить", "■  Stop");
        repeat.Content = T("↻  Повторить", "↻  Repeat");
        status.Text = T("Готов к запуску", "Ready");

        allCommands.Content = T("Все команды", "All commands");
        allFolders.Content = T("Все доступные папки", "All accessible folders");
        outsideSandbox.Content = T("Команды без песочницы", "Commands outside sandbox");

        web.Content = T("Доступ к веб-инструментам", "Allow web tools");
        web.IsChecked = settings.AllowWeb;
        account.Content = T("Вручную · аккаунт CLI", "Manual · CLI account");
        allCommands.IsChecked = settings.AllCommands;
        allFolders.IsChecked = settings.AllFolders;
        outsideSandbox.IsChecked = settings.OutsideSandbox;
        account.IsChecked = settings.UseCliAccount;

        googleImageModel.ItemsSource = imageModels.Select(item => item.Name).ToArray();
        var savedImageModel = settings.GoogleImageModelId ?? ImageGeneration.GoogleModel;
        var savedImageIndex = Array.FindIndex(imageModels, item => item.Id == savedImageModel);
        googleImageModel.SelectedIndex = savedImageIndex;
        googleImageModel.Text = savedImageIndex < 0 ? savedImageModel : imageModels[savedImageIndex].Name;
        googleImageModel.MinWidth = 220;
        googleImageModel.PlaceholderText = T("Модель или ID Gemini API", "Model or Gemini API ID");
        googleImageModel.IsVisible = false;
        googleImageModel.PropertyChanged += (_, args) =>
        {
            if (args.Property == ComboBox.TextProperty) UpdateGoogleImageModelId();
        };
        UpdateGoogleImageModelId();
        var catalogPanel = new StackPanel { Spacing = 4, Children = { googleImageModel, selectedImageId, imageCatalogStatus,
            Action(T("Обновить каталог", "Refresh catalog"), RefreshImageCatalog) } };
        var composition = new StackPanel { Spacing = 8 };
        var modelBar = new WrapPanel();
        var chooseModel=Action(T("Модели","Models"),PickModel);
        ToolTip.SetTip(teamMode,T("Астра может подключать Luna и Sol для сложных задач. Расход токенов может вырасти.","Astra may delegate to Luna and Sol. May use more tokens."));
        reviewers.SelectionChanged+=(_,_)=>{lastPrompt=null;repeat.IsEnabled=false;};
        teamMode.IsCheckedChanged+=(_,_)=>{
            chooseModel.IsVisible=teamMode.IsChecked!=true;
            reviewers.IsVisible=!chooseModel.IsVisible;
            if(!reviewers.IsVisible)reviewers.SelectedIndex=0;
            teamMode.Content=teamMode.IsChecked==true?"Astra + Luna + Sol":T("Команда","Team");
            lastPrompt=null;repeat.IsEnabled=false;
        };
        modelBar.Children.AddRange([engineChoice,chooseModel,teamMode,reviewers,profile]);
        foreach (var item in modelBar.Children) item.Margin = new Thickness(0, 2, 6, 2);
        var referenceRow = Row(Action(T("Добавить образец…", "Add reference…"), async () =>
        {
            var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
            {
                FileTypeFilter = [new FilePickerFileType("PNG, JPEG, WebP") { Patterns = ["*.png", "*.jpg", "*.jpeg", "*.webp"] }]
            });
            if (files.FirstOrDefault()?.TryGetLocalPath() is { } path)
            {
                reference = path;
                referenceLabel.Text = Path.GetFileName(path);
            }
        }), Action(T("Убрать", "Remove"), () =>
        {
            reference = null;
            referenceLabel.Text = "";
        }), referenceLabel);
        resetOverride = Action(T("Сбросить замену", "Reset override"), ClearPromptOverride);
        resetOverride.IsVisible = false;
        var runActions = new WrapPanel { HorizontalAlignment = HorizontalAlignment.Right };
        runActions.Children.AddRange([Action(T("Текст для отправки", "Text to send"), () => EditPrompt()),
            resetOverride, repeat, stop, send]);
        foreach (var action in runActions.Children) action.Margin = new Thickness(5, 2, 0, 2);
        activeOverride.IsVisible = false;
        composition.Children.AddRange([catalogPanel, modelBar, request, scope, referenceRow, activeOverride, runActions]);
        composition.Children[^1].HorizontalAlignment = HorizontalAlignment.Right;
        scroll.Content = transcript;
        canvas.Children.AddRange([new StackPanel { Spacing = 4, Children = { toolbar, chatFilter } }, scroll, composition]);
        Grid.SetRow(scroll, 1);
        Grid.SetRow(composition, 2);

        void RefreshLayout()
        {
            toolbar.Children.Clear();
            toolbar.Children.AddRange([
                Action(T("Агент", "Agent"), () => ChangeMode(false), !image),
                Action(T("Картинка", "Image"), () => ChangeMode(true), image),
                Action(T("Проекты", "Projects"), () => ToggleSidebar("projects")),
                Action(T("Настройки", "Settings"), () => ToggleSidebar("settings")),
                Action("Git", ShowChanges), Action(T("Шаблон…", "Template…"), () => EditPrompt(true))
            ]);
            modelBar.IsVisible = !image;
            if (image) toolbar.Children.Add(Action(Engine.Gemini ? "Google" : "OpenAI", () => ToggleSidebar("settings")));
            if (!image) toolbar.Children.Add(Action(T("Файлы", "Files"), EditProjectFile));
            foreach (var control in toolbar.Children) control.Margin = new Thickness(0, 0, 6, 6);
            profile.IsVisible = !image;
            toolbar.Children[5].IsVisible = !image && ProfileKey.Length > 0;
            scope.IsVisible = !image && profile.SelectedIndex > 0;
            referenceRow.IsVisible = image;
            catalogPanel.IsVisible = googleImageModel.IsVisible = image && Engine.Gemini;
            imageCatalogStatus.IsVisible = googleImageModel.IsVisible && !string.IsNullOrEmpty(imageCatalogStatus.Text);
            transcript.MaxWidth = 940;
            Grid.SetRow(composition, 2);
            Grid.SetRow(scroll, 1);
            canvas.RowDefinitions[1].Height = new GridLength(1, GridUnitType.Star);
            canvas.RowDefinitions[2].Height = GridLength.Auto;
            RefreshSidebar();
        }
        updateLayout = RefreshLayout;
        void ToggleSidebar(string page)
        {
            sidebarPage = sidebarPage == page ? "" : page;
            RefreshSidebar();
        }
        void ChangeMode(bool value)
        {
            if (running is not null || image == value) return;
            ResetFilter();
            changingMode = true;
            if (value)
            {
                agentDraft = request.Text ?? "";
                agentPromptOverride = promptOverride;
                agentPrevious = lastPrompt;
                agentChat = chatId;
                draftSession = session;
                draftAgentEngine = Engine;
                draftAgentEffort = effort.SelectedItem as string;
                draftAgentModel = model.Text ?? model.SelectedItem as string;
            }
            else
            {
                imageDraft = request.Text ?? "";
                draftImageEngine = Engine;
                imagePromptOverride = promptOverride;
                imagePrevious = lastPrompt;
                imageChat = chatId;
            }
            image = value;
            provider.ItemsSource = value ? Engine.All.Where(item => item.Gemini || item.Codex).ToArray() : Engine.All;
            provider.SelectedItem = value ? draftImageEngine ?? Engine.All.First(item => item.Gemini) : draftAgentEngine ?? Engine.All[0];
            chatId = value ? imageChat : agentChat;
            session = value ? null : draftSession;
            if (!value && draftAgentModel is { } previousModel)
            {
                model.SelectedIndex = -1;
                model.Text = previousModel;
                UpdateThinkingChoices(draftAgentEffort);
            }
            request.Text = value ? imageDraft : agentDraft;
            promptOverride = value ? imagePromptOverride : agentPromptOverride;
            lastPrompt = value ? imagePrevious : agentPrevious;
            repeat.IsEnabled = lastPrompt is not null;
            changingMode = false;
            UpdatePromptLabel();
            if (image && Engine.Gemini) _ = RefreshImageCatalog();
            RefreshHistory();
            RefreshLayout();
            ShowConversation();
        }
        changeMode = ChangeMode;
        var language = new ComboBox { ItemsSource = new[] { "Русский", "English" }, SelectedIndex = IsEnglish ? 1 : 0 };
        language.SelectionChanged += (_, _) =>
        {
            settings = settings with { Language = language.SelectedIndex == 1 ? "en" : "ru" };
            Save();
            status.Text = T("Язык изменится после перезапуска", "Language changes after restarting");
        };
        var appearanceButton = Action("◐", ShowAppearance);
        ToolTip.SetTip(appearanceButton, T("Оформление", "Appearance"));
        var appTitle = Row(new Image { Width = 32, Height = 32 }, new TextBlock
        {
            Text = "Chernushka", FontSize = 21, FontFamily = DisplayFont, VerticalAlignment = VerticalAlignment.Center
        });
        using (var iconStream = typeof(WorkspaceWindow).Assembly.GetManifestResourceStream("WorkspaceIcon.png"))
            if (iconStream is not null && appTitle.Children[0] is Image mark)
                mark.Source = Avalonia.Media.Imaging.Bitmap.DecodeToWidth(iconStream, 64);
        var historyButton = Action("↶", RunHistory);
        ToolTip.SetTip(historyButton, T("История запусков", "Run history"));
        Avalonia.Automation.AutomationProperties.SetName(historyButton, T("История запусков", "Run history"));
        var header = new Grid { ColumnDefinitions = new("Auto,*,Auto"), ColumnSpacing = 14 };
        header.Children.AddRange([appTitle, Row(Action(T("Команды  Ctrl+K", "Commands  Ctrl+K"), CommandPalette), appearanceButton, language, historyButton)]);
        Grid.SetColumn(header.Children[1], 2);
        var statusRow = new Grid { ColumnDefinitions = new("*,Auto"), ColumnSpacing = 12 };
        statusRow.Children.AddRange([status, Row(busy, elapsed)]);
        Grid.SetColumn(statusRow.Children[1], 1);
        clock.Tick += (_, _) => UpdateElapsed();
        sidebarScroll.Content = sidebar;
        body.Children.AddRange([sidebarScroll, canvas]);
        shell.SizeChanged += (_, args) =>
        {
            header.MaxWidth = args.NewSize.Width;
            body.MaxWidth = args.NewSize.Width;
        };
        Grid.SetColumn(canvas, 1);
        Grid.SetRow(body, 1);
        shell.Children.AddRange([new StackPanel { Spacing = 7, Children = { Card(header), statusRow } }, body]);
        Content = shell;
        projectFilter.TextChanged += (_, _) => RefreshProjects();
        chatFilter.TextChanged += (_, _) => FilterTranscript();
        AddHandler(KeyDownEvent, async (_, e) =>
        {
            if (e.KeyModifiers == Avalonia.Input.KeyModifiers.Control && e.Key == Avalonia.Input.Key.K)
            { e.Handled = true; await CommandPalette(); }
            else if (!image && e.KeyModifiers == Avalonia.Input.KeyModifiers.Control && e.Key == Avalonia.Input.Key.F)
            { e.Handled = true; FindInChat(); }
            else if (e.Key == Avalonia.Input.Key.Escape && chatFilter.IsVisible)
            { e.Handled = true; ResetFilter(); request.Focus(); }
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);

        ConfigureEngineChoice();
        request.KeyDown += (_, args) =>
        {
            if (args.Key == Avalonia.Input.Key.Enter && args.KeyModifiers == Avalonia.Input.KeyModifiers.Control)
            { args.Handled = true; _ = Run(); }
        };
        model.SelectionChanged += (_, _) => UpdateThinkingChoices();
        model.PropertyChanged += (_, args) => { if (args.Property == ComboBox.TextProperty) UpdateThinkingChoices(); };
        effort.ItemTemplate = new Avalonia.Controls.Templates.FuncDataTemplate<string>((level, _) => new TextBlock
        {
            Text = level switch
            {
                "" => T("По умолчанию", "Default"), "none" => T("Без размышлений", "None"),
                "minimal" => T("Минимальный", "Minimal"), "low" => T("Низкий", "Low"),
                "medium" => T("Средний", "Medium"), "high" => T("Высокий", "High"),
                "xhigh" => T("Очень высокий", "Extra high"), "max" => T("Максимальный", "Maximum"),
                _ => level
            }
        });
        provider.SelectionChanged += (_, _) => { ChangeProvider(); SynchronizeEngineChoice(); RefreshRoutingCatalog(); catalogPanel.IsVisible = image && provider.SelectedItem is Engine { Gemini: true }; };
        profile.SelectionChanged += (_, _) => {
            scope.IsVisible=!image && !Planning;
            scope.Text="";
            toolbar.Children[5].IsVisible=!image;
            lastPrompt=null;
            repeat.IsEnabled=false;
            ClearPromptOverride();
        };
        request.PropertyChanged += (_, args) => { if (args.Property == TextBox.TextProperty && !changingMode) ClearPromptOverride(); };
        scope.TextChanged += (_, _) => { if (!changingMode) ClearPromptOverride(); };
        history.ItemTemplate = new Avalonia.Controls.Templates.FuncDataTemplate<object>((item, _) =>
            item is SavedSession saved
                ? new StackPanel
                {
                    Spacing = 2,
                    Children =
                    {
                        new TextBlock { Text = saved.Title, FontWeight = FontWeight.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis },
                        new TextBlock { Text = saved.Engine, FontSize = 12, Foreground = hintText }
                    }
                }
                : new TextBlock { Text = item?.ToString(), TextTrimming = TextTrimming.CharacterEllipsis });
        history.SelectionChanged += async (_, _) =>
        {
            if (!updatingHistory && running is null)
                await OpenSession(history.SelectedItem as SavedSession);
        };
        foreach (var item in new[] { allCommands, allFolders, outsideSandbox, account, web })
            item.IsCheckedChanged += (_, _) => SaveAccess();
        send.Click += async (_, _) => await Run();
        stop.Click += (_, _) => { stopRequested = true; running?.Cancel(); };
        repeat.Click += async (_, _) => await Run(lastPrompt);
        Closing += (_, _) => { clock.Stop(); running?.Cancel(); };
        ActualThemeVariantChanged += (_, _) => RefreshPalette();
        Opened += async (_, _) => { RefreshPalette(); RefreshRoutingCatalog(); await SyncSessions(); };
        ApplyTheme();
        ChangeProvider();
        RefreshLayout();
    }

    private static TextBlock Heading(string value) => new() { Text = value, FontSize = 17, FontFamily = DisplayFont };

    private static StackPanel Row(params Control[] controls)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        row.Children.AddRange(controls);
        return row;
    }

    private static Button Action(string label, Action handler, bool active = false)
    {
        var button = new Button { Content = label };
        button.Classes.Set("accent", active);
        button.Click += (_, _) => handler();
        return button;
    }

    private static Button Action(string label, Func<Task> handler)
    {
        var button = new Button { Content = label };
        button.Click += async (_, _) => await handler();
        return button;
    }

    private void Save()
    {
        settings=settings with {GatewayUrl=IsGateway(apiBase)?apiBase:null, GatewayModel=gatewayModel, GatewayRetry=gatewayRetry,SelectedAPI=selectedAPI};
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            settings.Save();
            if (Application.Current?.ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
            {
                foreach (var other in desktop.Windows.OfType<WorkspaceWindow>().Where(window => window != this))
                {
                    other.settings = other.settings with
                    {
                        Transcript = settings.Transcript, Sessions = settings.Sessions,
                        RunLog = settings.RunLog, HiddenSessions = settings.HiddenSessions
                    };
                    other.RefreshHistory();
                }
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { status.Text = T("Настройки не сохранены", "Settings could not be saved"); }
    }

    private void SaveAccess()
    {
        if (changingProvider) return;
        bool previousAccount = UsesAccount;
        var accountModes = new Dictionary<string, bool>(settings.AccountModes ?? []);
        if (!image && provider.SelectedItem is Engine current && current.SupportsAccount)
            accountModes[current.Name] = account.IsChecked == true;
        settings = settings with { AccountModes = accountModes, AllCommands = allCommands.IsChecked == true, AllFolders = allFolders.IsChecked == true,
            OutsideSandbox = outsideSandbox.IsChecked == true, AllowWeb = web.IsChecked == true };
        key.IsVisible = !UsesAccount;
        teamMode.IsVisible=Engine.Codex && UsesAccount;
        if(!teamMode.IsVisible)teamMode.IsChecked=false;
        if (previousAccount != UsesAccount && !image)
        {
            lastModels[(Engine,previousAccount)]=ModelId;
            lastAccount=UsesAccount;
            model.ItemsSource=Engine.Codex && UsesAccount ? new[]{""}.Concat(codexCatalog.Select(m=>m.Id)).ToArray() : Engine.Models;
            model.SelectedIndex=0;
            if(lastModels.TryGetValue((Engine,UsesAccount),out var prior)) model.Text=prior;
            UpdateThinkingChoices();

            RefreshRoutingCatalog();
        }
        Save();
    }

    private void RefreshSidebar()
    {
        sidebarItems?.Children.Clear();
        sidebar.Children.Clear();
        sidebarScroll.IsVisible = sidebar.IsVisible = sidebarPage.Length > 0;
        body.ColumnSpacing = sidebar.IsVisible ? 15 : 0;
        if (!sidebar.IsVisible) return;
        var items = sidebarItems = new StackPanel { Spacing = 8 };
        if (sidebarPage == "projects")
        {
            var folders = ConversationSessions().Select(item => item.Folder).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            var recent = new ComboBox { ItemsSource = folders, PlaceholderText = T("Недавние проекты", "Recent projects") };
            recent.SelectionChanged += (_, _) => { if (recent.SelectedItem is string path) SetFolder(path); };
            items.Children.AddRange([Heading(T("Проекты", "Projects")), project,
                Action(T("Открыть папку…", "Open folder…"), ChooseFolder), recent]);
            if (!image)
            {
                RefreshProjects();
                items.Children.AddRange([Action(T("+  Новый разговор", "+  New conversation"), NewConversation), projectFilter, projectRows]);
            }
            if (!image)
            {
                items.Children.Add(Action(T("Скрыть разговор", "Hide conversation"), HideConversation));
                if (settings.HiddenSessions is { Length: > 0 })
                    items.Children.Add(Action(T("Вернуть скрытые", "Restore hidden"), () =>
                    {
                        settings = settings with { HiddenSessions = [] };
                        Save();
                        RefreshHistory();
                        RefreshSidebar();
                    }));
            }
        }
        else
        {
            items.Children.AddRange([Heading(T("Подключение", "Connection")), provider, Action(T("Настройки подключения…", "Connection settings…"), ConnectionSettings), TimeoutPicker()]);
            if (!image) items.Children.Add(Action(T("Подтверждения Codex", "Codex approvals"), ConfigureRouting));
            if (!image && Engine.DeepSeek) items.Children.AddRange([Heading("DeepSeek API"), model]);
            else if (!image && !Engine.Compatible) items.Children.AddRange([Heading(T("Запуск", "Run settings")), model, effort,
                Action(T("Загрузить модели Antigravity", "Load Antigravity models"), LoadModels),
                Heading(T("Доступ агента", "Agent access")), allCommands, allFolders, outsideSandbox, web]);
        }
        // Controls move between cards when the sidebar changes.
        foreach (var control in items.Children) control.HorizontalAlignment = HorizontalAlignment.Stretch;
        sidebar.Children.Add(Card(items));
        sidebar.IsEnabled = running is null;
    }

    private readonly Dictionary<(Engine,bool),string> lastModels = new();
    private bool lastAccount;
    private bool selectingRoute;
    private void ChangeProvider()
    {
        if (provider.SelectedItem is not Engine selected) return;
        changingProvider = true;
        account.IsChecked = UsesCliAccount(selected);
        teamMode.IsVisible=selected.Codex && UsesAccount;
        if(!teamMode.IsVisible)teamMode.IsChecked=false;
        changingProvider = false;
        if (lastEngine is { } previous && (previous!=selected || lastAccount!=UsesAccount)) {
            if (!string.IsNullOrWhiteSpace(key.Text)) keys[previous] = key.Text;
            if (!string.IsNullOrWhiteSpace(ModelId)) lastModels[(previous,lastAccount)] = ModelId;
        }
        lastEngine = selected;
        lastAccount=UsesAccount;
        googleImageModel.IsVisible = image && selected.Gemini;
        imageCatalogStatus.IsVisible = googleImageModel.IsVisible && !string.IsNullOrEmpty(imageCatalogStatus.Text);
        model.ItemsSource = selected.Codex && UsesAccount
            ? new[] { "" }.Concat(codexCatalog.Select(option => option.Id)).ToArray()
            : selected.Gemini && modelCatalog.Count > 0
                ? modelCatalog.Keys.Select(item => item.Item1).Distinct().ToArray() : selected.Models;
        if (!selectingRoute && lastModels.TryGetValue((selected,UsesAccount),out var remembered)) model.Text=remembered;
        else model.SelectedIndex = 0;
        if (selected.Compatible && (selectingRoute || !lastModels.ContainsKey((selected,UsesAccount)))) model.Text = IsGateway(apiBase) ? gatewayModel : "";
        model.IsEnabled = !image;
        UpdateThinkingChoices();
        key.PlaceholderText = selected.Key;
        try { key.Text = selected.Compatible ? keys.GetValueOrDefault(selected) : keys.GetValueOrDefault(selected) ??
            (OperatingSystem.IsWindows() ? Settings.ReadKey(selected) : null) ?? Environment.GetEnvironmentVariable(selected.Key); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException)
        { key.Text = ""; }
        if (image && selected.Gemini && !changingMode) _ = RefreshImageCatalog();
        account.IsVisible = !image && selected.SupportsAccount;
        key.IsVisible = !UsesAccount;
        session = routes.TryGetValue(chatId, out var route) && route.Provider == selected.Name ? route.Session : null;
        lastPrompt = null;
        repeat.IsEnabled = false;
        RefreshHistory();
        ShowConversation();
        if (image && !changingMode) updateLayout?.Invoke();
        else if (sidebarPage == "settings") RefreshSidebar();
    }

    private void UpdateThinkingChoices(string? preferred = null)
    {
        if (provider.SelectedItem is not Engine selected) return;
        var chosen = preferred ?? effort.SelectedItem as string ?? "";
        var levels = selected.Gemini ? Agent.GeminiEfforts(ModelId, modelCatalog)
            : selected.Codex ? codexCatalog.FirstOrDefault(item => item.Id == ModelId ||
                (ModelId.Length == 0 && item.IsDefault))?.Efforts ?? [] : [];
        var options = new[] { "" }.Concat(levels).ToArray();
        if (effort.ItemsSource is not string[] current || !current.SequenceEqual(options))
            effort.ItemsSource = options;
        effort.SelectedItem = options.Contains(chosen) ? chosen : "";
        effort.IsEnabled = !image && levels.Length > 0;
    }

    private void UpdateGoogleImageModelId() => selectedImageId.Text =
        T("ID модели: ", "Model ID: ") + (GoogleImageSelection.Length == 0 ? ImageGeneration.GoogleModel : GoogleImageSelection);

    private async Task RefreshImageCatalog()
    {
        if (running is not null) return;
        if (string.IsNullOrWhiteSpace(key.Text))
        {
            ShowCatalogStatus(T("Добавьте API-ключ Google в настройках подключения.", "Add a Google API key in connection settings."));
            return;
        }
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        try
        {
            var models = await ImageGeneration.GoogleCatalog(key.Text.Trim(), timeout.Token);
            if (!image || !Engine.Gemini || running is not null) return;
            ShowCatalogStatus(models.Count == 0 ? T("В каталоге Google пока нет моделей изображений.", "Google returned no image models.") : "");
            var current = googleImageModel.Text;
            discoveredImageModels = models.Where(entry => !imageModels.Any(preset => preset.Id == entry.Id))
                .DistinctBy(entry => entry.Id).Select(entry => (Name: $"{entry.Name} · {entry.Id}", entry.Id)).ToArray();
            googleImageModel.ItemsSource = imageModels.Concat(discoveredImageModels).Select(entry => entry.Name).ToArray();
            googleImageModel.Text = current;
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or System.Text.Json.JsonException or
            KeyNotFoundException or InvalidOperationException)
        {
            ShowCatalogStatus(error is ImageGeneration.CatalogFailure ? error.Message :
                T("Не удалось загрузить каталог. Проверьте интернет и повторите.", "Could not load the catalog. Check your connection and retry."));
        }
    }

    private void ShowCatalogStatus(string message)
    {
        imageCatalogStatus.Text = message;
        imageCatalogStatus.IsVisible = googleImageModel.IsVisible && message.Length > 0;
    }

    private async Task LoadModels()
    {
        if (!Engine.Gemini || image || running is not null) return;
        var secret = UsesAccount ? "" : key.Text?.Trim() ?? "";
        if (!UsesAccount && secret.Length == 0)
        {
            status.Text = T("Добавьте API-ключ", "Add an API key");
            return;
        }
        var selected = Engine;
        var query = new AgentRequest(selected, secret, settings.Folder, "", "", false,
            settings, "", true, modelCatalog, null, UsesAccount);
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(60));
        try
        {
            status.Text = T("Загружаю каталог…", "Loading model catalog…");
            var output = await Agent.Run(query, _ => { }, deadline.Token);
            if (Engine != selected || image || running is not null) return;
            var entries = Agent.ParseGeminiCatalog(output.Stdout).ToArray();
            if (output.Code != 0 || entries.Length == 0)
            {
                status.Text = T("Каталог недоступен", "Model catalog unavailable");
                return;
            }
            var previousModel = ModelId;
            var previousEffort = effort.SelectedItem as string;
            modelCatalog.Clear();
            foreach (var entry in entries) modelCatalog[(entry.Name, entry.Effort)] = entry.Id;
            model.ItemsSource = entries.Select(entry => entry.Name).Distinct().ToArray();
            if (previousModel.Length == 0) model.SelectedIndex = 0;
            else { model.SelectedIndex = -1; model.Text = previousModel; }
            UpdateThinkingChoices(previousEffort);
            status.Text = T("Каталог обновлён", "Model catalog refreshed");
        }
        catch (Exception error) when (error is IOException or InvalidOperationException or OperationCanceledException or System.ComponentModel.Win32Exception)
        {
            status.Text = T("Каталог недоступен", "Model catalog unavailable");
        }
    }

    private SavedSession[] importedSessions = [];
    private async Task SyncSessions()
    {
        var index = await Task.Run(() => {
            var path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),".chernushka","sessions.json");
            try {
                var options = new System.Text.Json.JsonSerializerOptions { PropertyNameCaseInsensitive=true };
                return (System.Text.Json.JsonSerializer.Deserialize<SavedSession[]>(File.ReadAllText(path),options) ?? [])
                    .Where(s=>s!=null && s.Engine is ("Codex" or "Claude Code") && Guid.TryParse(s.Id,out _) &&
                        !string.IsNullOrEmpty(s.Title) && !string.IsNullOrEmpty(s.Folder) && Path.IsPathFullyQualified(s.Folder)).ToArray();
            } catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException) { return Array.Empty<SavedSession>(); }
        });
        var rows = new List<SavedSession>(index);
        var codex = Engine.All.FirstOrDefault(e=>e.Codex);
        if(codex?.Find() is string cli) {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            try { rows.AddRange(await CodexSessions.List(cli,codex.Name,timeout.Token)); }
            catch(Exception ex) when(ex is IOException or OperationCanceledException or System.ComponentModel.Win32Exception or System.Text.Json.JsonException or InvalidOperationException) {}
        }
        try { rows.AddRange(await Task.Run(()=>AntigravityHistory.Sessions())); } catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or DllNotFoundException or EntryPointNotFoundException) {}
        importedSessions=rows.ToArray();
        RefreshHistory();
        if(sidebarPage=="projects")RefreshSidebar();
    }

    private SavedSession[] ConversationSessions()
    {
        var groups = (settings.Transcript ?? []).Where(turn => turn.ConversationId is not null || turn.Task is not null)
            .GroupBy(turn => (turn.Provider, turn.Folder.ToUpperInvariant(), turn.Session))
            .ToDictionary(group => group.Key, group => group.Last().ConversationId ?? group.Last().Task?.Id);
        return (settings.Sessions ?? []).Concat(importedSessions).DistinctBy(item=>(item.Engine,item.Folder.ToUpperInvariant(),item.Id,item.Id==""?item.ConversationId:null)).Select(item => item.ConversationId is not null ? item :
            item with { ConversationId = groups.GetValueOrDefault((item.Engine, item.Folder.ToUpperInvariant(), item.Id)) }).ToArray();
    }

    private async Task OpenSession(SavedSession? picked)
    {
        ResetFilter();
        ClearPromptOverride();
        if (picked is not null && Engine.All.FirstOrDefault(item => item.Name == picked.Engine) is { } savedProvider)
            provider.SelectedItem = savedProvider;
        session = string.IsNullOrEmpty(picked?.Id) ? null : picked.Id;
        chatId = picked?.ConversationId ??
            (session is not null && chats.TryGetValue(SessionKey, out var existing) ? existing : Guid.NewGuid());
        if (picked is not null && !routes.ContainsKey(chatId))
        {
            var savedTurns = SavedSession.ConversationTurns(settings.Transcript ?? [], picked, ConversationSessions());
            routes[chatId] = (Engine.Name, savedTurns.LastOrDefault(turn => turn.Provider == Engine.Name &&
                turn.Session == (session ?? ""))?.Model ?? "", session);
            if (session is not null) chats[SessionKey] = chatId;
            if (savedTurns.Length > 0)
            {
                if (savedTurns.LastOrDefault(turn => turn.Task is not null)?.Task is { } savedTask)
                    routingTasks[chatId] = savedTask;
                context[chatId] = savedTurns.TakeLast(5).Select(turn => (turn.Question, turn.Answer)).ToList();
                turns[chatId] = savedTurns.Select(turn => (Control)StoredTurn(turn)).ToList();
            }
        }
        if (routes.TryGetValue(chatId, out var savedRoute))
        {
            model.SelectedIndex = -1;
            var lastScope=settings.Transcript?.LastOrDefault(t=>t.ConversationId==chatId)?.ConnectionID;
            if(ConnectionStore.AuthMode(Engine,lastScope) is bool cli)
                SelectModel(new ModelChoice(Engine,savedRoute.Model,savedRoute.Model,Account:cli));
            model.Text = savedRoute.Model;
            if(Engine.Compatible) {
                var scope=settings.Transcript?.LastOrDefault(t=>t.ConversationId==chatId)?.ConnectionID;
                selectedAPI=scope?.Contains(':')==true?scope.Split(':')[0]:null;
            }
        }
        RefreshHistory();
        lastPrompt = null;
        repeat.IsEnabled = false;
        ShowConversation();
        if (session is { } id && !turns.ContainsKey(chatId))
            await LoadImportedTranscript(Engine, chatId, settings.Folder, id);
    }

    private void SaveKey()
    {
        if (!OperatingSystem.IsWindows() || string.IsNullOrWhiteSpace(key.Text)) return;
        try
        {
            Settings.SaveKey(Engine, key.Text.Trim());
            if (image && Engine.Gemini) _ = RefreshImageCatalog();
            status.Text = T("Ключ сохранён", "Key saved");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException)
        { status.Text = T("Ключ не сохранён", "Key could not be saved"); }
    }

    private async Task ChooseFolder()
    {
        var selected = await StorageProvider.OpenFolderPickerAsync(new FolderPickerOpenOptions());
        if (selected.FirstOrDefault()?.TryGetLocalPath() is { } path) SetFolder(path);
    }

    private void SetFolder(string path)
    {
        ResetFilter();
        projectFilter.Text = "";
        scopedRetry = false;
        if (image && !settings.Folder.Equals(path, StringComparison.OrdinalIgnoreCase))
        {
            agentChat = Guid.NewGuid();
            draftSession = null;
            agentPrevious = agentPromptOverride = null;
        }
        ClearPromptOverride();
        if (!string.Equals(settings.Folder, path, StringComparison.OrdinalIgnoreCase)) gatewayFiles = false;
        settings = settings with { Folder = path };
        chatId = Guid.NewGuid();
        session = null;
        lastPrompt = null;
        repeat.IsEnabled = false;
        RefreshHistory();
        ShowConversation();
        Save();
    }

    private void RefreshHistory()
    {
        project.Text = settings.Folder.Length == 0 ? T("Папка не выбрана", "No folder selected") : settings.Folder;
        ToolTip.SetTip(project, settings.Folder);
        if (provider.SelectedItem is not Engine selected) return;
        updatingHistory = true;
        try
        {
            history.IsVisible = !image;
            var available = SavedSession.ProjectRows(ConversationSessions(), settings.Folder, settings.HiddenSessions ?? []);
            history.ItemsSource = new object[] { T("Новый разговор", "New conversation") }.Concat(available);
            history.SelectedIndex = Math.Max(0, 1 + Array.FindIndex(available, item =>
                item.ConversationId is { } group ? group == chatId : item.Id == session && item.Engine == selected.Name));
        }
        finally { updatingHistory = false; }
        RefreshProjects();
    }

    private async Task ImportCodex()
    {
        if (Engine.Find() is not { } executable)
        {
            status.Text = T("Установите Codex CLI", "Install Codex CLI");
            return;
        }
        try
        {
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(20));
            var available = await CodexSessions.List(executable, Engine.Name, deadline.Token);
            settings = settings with { Sessions = (settings.Sessions ?? []).Concat(available)
                .DistinctBy(item => (item.Engine, item.Id)).ToArray() };
            Save();
            RefreshHistory();
            RefreshSidebar();
            status.Text = T("История Codex обновлена", "Codex history refreshed");
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or System.ComponentModel.Win32Exception or System.Text.Json.JsonException)
        { status.Text = T("Не удалось загрузить историю", "Could not load history"); }
    }

    private void ShowConversation()
    {
        transcript.Children.Clear();
        if (provider.SelectedItem is not Engine _) return;
        if (turns.TryGetValue(chatId, out var messages)) transcript.Children.AddRange(messages);
        if (transcript.Children.Count == 0)
        {
            var welcome = new StackPanel { Spacing = 10, Margin = new Thickness(20, 46), HorizontalAlignment = HorizontalAlignment.Center };
            welcome.Children.Add(new TextBlock { Text = image ? T("Что нарисуем?", "What should we draw?") : T("С чего начнём?", "Where should we start?"), FontSize = 26, FontFamily = DisplayFont, Margin = new Thickness(0, 0, 0, 12) });
            foreach (var example in image ? new[] { T("Чёрная кошка на фоне звёзд", "A black cat under the stars"), T("Акварельный пейзаж", "Watercolor landscape") } : new[] { T("Объясни устройство проекта", "Explain the project structure"),
                T("Проверь последние изменения и найди ошибки", "Review the latest changes for bugs"),
                T("Составь план рефакторинга", "Plan a refactor") })
            {
                var suggestion = Action(example, () => { request.Text = example; request.Focus(); });
                suggestion.HorizontalAlignment = HorizontalAlignment.Stretch;
                welcome.Children.Add(suggestion);
            }
            transcript.Children.Add(welcome);
        }
        FilterTranscript();
        scroll.ScrollToEnd();
    }

    private string Outgoing()
    {
        var text = request.Text?.Trim() ?? "";
        var mode = ProfileKey;
        if (image || text.Length==0) return text;
        return string.Join("\n\n", new[] { TemplateFor(mode), text, scope.Text?.Trim() ?? "" }.Where(item => item.Length > 0));
    }

    private string ProfileKey => Planning ? "plan" : "build";

    private string TemplateFor(string mode)
    {
        var fallback=mode=="plan" ? T("Изучи задачу и предложи план. Не изменяй файлы и не выполняй действия с побочными эффектами.", "Inspect the task and propose a plan. Do not edit files or take actions with side effects.") : "";
        return settings.PromptTemplates?.GetValueOrDefault(mode) ?? fallback;
    }

    private async Task EditPrompt(bool template = false)
    {
        var mode = ProfileKey;
        if (template && mode.Length == 0) return;
        var editor = new TextBox { Text = template ? TemplateFor(mode) : promptOverride ?? Outgoing(),
            AcceptsReturn = true, TextWrapping = TextWrapping.Wrap };
        var dialog = new Window { Title = T("Текст для отправки", "Text to send"), Width = 650, Height = 460,
            WindowStartupLocation = WindowStartupLocation.CenterOwner, RequestedThemeVariant = RequestedThemeVariant };
        var layout = new Grid { RowDefinitions = new("*,Auto"), Margin = new Thickness(14), RowSpacing = 10 };
        var save = Action(T("Применить", "Apply"), () =>
        {
            if (template)
            {
                var templates = new Dictionary<string, string>(settings.PromptTemplates ?? []);
                templates[mode] = editor.Text ?? "";
                settings = settings with { PromptTemplates = templates };
                promptOverride = null;
                Save();
            }
            else promptOverride = editor.Text;
            UpdatePromptLabel();
            dialog.Close();
        });
        Grid.SetRow(save, 1);
        layout.Children.AddRange([editor, save]);
        dialog.Content = layout;
        await dialog.ShowDialog(this);
    }

    private void UpdateElapsed() => elapsed.Text = $"{(int)stopwatch.Elapsed.TotalMinutes}:{stopwatch.Elapsed.Seconds:00}";

    private async Task Run(string? previous = null, bool keepAutoAccess = false, Guid? routingId = null, bool previewOnly = false, ModelChoice? reserve = null)
    {
        if (running is not null || confirmingEconomyRun || (previewOnly && image)) return;
        var planning=Planning;
        var text = previous ?? promptOverride ?? Outgoing();
        if (string.IsNullOrWhiteSpace(text) || !Directory.Exists(settings.Folder))
        { status.Text = T("Выберите папку и введите задачу", "Choose a folder and enter a task"); return; }
        var protectedAuto = !image && (settings.AutomaticModel || previewOnly);
        var task = text;
        var source = chatId;
        if (!image && loadingConversation == source)
        {
            status.Text = T("Загружаю разговор…", "Loading conversation…");
            return;
        }
        if(protectedAuto && previous==null && !codexChecked && Engine.All.First(e=>e.Codex) is {} codexEngine &&
            EnabledForAuto(codexEngine,true) && codexEngine.Find() is string codexPath) {
            confirmingEconomyRun=true;
            var workspace=settings.Folder;
            try {await RefreshCodex(codexEngine,codexPath);}
            finally {confirmingEconomyRun=false;}
            if(source!=chatId || workspace!=settings.Folder || image || (!settings.AutomaticModel && !previewOnly)) return;
        }
        var lastScope=settings.Transcript?.LastOrDefault(t=>t.ConversationId==source)?.ConnectionID;
        context.TryGetValue(source, out var historyTurns);
        var hasRoute = routes.TryGetValue(source, out var previousRoute);
        LocalTurn[] firstTaskTurns = [];
        if (protectedAuto && ReturnsToFirstTask(task))
        {
            var sessions = ConversationSessions();
            var active = sessions.FirstOrDefault(item => item.Folder.Equals(settings.Folder, StringComparison.OrdinalIgnoreCase) &&
                (item.ConversationId == source || (hasRoute && item.Engine == previousRoute.Provider && item.Id == previousRoute.Session)));
            if (active is not null)
            {
                var saved = SavedSession.ConversationTurns(settings.Transcript ?? [], active, sessions);
                var firstTask = saved.FirstOrDefault(turn => turn.Task is not null)?.Task?.Id;
                if (firstTask is not null) firstTaskTurns = saved.Where(turn => turn.Task?.Id == firstTask).ToArray();
            }
        }
        var taskResume = firstTaskTurns.LastOrDefault();
        var decision = TaskDecision(task, routingTasks.GetValueOrDefault(source),
            historyTurns?.Select(turn => turn.Question) ?? [], taskResume?.Task);
        var kind = decision.Kind;
        var failureEscalation = decision.Reason is "reported_failure" or "repeated_test_failure";
        if (protectedAuto)
        {
            if (!previewOnly) routingId ??= Guid.NewGuid();
            RoutingLog.Write(routingId, previous is null && !scopedRetry ? "classified" : "repeat",
                new { taskClass = kind.ToString().ToLowerInvariant(), inputBytes = System.Text.Encoding.UTF8.GetByteCount(task),
                      availableTurns = historyTurns?.Count ?? 0, reason = decision.Reason, taskID = decision.Task?.Id,
                      attempt = decision.Reason == "retry_same_agent" ? 1 : decision.Reason == "repeated_test_failure" ? 2 : (int?)null });
        }
        ModelChoice? proposed = reserve;
        if (protectedAuto && !scopedRetry && previous is null)
        {
            if (kind == TaskClass.Unclear)
            {
                RoutingLog.Write(routingId, "needs_clarification");
                status.Text = decision.Reason == "task_not_found"
                    ? T("Авто · в этой переписке нет сохранённой первой задачи.", "Auto · there is no saved first task in this conversation.")
                    : T("Авто · что нужно исправить или сделать?", "Auto · what should I fix or do?");
                return;
            }
            var routeProvider = taskResume?.Provider ?? (hasRoute ? previousRoute.Provider : null);
            var routeModel = taskResume?.Model ?? (hasRoute ? previousRoute.Model : "");
            var currentProvider = Engine.All.FirstOrDefault(item => item.Name == routeProvider);
            bool blocked = !AllowedInAuto(routeProvider ?? "", routeModel);
            ModelChoice? current = !blocked && currentProvider is not null && (!currentProvider.Compatible || GatewayEligible(routeModel,text)) && EnabledForAuto(currentProvider,UsesCliAccount(currentProvider)) && !Cooling(currentProvider) && Credential(currentProvider) is not null &&
                (!currentProvider.Gemini || !Agent.RetiredGeminiModel(routeModel))
                ? new ModelChoice(currentProvider,
                    currentProvider.Codex && UsesCliAccount(currentProvider) ? CodexModel(routeModel, true, true, codexCatalog.Select(o => o.Id)) : routeModel, routeModel,Account:currentProvider.SupportsAccount?UsesCliAccount(currentProvider):null)
                : null;
            if(!blocked && currentProvider?.SupportsAccount==true &&
                ConnectionStore.AuthMode(currentProvider,taskResume?.ConnectionID??lastScope) is bool auth) {
                current=auth && quotaUntil.GetValueOrDefault(currentProvider)>DateTime.UtcNow ? null :
                    AvailableModels().FirstOrDefault(m=>m.Provider==currentProvider && m.Account==auth && m.Id==routeModel);
            }
            if(!blocked && currentProvider?.Compatible==true && settings.Transcript?.LastOrDefault(t=>t.ConversationId==source)?.ConnectionID is string scope) {
                var row=connections.Available.FirstOrDefault(c=>c.Scope==scope && c.Models.Contains(routeModel));
                if(row!=null && (row.Protocol!="gateway" || GatewayQuality(routeModel)!=null) && (row.Capabilities.Contains("tools") || !NeedsTools(text)))
                    current=new ModelChoice(currentProvider,routeModel,row.Title+" · "+routeModel,ConnectionID:row.Id);
                else if(scope!=EndpointScope(apiBase,Credential(currentProvider)??""))current=null;
            }
            if (taskResume is not null && current is null && !blocked)
            {
                RoutingLog.Write(routingId, "restore_unavailable");
                status.Text = T("Авто · подключите провайдера первой задачи.", "Auto · reconnect the provider for the first task.");
                return;
            }
            int? quality = currentProvider is null ? null :
                currentProvider.Codex && (current?.Account??UsesCliAccount(currentProvider)) ? SubscriptionQuality(routeModel) ?? 1 :
                Quality(new ModelChoice(currentProvider, routeModel, routeModel));
            var minimum = blocked ? (decision.Escalates ? 1 : 0) : decision.KeepsRoute && hasRoute ? quality ?? (kind == TaskClass.Simple ? 0 : 1)
                : MinimumQuality(decision, quality);
            if (decision.KeepsRoute && current is not null)
            {
                proposed = current;
                RoutingLog.Write(routingId, "ranking_skipped", new { reason = decision.Reason });
            }
            else if (decision.Escalates && current is not null && quality is null)
            {
                RoutingLog.Write(routingId, "ranking_skipped", new { reason = "unrated_current_model" });
                if (!failureEscalation) proposed = current;
            }
            else
                proposed = AutomaticModel(kind, routingId, minimum, decision.Escalates, decision.Reason == "repeated_test_failure", text: decision.KeepsRoute ? "" : text);
            if (decision.Escalates && proposed is null)
            {
                RoutingLog.Write(routingId, "escalation_unavailable");
                if (failureEscalation)
                {
                    status.Text = T("Авто · нет доступной модели более высокого класса.", "Auto · no higher-tier model is available.");
                    return;
                }
                proposed = current;
            }
            if (proposed is null)
            {
                var available=AvailableModels();
                var empty=available.Length==0;
                var missingTools=!empty && NeedsTools(text) && !available.Any(o =>
                    !o.Provider.Compatible || (o.ConnectionID==null ? gatewayFiles :
                    connections.Available.Any(c=>c.Id==o.ConnectionID && c.Capabilities.Contains("tools"))));
                var reason=empty?"no-connections":missingTools?"tools-unavailable":"no-matching-tier";
                RoutingLog.Write(routingId,"no_candidate",new {reason});
                status.Text=empty?T("Авто · нет подключений. Проверьте CLI, ключи и вход.","Auto · check CLI, keys and sign-in."):
                    missingTools?T("Авто · включите инструменты проекта в подключении.","Auto · enable project tools in connection settings."):
                    T("Авто · нет доступной модели нужного класса.","Auto · no available model matches this tier.");
                return;
            }
        }
        if (previewOnly)
        {
            if (proposed is null) return;
            var reason = decision.KeepsRoute ? T("Продолжение задачи", "Continuing the task") :
                decision.Escalates ? T("Повышение класса модели", "Escalating") :
                kind == TaskClass.Complex ? T("Сложная задача", "Complex task") :
                kind == TaskClass.Working ? T("Работа с проектом", "Project task") : T("Простой запрос", "Simple request");
            status.Text = T("Предпросмотр Авто · ", "Auto preview · ") + proposed + (proposed.Direct ? " · API" : "") + " · " + reason;
            return;
        }
        ResetFilter();
        var selected = proposed?.Provider ?? Engine;
        var useAccount = !image && (proposed?.Account??UsesCliAccount(selected));
        bool continuingPaid=decision.KeepsRoute && lastScope!=null && proposed?.Source==lastScope;
        bool paidSwitch=protectedAuto && !useAccount && proposed!=null && (!continuingPaid || reserve!=null) &&
            (reserve!=null || lastScope?.StartsWith("cli-",StringComparison.Ordinal)==true || quotaUntil.Values.Any(until=>until>DateTime.UtcNow));
        if(paidSwitch && !await ConfirmPaid(proposed!)) return;
        if (selected.Codex && useAccount && !codexSignedIn && selected.Find() is { } executable)
            _ = RefreshCodex(selected, executable);
        var requestedEffort = proposed is null ? effort.SelectedItem as string ?? "" : "";
        var modelName = proposed?.Id ?? ModelId;
        if (selected.DeepSeek && modelName.Length == 0) modelName = "deepseek-flash";
        if (selected.Gemini)
            modelName = Agent.ResolveGeminiModel(modelName, requestedEffort, modelCatalog);
        if (selected.Codex && useAccount)
        {
            modelName = CodexModel(modelName, useAccount, protectedAuto, codexCatalog.Select(option => option.Id));
            if (modelName.Length == 0) requestedEffort = "";
        }
        CodexTeam? team=null;
        if(selected.Codex && useAccount && teamMode.IsChecked==true && !scopedRetry) {
            team=CodexTeam.From(codexCatalog.Select(o=>o.Id));
            if(team==null) {
                status.Text=T("Для команды нужны Astra, Luna и Sol. Обновите модели Codex.","Team needs Astra, Luna and Sol. Refresh Codex models.");
                return;
            }
            modelName=team.Astra;
            requestedEffort="";
        }
        if (protectedAuto && !AllowedInAuto(selected.Name, modelName))
        {
            status.Text = T("DeepSeek Pro доступен только вручную.", "DeepSeek Pro is manual only.");
            return;
        }
        var connectionID=selected.Compatible ? (proposed==null?selectedAPI:proposed.ConnectionID):null;
        var external=connections.Available.FirstOrDefault(c=>c.Id==connectionID);
        var endpoint=external?.Endpoint??apiBase;
        var secret = connectionID==null ? Credential(selected,useAccount) : external==null?null:connections.Key(external);
        if (secret is null)
        {
            RoutingLog.Write(routingId, "launch_failed", new { reason = "connection_unavailable" });
            status.Text = useAccount ? T("Войдите в аккаунт через CLI", "Sign in through the CLI")
                : T("Добавьте API-ключ в настройках", "Add an API key in settings");
            return;
        }

        var nativeSession = taskResume is not null
            ? (taskResume.Provider != selected.Name || string.IsNullOrEmpty(taskResume.Session) ? null : taskResume.Session)
            : !image && hasRoute ? NativeSession(previousRoute.Session, previousRoute.Provider == selected.Name, previousRoute.Model, modelName)
            : null;
        if(selected.SupportsAccount && settings.Transcript?.LastOrDefault(t=>t.ConversationId==source)?.ConnectionID is string oldId &&
            oldId!=ConnectionStore.NativeId(selected,useAccount)) nativeSession=null;
        var quick = !decision.KeepsRoute && proposed is not null && Quality(proposed) == 0 && IsGreeting(task);
        var resetsContext = proposed is not null && decision.ResetsContext;
        bool share = !image && !quick && !resetsContext;
        if (proposed is not null)
            RoutingLog.Write(routingId, "proposed", new { provider = selected.Name, model = RoutingLog.Model(modelName),
                quickGreeting = quick });
        var changedAPI=selected.Compatible && settings.Transcript?.LastOrDefault(t=>t.ConversationId==source)?.ConnectionID!=(external?.Scope??EndpointScope(endpoint,secret));
        if (!paidSwitch && reserve is null && protectedAuto && hasRoute && (changedAPI || (ConnectionStore.AuthMode(selected,lastScope) is bool oldAuth && oldAuth!=useAccount) || previousRoute.Provider != selected.Name && RouteChanged(previousRoute.Provider, previousRoute.Model, selected.Name, modelName)))
        {
            var consent = await ConfirmEconomyRun(selected, external==null?modelName:external.Title+" · "+modelName,
                kind == TaskClass.Simple && Quality(new ModelChoice(selected, modelName, modelName)) != 0,
                !quick && !resetsContext && (nativeSession is not null || historyTurns is { Count: > 0 }),
                previousRoute.Provider + " · " + previousRoute.Model, restoreTask: taskResume is not null,
                repeatedFailure: decision.Reason == "repeated_test_failure");
            if (consent is null) { RoutingLog.Write(routingId, "cancelled"); return; }
            RoutingLog.Write(routingId, "switch_decision", new { choice = consent.ToString(),
                previousProvider = previousRoute.Provider, previousModel = RoutingLog.Model(previousRoute.Model) });
            if (consent == RouteDecision.KeepCurrent)
            {
                if (Engine.All.FirstOrDefault(item => item.Name == previousRoute.Provider) is not { } currentProvider) return;
                automatic.IsChecked = false;
                var scope=settings.Transcript?.LastOrDefault(t=>t.ConversationId==source)?.ConnectionID;
                var old=connections.Available.FirstOrDefault(c=>c.Scope==scope);
                if(currentProvider.Compatible && scope!=null && old==null && scope!=EndpointScope(apiBase,Credential(currentProvider)??"")) {
                    status.Text="Подключение прошлого диалога недоступно";return;
                }
                SelectModel(new ModelChoice(currentProvider,previousRoute.Model,previousRoute.Model,ConnectionID:old?.Id,Account:ConnectionStore.AuthMode(currentProvider,scope)));
                await Run(text, keepAutoAccess: true, routingId: routingId);
                return;
            }
            share = consent == RouteDecision.WithContext;
        }

        if (proposed is not null) SelectModel(proposed);
        string? imageModelId = image && selected.Gemini ? GoogleImageSelection : null;
        if (imageModelId is not null)
        {
            if (imageModelId.Length == 0) imageModelId = ImageGeneration.GoogleModel;
            settings = settings with { GoogleImageModelId = imageModelId };
            Save();
        }

        if (reserve is not null || paidSwitch) share = settings.ShareFallbackContext;
        string? apiScope=selected.Compatible?external?.Scope??EndpointScope(endpoint,secret):null;
        var previousMessages=ConversationMessages(share?settings.Transcript??[]:[],source,settings.Folder,apiScope);
        if (share && !protectedAuto && apiScope!=null && previousMessages.Count==0 && reserve==null) {
            var legacy=(settings.Transcript??[]).Where(t=>t.ConversationId==source && t.ConnectionID==null &&
                t.Provider==selected.Name && t.Model==modelName && t.Folder.Equals(settings.Folder,StringComparison.OrdinalIgnoreCase) && !t.IsImage)
                .TakeLast(12).Select(t=>t with {ConnectionID=apiScope}).ToArray();
            if(legacy.Length>0) {
                var confirm=Dialog("Передать предыдущие сообщения из 4.0?",490);
                confirm.Content=new StackPanel {Margin=new Thickness(16),Spacing=10,Children={
                    new TextBlock {TextWrapping=TextWrapping.Wrap,Text="В старой истории не указан адрес подключения. Отправить до 12 пар сообщений в "+
                        (external?.Title??"API")+" · "+(Uri.TryCreate(endpoint,UriKind.Absolute,out var destination)?destination.Host:"")+" · "+modelName+"?"},
                    Row(Action("Только запрос",()=>confirm.Close(false)),Action("Передать историю",()=>confirm.Close(true)))}};
                if(await confirm.ShowDialog<bool>(this))previousMessages=ConversationMessages(legacy,source,settings.Folder,apiScope);
                if(source!=chatId)return;
            }
        }
        var resume = share && reserve is null && !selected.DeepSeek ? nativeSession : null;
        var payload = quick ? text + T("\n\nОтветь кратко, без инструментов.", "\n\nReply briefly without using tools.") : text;
        var originalTask = proposed is not null && (decision.Escalates || taskResume is not null) ? decision.Task?.Anchor : null;
        var handoffTurns = taskResume is null ? historyTurns ?? [] :
            firstTaskTurns.Select(turn => (turn.Question, turn.Answer)).ToList();
        if (share && resume is null && !selected.Compatible)
            payload = HandoffPrompt(text, handoffTurns, originalTask);
        var externalRoute=team==null?"off":reviewers.SelectedIndex switch{1=>"cli",2=>"teamo",_=>"off"};
        if(externalRoute=="teamo" && (TeamBridge.Row() is not Connection accountRow || TeamBridge.Model(accountRow.Models,true)==null || TeamBridge.Model(accountRow.Models,false)==null)){
            status.Text="TeamoRouter · проверьте подключение и каталог Opus / Helium";return;
        }
        if(team!=null)payload=TeamBridge.Instructions(externalRoute)+team.Request(payload,quick || planning);
        if (!image && selected.Codex && settings.CodexApproval == "manual")
        {
            await ManualCodex(settings.Folder, modelName, resume, quick || planning, payload, team!=null,externalRoute);
            return;
        }
        var taskForSave = proposed is not null && decision.Task is { } chosenTask
            ? chosenTask with { Anchor = Redact(chosenTask.Anchor) } : routingTasks.GetValueOrDefault(source);
        var requestAccess = planning || scopedRetry || protectedAuto || keepAutoAccess
            ? settings with { AllCommands = false, AllFolders = false, OutsideSandbox = false, AllowWeb = !quick && settings.AllowWeb }
            : settings;
        var requestData = new AgentRequest(selected, secret, settings.Folder, modelName, requestedEffort,
            quick || planning, requestAccess, payload, false,
            new Dictionary<(string, string), string>(modelCatalog), resume, useAccount, team!=null,externalRoute);
        RoutingLog.Write(routingId, "launch", new { provider = selected.Name, model = RoutingLog.Model(modelName),
            connection = useAccount ? "account" : "api_key", context = resume is not null ? "native_session" :
                payload != text && share ? "excerpt" : "none",
            excerptTurns = share && resume is null ? Math.Min(originalTask is null ? 5 : 2, handoffTurns.Count) : 0 });
        using var cancellation = new CancellationTokenSource();
        if (settings.TimeoutSeconds is >= 30 and <= 900)
            cancellation.CancelAfter(TimeSpan.FromSeconds(settings.TimeoutSeconds.Value));
        if(settings.TimeoutSeconds==null && (selected.Compatible||selected.DeepSeek))cancellation.CancelAfter(TimeSpan.FromSeconds(600));
        stopRequested = false;
        running = cancellation;
        busy.IsVisible = busy.IsIndeterminate = true;
        stopwatch.Restart();
        UpdateElapsed();
        clock.Start();
        lastPrompt = text;
        send.IsVisible = false;
        stop.IsVisible = true;
        googleImageModel.IsEnabled = false;
        repeat.IsEnabled = sidebar.IsEnabled = reviewers.IsEnabled = teamMode.IsEnabled = profile.IsEnabled = engineChoice.IsEnabled = false;
        var message = new SelectableTextBlock { TextWrapping = TextWrapping.Wrap };
        var progress = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = .72, FontSize = 12 };
        var thinking = new SelectableTextBlock { TextWrapping = TextWrapping.Wrap, Opacity = .8 };
        var thoughts = new Expander { Header = T("Размышляет…", "Thinking…"), Content = thinking, IsVisible = false };
        var editList = new StackPanel { Spacing = 6 };
        var details = new Expander { Header = T("Диагностика", "Diagnostics"), IsVisible = false };
        var usage = new TextBlock { Opacity = .75, FontSize = 12, TextWrapping = TextWrapping.Wrap };
        var agentHeading = Heading(selected.Name + (modelName.Length > 0 ? " · " + modelName : ""));
        var card = Card(new StackPanel
        {
            Spacing = 12,
            Children = { PromptBubble(Redact(text)),
                progress, agentHeading, thoughts, message, editList, usage, details }
        });
        if (!turns.TryGetValue(source, out var messages)) turns[source] = messages = [];
        messages.Add(card);
        ShowConversation();
        var steps = new StackPanel { Spacing = 3 };
        var activity = new Expander { Header = T("Ход работы", "Activity"), Content = steps, IsVisible = false };
        var replyPanel = (StackPanel)card.Child!;
        replyPanel.Children.Add(activity);
        var reports = new Progress<string>(line =>
        {
            if (running != cancellation || cancellation.IsCancellationRequested) return;
            status.Text = progress.Text = Redact(line);
            activity.IsVisible = true;
            if (steps.Children.Count >= 30) steps.Children.RemoveAt(0);
            steps.Children.Add(new TextBlock { Text = elapsed.Text + "  " + progress.Text, FontSize = 12, TextWrapping = TextWrapping.Wrap });
        });
        void AppendSummary(string line)
        {
            if (running != cancellation || cancellation.IsCancellationRequested || string.IsNullOrWhiteSpace(line)) return;
            var prior = thinking.Text ?? "";
            if (prior.Length >= 20_000 || prior.EndsWith(line, StringComparison.Ordinal)) return;
            thinking.Text = (prior.Length == 0 ? line : prior + "\n\n" + line)[..Math.Min(20_000, prior.Length == 0 ? line.Length : prior.Length + 2 + line.Length)];
            if (!thoughts.IsVisible) thoughts.IsExpanded=true;
            thoughts.IsVisible = true;
        }
        var thoughtReports = new Progress<string>(AppendSummary);
        status.Text = T("Выполняю запрос…", "Working on the request…");
        bool rejectedEdit = false, appliedEdit = false, blockedCommand = false;
        ModelChoice? retry = null;
        bool succeeded = true;
        try
        {
            if (image)
            {
                var path = await ImageGeneration.Generate(selected, text, secret, settings.Folder, cancellation.Token, reference, googleModel: imageModelId);
                message.Text = path;
                try
                {
                    using var stream = File.OpenRead(path);
                    if (card.Child is StackPanel panel)
                        panel.Children.Add(new Image { MaxHeight = 440, Stretch = Stretch.Uniform,
                            Source = Avalonia.Media.Imaging.Bitmap.DecodeToWidth(stream, 900) });
                }
                catch (Exception error) when (error is IOException or ArgumentException or InvalidOperationException) { }
            }
            else
            {
                if (selected.DeepSeek && DeepSeekUsesClaude && selected.Find() is null)
                {
                    var choice = await MissingDeepSeekCli();
                    if (choice is not (MissingCliChoice.Install or MissingCliChoice.Api)) { status.Text = T("Запуск отменён", "Run cancelled"); return; }
                    if (choice == MissingCliChoice.Api) { settings = settings with { DeepSeekTransport = "api" }; Save(); }
                    else
                    {
                        try
                        {
                            await Agent.Install(selected, line => status.Text = line, cancellation.Token);
                            if (selected.Find() is null) { status.Text = T("CLI не найден после установки. Укажите путь вручную.", "CLI was not found after installation. Enter its path manually."); return; }
                        }
                        catch (Exception error) when (error is IOException or InvalidOperationException or OperationCanceledException or System.ComponentModel.Win32Exception)
                        { status.Text = error.Message; return; }
                    }
                }
                var tools = (selected.DeepSeek && proposed?.Direct != true && !DirectText(requestData.Prompt)) || (selected.Compatible && (external?.Capabilities.Contains("tools") ?? (gatewayFiles && IsGateway(apiBase))))
                    ? new DeepSeekTools(requestData.Folder, !requestData.Plan, ReviewDeepSeek) : null;
                var direct=selected.DeepSeek && !DeepSeekUsesClaude;
                var output = selected.Compatible || direct ? new ProcessOutput(0, "", "") : await Agent.Run(requestData, ((IProgress<string>)reports).Report, cancellation.Token, ((IProgress<string>)thoughtReports).Report);
                cancellation.Token.ThrowIfCancellationRequested();
                var reply = direct || external?.Protocol=="anthropic"
                    ? await DirectDeepSeek(requestData,cancellation.Token,tools,((IProgress<string>)reports).Report,external,previousMessages,settings.DeepSeekMaxTokens)
                    : selected.Compatible ? await Chat(endpoint,requestData,cancellation.Token,tools,external,previousMessages,AppendSummary,((IProgress<string>)reports).Report) : Agent.Parse(selected,output,secret);
                if (!reply.Success && reserve==null && selected.Gemini && !useAccount && !scopedRetry && (!protectedAuto || settings.AutomaticQuotaRetry) && gatewayRetry && IsGateway(apiBase)
                    && QuotaBeforeTools(output,true) && Engine.All.FirstOrDefault(e=>e.Compatible) is { } gateway
                    && keys.GetValueOrDefault(gateway) is {Length:>=32} gatewayKey) {
                    quotaUntil[selected] = DateTime.UtcNow.AddMinutes(5);
                    if (protectedAuto && AutomaticModel(kind,routingId,0,false,false,true,text) is { } alternative &&
                        alternative.Account==true) {
                        retry=alternative;
                    } else {
                    var target=gatewayModels.FirstOrDefault(m=>m==Agent.GeminiFamily(modelName) && (!protectedAuto || GatewayQuality(m)!=null))
                        ?? (!protectedAuto && gatewayModel.StartsWith("gemini-") ? gatewayModel : "gemini-3.8-flash");
                    var retryRequest=requestData with {Engine=gateway,Key=gatewayKey,Model=target,Prompt=text,SessionId=null};
                    tools=gatewayFiles?new DeepSeekTools(requestData.Folder,!requestData.Plan,ReviewDeepSeek):null;
                    agentHeading.Text="Gateway · "+target;
                    reply=await Chat(apiBase,retryRequest,cancellation.Token,tools,summary:AppendSummary,progress:((IProgress<string>)reports).Report);
                    selected=gateway;
                    apiScope=EndpointScope(apiBase,gatewayKey);
                    modelName=target;
                    resume=null;
                    }
                }
                if (tools != null)
                    foreach (var path in tools.Saved.Distinct())
                        editList.Children.Add(new TextBlock { Text = "✓ " + path });
                if (!reply.Success && protectedAuto && reserve==null && !scopedRetry && useAccount && !cancellation.IsCancellationRequested &&
                    QuotaBeforeTools(output))
                {
                    quotaUntil[selected] = DateTime.UtcNow.AddMinutes(5);
                    if (settings.AutomaticQuotaRetry)
                        retry = AutomaticModel(kind, routingId, 0, false, false, true, text);
                }
                succeeded = reply.Success;
                var edits = ReadEdits(output.Stdout, requestData.Folder, secret);
                appliedEdit = edits.Any(edit => !edit.IsCommand && edit.State == "applied");
                blockedCommand = edits.Any(edit => edit.IsCommand && edit.State == "rejected");
                rejectedEdit = edits.Any(edit => !edit.IsCommand && edit.State == "rejected");
                ShowBlockedCommands(editList, edits, text, requestData.Folder);
                ShowEdits(editList, edits, text, requestData.Folder);
                message.Text = ReadableResponse(reply.Answer);
                if(reply.Answer.Contains("http",StringComparison.OrdinalIgnoreCase)) {
                    replyPanel.Children.Insert(replyPanel.Children.IndexOf(message), AnswerView(Redact(reply.Answer)));
                    message.IsVisible=false;
                }
                usage.Text = reply.Usage;
                var cost = reply.Cost;
                if (selected.Router && cost is null && reply.ModelUsage.ValueKind == System.Text.Json.JsonValueKind.Object)
                    cost = await Agent.EstimateRouter(reply.ModelUsage, cancellation.Token);
                if (cost is { } amount) usage.Text += $"    ≈ ${amount:0.00####}";
                if (!string.IsNullOrWhiteSpace(reply.Diagnostics))
                {
                    details.Content = new SelectableTextBlock { TextWrapping = TextWrapping.Wrap, Text = reply.Diagnostics };
                    details.IsVisible = true;
                }
                var completedTurn = new LocalTurn(requestData.Folder, selected.Name, modelName, reply.SessionId ?? resume ?? "",
                    Redact(text), Redact(reply.Answer), thinking.Text ?? "", Task: taskForSave, ConversationId: source, ConnectionID:selected.SupportsAccount ? ConnectionStore.NativeId(selected,useAccount):apiScope);
                replyPanel.Children.Add(ReplyActions(card, completedTurn));
                if (reply.Success)
                {
                    if (taskForSave is not null) routingTasks[source] = taskForSave;
                    if (!context.TryGetValue(source, out var priorTurns)) context[source] = priorTurns = [];
                    priorTurns.Add((Redact(text), Redact(reply.Answer)));
                    if (priorTurns.Count > 5) priorTurns.RemoveAt(0);
                    routes[source] = (selected.Name, modelName, reply.SessionId ?? resume);
                }
                if (reply.Success)
                {
                    session = reply.SessionId ?? resume;
                    if (session is not null) chats[SessionKey] = source;
                    var id = session ?? "";
                    var old = ConversationSessions();
                    var related = old.Where(item => item.Folder.Equals(requestData.Folder, StringComparison.OrdinalIgnoreCase) &&
                        (item.ConversationId == source || (item.ConversationId is null &&
                            chats.GetValueOrDefault((item.Engine, item.Folder.ToUpperInvariant(), item.Id)) == source))).ToArray();
                    var title = related.LastOrDefault()?.Title ?? Redact(text).Split('\n')[0].Trim();
                    var latest = new SavedSession(id, selected.Name, requestData.Folder, title[..Math.Min(title.Length, 84)], source);
                    settings = settings with { Sessions = new[] { latest }.Concat(old
                        .Where(item => !(item.Engine == latest.Engine && item.Id == latest.Id &&
                            item.Folder.Equals(latest.Folder, StringComparison.OrdinalIgnoreCase) &&
                            (id.Length > 0 || item.ConversationId == source)))
                        .Select(item => related.Contains(item) ? item with { ConversationId = source } : item)).ToArray() };
                    settings = settings with { Transcript = (settings.Transcript ?? []).Append(completedTurn).TakeLast(120).ToArray() };
                    Save();
                    RefreshHistory();
                }
            }
            if (!cancellation.IsCancellationRequested)
                status.Text = appliedEdit && (rejectedEdit || blockedCommand) ? T("Выполнено частично", "Partially completed")
                    : blockedCommand ? T("Задача заблокирована", "Task blocked") : rejectedEdit ? T("Изменение не применено", "Change not applied") : succeeded ? T("Готово", "Done") : T("Запуск завершился с ошибкой", "Run failed");
        }
        catch (GatewayException ex) {status.Text=(external?.Title??selected.Name)+" · "+modelName;message.Text=ex.Message;}
        catch (HttpRequestException ex) {status.Text=ex.HttpRequestError==HttpRequestError.NameResolutionError?"DNS":"Нет соединения или TLS";}
        catch (OperationCanceledException) { status.Text = stopRequested ? T("Остановлено", "Stopped") : T("Время задачи истекло", "Task time limit reached"); }
        catch (Exception error) { status.Text = T("Ошибка", "Error"); message.Text = Redact(error.Message); }
        finally
        {
            RoutingLog.Write(routingId, "finished", new { status = status.Text, provider = selected.Name,
                model = RoutingLog.Model(modelName), durationSeconds = (int)stopwatch.Elapsed.TotalSeconds });
            running = null;
            settings = settings with { RunLog = (settings.RunLog ?? []).Append(new LocalTurn(
                requestData.Folder, selected.Name, modelName, session ?? "", Redact(text), Redact(message.Text ?? ""), thinking.Text ?? "", image, status.Text, ConversationId: image ? null : source))
                .TakeLast(120).ToArray() };
            Save();
            busy.IsIndeterminate = busy.IsVisible = false;
            thoughts.Header=T("Размышления","Thinking");
            thoughts.IsExpanded=false;
            stopwatch.Stop();
            clock.Stop();
            UpdateElapsed();
            send.IsVisible = sidebar.IsEnabled = repeat.IsEnabled = reviewers.IsEnabled = teamMode.IsEnabled = profile.IsEnabled = engineChoice.IsEnabled = true;
            stop.IsVisible = false;
            googleImageModel.IsEnabled = true;
            scroll.ScrollToEnd();
        }
        if (retry is not null && !cancellation.IsCancellationRequested && !image && source == chatId && settings.AutomaticModel)
            await Run(text, routingId: Guid.NewGuid(), reserve: retry);
        string Redact(string value) => secret.Length == 0 ? value : value.Replace(secret, "[•••]");
    }
}
