using System.Text.Json;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Storage;
using Windows.Storage.FileProperties;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    // Only the browser choice survives a restart. Ignore CrossFolders in older JSON.
    private sealed record DirectoryPreference(bool Ordinary);
    private FolderBrowsing directoryMode=new();
    private bool updatingModeControls;
    private bool OrdinaryDirectory=>directoryMode.Ordinary&&activeCollectionId is null;
    private DirectoryPageSource? directoryPages;
    private long directoryRevision;
    private Task<BitmapImage?>? directoryIcon;
    private static int FolderCount(ListViewBase view)=>view.ItemsSource is DirectoryBrowserItems items?items.Folders.Count:0;
    private static DirectoryCard? SelectedDirectory(ListViewBase view)=>view.SelectedItem as DirectoryCard;
    private async Task RestoreDirectoryMode()
    {
        var preference=await settings!.Load<DirectoryPreference>("directory-view.json");
        directoryMode=new(Ordinary:preference?.Ordinary??false);
        UpdateBrowseDepthLabel();
    }
    private void DisplayMode(bool ordinary)
    {
        directoryMode=directoryMode with{Ordinary=ordinary};
        UpdateBrowseDepthLabel();
    }
    private async void ChooseDirectoryMode(object sender,RoutedEventArgs args)
    {
        try{await SwitchDirectoryMode(ReferenceEquals(sender,OrdinaryMode));}
        catch(OperationCanceledException){}
        catch(Exception ex){ShowError(ex);}
        finally{if(!closing)UpdateBrowseDepthLabel();}
    }
    private async Task SwitchDirectoryMode(bool ordinary)
    {
        if(closing||activeCollectionId is not null||ordinary==directoryMode.Ordinary)return;
        if(!controlsReady)return;
        if(browserRootReady&&rootId.Length>0)
        {
            if(!TryCurrentFilter(out var filter))return;
            var saved=CaptureView(filter) with{Ordinary=ordinary,SelectedDirectoryPath=null};
            await RestoreSavedView(saved,false);
        }
        else DisplayMode(ordinary);
        if(closing||directoryMode.Ordinary!=ordinary)return;
        externalImageSession=null;
        if(settings is not null)await settings.Save("directory-view.json",new DirectoryPreference(ordinary));
    }
    private void ToggleCrossDirectory(object sender,RoutedEventArgs args)
    {
        if(!updatingModeControls&&controlsReady&&sender is ToggleSwitch toggle)SetCrossDirectory(toggle.IsOn);
    }
    private void SetCrossDirectory(bool enabled)
    {
        if(directoryMode.CrossFolders==enabled)return;
        if(!enabled)directoryStep?.Cancel();
        directoryMode=directoryMode with{CrossFolders=enabled};
        UpdateBrowseDepthLabel();UpdateCommandAvailability();
    }
    private async Task<BitmapImage?> LoadDirectoryIcon()
    {
        // Obtain one generic system icon from our empty local scratch directory.
        // Never ask the shell to inspect a user's source directory for artwork.
        string path=Path.Combine(RuntimeDataDirectory,"temp","folder-icon");
        await Task.Run(()=>Directory.CreateDirectory(path),lifetime.Token);
        var folder=await StorageFolder.GetFolderFromPathAsync(path);
        using var icon=await folder.GetThumbnailAsync(Windows.Storage.FileProperties.ThumbnailMode.SingleItem,128,ThumbnailOptions.UseCurrentScale);
        if(icon is null||closing)return null;
        var image=new BitmapImage();
        await image.SetSourceAsync(icon);
        return image;
    }
    private async void DirectoryIconLoaded(object sender,RoutedEventArgs args)
    {
        if(sender is not Image image||image.Parent is not Grid grid||grid.Children[0] is not FontIcon fallback)return;
        try
        {
            var icon=await (directoryIcon??=LoadDirectoryIcon());
            if(!closing&&icon is not null){image.Source=icon;fallback.Visibility=Visibility.Collapsed;}
        }
        catch(Exception error){RecordWebView("DirectoryIcon "+error.GetType().Name);}
    }
    private void UpdateDirectorySummary(ResultHandle handle)
    {
        string summary=UserMessages.Results(handle.Count,handle.Pending,handle.Unresolvable,handle.IsPendingView);
        ResultSummary.Text=directoryPages is { Count:>0 } pages
            ?$"{pages.Count:N0} 个目录 · {summary}"
            :summary+(handle.Count==0?(scanTask is {IsCompleted:false}?" · 正在查找更多文件":" · 当前没有可显示的文件"):"");
    }
    private string DirectoryKey(string folder,FilterSpec filter)=>JsonSerializer.Serialize(
        new{folder,filter.ObservedRootEpoch,directoryRevision,filter.DirectoryScope,filter.ShowHidden,filter.Exclusions,filter.DirectoryRules});
    private async Task<DirectoryPageSource> ReadDirectoryRows(string folder,FilterSpec filter,double width,bool paths,CancellationToken cancellation)
    {
        string key=DirectoryKey(folder,filter);
        var listing=await directoryMode.Children(folder,filter with{Exclusions=ScanExclusions(filter,folder)},TreeListingDirectory,cancellation);
        if(listing is null)throw new OperationCanceledException();
        try
        {
            var first=await listing.ReadPage(0,cancellation);
            cancellation.ThrowIfCancellationRequested();
            return new(listing,key,width,paths,first);
        }
        catch{await listing.DisposeAsync();throw;}
    }
    private async Task PrepareDirectoryRows(FilterSpec filter,CancellationToken cancellation)
    {
        string? key=OrdinaryDirectory&&filter.CollectionId is null?DirectoryKey(root,filter):null;
        if(directoryPages?.Key==key)return;
        var next=key is null?null:await ReadDirectoryRows(root,filter,GridCardWidth,gridShowPaths,cancellation);
        var old=directoryPages;directoryPages=next;
        if(old is not null)await old.DisposeAsync();
    }
    private async Task ReleaseDirectoryPages()
    {
        var old=directoryPages;directoryPages=null;
        if(old is not null)await old.DisposeAsync();
    }
    private async void DemandDirectory(DirectoryCard row)
    {
        using var work=browserWork.Enter();
        if(work is null||row.Owner!=directoryPages)return;
        try{await row.Owner.Load(row);}
        catch(OperationCanceledException){}
        catch(Exception error){if(!closing&&row.Owner==directoryPages)ShowError(error);}
    }
    private async Task SelectDirectoryCard(DirectoryCard row)
    {
        if(row.Owner!=directoryPages||closing)return;
        AcceptBrowserInteraction();browserSelectionRequest++;
        ClearResultSelection();
        try
        {
            await row.Owner.Load(row);
            if(closing||row.Owner!=directoryPages||!ReferenceEquals(SelectedDirectory(ActiveBrowser),row))return;
            FileTitle.Text=row.Name;QualityLabel.Text="目录";UpdateViewerInformation();
        }
        catch(OperationCanceledException){}
        catch(Exception error){if(!closing&&row.Owner==directoryPages)ShowError(error);}
    }
    private async Task ActivateDirectoryAt(ListViewBase view,DependencyObject? source,DirectoryCard directory)
    {
        while(source is not null&&source!=view&&source is not Microsoft.UI.Xaml.Controls.Primitives.SelectorItem)
            source=Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(source);
        if(source is Microsoft.UI.Xaml.Controls.Primitives.SelectorItem container&&ReferenceEquals(view.ItemFromContainer(container),directory))
            await OpenDirectoryCard(directory);
    }
    private async Task OpenDirectoryCard(DirectoryCard row)
    {
        if(!OrdinaryDirectory||row.Owner!=directoryPages||closing||replacingRoot)return;
        using var work=browserWork.Enter();if(work is null)return;
        try
        {
            await row.Owner.Load(row);
            if(!closing&&row.Owner==directoryPages&&row.FullPath is {} path&&ReferenceEquals(SelectedDirectory(ActiveBrowser),row))
                await NavigateFolderPath(path);
        }
        catch(OperationCanceledException){}
        catch(Exception error){if(!closing)ShowError(error);}
    }
    private async Task RestoreDirectoryCard(string path,bool reveal)
    {
        if(!OrdinaryDirectory||directoryPages is not {} pages||closing)return;
        long version=browserInteractionVersion;
        var row=await pages.Find(path,queryStop.Token);
        if(row is null||closing||pages!=directoryPages||version!=browserInteractionVersion||ActiveBrowser.Items.IndexOf(row)<0)return;
        bool prior=syncingBrowserSelection;syncingBrowserSelection=true;
        try
        {
            ActiveBrowser.SelectedItem=row;
            if(reveal)ActiveBrowser.ScrollIntoView(row);
            ClearResultSelection();FileTitle.Text=row.Name;QualityLabel.Text="目录";
        }
        finally{syncingBrowserSelection=prior;}
    }
}
