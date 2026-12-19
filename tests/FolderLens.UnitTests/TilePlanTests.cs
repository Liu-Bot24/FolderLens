using FolderLens.Core;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class TilePlanTests
{
    [Fact]
    public void OnlyContiguousHolesAreGroupedAndScreenComesFirst()
    {
        var all=new TileRange(0,0,11,4);
        var view=new TileRange(1,1,10,3);
        var runs=ImageViewport.MissingRuns(all,view,(x,y)=>x==3||y==2,4).ToArray();
        Assert.Equal(new TileRun(1,1,2),runs[0]);
        Assert.Equal(new TileRun(4,1,4),runs[1]);
        Assert.Equal(new TileRun(8,1,3),runs[2]);
        var cells=runs.SelectMany(r=>Enumerable.Range(r.X,r.Columns).Select(x=>(x,r.Y))).ToList();
        Assert.Equal(44,cells.Count);
        Assert.Equal(cells.Count,cells.Distinct().Count());
        Assert.All(cells.Take(18),p=>Assert.True(view.Contains(p.x,p.Y)));
        Assert.All(cells.Skip(18),p=>Assert.False(view.Contains(p.x,p.Y)));
        Assert.DoesNotContain(cells,p=>p.x==3||p.Y==2);
        Assert.All(runs,r=>Assert.InRange(r.Columns,1,4));
        Assert.All(ImageViewport.MissingRuns(all,all,(_,_)=>false,1),r=>Assert.Equal(1,r.Columns));
        Assert.Empty(ImageViewport.MissingRuns(all,view,(_,_)=>true,4));
    }
    [Fact]
    public void MalformedOrCancelledRowIsNeverPresented()
    {
        var frame=new FolderLens.Contracts.PixelPayload(1025,1,4100,4100);
        Assert.Throws<InvalidDataException>(()=>TilePixels.Split(frame,new byte[4100],3,default));
        Assert.Throws<InvalidDataException>(()=>TilePixels.Split(frame,new byte[4099],2,default));
        Assert.Throws<OperationCanceledException>(()=>TilePixels.Split(frame,new byte[4100],2,new(true)));
    }
}
