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
            await BoundedProcess.Run(ffmpeg,["-nostdin","-v","error","-f","lavfi","-i","anullsrc=r=48000:cl=mono:d=0.4",output],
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
        var readme=all.Single(item=>item.RelativePath=="README");
        var original=await catalog.ReadFileProperties(rootId,readme.EntryId,readme.Version)
            ?? throw new InvalidOperationException("缺少探测前的 README 属性。");
        if(original.Kind!="other")throw new InvalidOperationException("全部文件不应提前探测未选中的无扩展名文件。");
        foreach(string name in new[]{"README","BINARY"})
        {
            int index=(int)all.Single(item=>item.RelativePath==name).Ordinal;
            bool adopted=await SelectBrowserOrdinal(results!,index,lifetime.Token);
            bool text=name=="README",reader=TextScroll.Visibility==Microsoft.UI.Xaml.Visibility.Visible;
            report[name]=new{adopted,selected=selected?.Name,kind=selected?.Kind,properties=selectedProperties?.Kind,
                ready=previewReadySelection==selection,reader,previewStage,previewFailure};
            if(!adopted||selected?.Name!=name||selected.Kind!=(text?"text":"other")||previewReadySelection!=selection||
                previewFailure is not null||reader!=text||text&&!TextContent.Text.Contains("第一行"))
                throw new InvalidOperationException("从全部文件打开时类型错误："+name+" / "+previewFailure);
        }
        var verified=await catalog.ReadFileProperties(rootId,readme.EntryId,readme.Version)
            ?? throw new InvalidOperationException("缺少探测后的 README 属性。");
        await VerifyLateClassification(readme,original,verified,report);
        ClearResultSelection();
        await Check("text",["LICENSE","README","caption.srt"]);
        await SelectBrowserOrdinal(results!,1,lifetime.Token);
        if(selected?.Kind!="text"||previewReadySelection!=selection||previewFailure is not null)
            throw new InvalidOperationException("无扩展名文档未进入阅读器。");
        report["status"]="PASS";
    }

    private static async Task VerifyLateClassification(SnapshotItem item,FileProperties before,FileProperties after,Dictionary<string,object> report)
    {
        // A visible page and its properties can have been read before the user
        // selects a file. Complete both after its verified kind is available.
        var page=new[]{item with{Ordinal=0}};
        var held=new TaskCompletionSource<IReadOnlyList<SnapshotItem>>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var view=new VirtualResults(1,(_,_)=>held.Task,(_,_)=>Task.FromResult<IReadOnlyList<SnapshotItem>>(page));
        var row=(FileRow)view[0]!;
        var pending=view.EnsureLoaded(row,CancellationToken.None);
        try
        {
            if(pending.IsCompleted)throw new InvalidOperationException("未挂起后台结果页。");
            await view.EnsureLoaded(row,CancellationToken.None,foreground:true);
            row.UpdateProperties(after);
            if(row.Kind!="text")throw new InvalidOperationException("前台未识别 README。");
        }
        finally{held.TrySetResult(page);}
        await pending.WaitAsync(TimeSpan.FromSeconds(5));
        bool latePage=row.Kind=="text"&&row.SourceSignature==after.SourceSignature&&row.KindVerified;
        row.UpdateProperties(after);
        row.UpdateProperties(before);
        bool lateProperties=row.Kind=="text"&&row.KindVerified&&!before.KindVerified&&after.KindVerified;
        row.Fill(page[0] with{Version=item.Version+1});
        bool newVersion=row.Kind=="other"&&!row.KindVerified;
        report["classificationLifetime"]=new{latePage,lateProperties,newVersion};
        if(!latePage||!lateProperties||!newVersion)throw new InvalidOperationException("迟到的列表或属性覆盖了已探测的文件类型，或新版本保留了旧类型。");
    }
}
