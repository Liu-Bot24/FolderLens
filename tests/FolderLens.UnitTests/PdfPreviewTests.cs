using FolderLens.Contracts;
using FolderLens.Infrastructure;
using System.Buffers.Binary;
using FolderLens.App;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class PdfPreviewTests
{
    [Fact]
    public async Task PdfPagesUseBoundedOwnedOutputAndRejectChangedInput()
    {
        var root=new DirectoryInfo(AppContext.BaseDirectory);
        while(root is not null&&!File.Exists(Path.Combine(root.FullName,"FolderLens.slnx")))root=root.Parent;
        var exe=Path.Combine(root!.FullName,"src","FolderLens.Content.Worker","bin","Release","net10.0-windows10.0.26100.0","win-x64","FolderLens.Content.Worker.exe");
        var directory=Directory.CreateDirectory(Path.Combine(Path.GetTempPath(),"FolderLens-pdf",Guid.NewGuid().ToString("N")));
        var source=Path.Combine(directory.FullName,"two.PDF");
        await File.WriteAllBytesAsync(source,PreviewVerificationPdf.TwoPages());
        await using var worker=new WorkerClient(exe,Path.Combine(directory.FullName,"preview"));
        var observation=FileReadObservation.Read(source);
        var stamp=new SourceFileStamp(observation.Length,observation.ModifiedUtcTicks,observation.Signature);
        var context=new RequestContext("quick",1,1,1,1,1);
        foreach(int page in new[]{0,1})
        {
            var reply=await worker.PreviewPdf(source,context,new(page,800,800),stamp,default);
            var meta=reply.Message.Metadata!.Value;
            Assert.Equal(2,meta.GetProperty("pages").GetInt32());
            Assert.Equal(page,meta.GetProperty("pageIndex").GetInt32());
            byte[] image=await File.ReadAllBytesAsync(reply.AssetPath!);
            Assert.True(image.AsSpan(1,3).SequenceEqual("PNG"u8));
            Assert.Equal(page==0?800:400,BinaryPrimitives.ReadInt32BigEndian(image.AsSpan(16)));
            Assert.Equal(page==0?400:800,BinaryPrimitives.ReadInt32BigEndian(image.AsSpan(20)));
            await worker.ReleaseAsset(reply);
            Assert.False(File.Exists(reply.AssetPath));
        }
        await Assert.ThrowsAsync<InvalidDataException>(()=>worker.PreviewPdf(source,context,new(2,800,800),stamp,default));
        await Assert.ThrowsAsync<InvalidDataException>(()=>worker.PreviewPdf(source,context,new(1,int.MaxValue,800),stamp,default));
        Assert.Equal(PreviewVerificationPdf.TwoPages(),await File.ReadAllBytesAsync(source));
        await File.AppendAllTextAsync(source," ");
        await Assert.ThrowsAsync<IOException>(()=>worker.PreviewPdf(source,context,new(0,800,800),stamp,default));
    }
}
