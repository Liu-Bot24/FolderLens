namespace FolderLens.Infrastructure;

public static class FolderChildren
{
    public static Task<DirectoryListing> Read(string path,string storage,CancellationToken cancellation)=>
        Read(path,storage,cancellation,null);

    internal static Task<DirectoryListing> Read(string path,string storage,CancellationToken cancellation,
        Func<ScanEntry,bool>? include)=>Task.Run(async()=>
    {
        string executable=ScanWorkerClient.FindExecutable()??throw new InvalidOperationException("目录读取组件缺失。");
        await using var worker=new ScanWorkerClient(executable);
        using var children=new DirectoryListing.Builder(storage,cancellation);bool complete=false;
        await foreach(var packet in worker.Read(path,false,cancellation).ConfigureAwait(false))
        {
            if(packet.State is "failed" or "excluded")throw new IOException("目录暂时无法展开："+packet.ErrorCode);
            if(include is not null && (packet.State is "offline" or "inaccessible" || packet.ErrorCode=="DirectoryMissing"))
                throw new IOException("目录已变化或暂时不可用，请刷新。");
            foreach(var entry in packet.Entries.Where(entry=>entry.Directory))
            {
                if(include is not null&&!include(entry))continue;
                children.Add(Path.Combine(path,entry.Name));
            }
            complete|=packet.State=="completed";
        }
        if(!complete)throw new IOException("目录读取尚未完成，请再次展开重试。");
        return children.Complete();
    },cancellation);
}
