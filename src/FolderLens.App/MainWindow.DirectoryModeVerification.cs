using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;
using System.Runtime.InteropServices.WindowsRuntime;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private async Task VerifyDirectoryMode(string source,byte[] png,Dictionary<string,object> report)
    {
        string top=Path.Combine(source,"ordinary");
        foreach(string name in new[]{"Set 2","Set 10","Set 3","Set 4","Set 2/Empty","Set 2/Album","Set 2/Album/Nested"})
            Directory.CreateDirectory(Path.Combine(top,name));
        foreach(string name in new[]{"Set 2/01.png","Set 2/03.png","Set 2/Album/inside.png","Set 2/Album/Nested/deep.png","Set 10/01.png","Set 10/04.png"})
            await File.WriteAllBytesAsync(Path.Combine(top,name),png);
        foreach(string name in new[]{"Set 2/02.txt","Set 2/04.md","Set 4/notes.txt","Set 10/00.md"})
            await File.WriteAllTextAsync(Path.Combine(top,name),"fixture");
        string current=Path.Combine(top,"Set 2");
        await OpenRoot(current);await SettleFunctionalCollection();
        report["original"]=new{count=resultHandle?.Count,kind=Tag(Category),depth=browseDepth};
        if(BrowseDepthButton.Flyout is not Flyout mode)throw new InvalidOperationException("缺少普通浏览入口。");
        void Check(bool ok,string why)
        {
            if(!ok)throw new InvalidOperationException(why+" · "+ResultSummary.Text+" · "+Status.Text+" · "+FileTitle.Text+" · "+browserEmptyError);
        }
        async Task Settle()
        {
            await SettleFunctionalCollection();await WaitUntil(()=>!queryBusy&&!replacingRoot,TimeSpan.FromSeconds(8));
            ActiveBrowser.UpdateLayout();await Task.Delay(100);
        }
        var before=CurrentFilter();
        await SwitchDirectoryMode(true);await Settle();
        var after=CurrentFilter();
        Check(before.Kinds.SequenceEqual(after.Kinds)&&before.Extensions.SequenceEqual(after.Extensions)&&before.Sort==after.Sort&&before.Grouping==after.Grouping,"原始筛选发生变化");
        Check(OrdinaryDirectory&&directoryMode.CrossFolders&&resultHandle?.Count==2&&FolderCount(ActiveBrowser)==2&&ActiveBrowser.Items.Count==4,"目录和直属图片数量错误");
        Check(ActiveBrowser.Items[0] is DirectoryCard {Name:"Album"}&&ActiveBrowser.Items[1] is DirectoryCard {Name:"Empty"}&&ActiveBrowser.Items[2] is FileRow{Ordinal:0},"目录与文件序号错位");
        Check(ActiveBrowser.ContainerFromIndex(0) is not null&&ActiveBrowser.ContainerFromIndex(2) is not null,"目录或文件未生成控件");
        await CaptureDirectoryDemo("ordinary",Shell);
        mode.ShowAt(BrowseDepthButton);await Task.Delay(220);
        Check(OrdinaryMode.IsChecked==true&&ThroughMode.IsChecked!=true&&CrossDirectorySwitch.IsOn&&ThroughDepthRow.Visibility==Visibility.Collapsed,"模式开关状态错误");
        await CaptureDirectoryDemo("modes",mode.Content);
        mode.Hide();await Task.Delay(120);
        void SelectDirectory(int index)
        {
            var view=ActiveBrowser;var item=view.Items[index];
            var peer=FrameworkElementAutomationPeer.FromElement(view)??FrameworkElementAutomationPeer.CreatePeerForElement(view);
            ISelectionItemProvider provider=peer switch
            {
                GridViewAutomationPeer grid=>new GridViewItemDataAutomationPeer(item,grid),
                ListViewAutomationPeer list=>new ListViewItemDataAutomationPeer(item,list),
                _=>throw new InvalidOperationException("没有原生选择控件。")
            };
            provider.Select();
        }
        async Task ActivateDirectory(int index)
        {
            var view=ActiveBrowser;var item=(DirectoryCard)view.Items[index];
            view.ScrollIntoView(item);Shell.UpdateLayout();
            await WaitUntil(()=>view.ContainerFromIndex(index) is FrameworkElement,TimeSpan.FromSeconds(5));
            var control=(FrameworkElement)view.ContainerFromIndex(index);
            await ActivateDirectoryAt(view,Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(control,0),item);
            await Settle();
        }
        SelectDirectory(0);
        await Task.Delay(120);
        Check(selected is null&&FileTitle.Text=="Album"&&root==current&&SelectedOrdinals(ActiveBrowser).Count==0,"单击目录不应打开或指向文件");
        ChooseBrowserView(DetailsMode,new());await Settle();
        Check(ActiveBrowser.SelectedItem is DirectoryCard {Name:"Album"},"详情未保留目录选择");
        await CaptureDirectoryDemo("details",Shell);
        ActiveBrowser.SelectedIndex=2;
        await WaitUntil(()=>selected?.Ordinal==0&&!previewLoading,TimeSpan.FromSeconds(8));
        Check(selected?.Name=="01.png"&&SelectedOrdinals(ActiveBrowser).Single().Start==0&&fitBitmap is not null,"文件选择序号偏移");
        ActiveBrowser.SelectedIndex=0;
        await ActivateDirectory(0);
        Check(root==Path.Combine(current,"Album")&&FolderCount(ActiveBrowser)==1&&resultHandle?.Count==1,"没有进入指定目录");
        await NavigateHistory(false);await Settle();
        Check(root==current&&SelectedDirectory(ActiveBrowser)?.Name=="Album","后退未恢复原目录选中位置");
        await ActivateDirectory(0);
        await NavigateParent();await Settle();
        Check(root==current&&SelectedDirectory(ActiveBrowser)?.Name=="Album","上一级未恢复选中目录");
        ChooseBrowserView(ThumbnailMode,new());await Settle();SelectDirectory(1);await ActivateDirectory(1);
        Check(root==Path.Combine(current,"Empty")&&ActiveBrowser.Items.Count==0,"空目录未进入");
        await NavigateHistory(false);await Settle();
        ChooseBrowserView(ThumbnailMode,new());
        await SwitchDirectoryMode(false);await Settle();
        Check(!OrdinaryDirectory&&FolderCount(ActiveBrowser)==0&&resultHandle?.Count==4,"穿透浏览未恢复");
        await ApplyBrowseDepth(1);await Settle();
        Check(ActiveBrowser.Items.Count==2&&FolderCount(ActiveBrowser)==0,"一层不应显示目录");
        await SwitchDirectoryMode(true);await Settle();await SetCrossDirectory(false);
        Check(ActiveBrowser.Items.Count==4&&browseDepth==1&&!directoryMode.CrossFolders,"未保留穿透偏好");
        await SelectBrowserOrdinal(results!,1,lifetime.Token);
        await Task.Run(()=>Directory.CreateDirectory(Path.Combine(current,"New")));
        reconcilePending=true;await Reconcile(true);await Settle();
        Check(FolderCount(ActiveBrowser)==3&&selected?.Name=="03.png"&&ActiveBrowser.SelectedIndex==4&&SelectedOrdinals(ActiveBrowser).Single().Start==1,"更新目录后原有选择错位");
        await SwitchDirectoryMode(false);await Settle();
        Check(ActiveBrowser.Items.Count==2&&browseDepth==1&&resultHandle?.Count==2,"返回穿透层数错误");
        report["ordinaryMode"]=true;
        await SetCrossDirectory(true);
        report["status"]="PASS";
    }

    private async Task CaptureDirectoryDemo(string file,UIElement element)
    {
        await Task.Delay(180);
        var bitmap=new RenderTargetBitmap();await bitmap.RenderAsync(element);
        using var output=File.Create(Path.Combine(dataDirectory,file+".png"));
        using var stream=output.AsRandomAccessStream();
        var encoder=await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId,stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8,BitmapAlphaMode.Premultiplied,(uint)bitmap.PixelWidth,(uint)bitmap.PixelHeight,96,96,(await bitmap.GetPixelsAsync()).ToArray());
        await encoder.FlushAsync();
    }
}
