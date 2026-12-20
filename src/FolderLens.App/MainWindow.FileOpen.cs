using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.UI.Xaml.Controls;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private async Task OpenActivation(ActivationRequest request,DirectImage? startup=null)
    {
        if(!string.IsNullOrEmpty(request.File))await OpenPath(request.File,IsExplorerPicture(request),startup,request.RequestedForeground);
        else if(!string.IsNullOrEmpty(request.Root)){RootPath.Text=request.Root;await OpenRoot(request.Root);}
    }

    private sealed class PendingFileOpen(string path,long interaction,CancellationTokenSource cancellation,bool showImageViewer)
    {
        public DirectImage? FirstFrame {get;init;}
        public bool ShowImageViewer {get;}=showImageViewer;
        public string Path=>FirstFrame?.Path??path;
        public long Interaction {get;}=interaction;
        public CancellationTokenSource Cancellation {get;}=cancellation;
        public long RootVersion {get;set;}=-1;
        public long Navigation {get;set;}=-1;
        public Task? LocationTask {get;set;}
        public Exception? Failure {get;set;}
    }
    private PendingFileOpen? pendingFileOpen;
    private void CancelPendingFileOpen()
    {
        var pending=pendingFileOpen;pendingFileOpen=null;
        pending?.Cancellation.Cancel();
    }
    private bool OwnsFileOpen(PendingFileOpen request)=>!closing&&ReferenceEquals(pendingFileOpen,request)
        &&!request.Cancellation.IsCancellationRequested&&request.Interaction==browserInteractionVersion
        &&(request.RootVersion<0||request.RootVersion==rootChangeVersion&&request.Navigation==directoryNavigationRequest);

    private async Task OpenPath(string path,bool showImageViewer=false,DirectImage? startup=null,long foreground=0)
    {
        CancelPendingFileOpen();path=Path.GetFullPath(path);
        using var cancellation=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        using var work=browserWork.Enter();
        if(work is null||closing)return;
        var first=startup??(showImageViewer?BeginDirectImage(path,foreground:foreground):null);
        var request=new PendingFileOpen(path,browserInteractionVersion,cancellation,showImageViewer){FirstFrame=first};
        pendingFileOpen=request;
        try
        {
            if(first is not null&&startup is null)
            {
                await DecodeDirectImage(first,cancellation.Token);
                if(OwnsFileOpen(request)&&foreground!=0)WindowFocus.Show(this,foreground);
            }
            if(first is not null)first.Order=await first.OrderTask;
            if(!OwnsFileOpen(request))return;
            bool directory=first?.Message is null&&await prefetchSourceProbe.IsDirectory(path,cancellation.Token);
            if(!OwnsFileOpen(request))return;
            if(directory){pendingFileOpen=null;await OpenRoot(path);return;}
            string parent=Path.GetDirectoryName(path)??throw new ArgumentException("文件路径无效。");
            // Explicit file activation starts a neutral browser query. Keep the
            // user's hidden-file choice; never reveal every hidden file silently.
            var filter=new FilterSpec{RootId=rootId.Length>0?rootId:"file-open",Kinds=[],ShowHidden=ShowHidden.IsChecked==true,
                Sort=first?.Order?.Sort??new(),Grouping=folderGrouping,MaxFolderLevels=request.ShowImageViewer?browseDepth:null};
            var view=new SavedView(parent,filter,null,0,DetailsMode.IsChecked==true){Ordinary=request.ShowImageViewer||directoryMode.Ordinary};
            await OpenRoot(parent,preserveDirectoryScope:true,restoredView:view,fileOpen:request,
                canAccept:()=>OwnsFileOpen(request),onAccepted:()=>{request.RootVersion=rootChangeVersion;request.Navigation=directoryNavigationRequest;});
            await TryConsumeFileOpen();
            if(OwnsFileOpen(request)&&request.RootVersion>=0)
            {
                pendingFileOpen=null;
                if(request.Failure is {} failure)
                {
                    FileTitle.Text=Path.GetFileName(path);QualityLabel.Text=UserMessages.Error(failure);ShowError(failure);
                    return;
                }
                string message=browserScanError is not null?"当前已加载的文件中没有找到指定文件，请先处理文件夹扫描错误。":
                    "没有在当前列表中找到指定文件。它可能已移动、无法访问，或被“显示隐藏文件”设置排除。";
                FileTitle.Text=Path.GetFileName(path);QualityLabel.Text=message;Status.Text=message;
            }
        }
        catch(OperationCanceledException) when(cancellation.IsCancellationRequested){}
        finally
        {
            if(ReferenceEquals(pendingFileOpen,request))pendingFileOpen=null;
            if(first is not null)FinishDirectImage(first);
        }
    }
    private Task TryConsumeFileOpen()
    {
        if(pendingFileOpen is not {Failure:null} request||request.RootVersion<0||!OwnsFileOpen(request)||catalog is null)return Task.CompletedTask;
        return request.LocationTask is {IsCompleted:false} active?active:request.LocationTask=ConsumeFileOpen(request);
    }
    private async Task ConsumeFileOpen(PendingFileOpen request)
    {
        try
        {
            if(resultHandle is not null&&request.FirstFrame is {} first)first.Binding=true;
            string relative=Path.GetRelativePath(root,request.Path);
            if(resultHandle is {} handle&&results is {} source)
            {
                var token=request.Cancellation.Token;
                long? ordinal=await catalog!.FindOrdinal(handle.Id,relative,token);
                if(!OwnsFileOpen(request)||!ReferenceEquals(resultHandle,handle)||!ReferenceEquals(results,source))return;
                if(ordinal is null)return;
                if(request.FirstFrame is {} image&&image==directImage)
                {
                    await SeedViewerCache(image,handle,token);
                    if(!OwnsFileOpen(request)||!ReferenceEquals(results,source))return;
                }
                // Keep ownership and its cancellation through the target page
                // read. Detach only at the synchronous selection commit point.
                await SelectBrowserOrdinal(source,checked((int)ordinal.Value),token,request);
            }
            else if(!request.ShowImageViewer&&firstPageSequence.FirstOrDefault(row=>row.RelativePath==relative) is {} row)
            {
                pendingFileOpen=null;BeginBrowserMovement();
                bool prior=syncingBrowserSelection;syncingBrowserSelection=true;
                try{ActiveBrowser.SelectedItem=row;ActiveBrowser.ScrollIntoView(row,ScrollIntoViewAlignment.Leading);}
                finally{syncingBrowserSelection=prior;}
                await SelectPreview(row);
            }
        }
        catch(OperationCanceledException){}
        catch(Exception error)
        {
            // A final scan progress notification may overwrite the status
            // bar before OpenPath returns. Retain the error only for its owner.
            if(OwnsFileOpen(request)){request.Failure=error;ShowError(error);}
        }
    }
}
