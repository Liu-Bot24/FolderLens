using Microsoft.UI.Xaml;
using Microsoft.UI.Windowing;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private bool maximizeOnActivation;
    private bool FocusIfForeground(UIElement element,FocusState state)=>WindowFocus.Focus(this,element,state);
    internal async Task ShowAtStartup(long requestedForeground)
    {
        // Maximize() can activate a hidden window. Defer it until our window owns focus.
        maximizeOnActivation=startupDecode is null;
        Activated+=(_,args)=>
        {
            if(args.WindowActivationState==WindowActivationState.Deactivated||!maximizeOnActivation||!WindowFocus.IsForeground(this))return;
            maximizeOnActivation=false;
            if(AppWindow.Presenter is OverlappedPresenter presenter)presenter.Maximize();
        };
        if(startupDecode is not null)await StartImageViewer(requestedForeground);
        else WindowFocus.Show(this,requestedForeground);
    }
}
