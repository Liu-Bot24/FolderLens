using Microsoft.UI.Xaml;
using FolderLens.Infrastructure;

namespace FolderLens.App;

public partial class LensApplication : Application
{
    private readonly long launchForeground=WindowFocus.Foreground;
    private Window? window;
    private string? diagnosticDirectory;
    public LensApplication() {
        UnhandledException+=(_,error)=>RecordFatal(error.Exception);
        var command=Environment.GetCommandLineArgs();
        if(command.Contains("--verify-refresh"))
        {
            UnhandledException+=(_,error)=>Console.Error.WriteLine(error.Exception.ToString());
            if(command.Contains("--verify-dark"))RequestedTheme=ApplicationTheme.Dark;
            else if(command.Contains("--verify-light"))RequestedTheme=ApplicationTheme.Light;
        }
        InitializeComponent();
    }
    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            string[] command=Environment.GetCommandLineArgs();string directory=await AppPaths.DataDirectory(command);
            if(FolderLens.Core.DevelopmentDiagnostics.Enabled)diagnosticDirectory=Path.Combine(directory,"logs");
            var activation=ActivationRequest.Parse(command[1..]) with{RequestedForeground=launchForeground};
            var broker=await SingleInstanceBroker.Acquire(directory,activation);if(broker is null){Exit();return;}
            var main=new MainWindow{InstanceBroker=broker,InitialDataDirectory=directory,InitialActivation=activation};window=main;
            if(command.Contains("--verify-refresh"))
            {
                bool wide=command.Contains("--verify-wide");
                // Moving outside the display does not remove a window from the
                // taskbar. This is not a guarantee of foreground isolation.
                main.AppWindow.IsShownInSwitchers=false;
                main.AppWindow.MoveAndResize(new(-16000,-16000,wide?3840:1280,wide?2088:900));
                main.AppWindow.Show(false);
            }
            else main.ShowAtStartup(launchForeground);
        }
        catch(Exception error)
        {
            RecordFatal(error);
            if(Environment.GetCommandLineArgs().Contains("--verify-refresh"))
            {Console.Error.WriteLine(error);Environment.ExitCode=1;Exit();return;}
            window=new Window{Title="FolderLens",Content=new Microsoft.UI.Xaml.Controls.TextBlock{Text="无法启动 FolderLens："+UserMessages.Error(error),TextWrapping=TextWrapping.Wrap,Margin=new Thickness(24)}};window.Closed+=(_,_)=>Exit();WindowFocus.Show(window,launchForeground);
        }
    }
    private void RecordFatal(Exception error)=>FatalDiagnosticLog.Record(diagnosticDirectory,error,typeof(LensApplication).Assembly.GetName().Version?.ToString());
}
