using FolderLens.Core;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class MediaNavigationTests
{
    [Theory]
    [InlineData(0,1,3)]
    [InlineData(0,2,5)]
    [InlineData(0,20,5)]
    [InlineData(5,-1,3)]
    [InlineData(5,-2,0)]
    [InlineData(0,-1,0)]
    [InlineData(5,1,5)]
    public async Task WheelSequenceSkipsNonMediaAndPreservesFrozenOrder(int origin,int steps,int expected)
    {
        string[] kinds=["image","text","markdown","video","audio","image","other"];
        Assert.Equal(expected,PreviewSequence.Move(kinds,origin,steps));
        await using var catalog=new CatalogStore(Path.Combine(Path.GetTempPath(),"FolderLens-navigation",Guid.NewGuid().ToString("N")));
        await catalog.Initialize();await catalog.SeedBenchmark(kinds.Length);
        await catalog.Write(c=>{for(int i=0;i<kinds.Length;i++){using var cmd=c.CreateCommand();cmd.CommandText="UPDATE Files SET kind=$kind WHERE entry_id=$id";cmd.Parameters.AddWithValue("$kind",kinds[i]);cmd.Parameters.AddWithValue("$id",(i+1).ToString("D12"));cmd.ExecuteNonQuery();}return true;});
        var handle=await catalog.CreateSnapshot(new FilterSpec{RootId="benchmark",Kinds=[]},1,1);
        await catalog.Write(c=>{using var cmd=c.CreateCommand();cmd.CommandText="UPDATE Files SET kind='text'";return cmd.ExecuteNonQuery();});
        Assert.Equal(expected,await catalog.ReadMediaNavigationTarget(handle.Id,origin,steps));
        var sequence=Assert.IsType<MediaSequence>(handle.Navigation);
        Assert.Equal(expected,sequence.Move(origin,steps));
        Assert.Equal(5,sequence.NextImage(0,false));
        Assert.False(sequence.IsImage(3));
        Assert.Null(sequence.NextImage(5,false));
        Assert.Equal(0,sequence.NextImage(5,true));
    }
    [Fact] public void NoMediaNeighborKeepsCurrentImage()=>Assert.Equal(0,PreviewSequence.Move(["image","text","audio","other"],0,10));

    [Fact] public void PredictionsFollowDirectionBudgetAndVideoBoundaries()
    {
        static MediaSequence Make(params string[] kinds)
        {
            var builder=new MediaSequence.Builder();
            foreach(string kind in kinds)builder.Add(kind);
            return builder.Build()!;
        }
        var images=Make(Enumerable.Repeat("image",16).ToArray());
        int[] Plan(int direction,int capacity,bool viewing=true,bool continuous=true)=>
            PreviewSequence.Prefetch(6,16,images,direction,4000,2000,32_000_000L*capacity,viewing,continuous).ToArray();
        Assert.Equal([7,5,8,4,9,10,11],Plan(1,8));
        Assert.Equal([5,7,4,3],Plan(-1,6,true,false));
        Assert.Equal([7,5],Plan(1,6,false));
        Assert.Equal([5,7],Plan(-1,2));
        Assert.Equal([5],Plan(-1,1));
        Assert.Empty(Plan(1,0));
        var mixed=Make("image","text","image","other","image","video","image");
        Assert.Equal([4,0],PreviewSequence.Prefetch(2,7,mixed,1,800,600,128<<20,true,true));
        Assert.Empty(PreviewSequence.Prefetch(6,7,mixed,1,800,600,128<<20,true,true));
    }

    [Fact] public void PackedSequenceAgreesWithLinearWalkAtBitBoundariesAndAfterLargeJumps()
    {
        var random=new Random(20261220);
        foreach(int count in new[]{1,63,64,65,127,128,129,2049})
        {
            string[] choices=["image","video","audio","text","markdown","other"];
            var builder=new MediaSequence.Builder();
            string[] items=Enumerable.Range(0,count).Select(i=>i is >128 and <1800?"text":choices[random.Next(choices.Length)]).ToArray();
            foreach(string kind in items)builder.Add(kind);
            var seq=Assert.IsType<MediaSequence>(builder.Build());
            builder.Add("image");
            Assert.Equal(count,seq.Count);
            for(int i=0;i<count;i++)
            {
                Assert.Equal(items[i]=="image",seq.IsImage(i));
                foreach(int steps in new[]{int.MinValue,-65,-2,-1,0,1,2,64,int.MaxValue})
                    Assert.Equal(PreviewSequence.Move(items,i,steps),seq.Move(i,steps));
                int next=Array.IndexOf(items,"image",i+1),first=Array.IndexOf(items,"image");
                Assert.Equal(next<0?null:next,seq.NextImage(i,false));
                Assert.Equal(next<0?(first<0?null:first):next,seq.NextImage(i,true));
            }
        }
    }
}
