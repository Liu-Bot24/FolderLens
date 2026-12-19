using System.Numerics;
using FolderLens.Contracts;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.Graphics.Canvas;
using Microsoft.UI.Xaml;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private WorkerClient? prefetchWorker;
    private CancellationTokenSource prefetchStop=new();
    private Task? prefetchTask;
    private PendingImagePrefetch? pendingImagePrefetch;
    private int prefetchDirection=1;
    private long lastNavigation;
    private int directionalRun;
    private double fitLatencyMs;
    private void ObserveFitLatency(long start)
    {
        double elapsed=System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        fitLatencyMs=fitLatencyMs==0?elapsed:.75*fitLatencyMs+.25*elapsed;
    }
    private void TrackPrefetchDirection(FileRow target)
    {
        if(selected is not {} previous||previous.Ordinal==target.Ordinal)
        {
            directionalRun=0;
            lastNavigation=0;
            return;
        }
        int direction=target.Ordinal>previous.Ordinal?1:-1;
        long now=System.Diagnostics.Stopwatch.GetTimestamp();
        var elapsed=System.Diagnostics.Stopwatch.GetElapsedTime(lastNavigation,now);
        bool adjacent=Math.Abs(target.Ordinal-previous.Ordinal)==1 ||
            results?.Navigation?.Move((int)previous.Ordinal,direction)==target.Ordinal;
        directionalRun=adjacent && lastNavigation!=0 && direction==prefetchDirection &&
            elapsed<TimeSpan.FromMilliseconds(800)?Math.Min(3,directionalRun+1):adjacent?1:0;
        prefetchDirection=direction;
        lastNavigation=now;
    }
    private sealed record PendingImagePrefetch(FileRow Row,string Root,long Epoch,long Generation,int Width,int Height,CancellationToken Token)
    {
        public TaskCompletionSource Completed {get;}=new(TaskCreationOptions.RunContinuationsAsynchronously);
        public long Started;
        public bool PixelsDecoded;
    }
    // Only give a matching decode with a substantial head start a chance
    // to complete. Never hold up a reversal or unrelated selection.
    private bool CanAdoptPrefetch(FileRow row)=>pendingImagePrefetch is {} pending&&!pending.Token.IsCancellationRequested&&
        ReferenceEquals(pending.Row,row)&&pending.Root==rootId&&pending.Epoch==epoch&&pending.Generation==generation&&
        (pending.PixelsDecoded||pending.Started!=0&&System.Diagnostics.Stopwatch.GetElapsedTime(pending.Started).TotalMilliseconds>=Math.Clamp(.55*fitLatencyMs,40,200));
    private readonly LinkedList<PrefetchedImage> prefetched=[];
    private long prefetchBytes;
    private long preparedPrefetchBytes;
    private readonly SemaphoreSlim preparedPrefetchGate=new(1,1);
    private long preparingPrefetchBytes;
    private static long PreparedPrefetchLimit=>Math.Clamp(WorkerResources.Shared.Snapshot.SoftLimitBytes/16,64L<<20,384L<<20);
    private const long PrefetchPayloadLimit=128L*1024*1024;
    private const int FitHistoryEntries=14;
    private PrefetchedImage? displayedFit;
    private readonly LinkedList<PrefetchedDetail> prefetchedDetails=[];
    private long prefetchedDetailBytes;
    private int prefetchPressurePending;
    private void OnPrefetchMemoryPressure()
    {
        if(Interlocked.Exchange(ref prefetchPressurePending,1)!=0)return;
        if(!DispatcherQueue.TryEnqueue(()=>
        {
            try
            {
                if(closing)return;
                prefetchStop.Cancel();ClearPrefetchedImages();prefetchedDetails.Clear();prefetchedDetailBytes=0;
            }
            finally{Volatile.Write(ref prefetchPressurePending,0);}
        }))Volatile.Write(ref prefetchPressurePending,0);
    }
    private sealed record PrefetchedDetail(string Root,long Epoch,string Path,long Version,SourceFileStamp Stamp,int X,int Y,byte[] Payload,PixelPayload? Pixels=null);
    private readonly SourceFileProbe prefetchSourceProbe=new();
    private sealed record PrefetchedImage(string Root,long Epoch,string Path,long Version,SourceFileStamp Stamp,int TargetWidth,int TargetHeight,byte[] Payload,WorkerEnvelope Message)
    {
        public byte[] Payload {get;set;}=Payload; // Encoded fallback or tightly packed pixels, as Message.Pixels declares.
        public CanvasBitmap? Bitmap;
        public long DeviceRevision;
        public long BitmapBytes;
        public bool WasDisplayed;
    }
    private void ReleasePreparedImage(PrefetchedImage image)
    {
        image.Bitmap?.Dispose();image.Bitmap=null;preparedPrefetchBytes-=image.BitmapBytes;image.BitmapBytes=0;
    }
    private void RemovePrefetchedImage(PrefetchedImage image)
    {
        if(!prefetched.Remove(image))return;prefetchBytes-=image.Payload.Length;image.Payload=[];ReleasePreparedImage(image);
    }
    private void ClearPrefetchedImages()
    {
        foreach(var image in prefetched){image.Payload=[];ReleasePreparedImage(image);}
        prefetched.Clear();prefetchBytes=0;
        ClearThumbnailBitmaps();
    }
    private void TrimFitHistory()
    {
        while(prefetched.Last is {} last&&(prefetched.Count>FitHistoryEntries||preparedPrefetchBytes+preparingPrefetchBytes>PreparedPrefetchLimit||prefetchBytes>PrefetchPayloadLimit))
            RemovePrefetchedImage(last.Value);
    }
    private void RetainDisplayedFit()
    {
        var cached=displayedFit;displayedFit=null;
        if(verifyColdSwitch||verifyEncodedPrefetch||cached is null||fitBitmap is null||offlinePreview
            ||cached.DeviceRevision!=imageResourceRevision||WorkerResources.Shared.Snapshot.UnderPressure)return;
        if(cached.Root==rootId&&cached.Epoch==epoch&&selected?.Item is {} item&&cached.Path==SourcePath(selected)&&cached.Version==item.Version)return;
        long cost=checked((long)fitBitmap.SizeInPixels.Width*fitBitmap.SizeInPixels.Height*4);
        if(cost>PreparedPrefetchLimit)return;
        foreach(var old in prefetched.Where(item=>item.Root==cached.Root&&item.Path==cached.Path).ToArray())RemovePrefetchedImage(old);
        cached.Bitmap=fitBitmap;fitBitmap=null;cached.BitmapBytes=cost;cached.WasDisplayed=true;
        prefetched.AddFirst(cached);preparedPrefetchBytes+=cost;TrimFitHistory();
    }
    private void TrackDisplayedFit(WorkerEnvelope message)
    {
        displayedFit=null;
        if(selected?.Item is null||Stamp(selected) is not {} stamp||message.Metadata is not {} metadata
            ||message.Context is not {} context||context.RootId!=rootId||context.RootEpoch!=epoch||context.FileVersion!=selected.Item.Version
            ||metadata.GetProperty("isAnimated").GetBoolean()||metadata.GetProperty("pages").GetInt32()>1&&!metadata.GetProperty("isRaw").GetBoolean())return;
        displayedFit=new(rootId,epoch,SourcePath(selected),selected.Item.Version,stamp,
            metadata.GetProperty("targetWidth").GetInt32(),metadata.GetProperty("targetHeight").GetInt32(),[],message){DeviceRevision=imageResourceRevision};
    }
    private static bool FitsTarget(PrefetchedImage image,int width,int height)
    {
        if(image.Message.Pixels is not {} pixels)return image.TargetWidth>=width&&image.TargetHeight>=height;
        var metadata=image.Message.Metadata!.Value;
        int sourceWidth=metadata.GetProperty("width").GetInt32(),sourceHeight=metadata.GetProperty("height").GetInt32();
        double scale=Math.Min(1,Math.Min((double)width/sourceWidth,(double)height/sourceHeight));
        return pixels.Width+1>=sourceWidth*scale&&pixels.Height+1>=sourceHeight*scale;
    }
    private async Task<CanvasBitmap> LoadPrefetchedBitmap(PrefetchedImage image)
    {
        if(image.Message.Pixels is {} pixels)return CreatePixelBitmap(pixels,image.Payload);
        using var bytes=new MemoryStream(image.Payload,false);using var random=bytes.AsRandomAccessStream();
        return await CanvasBitmap.LoadAsync(ImageCanvas,random);
    }
    private async Task PreparePrefetchedImage(PrefetchedImage image,CancellationToken token)
    {
        await preparedPrefetchGate.WaitAsync(token);
        try
        {
        token.ThrowIfCancellationRequested();
        if(closing||!prefetched.Contains(image))return;
        if(verifyEncodedPrefetch||image.Bitmap is not null||WorkerResources.Shared.Snapshot.UnderPressure)return;
        long reserve=image.Message.Pixels?.ByteLength??checked((long)image.TargetWidth*image.TargetHeight*4);
        if(reserve>PreparedPrefetchLimit)return;
        foreach(var old in prefetched.Reverse().ToArray())
        {if(preparedPrefetchBytes+reserve<=PreparedPrefetchLimit)break;if(!ReferenceEquals(old,image))RemovePrefetchedImage(old);}
        if(preparedPrefetchBytes+reserve>PreparedPrefetchLimit)return;
        preparingPrefetchBytes=reserve;
        long deviceRevision=imageResourceRevision;
        var bitmap=await LoadPrefetchedBitmap(image);
        if(token.IsCancellationRequested||closing||deviceRevision!=imageResourceRevision||!prefetched.Contains(image)||WorkerResources.Shared.Snapshot.UnderPressure)
        {bitmap.Dispose();return;}
        long cost=checked((long)bitmap.SizeInPixels.Width*bitmap.SizeInPixels.Height*4);
        if(preparedPrefetchBytes+cost>PreparedPrefetchLimit){bitmap.Dispose();return;}
        image.Bitmap=bitmap;image.BitmapBytes=cost;image.DeviceRevision=deviceRevision;preparedPrefetchBytes+=cost;
        // The GPU copy now owns the drawable pixels. Retaining another raw/PNG
        // copy for every history entry only wastes memory and GC bandwidth.
        prefetchBytes-=image.Payload.Length;image.Payload=[];
        }
        finally{preparingPrefetchBytes=0;preparedPrefetchGate.Release();}
    }
    private async Task<PrefetchedImage?> FindPrefetched(FileRow row,int width,int height,CancellationToken token)
    {
        string path=SourcePath(row);
        if(CanAdoptPrefetch(row)&&pendingImagePrefetch is {} pending&&pending.Width>=width&&pending.Height>=height)
        {
            int grace=pending.PixelsDecoded?200:(int)Math.Clamp(fitLatencyMs*1.1,25,310);
            try{await pending.Completed.Task.WaitAsync(TimeSpan.FromMilliseconds(grace),token);}
            catch(TimeoutException){token.ThrowIfCancellationRequested();if(ReferenceEquals(pendingImagePrefetch,pending))prefetchStop.Cancel();}
        }
        var cached=prefetched.FirstOrDefault(item=>item.Root==rootId&&item.Epoch==epoch&&item.Path==path&&item.Version==row.Item!.Version&&FitsTarget(item,width,height));
        if(cached is null)
        {
            if(verifyPreviewStage is not null&&ReferenceEquals(row,selected))
            {
                var candidate=prefetched.FirstOrDefault(item=>item.Path==path);
                verifyPreviewStage(candidate is null?"cacheAbsent":$"cacheMismatch version={candidate.Version}/{row.Item!.Version} size={candidate.TargetWidth}x{candidate.TargetHeight}/{width}x{height} epoch={candidate.Epoch}/{epoch}");
            }
            return null;
        }
        var stat=await prefetchSourceProbe.Read(path,token,approvedCloud.Contains(CloudKey(row)));
        token.ThrowIfCancellationRequested();
        if(!prefetched.Contains(cached)||cached.Root!=rootId||cached.Epoch!=epoch||cached.Version!=row.Item?.Version||cached.Path!=SourcePath(row))return null;
        bool current=stat==cached.Stamp;
        if(!current){RemovePrefetchedImage(cached);return null;}
        if(cached.Bitmap is not null&&cached.DeviceRevision!=imageResourceRevision){RemovePrefetchedImage(cached);return null;}
        if(cached.Bitmap is null&&cached.Payload.Length==0){RemovePrefetchedImage(cached);return null;}
        if(prefetched.Remove(cached))prefetched.AddFirst(cached);
        if(Environment.GetCommandLineArgs().Contains("--diagnostic-ui"))RecordWebView($"Prefetch hit ordinal={row.Ordinal}");
        return cached;
    }
    private async Task<bool> PresentPrefetched(PrefetchedImage cached,long current,CancellationToken token)
    {
        // Source observation and presentation have an await boundary. A pressure
        // event can retire the entry between them; treat that as a cache miss.
        if(!prefetched.Contains(cached)||cached.Bitmap is null&&cached.Payload.Length==0)return false;
        if(cached.Bitmap is not null&&cached.DeviceRevision!=imageResourceRevision){RemovePrefetchedImage(cached);return false;}
        CanvasBitmap bitmap;
        if(cached.Bitmap is {} prepared&&cached.DeviceRevision==imageResourceRevision)
        {
            // Ownership moves to the displayed image; cache eviction must never dispose it.
            bitmap=prepared;cached.Bitmap=null;preparedPrefetchBytes-=cached.BitmapBytes;cached.BitmapBytes=0;
            verifyPreviewStage?.Invoke("preparedBitmapHit");
        }
        else
        {
            ReleasePreparedImage(cached);
            bitmap=await LoadPrefetchedBitmap(cached);
        }
        RemovePrefetchedImage(cached);cached.Payload=[];
        if(current!=selection||token.IsCancellationRequested){bitmap.Dispose();return false;}
        ReplaceDisplayedBitmap(bitmap);verifyBitmapSelection=current;sourceWidth=cached.Message.Metadata!.Value.GetProperty("width").GetInt32();sourceHeight=cached.Message.Metadata.Value.GetProperty("height").GetInt32();rawPreviewOnly=cached.Message.Quality=="rawEmbedded";ApplyViewerSizing();
        displayedFit=cached;cached.DeviceRevision=imageResourceRevision;
        return true;
    }
    private void SchedulePrefetch(long current,bool yieldToInput=false,bool loadingTarget=false)
    {
        if(verifyColdSwitch)return;
        prefetchStop.Cancel();prefetchStop.Dispose();prefetchStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var token=prefetchStop.Token;prefetchTask=PrefetchNeighbours(current,token,yieldToInput,loadingTarget);
    }
    private async Task PrefetchNeighbours(long current,CancellationToken token,bool yieldToInput,bool loadingTarget)
    {
        using var work=browserWork.Enter();if(work is null||closing)return;
        if(selected is null||results is null||prefetchWorker is null||WorkerResources.Shared.Snapshot.UnderPressure)return;
        var sourceResults=results;long ordinal=selected.Ordinal;string sourceRoot=root,sourceRootId=rootId;long sourceEpoch=epoch,sourceGeneration=generation;
        // Prefetch for the current display size; enlarging the viewer requests more pixels on demand.
        int width=Math.Max(256,(int)(ImageCanvas.ActualWidth*Shell.XamlRoot.RasterizationScale)),height=Math.Max(256,(int)(ImageCanvas.ActualHeight*Shell.XamlRoot.RasterizationScale));

        try
        {
            // A held key can select another file within one frame of a hit.
            // Avoid starting and immediately tearing down the warm worker.
            if(yieldToInput)await Task.Delay(48,token);
            var resources=WorkerResources.Shared.Snapshot;
            long budget=Math.Min(PreparedPrefetchLimit,Math.Max(0,resources.SoftLimitBytes-resources.ProcessTreeBytes));
            // Backtracking in a hot set must not evict the pictures we just saw
            // to speculate past the end of the user's repeated range.
            bool extend=(immersive||fullScreen)&&(loadingTarget||displayedFit?.WasDisplayed!=true);
            var plan=PreviewSequence.Prefetch(checked((int)ordinal),sourceResults.Count,sourceResults.Navigation,
                prefetchDirection,width,height,budget,extend,directionalRun>=2&&fitLatencyMs<600);
            foreach(int index in plan)
            {
                token.ThrowIfCancellationRequested();
                if(sourceResults!=results||current!=selection||WorkerResources.Shared.Snapshot.UnderPressure)return;
                var row=(FileRow)sourceResults[index]!;await sourceResults.EnsureLoaded(row,token);
                if(current!=selection||sourceResults!=results||token.IsCancellationRequested)return;
                if(row.Item is null||row.Kind!="image")continue;
                // A warm prediction needs no I/O. Actual display still probes
                // the source before transferring bitmap ownership.
                string path=SourcePath(row);
                if(displayedFit is {} shown&&shown.Path==path&&shown.Version==row.Item?.Version&&shown.Root==rootId&&shown.Epoch==epoch)continue;
                if(row.Item is {} item&&prefetched.FirstOrDefault(p=>p.Root==rootId&&p.Epoch==epoch&&p.Path==path
                    &&p.Version==item.Version&&p.Bitmap is not null&&p.DeviceRevision==imageResourceRevision&&FitsTarget(p,width,height)) is {} warm)
                {
                    if(Math.Abs(index-ordinal)==1&&prefetched.Remove(warm))prefetched.AddFirst(warm);
                    continue;
                }
                bool missingProperties=Stamp(row) is null;
                var properties=await ResolveRow(row,sourceRootId,token);
                if(current!=selection||sourceRootId!=rootId||sourceEpoch!=epoch||sourceGeneration!=generation||sourceResults!=results||token.IsCancellationRequested)return;
                if(properties.HydrationState=="placeholder"&&!approvedCloud.Contains(CloudKey(row)))continue;
                if(Stamp(row) is not {} expectedStamp)continue;
                var observation=row.Item!;
                bool RowStillCurrent()=>sourceResults==results||results?.IndexOf(row)>=0&&row.Item is {} item&&SameCollectionObservation(item,observation);
                if(await FindPrefetched(row,width,height,token) is {} ready)
                {await PreparePrefetchedImage(ready,token);continue;}
                ImageReply? reply=null;
                var pending=new PendingImagePrefetch(row,sourceRootId,sourceEpoch,sourceGeneration,width,height,token);pendingImagePrefetch=pending;
                try
                {
                    // Start the isolated source probe while the image is still background work.
                    // Selection validates again: this warm-up does not authorize stale pixels.
                    var sourceStat=await prefetchSourceProbe.Read(path,token,approvedCloud.Contains(CloudKey(row)));
                    if(sourceStat!=expectedStamp)continue;
                    bool raw=FileKinds.Raw.Contains(Path.GetExtension(path));
                    var context=new RequestContext(sourceRootId,sourceEpoch,sourceGeneration,current,row.Item!.Version,1);
                    pending.Started=System.Diagnostics.Stopwatch.GetTimestamp();
                    reply=verifyEncodedPrefetch
                        ?await prefetchWorker.Request(path,raw?"rawEmbedded":"fit",context,new(width,height),token,expectedStamp,approvedCloud.Contains(CloudKey(row)))
                        :await prefetchWorker.RequestPixels(path,raw?"rawEmbedded":"fit",context,new(width,height),token,expectedStamp,approvedCloud.Contains(CloudKey(row)));
                    pending.PixelsDecoded=true;ObserveFitLatency(pending.Started);
                    if(verifyPrefetchBarrier is not null)await verifyPrefetchBarrier(row,token);
                    if(reply.Message.Metadata!.Value.GetProperty("isAnimated").GetBoolean())continue;
                    long encodedLength=reply.Message.Pixels?.ByteLength??new FileInfo(reply.AssetPath!).Length;if(encodedLength>PrefetchPayloadLimit)continue;
                    var metadata=reply.Message.Metadata!.Value;
                    if(metadata.GetProperty("pages").GetInt32()>1&&!metadata.GetProperty("isAnimated").GetBoolean()&&!metadata.GetProperty("isRaw").GetBoolean())continue;
                    byte[] png=reply.Message.Pixels is not null?reply.TakePixels():await File.ReadAllBytesAsync(reply.AssetPath!,token);
                    if((current!=selection&&!ReferenceEquals(row,selected))||sourceRootId!=rootId||sourceEpoch!=epoch||sourceGeneration!=generation||!RowStillCurrent()||token.IsCancellationRequested)return;
                    var cached=new PrefetchedImage(sourceRootId,sourceEpoch,path,row.Item.Version,expectedStamp,width,height,png,reply.Message);
                    prefetched.AddFirst(cached);prefetchBytes+=png.Length;
                    if(Environment.GetCommandLineArgs().Contains("--diagnostic-ui"))RecordWebView($"Prefetch ready ordinal={row.Ordinal} resolvedMissingProperties={missingProperties}");
                    TrimFitHistory();
                    await PreparePrefetchedImage(cached,token);

                }
                finally
                {
                    try{if(reply is not null)await prefetchWorker.ReleaseAsset(reply);}
                    finally{if(ReferenceEquals(pendingImagePrefetch,pending))pendingImagePrefetch=null;pending.Completed.TrySetResult();}
                }
                // An incremental publication can retain this row, but its old
                // ordinal sequence must not be used to prefetch another neighbour.
                if(sourceResults!=results||current!=selection)return;
                if(extend&&directionalRun>0&&Math.Abs(index-ordinal)==1)
                    await Task.Delay(48,token);
            }
        }
        catch(OperationCanceledException){}
        catch(Exception ex){if(!closing)RecordWebView("Prefetch skipped: "+ex.GetType().Name);}
    }
    private async Task WarmPressDetails(FileRow row,int width,int height,long current,CancellationToken token)
    {
        if(width<=0||height<=0||Stamp(row) is not {} stamp||FileKinds.Raw.Contains(Path.GetExtension(row.RelativePath)))return;
        string path=SourcePath(row),id=rootId;long activeEpoch=epoch;
        for(int y=Math.Max(0,height/2-512)/1024;y<=Math.Min(height-1,height/2+511)/1024;y++)
        for(int x=Math.Max(0,width/2-512)/1024;x<=Math.Min(width-1,width/2+511)/1024;x++)
        {
            if(prefetchedDetails.Any(item=>item.Root==id&&item.Epoch==activeEpoch&&item.Path==path&&item.Version==row.Item!.Version&&item.Stamp==stamp&&item.X==x&&item.Y==y))continue;
            ImageReply? reply=null;
            try
            {
                reply=await prefetchWorker!.RequestPixels(path,"fullTile",new(id,activeEpoch,generation,current,row.Item!.Version,1),new(1024,1024,TileX:x,TileY:y),token,stamp,approvedCloud.Contains(CloudKey(row)));
                byte[] bytes=reply.TakePixels();
                if(current!=selection||rootId!=id||epoch!=activeEpoch||token.IsCancellationRequested)return;
                prefetchedDetails.AddFirst(new PrefetchedDetail(id,activeEpoch,path,row.Item.Version,stamp,x,y,bytes,reply.Message.Pixels));prefetchedDetailBytes+=bytes.Length;
                while(prefetchedDetails.Count>12||prefetchedDetailBytes>32L*1024*1024){prefetchedDetailBytes-=prefetchedDetails.Last!.Value.Payload.Length;prefetchedDetails.RemoveLast();}
            }
            finally{if(reply is not null)await prefetchWorker!.ReleaseAsset(reply);}
        }
    }
    private async Task<CanvasBitmap?> ReadPrefetchedDetail(FileRow row,(int X,int Y) key,CancellationToken token)
    {
        if(Stamp(row) is not {} stamp)return null;string path=SourcePath(row);
        var cached=prefetchedDetails.FirstOrDefault(item=>item.Root==rootId&&item.Epoch==epoch&&item.Path==path&&item.Version==row.Item!.Version&&item.Stamp==stamp&&item.X==key.X&&item.Y==key.Y);
        if(cached is null)return null;token.ThrowIfCancellationRequested();
        var observed=await prefetchSourceProbe.Read(path,token,approvedCloud.Contains(CloudKey(row)));
        token.ThrowIfCancellationRequested();
        if(!prefetchedDetails.Contains(cached)||cached.Root!=rootId||cached.Epoch!=epoch||cached.Version!=row.Item?.Version||cached.Path!=SourcePath(row))return null;
        if(observed!=cached.Stamp)
        {if(prefetchedDetails.Remove(cached))prefetchedDetailBytes-=cached.Payload.Length;return null;}
        if(cached.Pixels is {} pixels)return CreatePixelBitmap(pixels,cached.Payload);
        using var stream=new MemoryStream(cached.Payload,false);using var random=stream.AsRandomAccessStream();
        return await CanvasBitmap.LoadAsync(ImageCanvas,random);
    }
}
