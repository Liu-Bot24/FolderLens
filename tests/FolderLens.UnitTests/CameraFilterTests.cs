using System.Text.Json;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class CameraFilterTests
{
    [Theory]
    [InlineData("image","SRF SR2 CRW NRW SRW 3FR IIQ ERF MEF MOS X3F")]
    [InlineData("video","mts m2ts mpg mpeg 3gp flv")]
    [InlineData("audio","aif aiff alac caf")]
    [InlineData("text","tsv cfg conf srt ass vtt")]
    [InlineData("markdown","mdown mkd")]
    public void AddedExtensionsAreClassifiedCaseInsensitively(string category,string extensions)
    {
        foreach(string extension in extensions.Split(' '))
        {
            Assert.Equal(category,FileKinds.Candidate("sample."+extension.ToUpperInvariant()));
            Assert.Equal(category=="image",FileKinds.Raw.Contains("."+extension));
            Assert.Equal("other",FileKinds.Candidate("sample."+extension+".unknown"));
        }
    }

    [Fact]
    public async Task HideOnlySameFolderSameStemPairsInFirstAndCompleteResults()
    {
        string folder=Path.Combine(Path.GetTempPath(),"FolderLens-pairs",Guid.NewGuid().ToString("N"));
        string source=Path.Combine(folder,"source");
        Directory.CreateDirectory(Path.Combine(source,"sub"));
        string[] names=["a.b.ARW","A.B.JPG","a.arw","sub\\a.b.ARW","É.sr2","é.Jpeg","none.3FR","f.DNG","F.jpg","f-extra.dng"];
        foreach(string name in names)await File.WriteAllBytesAsync(Path.Combine(source,name),[5,2,0]);
        File.SetAttributes(Path.Combine(source,"F.jpg"),FileAttributes.Hidden);
        await using var catalog=new CatalogStore(Path.Combine(folder,"catalog"));
        await catalog.Initialize();
        long epoch=await catalog.OpenRoot("root",source);
        await new DirectoryIndexer(catalog).Scan("root",source,epoch,true,[],null,default);
        var options=new JsonSerializerOptions(JsonSerializerDefaults.Web);
        var filter=JsonSerializer.Deserialize<FilterSpec>("""{"rootId":"root","hidePairedRaw":true}""",options)!;
        filter=filter with{ObservedRootEpoch=epoch};
        var fresh=await catalog.ReadFirstPage(filter);
        string[] filenames=fresh.Items.Select(i=>i.RelativePath).ToArray();
        Assert.DoesNotContain("a.b.ARW",filenames);
        Assert.DoesNotContain("É.sr2",filenames);
        Assert.Contains("f.DNG",filenames);
        Assert.Contains("a.arw",filenames);
        Assert.Contains("sub\\a.b.ARW",filenames);
        Assert.Contains("none.3FR",filenames);
        Assert.Equal(7,filenames.Length);
        Assert.Equal(7,(await catalog.CreateSnapshot(filter,epoch,1)).Count);
        Assert.Equal(7,(await catalog.CreateSnapshot(filter with{Grouping=new(true)},epoch,2)).Count);
        Assert.Equal(9,(await catalog.ReadFirstPage(new(){RootId="root"})).Items.Count);
        Assert.DoesNotContain((await catalog.ReadFirstPage(filter with{ShowHidden=true})).Items,x=>x.RelativePath=="f.DNG");
        Assert.Equal(5,(await catalog.ReadFirstPage(filter with{Raw="only"})).Items.Count);
        Assert.Equal(2,(await catalog.ReadFirstPage(filter with{Raw="exclude"})).Items.Count);
        Assert.Empty((await catalog.ReadFirstPage(filter with{IncludePending=true})).Items);
        Assert.False(MetadataDemand.ForQuery(filter));
        Assert.Contains("hidePairedRaw",JsonSerializer.Serialize(filter,options));
        string group=(await catalog.CreateCollection("only-camera")).Id;
        var all=(await catalog.ReadFirstPage(filter with{HidePairedRaw=false})).Items;
        await catalog.ChangeCollectionItems([group],[all.Single(i=>i.RelativePath=="a.b.ARW")],true);
        var collection=filter with{CollectionId=group,ObservedRootEpoch=null};
        Assert.Equal("a.b.ARW",Assert.Single((await catalog.ReadFirstPage(collection)).Items).RelativePath);
        await catalog.ChangeCollectionItems([group],[all.Single(i=>i.RelativePath=="A.B.JPG")],true);
        Assert.Equal("A.B.JPG",Assert.Single((await catalog.ReadFirstPage(collection)).Items).RelativePath);
        await catalog.Write(c=>{
            using var cmd=c.CreateCommand();
            cmd.CommandText="UPDATE Files SET entry_state='missing' WHERE name='A.B.JPG'";
            return cmd.ExecuteNonQuery();
        });
        Assert.Contains((await catalog.ReadFirstPage(filter)).Items,i=>i.RelativePath=="a.b.ARW");
    }
}
