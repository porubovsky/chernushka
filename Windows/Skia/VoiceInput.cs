using System.Runtime.InteropServices;
using Avalonia.Threading;
using static L10n;

sealed partial class WorkspaceWindow
{
    [DllImport("user32.dll")]
    private static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);

    private async Task Dictate()
    {
        if(running!=null || !OperatingSystem.IsWindows())return;
        if(promptOverride!=null){
            status.Text=T("Сначала сбросьте замену текста запроса.","Reset the prompt override first.");
            return;
        }
        request.Focus();
        await Dispatcher.UIThread.InvokeAsync(()=> {
            if(!IsActive || !request.IsFocused || running!=null)return;
            status.Text=T("Диктовка Windows · Win+H · проверьте текст перед отправкой",
                          "Windows dictation · Win+H · review before sending");
            const byte win=0x5B,h=0x48;
            keybd_event(win,0,1,0);
            keybd_event(h,0,0,0);
            keybd_event(h,0,2,0);
            keybd_event(win,0,3,0);
        },DispatcherPriority.Background);
    }
}
