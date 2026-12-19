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
        directoryMode=await settings!.Load<FolderBrowsing>("directory-view.json")??new();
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
        if(!closing&&settings is not null)await settings.Save("directory-view.json",directoryMode);
    }
    private async void ToggleCrossDirectory(object sender,RoutedEventArgs args)
    {
        if(!updatingModeControls&&controlsReady&&sender is ToggleSwitch toggle)await SetCrossDirectory(toggle.IsOn);
    }
    private async Task SetCrossDirectory(bool enabled)
    {
        if(directoryMode.CrossFolders==enabled)return;
        directoryMode=directoryMode with{CrossFolders=enabled};
        UpdateBrowseDepthLabel();
        try{if(settings is not null)await settings.Save("directory-view.json",directoryMode);}
        catch(Exception error){if(!closing)ShowError(error);}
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
    private async Task<bool> PrepareDirectoryRows(FilterSpec filter,CancellationToken cancellation)
    {
        bool include=OrdinaryDirectory&&filter.CollectionId is null;
        string? key=include?JsonSerializer.Serialize(new{root,epoch,directoryRevision,filter.DirectoryScope,filter.ShowHidden,filter.Exclusions,filter.DirectoryRules}):null;
        if(directoryPages?.Key==key)return false;
        DirectoryPageSource? next=null;
        if(key is not null)
        {
            var listing=await directoryMode.Children(root,filter with{Exclusions=ScanExclusions(filter)},TreeListingDirectory,cancellation);
            if(listing is null)throw new OperationCanceledException();
            try
            {
                var first=await listing.ReadPage(0,cancellation);
                cancellation.ThrowIfCancellationRequested();
                next=new(listing,key,GridCardWidth,gridShowPaths,first);
            }
            catch{await listing.DisposeAsync();throw;}
        }
        var old=directoryPages;directoryPages=next;
        if(old is not null)await old.DisposeAsync();
        return true;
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
