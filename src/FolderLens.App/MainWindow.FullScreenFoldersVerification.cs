using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Windowing;
using FolderLens.Infrastructure;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private Action<Exception>? verifySiblingFailure;
    private async Task VerifyFullScreenFolders(string source,byte[] png,Dictionary<string,object> report)
    {
        string top=Path.Combine(source,"sequence"),a=Path.Combine(top,"Set 2"),b=Path.Combine(top,"Set 10");
        foreach(var path in new[]{a,b,Path.Combine(top,"Set 3"),Path.Combine(top,"Set 4"),Path.Combine(a,"Nested")})Directory.CreateDirectory(path);
        foreach(string path in new[]{Path.Combine(a,"01.png"),Path.Combine(a,"03.png"),Path.Combine(a,"Nested","outside.png"),Path.Combine(b,"01.png"),Path.Combine(b,"03.png")})
            await File.WriteAllBytesAsync(path,png);
        foreach(string path in new[]{Path.Combine(a,"02.txt"),Path.Combine(a,"04.md"),Path.Combine(top,"Set 4","notes.txt"),Path.Combine(b,"00.md")})
            await File.WriteAllTextAsync(path,"document");
        verifySiblingFailure=error=>report["siblingError"]=error.ToString();
        var seen=new List<string>();report["sequence"]=seen;
        async Task Expect(string directory,string name)
        {
            await WaitUntil(()=>!queryBusy&&!previewLoading&&selected?.Item!=null&&previewReadySelection==selection,TimeSpan.FromSeconds(10));
            var actual=selected is null?"":SourcePath(selected);
            seen.Add(Path.GetRelativePath(top,actual));
            if(actual!=Path.Combine(directory,name)||root!=directory||!fullScreen||!immersive||
               AppWindow.Presenter.Kind!=AppWindowPresenterKind.FullScreen||!ReferenceEquals(selected,ActiveBrowser.SelectedItem)||fitBitmap is null)
                throw new InvalidOperationException("全屏跨目录结果错误："+string.Join(", ",seen)+" · "+Status.Text+" · "+QualityLabel.Text);
        }
        // Upgrade from a version that persisted the previous run's off switch.
        await settings!.Save("directory-view.json",new{Ordinary=false,CrossFolders=false});
        await RestoreDirectoryMode();
        if(OrdinaryDirectory||!directoryMode.CrossFolders)throw new InvalidOperationException("旧开关覆盖新启动的默认值。");
        await OpenRoot(b);await SettleFunctionalCollection();
        await OpenActivation(ActivationRequest.Parse([Path.Combine(a,"01.png")]));
        if(!OrdinaryDirectory||!directoryMode.CrossFolders)throw new InvalidOperationException("右键未使用普通浏览和跨目录。");
        await Expect(a,"01.png");
        await RunViewerAction(ViewerAction.Next);await Expect(a,"03.png");
        SetCrossDirectory(false);
        await RunViewerAction(ViewerAction.Right);await Expect(a,"03.png");
        await ReturnToBrowser();
        if(!OrdinaryDirectory||CrossDirectorySwitch.IsOn)throw new InvalidOperationException("退回列表丢失本次开关。");
        await OpenActivation(ActivationRequest.Parse([Path.Combine(a,"03.png")]));
        await Expect(a,"03.png");
        await ApplyViewerWheel(-120,new(100,100),0);await Expect(a,"03.png");
        if(directoryMode.CrossFolders||await settings.Load<string>("last-root.json")!=b)throw new InvalidOperationException("再次打开重置了开关。");
        SetCrossDirectory(true);
        await ApplyViewerWheel(-120,new(100,100),0);await Expect(b,"01.png");
        await RunViewerAction(ViewerAction.Previous);await Expect(a,"03.png");
        await RunViewerAction(ViewerAction.Right);await Expect(b,"01.png");
        await RunViewerAction(ViewerAction.Left);await Expect(a,"03.png");
        await RunViewerAction(ViewerAction.Next);await Expect(b,"01.png");
        await RunViewerAction(ViewerAction.Next);await Expect(b,"03.png");
        await RunViewerAction(ViewerAction.Next);await Expect(b,"03.png");
        BuildViewerContextMenu();
        if(!viewerContextMenu!.Items.OfType<ToggleMenuFlyoutItem>().Any(item=>item.Text=="全屏时跨目录浏览"&&item.IsChecked))
            throw new InvalidOperationException("查看器菜单缺少跨目录开关。");
        await ReturnToBrowser();
        if(root!=b||ActiveBrowser.SelectedItem!=selected||FolderCount(ActiveBrowser)!=0||resultHandle?.Count!=3)throw new InvalidOperationException("返回列表位置错误。");
        await ApplyViewerWheel(-120,new(100,100),0);
        if(root!=b)throw new InvalidOperationException("小窗误跨目录。");
        var prior=CaptureClosingView();
        if(prior?.Root!=b||prior.Ordinary!=false||await settings.Load<string>("last-root.json")!=b)
            throw new InvalidOperationException("外部查看覆盖了主窗口的穿透模式或目录。");
        report["sessionSwitch"]=true;
        await NavigateHistory(false);await SettleFunctionalCollection();
        if(root!=a||selected?.Name!="03.png"||FolderCount(ActiveBrowser)!=1)throw new InvalidOperationException("跨目录返回后未恢复原图。");
        var args=Environment.GetCommandLineArgs();int option=Array.IndexOf(args,"--verify-fullscreen-folders");
        if(option>=0&&option+1<args.Length&&File.Exists(args[option+1]))
        {
            string set=Path.Combine(source,"movies"),left=Path.Combine(set,"01"),right=Path.Combine(set,"02");
            Directory.CreateDirectory(left);Directory.CreateDirectory(right);
            await File.WriteAllBytesAsync(Path.Combine(left,"01.png"),png);
            await File.WriteAllTextAsync(Path.Combine(left,"02.md"),"document");
            await File.WriteAllTextAsync(Path.Combine(right,"01.txt"),"document");
            File.Copy(args[option+1],Path.Combine(right,"02.mp4"));
            await File.WriteAllBytesAsync(Path.Combine(right,"03.png"),png);
            await OpenActivation(ActivationRequest.Parse([Path.Combine(left,"01.png")]));
            await Expect(left,"01.png");
            // The active viewer has a complete immutable sequence, even when a watcher
            // starts rechecking that directory just before the next key arrives.
            var entered=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            verifyReconcileBarrier=async token=>{entered.TrySetResult();await release.Task.WaitAsync(token);};
            reconcilePending=true;
            var pending=Reconcile();
            try
            {
                await entered.Task.WaitAsync(TimeSpan.FromSeconds(8));
                report["beforeVideo"]=new{scanPending=scanTask is {IsCompleted:false},queryBusy,
                    fullScreen,FullScreenMedia,locked=BrowserSequenceLocked,canStep=HasMediaStep(1),directoryMode.CrossFolders};
                await RunViewerAction(ViewerAction.Next);
            }
            finally{verifyReconcileBarrier=null;release.TrySetResult();await pending;}
            await WaitUntil(()=>!previewLoading&&previewReadySelection==selection,TimeSpan.FromSeconds(6));
            if(!fullScreen||root!=right||selected?.Name!="02.mp4"||selected.Kind!="video"||previewFailure is not null)
                throw new InvalidOperationException("未跨到视频："+FileTitle.Text+" / "+QualityLabel.Text);
            await RunViewerAction(ViewerAction.Right);await Expect(right,"03.png");
            await RunViewerAction(ViewerAction.Previous);
            await WaitUntil(()=>!previewLoading&&previewReadySelection==selection,TimeSpan.FromSeconds(6));
            if(selected?.Name!="02.mp4")throw new InvalidOperationException("未回到视频。");
            await ApplyViewerWheel(120,new(100,100),0);await Expect(left,"01.png");
            await ReturnToBrowser();
            await RunViewerAction(ViewerAction.ToggleWindowViewer);
            await ApplyViewerWheel(-120,new(100,100),0);
            if(root!=left||fullScreen||!immersive)throw new InvalidOperationException("窗口预览误跨目录。");
            await ReturnToBrowser();
            await OpenActivation(ActivationRequest.Parse(["--open",Path.Combine(right,"01.txt")]));
            await EnterFullScreen();
            await RunViewerAction(ViewerAction.Previous);
            if(root!=right||selected?.Kind!="text")throw new InvalidOperationException("文本查看误跨目录。");
            await ReturnToBrowser();
            report["silentVideoAndText"]=true;
        }
        report["status"]="PASS";
    }
}
