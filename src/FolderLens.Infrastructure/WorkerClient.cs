using System.Diagnostics;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text;
using FolderLens.Contracts;
using FolderLens.Core;
using Microsoft.Win32.SafeHandles;

namespace FolderLens.Infrastructure;

public sealed record ImageReply(WorkerEnvelope Message,string? AssetPath)
{
    internal byte[]? PixelBytes {get;set;}
    public byte[] TakePixels()
    {
        var bytes=PixelBytes??throw new InvalidDataException("No pixel payload available.");
        PixelBytes=null;return bytes;
    }
}

/// <summary>One persistent foreground worker, one active request. Cancelling invalidates and terminates that instance.</summary>
public sealed class WorkerClient : IAsyncDisposable
{
    private readonly string executable,tempRoot;
    private readonly WorkerPriority priority;
    private readonly WorkerResources resources;
    public WorkerClient(string executable,string tempRoot,WorkerPriority priority=WorkerPriority.Foreground):this(executable,tempRoot,priority,WorkerResources.Shared){}
    internal WorkerClient(string executable,string tempRoot,WorkerPriority priority,WorkerResources resources)
    {
        this.executable=executable;this.tempRoot=tempRoot;this.priority=priority;this.resources=resources;
        idleTimer=new(_=>OnIdleTimeout(),null,Timeout.InfiniteTimeSpan,Timeout.InfiniteTimeSpan);
        resources.MemoryPressure+=OnMemoryPressure;
    }
    private readonly SemaphoreSlim gate=new(1,1);
    private readonly SemaphoreSlim requestGate=new(1,1);
    private readonly CancellationTokenSource lifetime=new();
    private Task idleReclaimTask=Task.CompletedTask;
    private readonly Timer idleTimer;
    private long lastIdleActivity;
    private void ArmIdleReclaim()
    {
        // Foreground sessions carry animation/text state. Only reconstructible
        // background decoders expire, after their last output has been consumed.
        if(priority!=WorkerPriority.Foreground&&Volatile.Read(ref disposing)==0&&process is not null&&producedAssets.Count==0)
        {
            lastIdleActivity=Stopwatch.GetTimestamp();
            idleTimer.Change(TimeSpan.FromSeconds(30),Timeout.InfiniteTimeSpan);
        }
    }
    private void OnIdleTimeout()
    {
        if(Volatile.Read(ref disposing)!=0||!gate.Wait(0))return;
        if(process is null||producedAssets.Count!=0){gate.Release();return;}
        var remaining=TimeSpan.FromSeconds(30)-Stopwatch.GetElapsedTime(lastIdleActivity);
        if(remaining>TimeSpan.Zero){gate.Release();return;} // A newer arm already owns the next deadline.
        idleReclaimTask=ReclaimIdle();
    }
    private int disposing;
    private readonly object disposalSync=new();
    private Task? disposalTask;
    private void OnMemoryPressure()
    {
        // A foreground animation/text session can carry required decoder state.
        // Background workers are reconstructible, but assets still belong to their
        // consumers until ReleaseAsset; never remove those files prematurely.
        if(priority==WorkerPriority.Foreground||Volatile.Read(ref disposing)!=0||!gate.Wait(0))return;
        if(process is null||producedAssets.Count!=0){gate.Release();return;}
        idleReclaimTask=ReclaimIdle();
    }
    private async Task ReclaimIdle()
    {
        try{await Stop().ConfigureAwait(false);}
        finally{gate.Release();}
    }
    private Process? process;
    private NamedPipeServerStream? pipe;
    private WorkerJob? job;
    private string? instance,taskDirectory,currentPath,currentInput;
    private long? currentLength,currentWrite;
    private string? currentSignature;
    private long currentVersion;
    private readonly Dictionary<string,(string Path,string Instance)> producedAssets=new(StringComparer.Ordinal);
    private string? currentInputFile;
    private readonly SemaphoreSlim identityGate=new(1,1);
    private string? providerIdentity;
    private WorkerTemporaryFiles.Session? temporarySession;
    public WorkerTemporaryCleanup? LastTemporaryCleanup {get;private set;}

    /// <summary>Local file that remembers the identity for unchanged component stamps,
    /// so a normal launch does not re-hash the whole decoder directory.</summary>
    public string? ProviderIdentityCachePath {get;set;}
    public async Task<string> GetProviderIdentity(CancellationToken cancellation)
    {
        await identityGate.WaitAsync(cancellation).ConfigureAwait(false);
        try{return providerIdentity??=await Task.Run(()=>ComputeProviderIdentity(executable,cancellation,stampCache:ProviderIdentityCachePath),cancellation).ConfigureAwait(false);}
        finally{identityGate.Release();}
    }
    private sealed record ProviderIdentityStamp(string Stamps,string Identity);
    internal static string ComputeProviderIdentity(string executable,CancellationToken cancellation,Action<int>? readObserved=null,string? stampCache=null)
    {
        cancellation.ThrowIfCancellationRequested();using var background=new BackgroundThreadScope();
        string directory=Path.GetDirectoryName(Path.GetFullPath(executable))!;
        var enumeration=new EnumerationOptions{RecurseSubdirectories=true,AttributesToSkip=FileAttributes.ReparsePoint,IgnoreInaccessible=false,MaxRecursionDepth=8};
        string[] files=Directory.EnumerateFiles(directory,"*",enumeration).Select(p=>{cancellation.ThrowIfCancellationRequested();return p;}).Where(p=>Path.GetExtension(p).Equals(".dll",StringComparison.OrdinalIgnoreCase)||Path.GetFileName(p).Equals("policy.xml",StringComparison.OrdinalIgnoreCase)||Path.GetExtension(p).Equals(".icc",StringComparison.OrdinalIgnoreCase)).Append(Path.GetFullPath(executable)).Distinct(StringComparer.OrdinalIgnoreCase).Take(4097).Order(StringComparer.Ordinal).ToArray();
        if(files.Length>4096)throw new IOException("工作进程组件超过版本校验文件预算。");
        string? stamps=null;
        if(stampCache is not null)
        {
            // Any replaced component changes its size, write time or creation time.
            var text=new StringBuilder(WorkerProtocol.BuildId).Append('\n').Append(directory).Append('\n');
            foreach(string path in files){var info=new FileInfo(path);text.Append(Path.GetRelativePath(directory,path)).Append('|').Append(info.Length).Append('|').Append(info.LastWriteTimeUtc.Ticks).Append('|').Append(info.CreationTimeUtc.Ticks).Append('\n');}
            stamps="sha256:"+Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text.ToString())));
            try
            {
                if(File.Exists(stampCache)&&new FileInfo(stampCache).Length<4096&&JsonSerializer.Deserialize<ProviderIdentityStamp>(File.ReadAllBytes(stampCache)) is {} cached&&cached.Stamps==stamps&&cached.Identity?.StartsWith("sha256:",StringComparison.Ordinal)==true)return cached.Identity;
            }
            catch(Exception error) when(error is IOException or UnauthorizedAccessException or JsonException){}
        }
        string identity=HashProviderFiles(directory,files,cancellation,readObserved);
        if(stampCache is not null)
        {
            string temporary=stampCache+"."+Guid.NewGuid().ToString("N")+".tmp";
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(stampCache))!);
                File.WriteAllBytes(temporary,JsonSerializer.SerializeToUtf8Bytes(new ProviderIdentityStamp(stamps!,identity)));File.Move(temporary,stampCache,true);
            }
            catch(Exception error) when(error is IOException or UnauthorizedAccessException){try{File.Delete(temporary);}catch(Exception cleanup) when(cleanup is IOException or UnauthorizedAccessException){}}
        }
        return identity;
    }
    private static string HashProviderFiles(string directory,string[] files,CancellationToken cancellation,Action<int>? readObserved)
    {
        using var hash=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);byte[] buffer=new byte[128*1024];
        hash.AppendData(Encoding.UTF8.GetBytes(WorkerProtocol.BuildId));
        foreach(string path in files)
        {
            cancellation.ThrowIfCancellationRequested();
            hash.AppendData(Encoding.UTF8.GetBytes(Path.GetRelativePath(directory,path)));hash.AppendData(new byte[]{0});
            using var file=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read,buffer.Length,FileOptions.SequentialScan);hash.AppendData(BitConverter.GetBytes(file.Length));
            while(true){cancellation.ThrowIfCancellationRequested();int read=file.Read(buffer);if(read==0)break;readObserved?.Invoke(read);hash.AppendData(buffer.AsSpan(0,read));}
        }
        return "sha256:"+Convert.ToHexString(hash.GetHashAndReset());
    }
    public async Task ReleaseAsset(ImageReply reply)
    {
        reply.PixelBytes=null;
        if(reply.AssetPath is null)return;
        await gate.WaitAsync().ConfigureAwait(false);
        try
        {
            if(reply.AssetPath is null||reply.Message.RequestId is not {} token)return;
            if(!producedAssets.TryGetValue(token,out var registered))return;
            if(registered.Path!=reply.AssetPath||registered.Instance!=reply.Message.WorkerInstanceId)throw new InvalidDataException("不匹配的工作进程资产释放请求。");
            await Task.Run(()=>{if(File.Exists(registered.Path))ThumbnailCache.DeleteOwned(registered.Path);}).ConfigureAwait(false);
            producedAssets.Remove(token);
            ArmIdleReclaim();
        }
        finally{gate.Release();}
    }
    private bool currentAllowCloud;
    public Task<ImageReply> Request(string path,string operation,RequestContext context,ImageParameters parameters,CancellationToken cancellation,SourceFileStamp? sourceStamp=null,bool allowCloud=false)=>RequestCore(path,operation,context,parameters,cancellation,sourceStamp,false,allowCloud:allowCloud);
    public Task<ImageReply> RequestPixels(string path,string operation,RequestContext context,ImageParameters parameters,CancellationToken cancellation,SourceFileStamp? sourceStamp=null,bool allowCloud=false)
    {
        // A very large full-size camera preview can exceed the binary frame cap.
        // Preserve the existing encoded path instead of rejecting a formerly viewable image.
        bool pixels=operation=="fullTile"||parameters.TargetWidth is >0 and <=16384&&parameters.TargetHeight is >0 and <=16384
            &&(long)parameters.TargetWidth*parameters.TargetHeight*4<=PixelPayload.MaximumBytes;
        return Request(path,operation,context,parameters with{PixelOutput=pixels},cancellation,sourceStamp,allowCloud);
    }
    public async Task<RuntimeCapabilities> GetRuntimeCapabilities(CancellationToken cancellation)
    {
        var reply=await RequestCore(null,"capabilities",new("runtime",1,1,1,1,1),new ImageParameters(),cancellation,null,false,true);
        return reply.Message.Metadata!.Value.GetProperty("capabilities").Deserialize<RuntimeCapabilities>(WorkerProtocol.Json)??throw new InvalidDataException("Invalid capability report.");
    }
    public Task<ImageReply> RenderMarkdown(string path,RequestContext context,CancellationToken cancellation,string? encoding=null,SourceFileStamp? sourceStamp=null,bool allowCloud=false)=>RequestCore(path,"markdownRender",context,new{maxInputBytes=8388608,maxAstNodes=100000,maxHtmlBytes=16777216,encoding},cancellation,sourceStamp,false,allowCloud:allowCloud);
    public Task<ImageReply> PreviewPdf(string path,RequestContext context,PdfPreviewParameters page,SourceFileStamp stamp,CancellationToken cancellation,bool allowCloud=false)
    {
        page.Validate();
        return RequestCore(path,"pdfPreview",context,page,cancellation,stamp,false,allowCloud:allowCloud);
    }
    public Task<ImageReply> ReadMediaRange(string path,string? range,RequestContext context,SourceFileStamp sourceStamp,CancellationToken cancellation)=>RequestCore(path,"mediaRange",context,new{range},cancellation,sourceStamp,true);
    public Task<ImageReply> RequestData(string path,string operation,RequestContext context,object parameters,CancellationToken cancellation,SourceFileStamp? sourceStamp=null,bool allowCloud=false)
    {
        if(operation is not("textExcerpt" or "textWindow" or "textFind" or "textLinePosition" or "textIndexStep"))throw new ArgumentException("未知文本工作进程操作。",nameof(operation));
        return RequestCore(path,operation,context,parameters,cancellation,sourceStamp,true,allowCloud:allowCloud);
    }
    internal Func<string,CancellationToken,Task>? BeforeResponseRead {get;set;}
    private async Task<ImageReply> RequestCore(string? path,string operation,RequestContext context,object parameters,CancellationToken cancellation,SourceFileStamp? sourceStamp,bool dataOnly,bool fileless=false,bool allowCloud=false)
    {
        if(parameters is ImageParameters image)image.ValidateTileColumns(operation);
        if(!fileless)path=PathRules.ValidateSource(path!);sourceStamp?.Validate();
        using var linked=CancellationTokenSource.CreateLinkedTokenSource(cancellation,lifetime.Token);cancellation=linked.Token;
        await requestGate.WaitAsync(cancellation).ConfigureAwait(false);
        WorkerResources.Lease? lease=null;CancellationTokenSource? deadline=null;Timer? diskGuard=null;
        Exception? diskFailure=null;bool ownsGate=false;
        async ValueTask RetireDiskGuard()
        {
            var guard=diskGuard;diskGuard=null;
            if(guard is not null)await guard.DisposeAsync().ConfigureAwait(false);
        }
        try
        {
            lease=await resources.Acquire(priority,cancellation).ConfigureAwait(false);
            await gate.WaitAsync(cancellation).ConfigureAwait(false);ownsGate=true;
            idleTimer.Change(Timeout.InfiniteTimeSpan,Timeout.InfiniteTimeSpan);
            var reclaim=idleReclaimTask;idleReclaimTask=Task.CompletedTask;await reclaim.ConfigureAwait(false);
            deadline=CancellationTokenSource.CreateLinkedTokenSource(cancellation,lease.PressureCancellation);
            double seconds=operation=="textExcerpt"?5:operation=="markdownRender"?3:operation=="pdfPreview"?12:operation=="capabilities"||dataOnly?30:priority!=WorkerPriority.Foreground?10:60;
            deadline.CancelAfter(TimeSpan.FromSeconds(seconds));var token=deadline.Token;
            long memoryLimit=operation is "markdownRender" or "pdfPreview"||dataOnly?1L<<30:2L<<30;
            memoryLimit=Math.Min(memoryLimit,Math.Max(256L<<20,resources.Snapshot.HardLimitBytes/2));
            if(process is null||process.HasExited)await Start(token,lease.CpuThreads,memoryLimit).ConfigureAwait(false);
            if(producedAssets.Count>=512)throw new WorkerResourceLimitException("待释放的媒体预览过多，请关闭旧预览后重试。");
            diskGuard=new Timer(_=>
            {
                try{temporarySession?.CheckBudget(1L<<30);}
                catch(Exception ex) when(ex is IOException or System.ComponentModel.Win32Exception or UnauthorizedAccessException){Interlocked.CompareExchange(ref diskFailure,ex,null);try{deadline.Cancel();}catch(ObjectDisposedException){}}
            },null,TimeSpan.FromMilliseconds(250),TimeSpan.FromMilliseconds(250));
            // Only local approval descriptors are read/written by the host. All
            // source stat calls, including unindexed opens, belong to the worker.
            if(!fileless&&(dataOnly||currentAllowCloud!=allowCloud||currentPath!=path||currentLength!=sourceStamp?.Length||currentWrite!=sourceStamp?.ModifiedUtcTicks||currentSignature!=sourceStamp?.SourceSignature||currentVersion!=context.FileVersion))
            {
                if(currentInputFile is {} previous){await Task.Run(()=>{if(File.Exists(previous))ThumbnailCache.DeleteOwned(previous);},token).ConfigureAwait(false);currentInputFile=null;}
                currentInput=Guid.NewGuid().ToString("N");currentPath=dataOnly?null:path;currentLength=sourceStamp?.Length;currentWrite=sourceStamp?.ModifiedUtcTicks;currentSignature=sourceStamp?.SourceSignature;currentVersion=context.FileVersion;currentAllowCloud=allowCloud;
                currentInputFile=Path.Combine(taskDirectory!,currentInput+".input.json");
                object approved=dataOnly&&operation!="mediaRange"?new ApprovedTextInput(path!,sourceStamp?.Length,sourceStamp?.ModifiedUtcTicks,allowCloud,sourceStamp?.SourceSignature):new ApprovedInput(path!,currentLength,currentWrite,allowCloud,currentSignature);
                try{await File.WriteAllTextAsync(currentInputFile,JsonSerializer.Serialize(approved,WorkerProtocol.Json),token).ConfigureAwait(false);}catch{currentPath=null;throw;}
            }
            string requestId=Guid.NewGuid().ToString("N");
            long outputLimit=parameters is ImageParameters{PixelOutput:true}?PixelPayload.MaximumBytes:128L<<20;
            var request=new WorkerEnvelope{WorkerInstanceId=instance!,RequestId=requestId,Context=context,Operation=operation,FileRef=fileless?null:new(context.RootId+":"+Path.GetFileName(path),currentInput!),DeadlineUtc=DateTimeOffset.UtcNow.AddSeconds(seconds),ResourceBudget=new(memoryLimit,1L<<30,lease.CpuThreads,MaxOutputBytes:outputLimit),Parameters=JsonSerializer.SerializeToElement(parameters,WorkerProtocol.Json)};
            await WorkerProtocol.Write(pipe!,request,token).ConfigureAwait(false);
            if(BeforeResponseRead is not null)await BeforeResponseRead(operation,token).ConfigureAwait(false);
            var response=await WorkerProtocol.Read(pipe!,token).ConfigureAwait(false);token.ThrowIfCancellationRequested();
            if(response.Type!="response"||response.WorkerInstanceId!=instance||response.RequestId!=requestId||response.Context!=context)throw new InvalidDataException("Stale or mismatched worker response.");
            if(response.Status!="ok")
            {
                if(response.ErrorCode=="CloudReadNotApproved")throw new CloudFileRequiresApprovalException();
                if(response.ErrorCode=="FileChanged")throw new IOException("FileChanged");
                if(response.ErrorCode=="SourceMissing")throw new FileNotFoundException("原文件已不存在或目录暂不可用。",path);
                if(response.ErrorCode is "AccessDenied" or "TextAccessDenied")throw new UnauthorizedAccessException("没有读取原文件的权限。");
                if(response.ErrorCode=="SourceIoError")throw new IOException("原文件读取失败，目录可能已离线。");
                var failure=new InvalidDataException(response.ErrorCode??"DecodeFailed");
                failure.Data["WorkerDiagnostic"]=new{operation,requestId,worker=instance,diagnostic=response.Metadata};
                throw failure;
            }
            if((dataOnly||fileless)&&(response.AssetToken is not null||response.Pixels is not null))throw new InvalidDataException("数据响应不得包含图像资产。");
            byte[]? pixels=null;
            if(response.Pixels is {} layout)
            {
                if(parameters is not ImageParameters{PixelOutput:true}||response.AssetToken is not null||response.AssetFormat is not null)
                    throw new InvalidDataException("Unexpected pixel response.");
                layout.Validate(request.ResourceBudget!.MaxOutputBytes);
                var imageParameters=(ImageParameters)parameters;
                int maximumWidth=operation=="fullTile"?checked(imageParameters.TileSize*imageParameters.TileColumns):imageParameters.TargetWidth;
                int maximumHeight=operation=="fullTile"?imageParameters.TileSize:imageParameters.TargetHeight;
                if(layout.Width>maximumWidth||layout.Height>maximumHeight)throw new InvalidDataException("Pixel response exceeds requested dimensions.");
                if(imageParameters.TileColumns>1)
                {
                    var meta=response.Metadata??throw new InvalidDataException("Missing tile dimensions.");
                    int width=meta.GetProperty("width").GetInt32(),height=meta.GetProperty("height").GetInt32();
                    if(layout.Width<=(imageParameters.TileColumns-1)*1024||
                        layout.Width!=Math.Min(maximumWidth,width-1024L*imageParameters.TileX)||
                        layout.Height!=Math.Min(maximumHeight,height-1024L*imageParameters.TileY))
                        throw new InvalidDataException("Tile row does not match source bounds.");
                }
                pixels=GC.AllocateUninitializedArray<byte>(layout.ByteLength);
                await pipe!.ReadExactlyAsync(pixels,token).ConfigureAwait(false);
            }
            else if(parameters is ImageParameters{PixelOutput:true})throw new InvalidDataException("Missing requested pixel response.");
            string? asset=null;
            if(response.AssetToken is {} assetToken)
            {
                if(!WorkerProtocol.SafeToken(assetToken)||assetToken!=requestId)throw new InvalidDataException("Invalid asset token.");
                if(response.AssetFormat is not(null or "png" or "jpeg")||response.AssetFormat=="jpeg"&&parameters is not ImageParameters{CompactThumbnail:true})throw new InvalidDataException("Unexpected asset format.");
                asset=Path.Combine(taskDirectory!,assetToken+(operation=="markdownRender"?".html":response.AssetFormat=="jpeg"?".jpg":".png"));using(var verified=ThumbnailCache.OpenOwnedRead(asset)){}producedAssets.Add(assetToken,(asset,instance!));
            }
            // Include an already-running final sample in the outcome. Checking
            // cancellation before retiring it can otherwise return false success.
            await RetireDiskGuard().ConfigureAwait(false);
            token.ThrowIfCancellationRequested();return new(response,asset){PixelBytes=pixels};
        }
        catch(OperationCanceledException)
        {
            // Stop disposes the temporary session and its namespace pins. Wait
            // for every sampling callback before releasing either of them.
            await RetireDiskGuard().ConfigureAwait(false);
            // Cancellation while waiting for admission has not touched this
            // worker. Keep its warm decoder and previously handed-out assets.
            if(ownsGate)await Stop().ConfigureAwait(false);
            if(cancellation.IsCancellationRequested)throw;
            if(Volatile.Read(ref diskFailure) is {} failure)
            {
                if(failure is WorkerResourceLimitException)throw new WorkerResourceLimitException("工作进程临时磁盘预算已触发，任务已停止。");
                throw new WorkerTemporaryAccessException("工作进程临时目录无法安全访问，任务已停止。",failure);
            }
            if(lease?.PressureCancellation.IsCancellationRequested==true)throw new WorkerResourceLimitException("内存保护已暂停后台媒体任务。");
            throw new TimeoutException("媒体工作进程任务超时。");
        }
        catch{await RetireDiskGuard().ConfigureAwait(false);if(ownsGate)await Stop().ConfigureAwait(false);throw;}
        finally
        {
            await RetireDiskGuard().ConfigureAwait(false);
            deadline?.Dispose();lease?.Dispose();if(ownsGate){ArmIdleReclaim();gate.Release();}requestGate.Release();
        }
    }
    private async Task Start(CancellationToken cancellation,int threads,long memoryLimit)
    {
        await Stop().ConfigureAwait(false);
        instance=Guid.NewGuid().ToString("N");string name="FolderLens-"+instance,nonce=Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        await Task.Run(()=>{LastTemporaryCleanup=WorkerTemporaryFiles.Recover(tempRoot);temporarySession=WorkerTemporaryFiles.Create(tempRoot,instance);taskDirectory=temporarySession.Path;},cancellation).ConfigureAwait(false);
        currentPath=null;currentInput=null;
        pipe=new(name,PipeDirection.InOut,1,PipeTransmissionMode.Byte,PipeOptions.Asynchronous|PipeOptions.CurrentUserOnly,64*1024,64*1024);
        var start=new ProcessStartInfo(executable){UseShellExecute=false,CreateNoWindow=true,WorkingDirectory=Path.GetDirectoryName(executable)!};
        foreach(string argument in new[]{"serve",name,taskDirectory!,nonce,instance})start.ArgumentList.Add(argument);
        start.Environment["VIPS_CONCURRENCY"]=threads.ToString(System.Globalization.CultureInfo.InvariantCulture);start.Environment["OMP_NUM_THREADS"]=start.Environment["VIPS_CONCURRENCY"];start.Environment["MAGICK_THREAD_LIMIT"]=start.Environment["VIPS_CONCURRENCY"];
        start.Environment["TEMP"]=taskDirectory;start.Environment["TMP"]=taskDirectory;
        process=Process.Start(start)??throw new IOException("无法启动媒体工作进程。");job=new WorkerJob(memoryLimit);job.Assign(process);
        if(priority!=WorkerPriority.Foreground)process.PriorityClass=ProcessPriorityClass.BelowNormal;
        await Task.Run(()=>temporarySession!.Bind(process),cancellation).ConfigureAwait(false);
        using var startup=CancellationTokenSource.CreateLinkedTokenSource(cancellation);startup.CancelAfter(TimeSpan.FromSeconds(10));
        try
        {
            await pipe.WaitForConnectionAsync(startup.Token).ConfigureAwait(false);var hello=await WorkerProtocol.Read(pipe,startup.Token).ConfigureAwait(false);
            if(hello.Type!="hello"||hello.Nonce!=nonce||hello.WorkerInstanceId!=instance)throw new InvalidDataException("预览组件身份验证失败。");
            if(hello.BuildId!=WorkerProtocol.BuildId)throw new InvalidDataException("预览组件与主程序版本不一致，请更新完整程序。");
        }
        catch{await Stop().ConfigureAwait(false);throw;}
    }
    internal TimeSpan StopTimeout {get;set;}=TimeSpan.FromSeconds(5);
    internal Func<Process,TimeSpan,Task<bool>>? WaitForExitOverride {get;set;}
    private Task? lateRetirement;
    internal Task LateRetirement=>lateRetirement??Task.CompletedTask;
    private async Task Stop()
    {
        pipe?.Dispose();pipe=null;job?.Dispose();job=null;
        var exiting=process;process=null;
        var retired=temporarySession;temporarySession=null;
        producedAssets.Clear();currentPath=null;currentInput=null;currentInputFile=null;taskDirectory=null;
        if(exiting is not null)
        {
            if(!exiting.HasExited)
            {
                try{exiting.Kill(entireProcessTree:true);}
                catch(InvalidOperationException) when(exiting.HasExited){}
            }
            bool exited=await (WaitForExitOverride?.Invoke(exiting,StopTimeout)??WaitForExit(exiting,StopTimeout)).ConfigureAwait(false);
            if(!exited)
            {
                // A process stuck in kernel I/O (for example a dropped network share)
                // must not block this client forever. Its temporary directory stays
                // owned until it really exits; a fresh instance uses its own directory.
                lateRetirement=RetireAfterExit(exiting,retired);
                return;
            }
            exiting.Dispose();
        }
        if(retired is not null)LastTemporaryCleanup=await Task.Run(()=>WorkerTemporaryFiles.ReleaseExited(retired)).ConfigureAwait(false);
    }
    private static async Task<bool> WaitForExit(Process process,TimeSpan timeout)
    {
        try{await process.WaitForExitAsync().WaitAsync(timeout).ConfigureAwait(false);return true;}
        catch(TimeoutException){return false;}
    }
    private async Task RetireAfterExit(Process exiting,WorkerTemporaryFiles.Session? retired)
    {
        try
        {
            await exiting.WaitForExitAsync().ConfigureAwait(false);
            if(retired is not null)LastTemporaryCleanup=await Task.Run(()=>WorkerTemporaryFiles.ReleaseExited(retired)).ConfigureAwait(false);
        }
        catch(Exception error) when(error is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception or InvalidOperationException){}
        finally{exiting.Dispose();}
    }
    public ValueTask DisposeAsync()
    {lock(disposalSync)return new(disposalTask??=DisposeCore());}
    private async Task DisposeCore()
    {
        if(Interlocked.Exchange(ref disposing,1)!=0)return;
        resources.MemoryPressure-=OnMemoryPressure;lifetime.Cancel();
        await requestGate.WaitAsync().ConfigureAwait(false);
        await gate.WaitAsync().ConfigureAwait(false);
        try{await idleTimer.DisposeAsync().ConfigureAwait(false);try{await idleReclaimTask.ConfigureAwait(false);}finally{await Stop().ConfigureAwait(false);}}
        finally{gate.Release();requestGate.Release();}
    }
}
