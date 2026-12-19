using FolderLens.Contracts;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class WorkerTests
{
    private static string ProjectRoot()
    {
        var directory=new DirectoryInfo(AppContext.BaseDirectory);
        while(directory is not null && !File.Exists(Path.Combine(directory.FullName,"FolderLens.slnx")))directory=directory.Parent;
        return directory?.FullName??throw new DirectoryNotFoundException("Source tree required for media integration tests.");
    }
    private static string WorkerExecutable(string root)=>Environment.GetEnvironmentVariable("FOLDERLENS_TEST_MEDIA_WORKER")??Path.Combine(root,"src","FolderLens.Media.Worker","bin","Release","net10.0-windows10.0.26100.0","win-x64","FolderLens.Media.Worker.exe");
    [Theory]
    [InlineData(false)][InlineData(true)]
    public async Task SourceContentReadFailureRemainsRetryableAfterMetadataSucceeds(bool cachedDecoder)
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-source-retry",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        string source=Path.Combine(directory,"image.jpeg");File.Copy(Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg"),source);
        await using var worker=new WorkerClient(WorkerExecutable(root),Path.Combine(directory,"worker"));
        var context=new RequestContext("fixture",1,1,1,1,1);
        if(cachedDecoder)await worker.Request(source,"probe",context,new(256,256),default);
        // Byte-range locking denies content reads but permits the attribute and
        // identity preflight; this is our own generated/copied fixture only.
        using(var blocked=new FileStream(source,FileMode.Open,FileAccess.ReadWrite,FileShare.ReadWrite|FileShare.Delete))
        {
            blocked.Lock(0,blocked.Length);
            try
            {
                Assert.True(FileReadObservation.Read(source).Length>0);
                var error=await Assert.ThrowsAsync<IOException>(()=>worker.Request(source,"thumbnail",context,new(256,256),default));
                Assert.True(ThumbnailRecovery.CanRetry(error));
            }
            finally{blocked.Unlock(0,blocked.Length);}
        }
        var recovered=await worker.Request(source,"thumbnail",context,new(256,256),default);
        Assert.NotNull(recovered.AssetPath);Assert.True(File.Exists(recovered.AssetPath));await worker.ReleaseAsset(recovered);
        string damaged=Path.Combine(directory,"damaged.png");await File.WriteAllBytesAsync(damaged,[137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]);
        var invalid=await Assert.ThrowsAsync<InvalidDataException>(()=>worker.Request(damaged,"thumbnail",context,new(256,256),default));
        Assert.False(ThumbnailRecovery.CanRetry(invalid));
    }
    [Theory]
    [InlineData("png",false)]
    [InlineData("jpeg",false)]
    [InlineData("png",true)]
    [InlineData("jpeg",true)]
    public async Task EncodedThumbnailUsesOwnedAssetEvenBeyondLegacyPathLimit(string extension,bool longPath)
    {
        string root=ProjectRoot(),source=Path.Combine(root,"artifacts","m0","formats","synthetic."+extension);
        string directory=Path.Combine(Path.GetTempPath(),"FolderLens-output-path",Guid.NewGuid().ToString("N"));
        if(longPath)directory=Path.Combine(directory,new string('p',Math.Max(16,194-directory.Length-1)));
        Directory.CreateDirectory(directory);
        await using var worker=new WorkerClient(WorkerExecutable(root),directory);
        var image=await worker.Request(source,"thumbnail",new("path-fixture",1,1,1,1,1),new(256,256,CompactThumbnail:extension=="jpeg"),CancellationToken.None);
        try
        {
            Assert.Equal(longPath,image.AssetPath!.Length>260);Assert.True(File.Exists(image.AssetPath));
            byte[] bytes=await File.ReadAllBytesAsync(image.AssetPath);Assert.True(bytes.Length>4);
            Assert.Equal(extension=="jpeg"?"jpeg":"png",image.Message.AssetFormat);
            Assert.Equal(extension=="jpeg"?new byte[]{255,216}:new byte[]{137,80},bytes.Take(2).ToArray());
        }
        finally{await worker.ReleaseAsset(image);}
        Assert.False(File.Exists(image.AssetPath));
    }
    [Fact] public async Task FrameRejectsOversizedAndUnknownFields()
    {
        using var oversized=new MemoryStream(new byte[]{1,0,16,0});await Assert.ThrowsAsync<InvalidDataException>(()=>WorkerProtocol.Read(oversized));
        using var valid=new MemoryStream();await WorkerProtocol.Write(valid,new(){Type="hello",WorkerInstanceId="instance",Nonce=new string('a',32),BuildId=WorkerProtocol.BuildId});valid.Position=0;Assert.Equal("hello",(await WorkerProtocol.Read(valid)).Type);
        Assert.False(WorkerProtocol.SafeToken("../asset"));Assert.True(WorkerProtocol.SafeToken(new string('a',32)));
    }
    [Fact] public async Task ActualWorkerReturnsOwnImageAndRestartsAfterRawCancellation()
    {
        string root=ProjectRoot();string exe=WorkerExecutable(root);
        string jpeg=Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg");string raw=Path.Combine(root,"fixtures","public","sony-a7r4a-14bit.ARW");
        Assert.True(File.Exists(exe));Assert.True(File.Exists(jpeg));Assert.True(File.Exists(raw));
        string cache=Path.Combine(Path.GetTempPath(),"FolderLens-tests",Guid.NewGuid().ToString("N"));
        await using var worker=new WorkerClient(exe,cache);var context=new RequestContext("root",1,1,1,1,1);
        var first=await worker.Request(jpeg,"fit",context,new(256,256),CancellationToken.None);Assert.Equal("fit",first.Message.Quality);Assert.True(File.Exists(first.AssetPath));
        // Start the 150 ms timer only after the request crossed the pipe.
        // Under suite load the foreground lease itself can take longer.
        using var cancel=new CancellationTokenSource(TimeSpan.FromSeconds(20));
        bool sent=false;
        worker.BeforeResponseRead=(operation,_)=>
        {
            Assert.Equal("rawDevelop",operation);
            sent=true;cancel.CancelAfter(150);
            return Task.CompletedTask;
        };
        await Assert.ThrowsAnyAsync<OperationCanceledException>(()=>worker.Request(raw,"rawDevelop",context with{SelectionGeneration=2},new(1600,1200),cancel.Token));
        Assert.True(sent);worker.BeforeResponseRead=null;
        var next=await worker.Request(jpeg,"fit",context with{SelectionGeneration=3},new(128,128),CancellationToken.None);
        Assert.NotEqual(first.Message.WorkerInstanceId,next.Message.WorkerInstanceId);Assert.Equal(3,next.Message.Context!.SelectionGeneration);Assert.True(File.Exists(next.AssetPath));
    }
    [Fact] public async Task QueuedCancellationPreservesTheWorkerAndItsPreviousOutput()
    {
        string root=ProjectRoot(),jpeg=Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg");
        var resources=new WorkerResources(new(0,16L<<30,4L<<30,8L<<30,0,0,0,8,false,true));
        string cache=Path.Combine(Path.GetTempPath(),"FolderLens-queued-cancel",Guid.NewGuid().ToString("N"));
        await using var worker=new WorkerClient(WorkerExecutable(root),cache,WorkerPriority.Foreground,resources);
        var context=new RequestContext("root",1,1,1,1,1);
        var first=await worker.Request(jpeg,"fit",context,new(256,256),default);
        using(var held=await resources.Acquire(WorkerPriority.Foreground))
        using(var cancel=new CancellationTokenSource(TimeSpan.FromSeconds(10)))
        {
            var queued=worker.Request(Path.Combine(root,"fixtures","public","sony-a7r4a-14bit.ARW"),"rawDevelop",
                context with{SelectionGeneration=2},new(1600,1200),cancel.Token);
            Assert.Equal(1,resources.Snapshot.Pending);
            cancel.Cancel();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(()=>queued);
            Assert.Equal(0,resources.Snapshot.Pending);
        }
        var next=await worker.Request(jpeg,"fit",context with{SelectionGeneration=3},new(128,128),default);
        Assert.Equal(first.Message.WorkerInstanceId,next.Message.WorkerInstanceId);
        Assert.True(File.Exists(first.AssetPath));
        await worker.ReleaseAsset(first);await worker.ReleaseAsset(next);
    }
    [Fact] public async Task BinaryFitLeavesThePipeAlignedForProbeAndEncodedThumbnail()
    {
        string root=ProjectRoot(),source=Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg");
        string directory=Path.Combine(Path.GetTempPath(),"FolderLens-pixel-pipe",Guid.NewGuid().ToString("N"));
        await using var worker=new WorkerClient(WorkerExecutable(root),directory);
        var context=new RequestContext("fixture",1,1,1,1,1);
        var fit=await worker.RequestPixels(source,"fit",context,new(256,256),CancellationToken.None);
        Assert.Null(fit.AssetPath);Assert.Null(fit.Message.AssetToken);Assert.NotNull(fit.Message.Pixels);
        byte[] bytes=fit.TakePixels();Assert.Equal(fit.Message.Pixels.ByteLength,bytes.Length);
        Assert.All(bytes.Where((_,index)=>index%4==3),alpha=>Assert.Equal((byte)255,alpha));
        Assert.Throws<InvalidDataException>(()=>fit.TakePixels());await worker.ReleaseAsset(fit);
        var probe=await worker.Request(source,"probe",context,new(ReadDetails:false),CancellationToken.None);
        Assert.Equal(fit.Message.WorkerInstanceId,probe.Message.WorkerInstanceId);Assert.Null(probe.Message.Pixels);
        Assert.Empty(Directory.EnumerateFiles(directory,"*.png",SearchOption.AllDirectories));
        var thumbnail=await worker.Request(source,"thumbnail",context,new(256,256,CompactThumbnail:true),CancellationToken.None);
        Assert.Equal("jpeg",thumbnail.Message.AssetFormat);
        byte[] jpeg=await File.ReadAllBytesAsync(thumbnail.AssetPath!);Assert.Equal(0xff,jpeg[0]);Assert.Equal(0xd8,jpeg[1]);
        await using var cache=new ThumbnailCache(Path.Combine(directory,"cache"),new(){MinimumFreeBytes=0});await cache.Initialize();
        var key=new ThumbnailCacheKey("fixture",1,1,1,256,"pixel-pipe-v1");
        using(var lease=await cache.Store(key,thumbnail.AssetPath!))Assert.EndsWith(".thumb",lease.Path);
        using(var hit=await cache.TryGet(key)){Assert.NotNull(hit);using var stream=hit.OpenRead();Assert.Equal(jpeg.Length,stream.Length);}
        await worker.ReleaseAsset(thumbnail);
    }
    [Theory][InlineData("gif")][InlineData("webp")][InlineData("apng")]
    public async Task ActualAnimationFramesChangeAndStayInOneFile(string extension)
    {
        string root=ProjectRoot(),exe=WorkerExecutable(root);
        string input=Path.Combine(root,"artifacts","fixtures","animation","motion."+extension),temp=Path.Combine(Path.GetTempPath(),"FolderLens-tests",Guid.NewGuid().ToString("N"));
        await using var worker=new WorkerClient(exe,temp);var context=new RequestContext("root",1,1,1,1,1);var first=await worker.Request(input,"animationOpen",context,new(128,128),CancellationToken.None);
        var next=await worker.Request(input,"animationFrame",context,new(128,128),CancellationToken.None);
        Assert.Equal(first.Message.WorkerInstanceId,next.Message.WorkerInstanceId);Assert.Equal(0,first.Message.Metadata!.Value.GetProperty("frameIndex").GetInt32());Assert.Equal(1,next.Message.Metadata!.Value.GetProperty("frameIndex").GetInt32());
        Assert.NotEqual(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(await File.ReadAllBytesAsync(first.AssetPath!))),Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(await File.ReadAllBytesAsync(next.AssetPath!))));
        Assert.InRange(next.Message.Metadata!.Value.GetProperty("durationMs").GetInt32(),150,250);
        await worker.Request(input,"animationClose",context,new(128,128),CancellationToken.None);
    }
    [Theory][InlineData("gif")][InlineData("webp")][InlineData("apng")]
    public async Task AnimationOriginalTileUsesRequestedFrameWithoutAdvancingPlayback(string extension)
    {
        string root=ProjectRoot(),input=Path.Combine(root,"artifacts","fixtures","animation","motion."+extension);
        string directory=Path.Combine(Path.GetTempPath(),"FolderLens-animation-original",Guid.NewGuid().ToString("N"));
        await using var worker=new WorkerClient(WorkerExecutable(root),directory);var context=new RequestContext("root",1,1,1,1,1);
        var opened=await worker.Request(input,"animationOpen",context,new(16,16),CancellationToken.None);await worker.ReleaseAsset(opened);
        var first=await worker.Request(input,"fullTile",context,new(FrameIndex:0),CancellationToken.None);
        var second=await worker.Request(input,"fullTile",context,new(FrameIndex:1),CancellationToken.None);
        byte[] firstPng=await File.ReadAllBytesAsync(first.AssetPath!),secondPng=await File.ReadAllBytesAsync(second.AssetPath!);
        Assert.Equal("full",second.Message.Quality);Assert.Equal(1,second.Message.Metadata!.Value.GetProperty("frameIndex").GetInt32());
        Assert.Equal(first.Message.WorkerInstanceId,second.Message.WorkerInstanceId);
        Assert.NotEqual(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(firstPng)),Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(secondPng)));
        int width=second.Message.Metadata.Value.GetProperty("width").GetInt32(),height=second.Message.Metadata.Value.GetProperty("height").GetInt32();
        Assert.Equal(Math.Min(1024,width),System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(secondPng.AsSpan(16,4)));
        Assert.Equal(Math.Min(1024,height),System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(secondPng.AsSpan(20,4)));
        var next=await worker.Request(input,"animationFrame",context,new(16,16),CancellationToken.None);
        Assert.Equal(1,next.Message.Metadata!.Value.GetProperty("frameIndex").GetInt32());
        await worker.ReleaseAsset(first);await worker.ReleaseAsset(second);await worker.ReleaseAsset(next);
        await Assert.ThrowsAsync<InvalidDataException>(()=>worker.Request(input,"fullTile",context,new(FrameIndex:int.MaxValue),CancellationToken.None));
    }
    [Theory][InlineData("gif")][InlineData("webp")][InlineData("apng")]
    public async Task FiniteAnimationStopsAtItsTailAndReopensAtTheSavedCursor(string extension)
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-animation-timing",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        string input=Path.Combine(directory,"finite."+extension);AnimationTimingFixture.FiniteCopy(Path.Combine(root,"artifacts","fixtures","animation","motion."+extension),input,extension);
        await using var worker=new WorkerClient(WorkerExecutable(root),Path.Combine(directory,"worker"));var context=new RequestContext("root",1,1,1,1,1);
        var first=await worker.Request(input,"animationOpen",context,new(64,64),CancellationToken.None);var data=first.Message.Metadata!.Value;int count=data.GetProperty("frameCount").GetInt32();Assert.True(count>=2);Assert.Equal(2,data.GetProperty("totalPlays").GetInt64());await worker.ReleaseAsset(first);
        for(int ordinal=1;ordinal<count*2;ordinal++)
        {
            var reply=await worker.Request(input,"animationFrame",context,new(64,64),CancellationToken.None);data=reply.Message.Metadata!.Value;
            Assert.Equal(ordinal%count,data.GetProperty("frameIndex").GetInt32());Assert.Equal((ordinal+1)/count,data.GetProperty("completedLoops").GetInt64());Assert.Equal(ordinal==count*2-1,data.GetProperty("completed").GetBoolean());
            if(extension=="apng"&&ordinal%count==count-1)Assert.Equal(777,data.GetProperty("durationMs").GetInt32());await worker.ReleaseAsset(reply);
        }
        await worker.Request(input,"animationClose",context,new(),CancellationToken.None);
        var lost=await Assert.ThrowsAsync<InvalidDataException>(()=>worker.Request(input,"animationFrame",context,new(),CancellationToken.None));Assert.Equal("AnimationSessionLost",lost.Message);
        var resumed=await worker.Request(input,"animationOpen",context,new(64,64,FrameIndex:1,CompletedLoops:1),CancellationToken.None);
        Assert.Equal(1,resumed.Message.Metadata!.Value.GetProperty("frameIndex").GetInt32());Assert.Equal(1+(count==2?1:0),resumed.Message.Metadata.Value.GetProperty("completedLoops").GetInt64());await worker.ReleaseAsset(resumed);
        await Assert.ThrowsAsync<InvalidDataException>(()=>worker.Request(input,"animationOpen",context,new(64,64,CompletedLoops:2),CancellationToken.None));
        var replay=await worker.Request(input,"animationOpen",context,new(64,64),CancellationToken.None);Assert.Equal(0,replay.Message.Metadata!.Value.GetProperty("frameIndex").GetInt32());await worker.ReleaseAsset(replay);
    }
    [Fact] public async Task RuntimeCapabilitiesUseNoSourceInputAndDoNotReplaceTheCurrentDecoder()
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-capabilities",Guid.NewGuid().ToString("N"));
        await using var worker=new WorkerClient(WorkerExecutable(root),directory,WorkerPriority.Metadata);
        var report=await worker.GetRuntimeCapabilities(CancellationToken.None);
        Assert.Equal(WorkerProtocol.BuildId,report.BuildId);Assert.Equal(1,report.RawBridgeAbi);Assert.Equal("PASS",Assert.Single(report.Formats,f=>f.Format=="png").BasicDecodeStatus);
        Assert.Equal("NOT_RUN",Assert.Single(report.Formats,f=>f.Format=="arw").BasicDecodeStatus);Assert.All(report.Formats,f=>Assert.Equal("NOT_RUN",f.FullMatrixStatus));
        Assert.Empty(Directory.EnumerateFiles(directory,"*.input.json",SearchOption.AllDirectories));
        string input=Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg");var context=new RequestContext("root",1,1,1,1,1);
        var before=await worker.Request(input,"fit",context,new(64,64),CancellationToken.None);await worker.ReleaseAsset(before);
        await worker.GetRuntimeCapabilities(CancellationToken.None);
        var after=await worker.Request(input,"fullTile",context,new(),CancellationToken.None);Assert.Equal(before.Message.WorkerInstanceId,after.Message.WorkerInstanceId);await worker.ReleaseAsset(after);
        await Assert.ThrowsAsync<InvalidDataException>(()=>worker.Request(input,"capabilities",context,new(),CancellationToken.None));
    }
    // A killed worker that does not exit (stuck in kernel I/O) must not block the
    // client: the cancelled request returns and the next request uses a new instance.
    [Fact] public async Task WorkerThatDoesNotExitAfterKillDoesNotBlockLaterRequests()
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-stuck-exit",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        string input=Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg");var context=new RequestContext("root",1,1,1,1,1);
        await using var worker=new WorkerClient(WorkerExecutable(root),directory){StopTimeout=TimeSpan.FromMilliseconds(200)};
        var first=await worker.Request(input,"fit",context,new(64,64),CancellationToken.None);await worker.ReleaseAsset(first);int waits=0;
        worker.WaitForExitOverride=(_,timeout)=>{Interlocked.Increment(ref waits);return Task.Delay(timeout).ContinueWith(_=>false);};
        // Cancel only once the request is waiting on the worker, even under load.
        using var cancel=new CancellationTokenSource();
        worker.BeforeResponseRead=(_,token)=>{cancel.CancelAfter(TimeSpan.FromMilliseconds(100));return Task.Delay(Timeout.Infinite,token);};
        await Assert.ThrowsAnyAsync<OperationCanceledException>(()=>worker.Request(input,"fit",context,new(64,64),cancel.Token).WaitAsync(TimeSpan.FromSeconds(10)));
        Assert.Equal(1,waits);worker.BeforeResponseRead=null;worker.WaitForExitOverride=null;
        var next=await worker.Request(input,"fit",context,new(64,64),CancellationToken.None).WaitAsync(TimeSpan.FromSeconds(30));
        Assert.NotEqual(first.Message.WorkerInstanceId,next.Message.WorkerInstanceId);await worker.ReleaseAsset(next);
        // The retired instance is still cleaned up once it really exits.
        await worker.LateRetirement.WaitAsync(TimeSpan.FromSeconds(10));
    }
    [Fact] public async Task IndexedSourceStampCannotBeReassignedToChangedImage()
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-source-stamp",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        string input=Path.Combine(directory,"owned-copy.jpeg");File.Copy(Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg"),input);
        var info=new FileInfo(input);var indexed=new SourceFileStamp(info.Length,info.LastWriteTimeUtc.Ticks);
        await using var worker=new WorkerClient(WorkerExecutable(root),Path.Combine(directory,"worker"),WorkerPriority.Prefetch);var context=new RequestContext("root",1,1,1,1,1);
        var before=await worker.Request(input,"fit",context,new(32,32),CancellationToken.None,indexed);await worker.ReleaseAsset(before);
        using(var changed=new FileStream(input,FileMode.Append,FileAccess.Write,FileShare.Read)){changed.WriteByte(0);}
        var stale=await Assert.ThrowsAsync<IOException>(()=>worker.Request(input,"fit",context,new(32,32),CancellationToken.None,indexed));Assert.Equal("FileChanged",stale.Message);
        info.Refresh();var updated=new SourceFileStamp(info.Length,info.LastWriteTimeUtc.Ticks);
        var after=await worker.Request(input,"fit",context with{FileVersion=2},new(32,32),CancellationToken.None,updated);Assert.Equal(2,after.Message.Context!.FileVersion);await worker.ReleaseAsset(after);
    }
    [Fact] public async Task UnindexedImageVersionIsReadInsideWorkerAndRefreshesOnChange()
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-worker-stat",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        string input=Path.Combine(directory,"source.jpeg"),cache=Path.Combine(directory,"worker");
        File.Copy(Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg"),input);
        await using var worker=new WorkerClient(WorkerExecutable(root),cache);var context=new RequestContext("root",1,1,1,1,1);
        var first=await worker.Request(input,"fit",context,new(32,32),CancellationToken.None);await worker.ReleaseAsset(first);
        string descriptor=Assert.Single(Directory.GetFiles(cache,"*.input.json",SearchOption.AllDirectories));
        using(var json=System.Text.Json.JsonDocument.Parse(await File.ReadAllTextAsync(descriptor)))
        {
            Assert.False(json.RootElement.TryGetProperty("length",out _));
            Assert.False(json.RootElement.TryGetProperty("lastWriteTicks",out _));
        }
        using(var changed=new FileStream(input,FileMode.Append,FileAccess.Write,FileShare.Read)){changed.WriteByte(0);}
        var second=await worker.Request(input,"fit",context,new(32,32),CancellationToken.None);
        Assert.Equal(first.Message.WorkerInstanceId,second.Message.WorkerInstanceId);Assert.Equal("ok",second.Message.Status);await worker.ReleaseAsset(second);
        await Assert.ThrowsAsync<FileNotFoundException>(()=>worker.Request(Path.Combine(directory,"absent.jpeg"),"fit",context,new(32,32),CancellationToken.None));
        var recovered=await worker.Request(input,"fit",context,new(32,32),CancellationToken.None);Assert.Equal("ok",recovered.Message.Status);await worker.ReleaseAsset(recovered);
    }
    [Fact] public async Task SameSizeAndTimestampReplacementCannotUseOldObservation()
    {
        string root=ProjectRoot(),directory=Path.Combine(Path.GetTempPath(),"FolderLens-worker-identity",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        string input=Path.Combine(directory,"source.jpeg"),replacement=Path.Combine(directory,"replacement.jpeg");
        File.Copy(Path.Combine(root,"artifacts","m0","formats","synthetic.jpeg"),input);
        await using var probe=new SourceFileProbe(Path.Combine(root,"src","FolderLens.Scan.Worker","bin","Release","net10.0-windows10.0.26100.0","win-x64","FolderLens.Scan.Worker.exe"));
        var before=await probe.Read(input,CancellationToken.None);
        File.Copy(input,replacement);File.SetLastWriteTimeUtc(replacement,new DateTime(before.ModifiedUtcTicks,DateTimeKind.Utc));
        File.Move(input,Path.Combine(directory,"retained.jpeg"));File.Move(replacement,input);
        await using var worker=new WorkerClient(WorkerExecutable(root),Path.Combine(directory,"worker"));var context=new RequestContext("root",1,1,1,1,1);
        var error=await Assert.ThrowsAsync<IOException>(()=>worker.Request(input,"probe",context,new(ReadDetails:false),CancellationToken.None,before));
        Assert.Equal("FileChanged",error.Message);
        var current=await probe.Read(input,CancellationToken.None);Assert.NotEqual(before,current);
        var valid=await worker.Request(input,"probe",context,new(ReadDetails:false),CancellationToken.None,current);Assert.Equal("ok",valid.Message.Status);
    }
    [Fact]public async Task DisplayPixelsPreserveAlphaColorAndAllExifOrientations()
    {
        string exe=WorkerExecutable(ProjectRoot()),directory=Path.Combine(Path.GetTempPath(),"FolderLens-display-pixels",Guid.NewGuid().ToString("N"));
        string output=await BoundedProcess.Run(exe,["display-pixels",directory],TimeSpan.FromSeconds(15),1024*1024,CancellationToken.None);
        using(var report=System.Text.Json.JsonDocument.Parse(output))Assert.All(report.RootElement.GetProperty("checks").EnumerateArray(),check=>Assert.Equal("PASS",check.GetProperty("status").GetString()));
        await using var worker=new WorkerClient(exe,Path.Combine(directory,"worker"));var context=new RequestContext("root",1,1,1,1,1);
        foreach(string sample in new[]{"rgba8","rgba16"})
        {
            var reply=await worker.Request(Path.Combine(directory,sample+".png"),"fit",context,new(1,1),CancellationToken.None);
            Assert.Equal(await File.ReadAllBytesAsync(Path.Combine(directory,sample+"-fit.png")),await File.ReadAllBytesAsync(reply.AssetPath!));await worker.ReleaseAsset(reply);
        }
        await VerifyCameraThumbnail(worker,directory,context);
        await VerifyTileRows(worker,directory,context);
    }
    private static async Task VerifyTileRows(WorkerClient worker,string directory,RequestContext context)
    {
        foreach(int turn in new[]{1,6})
        {
            string path=Path.Combine(directory,$"large-{turn}-False.jpg");
            int columns=turn==1?3:2;
            var request=new ImageParameters(1024,1024,TileY:1,TileColumns:columns);
            var row=await worker.RequestPixels(path,"fullTile",context,request,default);
            var layout=row.Message.Pixels!;
            Assert.Equal(turn==1?2400:1600,layout.Width);
            Assert.Equal(turn==1?576:1024,layout.Height);
            var parts=TilePixels.Split(layout,row.TakePixels(),columns,default);
            for(int x=0;x<columns;x++)
            {
                var single=await worker.RequestPixels(path,"fullTile",context,request with{TileX=x,TileColumns=1},default);
                Assert.Equal(single.Message.Pixels,parts[x].Layout);
                Assert.True(single.TakePixels().AsSpan().SequenceEqual(parts[x].Bytes));
            }
            foreach(int invalid in new[]{0,columns+1,5,int.MaxValue})
                await Assert.ThrowsAsync<InvalidDataException>(()=>worker.RequestPixels(path,"fullTile",context,request with{TileColumns=invalid},default));
            await Assert.ThrowsAsync<InvalidDataException>(()=>worker.RequestPixels(path,"fit",context,request,default));
            await Assert.ThrowsAsync<InvalidDataException>(()=>worker.Request(path,"fullTile",context,request,default));
        }
    }
    private static async Task VerifyCameraThumbnail(WorkerClient worker,string directory,RequestContext context)
    {
        // The existing orientation fixtures share the same four encoded corner colours.
        string Photo(int turn,bool icc=false)=>Path.Combine(directory,$"large-{turn}-{icc}.jpg");
        var preview=await worker.Request(Photo(1),"thumbnail",context,new(600,600,CompactThumbnail:true),default);
        byte[] embedded=await File.ReadAllBytesAsync(preview.AssetPath!);
        await worker.ReleaseAsset(preview);
        async Task Check(int turn,bool profile,byte[] small,int edge,bool expected,bool little=false,Action<byte[]>? damage=null)
        {
            string path=Path.Combine(directory,$"camera-{Guid.NewGuid():N}.jpg");
            var bytes=WithMpf(File.ReadAllBytes(Photo(turn,profile)),small,little);
            damage?.Invoke(bytes);
            await File.WriteAllBytesAsync(path,bytes);
            var thumb=await worker.Request(path,"thumbnail",context,new(edge,edge),default);
            var meta=thumb.Message.Metadata!.Value;
            Assert.Equal(expected,meta.TryGetProperty("cameraThumbnail",out var used)&&used.GetBoolean());
            Assert.Equal(turn>=5?1600:2400,meta.GetProperty("width").GetInt32());
            Assert.Equal(turn>=5?2400:1600,meta.GetProperty("height").GetInt32());
            var fit=await worker.RequestPixels(path,"fit",context,new(edge,edge),default);
            Assert.False(fit.Message.Metadata!.Value.GetProperty("cameraThumbnail").GetBoolean());
            var decoded=await worker.RequestPixels(thumb.AssetPath!,"fit",context,new(edge,edge),default);
            Assert.Equal(fit.Message.Pixels,decoded.Message.Pixels);
            var (a,b)=(fit.TakePixels(),decoded.TakePixels());
            var frame=fit.Message.Pixels!;
            foreach(int y in new[]{10,frame.Height-11})foreach(int x in new[]{10,frame.Width-11})
                for(int c=0;c<3;c++)
                {
                    int i=y*frame.Stride+x*4+c;
                    Assert.InRange(Math.Abs(a[i]-b[i]),0,6);
                }
            await worker.ReleaseAsset(thumb);
            Assert.Equal(bytes,await File.ReadAllBytesAsync(path));
        }
        for(int turn=1;turn<=8;turn++)await Check(turn,false,embedded,120,true,turn%2==0);
        await Check(1,false,embedded,384,false); // not large enough
        await Check(1,true,embedded,120,false); // mismatched ICC
        await Check(1,false,[255,216,1,2,255,217],120,false);
        await Check(1,false,embedded[..^20],120,false);
        foreach(int offset in new[]{14,48,52,80,84})
            await Check(1,false,embedded,120,false,damage:b=>b.AsSpan(offset,4).Fill(0xff));
    }
    private static byte[] WithMpf(byte[] jpeg,byte[] preview,bool little)
    {
        using var stream=new MemoryStream();
        using var w=new BinaryWriter(stream);
        void Short(ushort n)=>w.Write(little?n:System.Buffers.Binary.BinaryPrimitives.ReverseEndianness(n));
        void Long(uint n)=>w.Write(little?n:System.Buffers.Binary.BinaryPrimitives.ReverseEndianness(n));
        w.Write(new byte[]{255,216,255,226,0,88});w.Write("MPF\0"u8);
        w.Write(little?"II"u8:"MM"u8);Short(42);Long(8);Short(3);
        Short(0xb000);Short(7);Long(4);w.Write("0100"u8);
        Short(0xb001);Short(4);Long(1);Long(2);
        Short(0xb002);Short(7);Long(32);Long(50);Long(0);
        Long(0x20030000);Long((uint)jpeg.Length+90);Long(0);Long(0);
        Long(0x010002);Long((uint)preview.Length);Long(1048576-10);Long(0);
        w.Write(jpeg.AsSpan(2));
        stream.Position=1048576;w.Write(preview);
        return stream.ToArray();
    }
    [Fact]public async Task ActualMultiVariantFramesAndRequestedTiffPageArePreserved()
    {
        string exe=WorkerExecutable(ProjectRoot()),directory=Path.Combine(Path.GetTempPath(),"FolderLens-image-variants",Guid.NewGuid().ToString("N"));
        string output=await BoundedProcess.Run(exe,["image-variants",directory],TimeSpan.FromSeconds(15),1024*1024,CancellationToken.None);
        using(var report=System.Text.Json.JsonDocument.Parse(output))Assert.All(report.RootElement.GetProperty("checks").EnumerateArray(),check=>Assert.True(check.GetProperty("Passed").GetBoolean()));
        string tiff=Path.Combine(directory,"profile-pages.tiff");await using var worker=new WorkerClient(exe,Path.Combine(directory,"worker"));var context=new RequestContext("root",1,1,1,1,1);
        // A newly started worker must honor PageIndex on fullTile without a prior page command.
        var second=await worker.Request(tiff,"fullTile",context,new(1024,1024,PageIndex:1),CancellationToken.None);
        Assert.Equal(64,second.Message.Metadata!.Value.GetProperty("width").GetInt32());Assert.Equal(32,second.Message.Metadata.Value.GetProperty("height").GetInt32());await worker.ReleaseAsset(second);
        var first=await worker.Request(tiff,"fullTile",context,new(1024,1024,PageIndex:0),CancellationToken.None);
        Assert.Equal(32,first.Message.Metadata!.Value.GetProperty("width").GetInt32());Assert.Equal(64,first.Message.Metadata.Value.GetProperty("height").GetInt32());await worker.ReleaseAsset(first);
    }
}
