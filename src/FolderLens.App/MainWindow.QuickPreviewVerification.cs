using FolderLens.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.System;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private async Task VerifyQuickPreview(string source,Dictionary<string,object> report)
    {
        string folder=Path.Combine(source,"peek");Directory.CreateDirectory(folder);
        byte[] image=await File.ReadAllBytesAsync(Path.Combine(source,"A","image-00.png"));
        for(int i=0;i<110;i++)await File.WriteAllBytesAsync(Path.Combine(folder,$"piece-{i:D3}.png"),image);
        await File.WriteAllTextAsync(Path.Combine(folder,"sample.txt"),"快速查看\n"+new string('文',24000));
        await File.WriteAllTextAsync(Path.Combine(folder,"note.md"),"# 示例\n\n<no script>");
        await File.WriteAllBytesAsync(Path.Combine(folder,"pages.pdf"),PreviewVerificationPdf.TwoPages());
        await File.WriteAllTextAsync(Path.Combine(folder,"broken.pdf"),"This is not a document");
        await OpenRoot(folder);await SettleFunctionalCollection();
        ApplySavedFilter(new FilterSpec{RootId=rootId,Kinds=[]});
        await RefreshQuery();await SettleFunctionalCollection();
        var cases=new List<object>();report["checks"]=cases;
        if(resultHandle is null||results is null)throw new InvalidOperationException("Missing browser");
        var all=await catalog!.ReadPage(resultHandle.Id,0);
        foreach(bool details in new[]{false,true})
        {
            ApplyAppearance(new(details?"glass":"soft"));Shell.RequestedTheme=details?ElementTheme.Dark:ElementTheme.Light;
            DetailsMode.IsChecked=details;ToggleView(DetailsMode,new());Shell.UpdateLayout();
            var list=ActiveBrowser;
            foreach(string name in new[]{"piece-083.png","sample.txt","note.md","pages.pdf","broken.pdf"})
            {
                int index=(int)all.Single(i=>i.RelativePath==name).Ordinal;
                await SelectBrowserOrdinal(results!,index,lifetime.Token);
                if(name.EndsWith(".png"))list.SelectRange(new ItemIndexRange(index,3));
                Shell.UpdateLayout();await Task.Delay(100);
                var ranges=SelectedOrdinals(list).ToArray();
                var before=CapturePublicationViewport(list);var owner=selected;long number=selection;
                if(QuickPreviewTarget(Search,0)!=null||QuickPreviewTarget(list,VirtualKeyModifiers.Control)!=null||
                    QuickPreviewTarget(list,VirtualKeyModifiers.Shift)!=null||QuickPreviewTarget(RootPath,0)!=null)
                    throw new InvalidOperationException("Quick preview took an editor or modified key.");
                var row=QuickPreviewTarget(list,0)??throw new InvalidOperationException("No target for the selection.");
                if(row.Name!=name)throw new InvalidOperationException("Unexpected selection target: "+row.Name);
                var shown=ShowQuickPreview(row);
                try
                {
                    await WaitUntil(()=>quickPreview?.Dialog.IsLoaded==true&&quickPreview.Loading.IsCompleted&&
                        (quickPreview.VisiblePage is not null||quickPreview.Failed),TimeSpan.FromSeconds(12));
                    var view=quickPreview!;
                    var page=view.VisiblePage;
                    if(name=="broken.pdf")
                    {
                        if(page is not null||!view.Failed)throw new InvalidOperationException("Malformed PDF exposed stale content.");
                    }
                    else if(name=="pages.pdf")
                    {
                        if(page?.Image is not BitmapImage first||page.Pages!=2||first.PixelWidth<=first.PixelHeight)
                            throw new InvalidOperationException("First PDF page unavailable.");
                        if(!view.HandleKey(VirtualKey.Right,0))throw new InvalidOperationException("No page key.");
                        await view.Loading;
                        if(view.Page!=1||view.VisiblePage?.Image is not BitmapImage next||next.PixelWidth>=next.PixelHeight)
                            throw new InvalidOperationException("Second PDF page unavailable.");
                        view.HandleKey(VirtualKey.PageUp,0);await view.Loading;
                        if(view.Page!=0)throw new InvalidOperationException("Cannot go back.");
                    }
                    else if(name=="sample.txt")
                    {
                        if(page?.Text?.StartsWith("快速查看")!=true||!page.Info.Contains("开头"))throw new InvalidOperationException("Missing bounded text preview.");
                    }
                    else if(name=="note.md")
                    {
                        if(page?.Text!="# 示例\n\n<no script>")throw new InvalidOperationException("Markdown was not shown as source text.");
                    }
                    else if(page?.Image is not BitmapImage{PixelWidth:64,PixelHeight:48})
                        throw new InvalidOperationException("Missing image.");
                    var content=(FrameworkElement)view.Dialog.Content;
                    if(content.ActualTheme!=Shell.ActualTheme)throw new InvalidOperationException("Quick dialog ignored the app theme.");
                    if(name=="pages.pdf"&&Environment.GetCommandLineArgs().Contains("--capture-quick-dialog"))
                    {
                        await Task.Delay(180);await SaveVerificationSurface(view.Dialog,$"quick-pdf-{details}");
                    }
                    if(content.ActualWidth<=0||content.ActualHeight<=0||content.ActualWidth>Shell.XamlRoot.Size.Width||
                        content.ActualHeight>Shell.XamlRoot.Size.Height)throw new InvalidOperationException("Invalid quick preview geometry.");
                    cases.Add(new{details,name,width=content.ActualWidth,height=content.ActualHeight,before,multi=ranges.Sum(r=>r.Count)});
                    if(!view.HandleKey(VirtualKey.Space,0,true)||view.HandleKey(VirtualKey.Space,VirtualKeyModifiers.Control))
                        throw new InvalidOperationException("Repeat or modifier guard failed.");
                    if(!view.HandleKey(details?VirtualKey.Space:VirtualKey.Escape,0))throw new InvalidOperationException("Close key ignored.");
                    await shown.WaitAsync(TimeSpan.FromSeconds(4));
                    if(quickPreview!=null||number!=selection||!ReferenceEquals(owner,selected)||!SelectedOrdinals(list).SequenceEqual(ranges)||
                        Math.Abs(before-CapturePublicationViewport(list))>1||immersive||fullScreen)
                        throw new InvalidOperationException("Closing quick preview changed the selection, viewport or viewer.");
                }
                finally
                {
                    if(quickPreview is {} current)current.Dialog.Hide();
                    await shown.WaitAsync(TimeSpan.FromSeconds(4));
                }
            }
        }
        // A stopped scan must not make its already published rows unpreviewable.
        scanStop.Cancel();
        var retry=ShowQuickPreview(selected!);
        try
        {
            await WaitUntil(()=>quickPreview?.Dialog.IsLoaded==true,TimeSpan.FromSeconds(4));
            quickPreview!.Dialog.Hide();
            await retry.WaitAsync(TimeSpan.FromSeconds(5));
            if(quickPreview is not null||quickPreviewOpening)throw new InvalidOperationException("Quick dialog did not release its request.");
        }
        finally{quickPreview?.Dialog.Hide();}
        report["mechanism"]="WinUI ContentDialog and native selected ranges. Dispatch through application key handlers without activating the desktop.";
        report["status"]="PASS";
    }
}
