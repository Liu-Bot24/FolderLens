using System.Runtime.InteropServices;
using FolderLens.Contracts;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    // Until the catalog publishes the siblings there is no row, ordinal or file
    // version to navigate. Own the first frame separately from the old selection.
    private sealed class DirectImage(string path,bool maximized)
    {
        public string Path=path;
        public Task<ExplorerSort.Order?> OrderTask=Task.FromResult<ExplorerSort.Order?>(null);
        public ExplorerSort.Order? Order;
        public bool Binding;
        public readonly CancellationTokenSource Stop=new();
        public string[] Neighbors=[];
        public int Index,Direction=1;
        public bool Pumping,Switching;
        public readonly Dictionary<string,EarlyFit> Ready=new(StringComparer.Ordinal);
        public readonly bool Maximized=maximized;
        public readonly Grid Surface=new();
        public readonly CanvasControl Canvas=new();
        public readonly TaskCompletionSource Drawn=new(TaskCreationOptions.RunContinuationsAsynchronously);
        public SourceFileStamp Stamp;
        public WorkerEnvelope? Message;
        public CanvasBitmap? Bitmap;
        public bool Adopted,Dismissed;
        public int Wheel;
    }
    private ExplorerSort.Order? explorerOrder;
    private Task<ExplorerSort.Order?>? startupOrder;
    private DirectImage? directImage,initialFrame;
    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint hwnd,int attribute,ref int value,int bytes);
    [DllImport("dwmapi.dll")]
    private static extern int DwmFlush();

    // A WinUI HWND can expose its white class background before the first
    // composition commit. Keep only the new viewer off the desktop until
    // Win2D has drawn the requested bitmap and the compositor has presented it.
    private async Task ShowFirstImage(DirectImage first,long foreground)
    {
        const int cloak=13;
        var hwnd=WinRT.Interop.WindowNative.GetWindowHandle(this);
        int enabled=1,disabled=0;
        var committed=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        void Rendered(object? sender,object args)
        {
            if(first.Drawn.Task.IsCompletedSuccessfully)committed.TrySetResult();
        }
        bool hidden=DwmSetWindowAttribute(hwnd,cloak,ref enabled,sizeof(int))>=0;
        try
        {
            CompositionTarget.Rendered+=Rendered;
            AppWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
            AppWindow.Show(false);
            first.Canvas.Invalidate();
            // Occlusion, display changes and device loss may suspend rendering.
            await Task.WhenAny(committed.Task,Task.Delay(700,lifetime.Token));
            if(hidden&&committed.Task.IsCompletedSuccessfully)await Task.Run(DwmFlush);
        }
        finally
        {
            CompositionTarget.Rendered-=Rendered;
            if(hidden)DwmSetWindowAttribute(hwnd,cloak,ref disabled,sizeof(int));
        }
        if(!lifetime.IsCancellationRequested)WindowFocus.Show(this,foreground);
    }

    private async Task StartImageViewer(long foreground)
    {
        var first=initialFrame=BeginDirectImage(InitialActivation.File!,startup:true);
        await DecodeDirectImage(first,lifetime.Token,startupDecode);
        if(first.Bitmap is not null)await ShowFirstImage(first,foreground);
        BuildBrowser();
        if(directImage is not null)FocusIfForeground(first.Canvas,FocusState.Programmatic);
        startupDecode=null;
        if(lifetime.IsCancellationRequested){await RequestShutdown();return;}
        if(directImage is null)
        {
            RestoreBrowserPresenter(true);
            WindowFocus.Show(this,foreground);
        }
        await Initialize();
        initialFrame=null;
    }
    private static bool IsExplorerPicture(ActivationRequest request)=>
        request.ShowImageViewer&&request.File is {} path&&FileKinds.Candidate(path)=="image";

    private DirectImage BeginDirectImage(string path,bool startup=false,long foreground=0)
    {
        bool maximized=directImage?.Maximized??(startup||fullScreen&&wasMaximized||
            AppWindow.Presenter is OverlappedPresenter {State:OverlappedPresenterState.Maximized});
        if(directImage is {} old)FinishDirectImage(old,keepPresenter:true);
        var image=directImage=new DirectImage(Path.GetFullPath(path),maximized);
        image.OrderTask=startupOrder??ExplorerSort.Read(foreground,path);
        startupOrder=null;
        _=PrepareOpeningNeighbors(image);
        var canvas=image.Canvas;
        canvas.ClearColor=browserBuilt&&PreviewSurface.Background is SolidColorBrush mat?mat.Color:Microsoft.UI.ColorHelper.FromArgb(255,32,36,43);
        canvas.Draw+=DrawDirectImage;
        image.Surface.PointerWheelChanged+=(_,args)=>
        {
            args.Handled=true;
            if(ViewerModifiers()==0&&wheelBehavior=="next")QueueDirectWheel(image,args.GetCurrentPoint(image.Surface).Properties.MouseWheelDelta);
        };
        image.Surface.PreviewKeyDown+=(_,args)=>
        {
            if(image!=directImage||ViewerModifiers()!=0)return;
            switch(args.Key)
            {
                case Windows.System.VirtualKey.Escape: DismissDirectImage(image);break;
                case Windows.System.VirtualKey.Right: case Windows.System.VirtualKey.PageDown: QueueDirectWheel(image,-120);break;
                case Windows.System.VirtualKey.Left: case Windows.System.VirtualKey.PageUp: QueueDirectWheel(image,120);break;
                default:return;
            }
            args.Handled=true;
        };
        image.Surface.DoubleTapped+=(_,args)=>{args.Handled=true;DismissDirectImage(image);};
        canvas.IsTabStop=true;
        image.Surface.Background=new SolidColorBrush(canvas.ClearColor);
        image.Surface.Children.Add(canvas);
        Canvas.SetZIndex(image.Surface,1);
        if(startup)Content=image.Surface;
        return image;
    }

    private void DrawDirectImage(CanvasControl sender,CanvasDrawEventArgs args)
    {
        if(directImage is not {} image||sender!=image.Canvas||image.Bitmap is not {} bitmap||
            image.Adopted&&!ReferenceEquals(bitmap,fitBitmap))return;
        var data=image.Message!.Metadata!.Value;
        double w=data.GetProperty("width").GetInt32(),h=data.GetProperty("height").GetInt32();
        double scale=Math.Min(1/sender.XamlRoot.RasterizationScale,Math.Min(sender.ActualWidth/w,sender.ActualHeight/h));
        w*=scale;h*=scale;
        args.DrawingSession.DrawImage(bitmap,new Rect((sender.ActualWidth-w)/2,(sender.ActualHeight-h)/2,w,h));
        if(image.Drawn.TrySetResult())DispatcherQueue.TryEnqueue(()=>PumpDirect(image));
    }

    private sealed record DirectDecode(SourceFileStamp Stamp,ImageReply Reply);
    private Task<DirectDecode?>? startupDecode;

    private async Task<DirectDecode?> ReadDirectImage(string path,int width,int height,bool showHidden,CancellationToken token,WorkerClient? decoder=null)
    {
        var observed=await prefetchSourceProbe.ReadObservation(path,token).ConfigureAwait(false);
        if(observed.Hydration!="local"||observed.SkipReason!=null||
            (observed.Attributes&(long)FileAttributes.Hidden)!=0&&!showHidden)return null;
        var stamp=SourceFileProbe.Stamp(observed);
        var target=new ImageParameters(Math.Max(256,width),Math.Max(256,height));
        Task<ImageReply> Request(string operation)=>(decoder??previewWorker!).RequestPixels(path,operation,
            new("direct",1,1,1,1,1),target,token,stamp);
        var reply=await (FileKinds.Raw.Contains(Path.GetExtension(path))?RawPreview.Open(Request):Request("fit")).ConfigureAwait(false);
        return new(stamp,reply);
    }

    private async Task DecodeDirectImage(DirectImage image,CancellationToken token,Task<DirectDecode?>? pending=null)
    {
        try
        {
            var size=AppWindow.Size;
            var decoded=await (pending??ReadDirectImage(image.Path,size.Width,size.Height,ShowHidden.IsChecked==true,token));
            if(decoded is null)return;
            var reply=decoded.Reply;
            image.Stamp=decoded.Stamp;
            try
            {
                if(image!=directImage||closing||token.IsCancellationRequested)return;
                var metadata=reply.Message.Metadata!.Value;
                if(metadata.GetProperty("pages").GetInt32()>1&&!metadata.GetProperty("isAnimated").GetBoolean()&&!metadata.GetProperty("isRaw").GetBoolean())return;
                image.Message=reply.Message;
                var device=CanvasDevice.GetSharedDevice();
                image.Bitmap=reply.Message.Pixels is {} pixels?CreatePixelBitmap(pixels,reply.TakePixels(),device):await LoadLocalBitmap(reply.AssetPath!,device);
                if(image!=directImage||closing){image.Bitmap.Dispose();image.Bitmap=null;return;}
                if(browserBuilt)
                {
                    WindowHost.Children.Add(image.Surface);
                    if(AppWindow.Presenter.Kind!=AppWindowPresenterKind.FullScreen)
                    {
                        SetContentInTitleBar(false);
                        AppWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
                    }
                }
                image.Canvas.Invalidate();
                PumpDirect(image);
                // An occluded or minimized window need not receive a draw callback.
                if(browserBuilt)await Task.WhenAny(image.Drawn.Task,Task.Delay(250,token));
            }
            finally{await previewWorker!.ReleaseAsset(reply);}
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){}
        catch(Exception error)
        {
            // Let the normal browser handle inaccessible sources, cloud approval
            // and decoder errors with the existing per-file diagnostics.
            RecordWebView("Direct image fallback: "+error.GetType().Name);
        }
        finally{if(image.Bitmap is null)FinishDirectImage(image);}
    }

    private WorkerEnvelope? AdoptDirectImage(FileRow row,long current,DirectImage? image)
    {
        if(image is null||image!=directImage||image.Bitmap is not {} bitmap||image.Adopted||
            !string.Equals(image.Path,SourcePath(row),StringComparison.OrdinalIgnoreCase)||
            Stamp(row)!=image.Stamp||bitmap.Device!=ImageCanvas.Device)return null;
        var message=image.Message! with{Context=Context(row,current)};
        var metadata=message.Metadata!.Value;
        if(metadata.GetProperty("isAnimated").GetBoolean())return null;
        image.Adopted=true;
        DisplayFit(bitmap,message,current);
        _=RecordPreviewMetadata(row,new(message,null),current,selectionStop.Token);
        return message;
    }

    private void DismissDirectImage(DirectImage image)
    {
        if(image!=directImage)return;
        image.Dismissed=true;
        FinishDirectImage(image);
        if(fullScreen)_=ReturnToBrowser();
    }

    private void FinishDirectImage(DirectImage image,bool keepPresenter=false)
    {
        if(image!=directImage)return;
        directImage=null;
        image.Stop.Cancel();
        foreach(var fit in image.Ready.Values)fit.Bitmap.Dispose();
        image.Ready.Clear();
        image.Canvas.Draw-=DrawDirectImage;
        if(browserBuilt)WindowHost.Children.Remove(image.Surface);
        else Content=null;
        image.Canvas.RemoveFromVisualTree();
        if(!image.Adopted)image.Bitmap?.Dispose();
        image.Bitmap=null;
        if(!browserBuilt||keepPresenter||fullScreen||closing||AppWindow.Presenter.Kind!=AppWindowPresenterKind.FullScreen)return;
        RestoreBrowserPresenter(image.Maximized);
    }
}
