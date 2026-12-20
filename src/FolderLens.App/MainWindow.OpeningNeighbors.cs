using FolderLens.Contracts;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.Graphics.Canvas;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private sealed record EarlyFit(SourceFileStamp Stamp,WorkerEnvelope Message,CanvasBitmap Bitmap);

    // The initial viewer needs a small neighborhood, not a second catalog.
    // Keep the nearest 32 in either direction even for a huge directory.
    private static async Task<string[]> OpeningNames(string path,bool hidden,ExplorerSort.Order? order,CancellationToken token)
    {
        const int radius=32;
        string parent=Path.GetDirectoryName(path)!,name=Path.GetFileName(path);
        if(order is not null)
        {
            var files=order.Names.OrderBy(pair=>pair.Value).Select(pair=>pair.Key)
                .Where(file=>PreviewSequence.IsMedia(FileKinds.Candidate(file))).ToArray();
            int index=Array.IndexOf(files,name);
            if(index<0)return [];
            return files[Math.Max(0,index-radius)..Math.Min(files.Length,index+radius+1)];
        }

        var before=new SortedSet<string>(Comparer<string>.Create(NaturalOrder.Compare));
        var after=new SortedSet<string>(before.Comparer);
        await using var worker=new ScanWorkerClient(ScanWorkerClient.FindExecutable()??throw new IOException());
        await foreach(var packet in worker.Read(parent,false,token).ConfigureAwait(false))
        {
            if(packet.State=="completed")return [..before,name,..after];
            foreach(var item in packet.Entries)
            {
                if(item.Directory||item.Name==name||item.SkipReason!=null||
                    !hidden&&(item.Attributes&(long)FileAttributes.Hidden)!=0||!PreviewSequence.IsMedia(FileKinds.Candidate(item.Name)))continue;
                bool earlier=NaturalOrder.Compare(item.Name,name)<0;
                var side=earlier?before:after;
                side.Add(item.Name);
                if(side.Count>radius)side.Remove(earlier?side.Min!:side.Max!);
            }
        }
        return [];
    }

    private async Task PrepareOpeningNeighbors(DirectImage image)
    {
        using var work=browserWork.Enter();
        if(work is null)return;
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token,image.Stop.Token);
        try
        {
            bool hidden=browserBuilt&&ShowHidden.IsChecked==true;
            var order=await image.OrderTask;
            string path=image.Path;
            var names=await Task.Run(()=>OpeningNames(path,hidden,order,stop.Token),stop.Token);
            if(stop.IsCancellationRequested||image!=directImage||image.Binding||names.Length<2)return;
            image.Index=Array.IndexOf(names,Path.GetFileName(path));
            image.Neighbors=names;
            PumpDirect(image);
        }
        catch(OperationCanceledException){}
        catch(Exception error){RecordWebView("Opening order fallback "+error.GetType().Name);}
    }
    // Transfer only validated entries to the normal viewer cache. Selection
    // probes the current file again before a prepared bitmap can be displayed.
    private async Task SeedViewerCache(DirectImage image,ResultHandle handle,CancellationToken token)
    {
        foreach(var (name,fit) in image.Ready.ToArray())
        {
            if(image!=directImage||WorkerResources.Shared.Snapshot.UnderPressure)return;
            var ordinal=await catalog!.FindOrdinal(handle.Id,name,token);
            if(ordinal is null)continue;
            var item=(await catalog.ReadPage(handle.Id,ordinal.Value,1,token,foreground:true)).SingleOrDefault();
            if(image!=directImage||handle!=resultHandle||item is null||item.Kind!="image"||item.RelativePath!=name||
                fit.Bitmap.Device!=ImageCanvas.Device||fit.Message.Metadata is not {} meta||meta.GetProperty("isAnimated").GetBoolean())continue;
            string path=Path.Combine(root,name);
            var cached=new PrefetchedImage(rootId,epoch,path,item.Version,fit.Stamp,
                meta.GetProperty("targetWidth").GetInt32(),meta.GetProperty("targetHeight").GetInt32(),[],fit.Message)
                {Bitmap=fit.Bitmap,DeviceRevision=imageResourceRevision,BitmapBytes=checked((long)fit.Bitmap.SizeInPixels.Width*fit.Bitmap.SizeInPixels.Height*4)};
            image.Ready.Remove(name);
            prefetched.AddFirst(cached);
            preparedPrefetchBytes+=cached.BitmapBytes;
            TrimFitHistory();
        }
    }
    private void QueueDirectWheel(DirectImage image,int delta)
    {
        image.Wheel=Math.Clamp(image.Wheel+delta,-120000,120000);
        // A ready neighbor must not wait behind speculative decoding of another file.
        int target=image.Index-image.Wheel/120;
        if(image.Pumping&&!image.Switching&&!image.Binding&&target!=image.Index&&
           target>=0&&target<image.Neighbors.Length&&image.Ready.ContainsKey(image.Neighbors[target]))
            ShowReadyNeighbor(image);
        else PumpDirect(image);
    }
    private async void PumpDirect(DirectImage image)
    {
        if(closing||directImage!=image||image.Pumping||image.Binding||image.Neighbors.Length==0||image.Bitmap is null||image.Switching)return;
        using var work=browserWork.Enter();
        if(work is null)return;
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token,image.Stop.Token);
        image.Pumping=true;
        bool Active()=>!stop.IsCancellationRequested&&directImage==image&&!image.Binding&&!closing;
        try
        {
            string folder=Path.GetDirectoryName(image.Path)!;
            var size=AppWindow.Size;
            var attempted=new HashSet<int>();
            while(Active()&&!image.Switching)
            {
                int steps=-image.Wheel/120;
                int next=image.Index+steps;
                if(steps==0)
                {
                    if(WorkerResources.Shared.Snapshot.UnderPressure)return;
                    next=-1;
                    foreach(int distance in new[]{image.Direction,2*image.Direction,-image.Direction})
                    {
                        int at=image.Index+distance;
                        if(at<0||at>=image.Neighbors.Length||attempted.Contains(at)||
                            image.Ready.ContainsKey(image.Neighbors[at]))continue;
                        next=at;break;
                    }
                }
                if(next<0||next>=image.Neighbors.Length)return;
                string name=image.Neighbors[next],path=Path.Combine(folder,name);
                if(FileKinds.Candidate(path)!="image")
                {
                    if(steps!=0)return; // The normal media sequence handles video and folder edges.
                    attempted.Add(next);continue;
                }
                if(!image.Ready.ContainsKey(name))
                {
                    if(!attempted.Add(next)&&steps==0)return;
                    if(image.Ready.Count>=3)
                    {
                        var drop=image.Ready.Keys.MaxBy(key=>Math.Abs(Array.IndexOf(image.Neighbors,key)-next))!;
                        image.Ready[drop].Bitmap.Dispose();image.Ready.Remove(drop);
                    }
                    var decoder=prefetchWorker??=new(Path.Combine(AppContext.BaseDirectory,"workers","FolderLens.Media.Worker.exe"),
                        Path.Combine(InitialDataDirectory??dataDirectory,"temp","opening-neighbors"),WorkerPriority.Prefetch);
                    var decoded=await ReadDirectImage(path,size.Width,size.Height,browserBuilt&&ShowHidden.IsChecked==true,stop.Token,decoder);
                    if(decoded is null)return;
                    var reply=decoded.Reply;
                    try
                    {
                        if(!Active()||reply.Message.Pixels is not {} pixels)return;
                        var metadata=reply.Message.Metadata!.Value;
                        if(metadata.GetProperty("pages").GetInt32()>1&&!metadata.GetProperty("isRaw").GetBoolean())return;
                        var cost=image.Ready.Values.Sum(v=>(long)v.Bitmap.SizeInPixels.Width*v.Bitmap.SizeInPixels.Height*4);
                        if(cost+pixels.ByteLength>PreparedPrefetchLimit)return;
                        var bitmap=CreatePixelBitmap(pixels,reply.TakePixels(),CanvasDevice.GetSharedDevice());
                        image.Ready.Add(name,new(decoded.Stamp,reply.Message,bitmap));
                    }
                    finally{await decoder.ReleaseAsset(reply);}
                    continue; // Newer input may have changed the target during decoding.
                }
                if(steps==0)return;
                ShowReadyNeighbor(image);
                return;
            }
        }
        catch(OperationCanceledException){}
        catch(Exception error){RecordWebView("Opening prefetch fallback "+error.GetType().Name);}
        finally{image.Pumping=false;}
    }

    private async void ShowReadyNeighbor(DirectImage image)
    {
        using var work=browserWork.Enter();
        if(work is null||image.Switching||image.Binding||closing||image!=directImage)return;
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token,image.Stop.Token);
        image.Switching=true;
        bool resume=false;
        try
        {
            int steps=-image.Wheel/120,next=image.Index+steps;
            string name=image.Neighbors[next],path=Path.Combine(Path.GetDirectoryName(image.Path)!,name);
            var fit=image.Ready[name];
            var current=await prefetchSourceProbe.Read(path,stop.Token);
            if(stop.IsCancellationRequested||directImage!=image||image.Binding||closing||current!=fit.Stamp)return;
            resume=true;
            if(steps!=-image.Wheel/120)return;
            image.Ready.Remove(name);
            foreach(var key in image.Ready.Keys.ToArray())
                if(Math.Abs(Array.IndexOf(image.Neighbors,key)-next)>2)
                {image.Ready[key].Bitmap.Dispose();image.Ready.Remove(key);}
            if(image.Bitmap is {} old)image.Ready[Path.GetFileName(image.Path)]=new(image.Stamp,image.Message!,old);
            image.Bitmap=fit.Bitmap;image.Message=fit.Message;image.Stamp=fit.Stamp;
            image.Index=next;image.Path=path;image.Direction=Math.Sign(steps);
            image.Wheel+=steps*120;
            image.Canvas.Invalidate();
        }
        catch(OperationCanceledException){}
        catch(Exception error){RecordWebView("Opening navigation fallback "+error.GetType().Name);}
        finally
        {
            image.Switching=false;
            if(resume)PumpDirect(image);
        }
    }
}
