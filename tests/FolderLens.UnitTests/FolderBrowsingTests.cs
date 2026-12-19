using FolderLens.Core;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class FolderBrowsingTests
{
    private readonly string temp=Path.Combine(Path.GetTempPath(),"FolderLens-folders",Guid.NewGuid().ToString("N"));
    private string Cache=>Path.Combine(temp,"directory-pages");
    private string Root=>Path.Combine(temp,"photos");
    private string Folder(string name)=>Path.Combine(Root,name);
    private void Sample()
    {
        foreach(string name in new[]{"Set 2","Set 3","Set 4","Set 10","Set 1","Set 5","Set 6","Set 7","Set 2\\Empty","Set 2\\Frame 10","Set 2\\Frame 2","Set 2\\Private"})
            Directory.CreateDirectory(Folder(name));
        File.SetAttributes(Folder("Set 5"),FileAttributes.Hidden);
        foreach(string name in new[]{"Set 1\\Only.jpg","Set 2\\A.jpg","Set 2\\B.jpg","Set 2\\Frame 2\\nested.jpg","Set 4\\notes.txt","Set 5\\hidden.jpg","Set 6\\skip.jpg","Set 7\\ignore.jpg","Set 10\\A.jpg","Set 10\\B.jpg"})
            File.WriteAllText(Folder(name),"fixture");
    }

    private FilterSpec View=>new(){RootId="photos",DirectoryScope="Set 2",MaxFolderLevels=2,Kinds=["image"],
        Grouping=new(true),Exclusions=[new("Set 6","skipScan")],
        DirectoryRules=[new("exclude","name","equals","Private"),new("exclude","name","equals","Set 7")]};

    [Fact] public void OrdinaryScopeIsDistinctFromOneLevelAndCollections()
    {
        var view=View;
        Assert.Same(view,new FolderBrowsing().Files(view));
        var browse=new FolderBrowsing(Ordinary:true);
        Assert.True(browse.CrossFolders);
        var files=browse.Files(view);
        Assert.True(files.ScopeDirectFiles);
        Assert.False(files.Grouping.Enabled);
        Assert.Equal(1,files.MaxFolderLevels);
        Assert.Equal(view.DirectoryScope,files.DirectoryScope);
        Assert.Equal(2,view.MaxFolderLevels);
        Assert.True(view.Grouping.Enabled);
        var favorite=view with{CollectionId="virtual"};
        Assert.Same(favorite,browse.Files(favorite));
    }

    [Fact] public async Task ListsOnlyImmediateFoldersAndKeepsFileOrdinals()
    {
        Sample();
        var browse=new FolderBrowsing(true);
        await using var catalog=new CatalogStore(Path.Combine(temp,"catalog"));
        await catalog.Initialize();
        long epoch=await catalog.OpenRoot("photos",Root);
        await new DirectoryIndexer(catalog).Scan("photos",Root,epoch,true,[],null,default);
        var filter=browse.Files(View);
        var handle=await catalog.CreateSnapshot(filter,epoch,10);
        await using var folders=await browse.Children(Root,View,Cache);
        Assert.NotNull(folders);
        Assert.Equal(new[]{"Empty","Frame 2","Frame 10"},(await folders.ReadPage(0)).Select(Path.GetFileName));
        var results=await FolderBrowsing.Page(folders,catalog,handle,1,4);
        Assert.Equal(4,results.Count);
        Assert.Equal(Folder(@"Set 2\Frame 2"),Assert.IsType<FolderRow.Directory>(results[0]).Path);
        Assert.Equal(Folder(@"Set 2\Frame 10"),Assert.IsType<FolderRow.Directory>(results[1]).Path);
        Assert.Equal(0,Assert.IsType<FolderRow.File>(results[2]).Item.Ordinal);
        Assert.Equal(@"Set 2\B.jpg",Assert.IsType<FolderRow.File>(results[3]).Item.RelativePath);
        Assert.Empty(await FolderBrowsing.Page(folders,catalog,handle,5,5));
        Assert.Null(await new FolderBrowsing().Children(Root,View with{MaxFolderLevels=1},Cache));
        Assert.Null(await browse.Children(Root,View with{CollectionId="virtual"},Cache));
        await catalog.ReleaseSnapshot(handle.Id);
    }

    [Fact] public async Task SiblingBoundaryUsesRealFilteredResultsAndSkipsEmpty()
    {
        Sample();
        var browse=new FolderBrowsing(true);
        await using var catalog=new CatalogStore(Path.Combine(temp,"catalog"));
        await catalog.Initialize();
        long epoch=await catalog.OpenRoot("photos",Root);
        await new DirectoryIndexer(catalog).Scan("photos",Root,epoch,true,[],null,default);
        var calls=new List<string>();
        async Task<string?> Resolve(string directory,bool last,CancellationToken cancellation)
        {
            calls.Add(Path.GetFileName(directory));
            var filter=browse.Files(View with{DirectoryScope=Path.GetRelativePath(Root,directory)});
            var handle=await catalog.CreateSnapshot(filter,epoch,1,cancellation);
            try{return await FolderBrowsing.MediaEdge(catalog,handle,last,cancellation);}
            finally{await catalog.ReleaseSnapshot(handle.Id);}
        }
        Assert.Equal(Folder(@"Set 10\A.jpg"),await browse.Cross(Root,View,1,Cache,true,"image",Resolve));
        Assert.Equal(new[]{"Set 3","Set 4","Set 10"},calls);
        Assert.Equal(Folder(@"Set 2\B.jpg"),await browse.Cross(Root,View with{DirectoryScope="Set 10"},-1,Cache,true,"image",Resolve));
        // Single-file activation can start with just the containing directory as a root.
        Assert.Equal(Folder(@"Set 1\Only.jpg"),await browse.Cross(Folder("Set 2"),View with{DirectoryScope=""},-1,Cache,true,"image",Resolve));
        Assert.Null(await browse.Cross(Root,View with{DirectoryScope="Set 1"},-1,Cache,true,"image",Resolve));
        Assert.Null(await browse.Cross(Root,View with{DirectoryScope="Set 10"},1,Cache,true,"image",Resolve));
    }

    [Fact] public async Task NoProbeWhenDisabledAndNoLateOrEscapingResult()
    {
        var browse=new FolderBrowsing(true);
        Task<string?> Forbidden(string path,bool last,CancellationToken token)=>throw new InvalidOperationException("unexpected probe");
        Assert.Null(await (browse with{CrossFolders=false}).Cross(Root,View,1,Cache,true,"image",Forbidden));
        Assert.Null(await new FolderBrowsing().Cross(Root,View,1,Cache,true,"image",Forbidden));
        Assert.Null(await browse.Cross(Root,View with{CollectionId="not-a-directory"},1,Cache,true,"image",Forbidden));
        Assert.False(Directory.Exists(Cache));
        Sample();
        await Assert.ThrowsAsync<InvalidDataException>(()=>browse.Cross(Root,View,1,Cache,true,"image",(_,_,_)=>Task.FromResult<string?>(Folder(@"Set 1\Only.jpg"))));
        await Assert.ThrowsAsync<IOException>(()=>browse.Cross(Root,View,1,Cache,true,"image",(_,_,_)=>throw new IOException("offline")));
        using var stop=new CancellationTokenSource();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(()=>browse.Cross(Root,View,1,Cache,true,"image",(dir,_,_)=>{
            stop.Cancel();return Task.FromResult<string?>(Path.Combine(dir,"late.jpg"));
        },stop.Token));
    }

    [Fact] public async Task MissingDirectoryIsNotAnEmptyFolderAndHiddenIsOptIn()
    {
        Sample();
        var browse=new FolderBrowsing(true);
        await Assert.ThrowsAsync<IOException>(()=>browse.Children(Root,View with{DirectoryScope="gone"},Cache));
        var visible=View with{DirectoryScope="",ShowHidden=true};
        await using var folders=await browse.Children(Root,visible,Cache);
        Assert.NotNull(folders);
        var page=await folders.ReadPage(0);
        Assert.Contains(Folder("Set 5"),page);
        Assert.DoesNotContain(Folder("Set 6"),page);
        Assert.DoesNotContain(Folder("Set 7"),page);
    }

    [Fact] public async Task MoreThanOnePageCanBeSkippedInBothDirections()
    {
        var browse=new FolderBrowsing(true);
        const int end=DirectoryListing.PageSize+3;
        for(int n=end;n>=0;n--)Directory.CreateDirectory(Folder($"Album {n}"));
        string first=Folder(@"Album 0\first.jpg"),last=Folder($@"Album {end}\last.jpg");
        File.WriteAllText(first,"fixture");
        File.WriteAllText(last,"fixture");
        var seen=new List<string>();
        Task<string?> Resolve(string dir,bool previous,CancellationToken token)
        {
            seen.Add(Path.GetFileName(dir));
            string target=previous?first:last;
            return Task.FromResult(Path.GetDirectoryName(target)==dir?target:null);
        }
        Assert.Equal(last,await browse.Cross(Root,View with{DirectoryScope="Album 0"},1,Cache,true,"image",Resolve));
        Assert.Equal(Enumerable.Range(1,end).Select(i=>$"Album {i}"),seen);
        seen.Clear();
        Assert.Equal(first,await browse.Cross(Root,View with{DirectoryScope=$"Album {end}"},-1,Cache,true,"image",Resolve));
        Assert.Equal(Enumerable.Range(0,end).Reverse().Select(i=>$"Album {i}"),seen);
    }

    [Fact] public async Task MediaEdgesRespectFileOrderWithAndWithoutTheIndex()
    {
        Directory.CreateDirectory(Folder("Set 2"));
        foreach(string name in new[]{"a.txt","b.jpg","c.jpg","d.txt"})
            File.WriteAllText(Folder(@"Set 2\"+name),"fixture");
        var browse=new FolderBrowsing(true);
        await using var catalog=new CatalogStore(Path.Combine(temp,"catalog"));
        await catalog.Initialize();
        long epoch=await catalog.OpenRoot("photos",Root);
        await new DirectoryIndexer(catalog).Scan("photos",Root,epoch,true,[],null,default);
        var filter=browse.Files(View with{Kinds=[],Sort=new("name","desc")});
        var files=await catalog.CreateSnapshot(filter,epoch,1);
        Assert.NotNull(files.Navigation);
        foreach(var handle in new[]{files,files with{Navigation=null}})
        {
            Assert.Equal(Folder(@"Set 2\d.txt"),Path.Combine(Root,(await catalog.ReadPage(handle.Id,0,1))[0].RelativePath));
            Assert.Equal(Folder(@"Set 2\c.jpg"),await FolderBrowsing.MediaEdge(catalog,handle,false));
            Assert.Equal(Folder(@"Set 2\b.jpg"),await FolderBrowsing.MediaEdge(catalog,handle,true));
            Assert.Equal(Folder(@"Set 2\a.txt"),Path.Combine(Root,(await catalog.ReadPage(handle.Id,handle.Count-1,1))[0].RelativePath));
        }
        await using var folders=DirectoryListing.Create(Cache,Enumerable.Range(0,130).Select(i=>Folder($"Item {i}")),default);
        var page=await FolderBrowsing.Page(folders,catalog,files,128);
        Assert.Equal(6,page.Count);
        Assert.Equal(Folder("Item 129"),Assert.IsType<FolderRow.Directory>(page[1]).Path);
        Assert.Equal(0,Assert.IsType<FolderRow.File>(page[2]).Item.Ordinal);
        Assert.Equal(3,Assert.IsType<FolderRow.File>(page[^1]).Item.Ordinal);
        await catalog.ReleaseSnapshot(files.Id);
        var pending=new ResultHandle("pending","photos",epoch,1,0,1,0);
        await Assert.ThrowsAsync<IOException>(()=>FolderBrowsing.MediaEdge(catalog,pending,false));
    }

    [Fact] public async Task CrossDirectoryRequiresFullScreenImageOrVideoBeforeAnyIO()
    {
        var browse=new FolderBrowsing(true);
        Task<string?> Forbidden(string dir,bool last,CancellationToken cancellation)=>throw new InvalidOperationException("unexpected probe");
        foreach(string kind in new[]{"image","video","audio","text","markdown","other"})
        {
            Assert.Null(await browse.Cross(Root,View,1,Cache,false,kind,Forbidden));
            if(kind is not ("image" or "video"))
                Assert.Null(await browse.Cross(Root,View,1,Cache,true,kind,Forbidden));
        }
        Assert.False(Directory.Exists(Cache));
        Sample();
        await Assert.ThrowsAsync<InvalidDataException>(()=>browse.Cross(Root,View,1,Cache,true,"image",
            (dir,_,_)=>Task.FromResult<string?>(Path.Combine(dir,"notes.md"))));
    }

    [Fact] public async Task CrossFromVideoSkipsTextOnlyDirectoriesAndHonorsTheCurrentFilter()
    {
        Sample();
        File.WriteAllText(Folder(@"Set 2\intro.mp4"),"fixture");
        File.WriteAllText(Folder(@"Set 10\00-notes.md"),"fixture");
        File.WriteAllText(Folder(@"Set 10\01-clip.mov"),"fixture");
        var browse=new FolderBrowsing(true);
        var mixed=View with{Kinds=[]};
        await using var catalog=new CatalogStore(Path.Combine(temp,"catalog"));
        await catalog.Initialize();
        long epoch=await catalog.OpenRoot("photos",Root);
        await new DirectoryIndexer(catalog).Scan("photos",Root,epoch,true,[],null,default);
        async Task<string?> Resolve(string dir,bool last,CancellationToken token)
        {
            var query=browse.Files(mixed with{DirectoryScope=Path.GetRelativePath(Root,dir)});
            var files=await catalog.CreateSnapshot(query,epoch,1,token);
            try{return await FolderBrowsing.MediaEdge(catalog,files,last,token);}
            finally{await catalog.ReleaseSnapshot(files.Id);}
        }
        Assert.Equal(Folder(@"Set 10\01-clip.mov"),await browse.Cross(Root,mixed,1,Cache,true,"video",Resolve));
        mixed=View;
        Assert.Equal(Folder(@"Set 10\A.jpg"),await browse.Cross(Root,mixed,1,Cache,true,"image",Resolve));
    }
}
