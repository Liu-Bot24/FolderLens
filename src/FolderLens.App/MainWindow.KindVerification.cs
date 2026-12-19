using FolderLens.Core;
using FolderLens.Infrastructure;
using System.Text;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private async Task VerifyContentKinds(string source,Dictionary<string,object> report)
    {
        string folder=Path.Combine(source,"mixed-kinds");
        Directory.CreateDirectory(folder);
        string ffmpeg=Path.Combine(AppContext.BaseDirectory,"native","ffmpeg","ffmpeg.exe");
        foreach(string extension in new[]{"mp4","mov","aiff","caf"})
        {
            string output=Path.Combine(folder,"sound."+extension);
            await BoundedProcess.Run(ffmpeg,["-nostdin","-v","error","-f","lavfi","-i","sine=frequency=315:duration=0.4",output],
                TimeSpan.FromSeconds(10),65536,lifetime.Token);
        }
        await BoundedProcess.Run(ffmpeg,["-nostdin","-v","error","-f","lavfi","-i","color=blue:s=64x48:d=0.3","-c:v","mpeg4",Path.Combine(folder,"scene.mp4")],
            TimeSpan.FromSeconds(10),65536,lifetime.Token);
        await File.WriteAllTextAsync(Path.Combine(folder,"README"),"第一行\nFolderLens");
        await File.WriteAllTextAsync(Path.Combine(folder,"LICENSE"),"纯文本 UTF-16",Encoding.Unicode);
        await File.WriteAllTextAsync(Path.Combine(folder,"caption.srt"),"1\n00:00:00,000 --> 00:00:01,000\n字幕\n");
        await File.WriteAllBytesAsync(Path.Combine(folder,"BINARY"),[0,1,2,3,4,5,0,1,2]);
        await File.WriteAllTextAsync(Path.Combine(folder,"HIDDEN"),"hidden words");
        File.SetAttributes(Path.Combine(folder,"HIDDEN"),FileAttributes.Hidden);
        await OpenRoot(folder);
        if(scanTask is not null)await scanTask;
        async Task Check(string category,string[] expected)
        {
            ApplySavedFilter(new FilterSpec{RootId=rootId,Kinds=FileCategories.Kinds(category)});
            await RefreshQuery();
            if(metadataTask is not null)await metadataTask.WaitAsync(TimeSpan.FromSeconds(30));
            if(queryBusy)await queryCompletion;
            var rows=await catalog!.ReadPage(resultHandle!.Id,0);
            string[] actual=rows.Select(item=>item.RelativePath).Order(StringComparer.Ordinal).ToArray();
            report[category]=actual;
            if(!actual.SequenceEqual(expected))throw new InvalidOperationException($"{category}: {string.Join(",",actual)}");
        }
        // Direct audio view: no video thumbnail or selection could have probed these files.
        await Check("audio",["sound.aiff","sound.caf","sound.mov","sound.mp4"]);
        await Check("video",["scene.mp4"]);
        await Check("all",["BINARY","LICENSE","README","caption.srt","scene.mp4","sound.aiff","sound.caf","sound.mov","sound.mp4"]);
        var all=await catalog!.ReadPage(resultHandle!.Id,0);
        foreach(string name in new[]{"README","BINARY"})
        {
            int index=(int)all.Single(item=>item.RelativePath==name).Ordinal;
            await SelectBrowserOrdinal(results!,index,lifetime.Token);
            if(selected?.Kind!=(name=="README"?"text":"other")||previewReadySelection!=selection||previewFailure is not null)
                throw new InvalidOperationException("从全部文件打开时类型错误："+name+" / "+previewFailure);
        }
        ClearResultSelection();
        await Check("text",["LICENSE","README","caption.srt"]);
        await SelectBrowserOrdinal(results!,1,lifetime.Token);
        if(selected?.Kind!="text"||previewReadySelection!=selection||previewFailure is not null)
            throw new InvalidOperationException("无扩展名文档未进入阅读器。");
        report["status"]="PASS";
    }
}
