using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private sealed record PreparedDirectory(OpenedRoot Root,ScanProgress Scan,FilterSpec Filter,
        ResultHandle Handle,SnapshotItem Selected,DirectoryPageSource Directories)
    {
        public bool Adopted {get;set;}
    }
    private CancellationTokenSource? directoryStep;
    private int directoryDirection;
    private bool FullScreenMedia=>!slideShow&&selected is {Item:not null} row&&TrySubmittedBrowserFilter(out var filter)
        &&directoryMode.UsesFullScreenMedia(filter,fullScreen,row.Kind);
    private bool HasMediaStep(int direction)
    {
        if(directoryMode.CrossFolders&&BrowserParentDirectory is not null)return true;
        if(selected is not {} row)return false;
        if(results?.Navigation is {} nav)return nav.Move((int)row.Ordinal,direction)!=row.Ordinal;
        return direction>0?row.Ordinal+1<(results?.Count??firstPageSequence.Length):row.Ordinal>0;
    }

    private async Task StepViewer(int direction)
    {
        if(!FullScreenMedia||selected is not {} origin||catalog is null){Navigate(direction);return;}
        var source=results;long at=origin.Ordinal,version=selection;
        long target=source?.Navigation is {} index?index.Move((int)at,direction)
            :resultHandle is {} handle?await catalog.ReadMediaNavigationTarget(handle.Id,at,direction,selectionStop.Token)
            :PreviewSequence.Move(firstPageSequence.Select(item=>item.Kind).ToArray(),(int)at,direction);
        if(version!=selection||closing||!FullScreenMedia||!ReferenceEquals(source,results))return;
        if(target!=at)Navigate(checked((int)(target-at)));
        else await StepOutsideCurrentDirectory(direction);
    }

    private async Task StepOutsideCurrentDirectory(int direction)
    {
        if(!FullScreenMedia||!directoryMode.CrossFolders||direction==0||resultHandle is not {} original||
           !TrySubmittedBrowserFilter(out var query)||selected is not {} origin||catalog is not {} store||
           replacingRoot||queryBusy||scanTask is {IsCompleted:false}&&!BrowserSequenceLocked)return;
        // An automatic recheck may still be running after file activation.
        // The viewer owns a frozen snapshot. OpenRoot retires the old scan only
        // after the adjacent directory has a readable, selected media item.
        if(directoryStep is not null)
        {
            if(direction==directoryDirection)return;
            directoryStep.Cancel();
        }
        using var work=browserWork.Enter();if(work is null)return;
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        stop.CancelAfter(TimeSpan.FromSeconds(45));
        directoryStep=stop;directoryDirection=direction;
        var mode=directoryMode;
        long view=viewerModeRevision,version=selection,request=directoryEntryRequest;
        bool Owns()=>!closing&&fullScreen&&view==viewerModeRevision&&version==selection&&ReferenceEquals(selected,origin)
            &&ReferenceEquals(original,resultHandle)&&mode==directoryMode&&directoryStep==stop&&!stop.IsCancellationRequested;
        string? worker=verifyScanWorkerExecutable??ScanWorkerClient.FindExecutable(ScanWorkerDirectory);
        // The sibling resolver continues off the dispatcher. Capture the XAML geometry here.
        double width=GridCardWidth;bool paths=gridShowPaths;
        long nextGeneration=generation+1;
        PreparedDirectory? prepared=null;
        async Task<string?> Resolve(string directory,bool last,CancellationToken token)
        {
            if(!Owns()||request!=directoryEntryRequest)throw new OperationCanceledException();
            var opened=await new RootIdentityResolver(store,worker).Open(directory,token);
            if(opened.Availability!="online")throw new IOException("相邻目录暂时不可用。");
            var scoped=query with{RootId=opened.RootId,ObservedRootEpoch=opened.Epoch,DirectoryScope="",ScopeDirectFiles=false};
            var exclusions=ScanExclusions(scoped,directory);
            var scan=await new DirectoryIndexer(store,worker).Scan(opened.RootId,directory,opened.Epoch,false,exclusions,null,token);
            if(scan.State!="ready"||scan.BudgetLimited)throw new IOException("相邻目录读取不完整。");
            var handle=await store.CreateSnapshot(mode.Files(scoped),opened.Epoch,nextGeneration,token);
            try
            {
                if(!await store.RetainSnapshot(handle.Id,token))throw new IOException("目录内容已经改变。");
                string? path=await FolderBrowsing.MediaEdge(store,handle,last,token);
                if(path is null)return null;
                var ordinal=await store.FindOrdinal(handle.Id,Path.GetRelativePath(directory,path),token);
                if(ordinal is null)throw new IOException("目标文件已经移动。");
                var row=(await store.ReadPage(handle.Id,ordinal.Value,1,token)).Single();
                var pages=await ReadDirectoryRows(directory,scoped,width,paths,token);
                prepared=new(opened,scan,scoped,handle,row,pages);
                return path;
            }
            finally{if(prepared is null)await store.ReleaseSnapshot(handle.Id);}
        }
        try
        {
            string? target=await mode.Cross(root,query,direction,TreeListingDirectory,fullScreen,origin.Kind,Resolve,stop.Token);
            if(target is null||prepared is null||!Owns()||request!=directoryEntryRequest)return;
            await OpenRoot(Path.GetDirectoryName(target)!,forceRefresh:true,canAccept:Owns,sibling:prepared);
        }
        catch(OperationCanceledException){}
        catch(Exception error){verifySiblingFailure?.Invoke(error);if(Owns()){Status.Text=UserMessages.Error(error);if(viewerCaption is not null)viewerCaption.Text=Status.Text;}}
        finally
        {
            if(directoryStep==stop)directoryStep=null;
            if(prepared is {Adopted:false})
            {
                await prepared.Directories.DisposeAsync();
                await store.ReleaseSnapshot(prepared.Handle.Id);
            }
        }
    }

    // Admission and history run through OpenRoot. The previous image remains
    // on screen until the new media row has been accepted by SelectPreview.
    private async Task PublishPreparedDirectory(PreparedDirectory next)
    {
        var store=catalog!;
        var previous=resultHandle;var prior=results;var oldFolders=directoryPages;
        var source=new VirtualResults(store,next.Handle,DispatcherQueue);
        var item=new FileRow(next.Selected.Ordinal);
        item.Fill(next.Selected);source.Retain(item,next.Selected.Ordinal,null);
        source.SetPresentation(GridCardWidth,gridShowPaths);
        queryStop.Dispose();queryStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        generation++;queryRequest++;queryBusy=false;automaticQueryPending=false;
        metadataDemandStop.Cancel();metadataDemandStop.Dispose();metadataDemandStop=new();
        CancelThumbnails();ClearPrefetchedImages();prefetchedDetails.Clear();prefetchedDetailBytes=0;
        firstPageRows.Clear();firstPageSequence=[];firstPageFilter=null;browserEmptyError=null;browserScanError=null;
        resultHandle=next.Handle;results=source;directoryPages=next.Directories;next.Adopted=true;
        submittedBrowserFilter=scannedPolicy=next.Filter;lastAppliedFilter=directoryMode.Files(next.Filter);
        scanTask=Task.FromResult(next.Scan);scanProgress[rootId]=(next.Scan,DateTimeOffset.UtcNow);
        scanScheduler.Prefer(rootId);browserRootReady=true;reconcilePending=false;
        monitor=MonitorOpenedDirectory(root,rootId,epoch);
        updatingBrowser=true;
        try
        {
            BindBrowserResults(source,[]);ActiveBrowser.SelectedItem=item;
            if(viewerStrip is not null){viewerStrip.ItemsSource=source;viewerStrip.SelectedItem=item;}
            browserEntryOrdinal=-1;browserOffset=0;browserAnchorPath=null;
            scanPreviewRefresh.Reset();
            if(activeTreeRoot is {} node)node.Content=new FolderNode(root,(node.Content as FolderNode)?.Label??FolderLabel(root),rootId,"",root,Icon:(node.Content as FolderNode)?.Icon);
            UpdateDirectoryScopeBanner(next.Filter);ShowActiveFilters(next.Filter);UpdateDirectorySummary(next.Handle);
            Status.Text="";replacingRoot=false;QueueTreeRefresh();
        }
        finally{updatingBrowser=false;prior?.Dispose();}
        var loading=SelectPreview(item);
        if(previous is not null)await store.ReleaseSnapshot(previous.Id);
        if(oldFolders is not null)await oldFolders.DisposeAsync();
        await loading;
        if(!closing&&ReferenceEquals(resultHandle,next.Handle))
        {
            if(externalImageSession is null&&settings is not null)await settings.Save("last-root.json",root);
            _=StartMetadataRefresh();
        }
    }
    private RootChangeMonitor MonitorOpenedDirectory(string path,string id,long activeEpoch)
        =>new(path,()=>DispatcherQueue.TryEnqueue(()=>
        {
            if(id!=rootId||activeEpoch!=epoch||replacingRoot||closing)return;
            reconcilePending=true;_=Reconcile();
        }),catalog!,id,activeEpoch,[dataDirectory]);
}
