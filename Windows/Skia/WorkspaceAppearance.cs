using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Presenters;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Styling;
using System.Runtime.InteropServices;
using static L10n;

sealed partial class WorkspaceWindow
{
    private readonly SolidColorBrush cardBackground = new();
    private readonly SolidColorBrush cardBorder = new();
    private readonly SolidColorBrush activeBackground = new();
    private readonly SolidColorBrush activeText = new();
    private readonly SolidColorBrush buttonBackground = new();
    private readonly SolidColorBrush hintText = new();
    private readonly SolidColorBrush selectorText = new();
    private readonly SolidColorBrush selectorBackground = new();

    private void InstallWorkspaceStyles()
    {
        Styles.Add(new Style(selector => selector.OfType<Button>())
        {
            Setters = { new Setter(Button.BackgroundProperty, buttonBackground) }
        });
        Styles.Add(new Style(selector => selector.OfType<Button>().Class("accent"))
        {
            Setters = { new Setter(Button.BackgroundProperty, activeBackground),
                new Setter(Button.ForegroundProperty, activeText) }
        });
        Styles.Add(new Style(selector => selector.OfType<Button>().Class("accent")
            .Template().OfType<ContentPresenter>().Name("PART_ContentPresenter"))
        {
            Setters = { new Setter(ContentPresenter.BackgroundProperty, activeBackground),
                new Setter(ContentPresenter.ForegroundProperty, activeText) }
        });
        Styles.Add(new Style(selector => selector.OfType<TextBox>().Template().OfType<TextBlock>().Name("PART_Watermark"))
        {
            Setters = { new Setter(TextBlock.ForegroundProperty, hintText), new Setter(TextBlock.OpacityProperty, 1d) }
        });
        Styles.Add(new Style(selector => selector.OfType<ComboBox>())
        {
            Setters = { new Setter(ComboBox.ForegroundProperty, selectorText),
                new Setter(ComboBox.BackgroundProperty, selectorBackground) }
        });
        Styles.Add(new Style(selector => selector.OfType<ComboBox>().Template().OfType<TextBox>())
        {
            Setters = { new Setter(TextBox.ForegroundProperty, selectorText) }
        });
        Styles.Add(new Style(selector => selector.OfType<ToggleSwitch>())
        {
            Setters = { new Setter(ToggleSwitch.OnContentProperty, ""),
                new Setter(ToggleSwitch.OffContentProperty, "") }
        });
    }

    private Border Card(Control child) => new()
    {
        Child = child, Padding = new Thickness(12), CornerRadius = new CornerRadius(12),
        Background = cardBackground, BorderBrush = cardBorder, BorderThickness = new Thickness(1)
    };

    private static readonly string[] Accents = ["blue", "green", "orange", "gray", "indigo"];

    private void ApplyTheme()
    {
        RequestedThemeVariant = settings.Theme switch
        {
            "dark" or "mono" => ThemeVariant.Dark, "light" => ThemeVariant.Light, _ => ThemeVariant.Default
        };
        RefreshPalette();
    }

    private void RefreshPalette()
    {
        var dark = ActualThemeVariant == ThemeVariant.Dark;
        var accent = Color.Parse((settings.Accent, dark) switch
        {
            ("green", false) => "#237646", ("green", true) => "#56BA80",
            ("orange", false) => "#A6470A", ("orange", true) => "#EE9B55",
            ("gray", false) => "#566276", ("gray", true) => "#A2AFBF",
            ("indigo", false) => "#5950B8", ("indigo", true) => "#AEA4FF",
            (_, false) => "#2467BA", _ => "#79AEFA"
        });
        if(settings.Theme=="mono")accent=Color.Parse("#70AEFF");
        Resources["SystemAccentColor"] = accent;
        Resources["SystemAccentColorLight1"] = accent;
        Resources["SystemAccentColorDark1"] = accent;
        Resources["SystemControlForegroundAccentBrush"] = new SolidColorBrush(accent);
        activeBackground.Color = accent;
        activeText.Color = Color.Parse(dark ? "#141922" : "#FFFFFF");
        buttonBackground.Color = Color.Parse(dark ? "#3A404D" : "#E3E9F1");
        selectorText.Color = Color.Parse(dark ? "#EEF2F7" : "#202835");
        selectorBackground.Color = Color.Parse(dark ? "#292E37" : "#F5F7FA");
        hintText.Color = Color.Parse(dark ? "#A4AEBD" : "#536278");
        Resources["TextControlPlaceholderForeground"] = hintText;
        cardBackground.Color = Color.FromArgb(dark ? (byte)31 : (byte)16, accent.R, accent.G, accent.B);
        cardBorder.Color = Color.FromArgb(dark ? (byte)62 : (byte)45, accent.R, accent.G, accent.B);
        Background = shell.Background = new SolidColorBrush(Color.Parse(dark ? "#1D2026" : "#F5F7FA"));

        if(settings.Theme=="mono") {
            Background = shell.Background = new SolidColorBrush(Color.Parse("#181818"));
            buttonBackground.Color=Color.Parse("#303030");
            selectorBackground.Color=Color.Parse("#212121");
            selectorText.Color=Color.Parse("#EEEEEE");
            hintText.Color=Color.Parse("#AAAAAA");
            cardBackground.Color=Color.Parse("#202020");
            cardBorder.Color=Color.Parse("#303030");
            activeText.Color=Color.Parse("#171717");
        }
        if (OperatingSystem.IsWindows() && TryGetPlatformHandle() is { HandleDescriptor: "HWND" } handle)
        {
            int useDark = dark ? 1 : 0;
            int caption = dark ? 0x26221F : 0xFAF7F5;
            DwmSetWindowAttribute(handle.Handle, 20, ref useDark, sizeof(int));
            DwmSetWindowAttribute(handle.Handle, 35, ref caption, sizeof(int));
        }
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr handle, int attribute, ref int value, int size);

    private async Task ShowAppearance()
    {
        string[] themes = ["system", "light", "dark", "mono"];
        var appearance = new ComboBox
        {
            ItemsSource = new[] { T("Системная", "System"), T("Светлая", "Light"), T("Тёмная", "Dark"), T("Графит","Graphite") },
            SelectedIndex = Math.Max(0, Array.IndexOf(themes, settings.Theme))
        };
        var accents = new ComboBox
        {
            ItemsSource = new[] { T("Синий", "Blue"), T("Зелёный", "Green"), T("Оранжевый", "Orange"),
                T("Серый", "Gray"), T("Индиго", "Indigo") },
            SelectedIndex = Math.Max(0, Array.IndexOf(Accents, settings.Accent))
        };
        var content = new StackPanel { Margin = new Thickness(18), Spacing = 10, HorizontalAlignment = HorizontalAlignment.Stretch };
        appearance.HorizontalAlignment = accents.HorizontalAlignment = HorizontalAlignment.Stretch;
        content.Children.AddRange([Heading(T("Тема", "Appearance")), appearance,
            Heading(T("Цвет акцента", "Accent color")), accents]);
        var dialog = new Window
        {
            Title = T("Оформление", "Appearance"), Width = 350, SizeToContent = SizeToContent.Height,
            CanResize = false, WindowStartupLocation = WindowStartupLocation.CenterOwner, Content = content
        };
        content.Children.Add(Action(T("Готово", "Done"), () => dialog.Close()));
        void Update()
        {
            settings = settings with { Theme = themes[appearance.SelectedIndex], Accent = Accents[accents.SelectedIndex] };
            ApplyTheme();
            dialog.RequestedThemeVariant = RequestedThemeVariant;
            Save();
        }
        dialog.RequestedThemeVariant = RequestedThemeVariant;
        appearance.SelectionChanged += (_, _) => Update();
        accents.SelectionChanged += (_, _) => Update();
        await dialog.ShowDialog(this);
    }
}
