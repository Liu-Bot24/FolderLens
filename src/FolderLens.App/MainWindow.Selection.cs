using FolderLens.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private bool syncingBrowserSelection;
    private long browserSelectionRequest;
    private ListViewBase ActiveBrowser=>DetailsMode.IsChecked==true?FilesList:FilesGrid;
    private void ClipBrowserViewport(object sender,SizeChangedEventArgs args)
    {
        if(sender is FrameworkElement element)element.Clip=new RectangleGeometry{Rect=new(0,0,args.NewSize.Width,args.NewSize.Height)};
    }
    private async Task<bool> SelectBrowserOrdinal(VirtualResults source,int index,CancellationToken cancellation,PendingFileOpen? fileOpen=null)
    {
        if(fileOpen is null){CancelIncomingPreparation();AcceptBrowserInteraction(changesViewport:true);}
        else if(!OwnsFileOpen(fileOpen))return false;
        long request=++browserSelectionRequest;
        if(fileOpen is not null&&verifyFileOpenPageBarrier is not null)await verifyFileOpenPageBarrier(cancellation);
        var row=(FileRow)source[index]!;await EnsureCurrentRowLoaded(row,cancellation,foreground:true);
        if(request!=browserSelectionRequest||closing||cancellation.IsCancellationRequested||results?.Contains(row)!=true||fileOpen is not null&&!OwnsFileOpen(fileOpen))return false;
        // The page read can outlive the input debounce. Reclaim positioning at
        // the actual navigation point, after its asynchronous boundary.
        BeginBrowserMovement();
        var view=ActiveBrowser;
        bool prior=syncingBrowserSelection;syncingBrowserSelection=true;
        try{RevealBrowserRow(row);view.SelectedItem=row;view.ScrollIntoView(row);}finally{syncingBrowserSelection=prior;}
        if(fileOpen is not null)pendingFileOpen=null;
        var preview=SelectPreview(row,fileOpen:fileOpen);long adopted=browserSelectionRequest;await preview;
        return adopted==browserSelectionRequest&&!closing&&!cancellation.IsCancellationRequested&&ReferenceEquals(selected,row);
    }
    private HashSet<FileRow> firstPageRows=[];
    private void AttachBrowserView(object? source)
    {
        ThumbnailMode.IsChecked=DetailsMode.IsChecked!=true;
        CancelMarquee();
        // A collapsed ListView still receives every notification and may build a
        // nonvirtual item cache. Only the displayed view owns a source subscription.
        bool prior=syncingBrowserSelection;syncingBrowserSelection=true;
        if(!ReferenceEquals(source,flatBrowserItems)&&source is not DirectoryBrowserItems)firstPageRows.Clear();
        try
        {
            if(source is VirtualRangeCollection<FileRow> files&&directoryPages is {Count:>0} folders&&OrdinaryDirectory)
                source=new DirectoryBrowserItems(folders,files);
            var view=ActiveBrowser;
            bool details=view==FilesList;
            if(source is DirectoryBrowserItems&&view.ItemTemplateSelector is null)
            {
                view.ItemsSource=null;view.ItemTemplate=null;
                view.ItemTemplateSelector=(DataTemplateSelector)Shell.Resources[details?"DetailsSelector":"TileSelector"];
            }
            else if(source is not DirectoryBrowserItems&&view.ItemTemplateSelector is not null)
            {
                view.ItemsSource=null;view.ItemTemplateSelector=null;
                view.ItemTemplate=(DataTemplate)Shell.Resources[details?"DetailRow":"Card"];
            }
            if(DetailsMode.IsChecked==true){FilesList.ItemsSource=source;FilesGrid.ItemsSource=null;}
            else{FilesGrid.ItemsSource=source;FilesList.ItemsSource=null;}
        }
        finally{syncingBrowserSelection=prior;}
    }
    private IReadOnlyList<OrdinalRange> SelectedOrdinals(ListViewBase view)
    {
        var ranges=view.SelectedRanges.Select(range=>new OrdinalRange(range.FirstIndex,range.Length));
        if(browserGroups is null)
        {
            int prefix=FolderCount(view);
            if(prefix==0)return OrdinalSelection.Normalize(ranges,view.Items.Count);
            var files=ranges.Where(r=>r.End>prefix)
                .Select(r=>new OrdinalRange(Math.Max(0,r.Start-prefix),r.End-Math.Max(prefix,r.Start)));
            return OrdinalSelection.Normalize(files,view.Items.Count-prefix);
        }
        var mapped=new List<OrdinalRange>();long offset=0;
        foreach(var group in browserGroups)
        {
            if(group.IsCollapsed)continue;
            foreach(var range in ranges)
            {
                long start=Math.Max(offset,range.Start),end=Math.Min(offset+group.Info.Count,range.Start+range.Count);
                if(end>start)mapped.Add(new(group.Info.Start+start-offset,end-start));
            }
            offset+=group.Info.Count;
        }
        return OrdinalSelection.Normalize(mapped,results?.Count??view.Items.Count);
    }
    private FileRow? SelectionPreview(ListViewBase view)
    {
        if(syncingBrowserSelection||view.SelectedIndex<0)return null;
        int index=view.SelectedIndex;var ranges=view.SelectedRanges;
        for(var node=FocusManager.GetFocusedElement(Shell.XamlRoot) as DependencyObject;node is not null;node=VisualTreeHelper.GetParent(node))
        {
            if(node is FrameworkElement{DataContext:FileRow focused}&&view.Items.IndexOf(focused) is var focusedIndex&&focusedIndex>=0&&ranges.Any(range=>focusedIndex>=range.FirstIndex&&focusedIndex<(long)range.FirstIndex+range.Length))
            {index=focusedIndex;break;}
            if(ReferenceEquals(node,view))break;
        }
        return index<view.Items.Count?view.Items[index] as FileRow:null;
    }
    private void ChooseBrowserView(object sender,RoutedEventArgs args)
    {
        bool details=ReferenceEquals(sender,DetailsMode);
        bool alreadyVisible=details?DetailsPane.Visibility==Visibility.Visible:FilesGrid.Visibility==Visibility.Visible;
        DetailsMode.IsChecked=details;ThumbnailMode.IsChecked=!details;
        // Clicking the selected option must not clear it or rebind the list.
        if(alreadyVisible)return;
        ToggleView(DetailsMode,args);
    }
    private void ToggleView(object sender,RoutedEventArgs args)
    {
        if(controlsReady&&!suppressFilters){CancelIncomingPreparation();AcceptBrowserInteraction(changesViewport:true);}
        bool details=DetailsMode.IsChecked==true;
        UpdatePathPresentationControl();
        if(controlsReady&&!suppressFilters&&ReferenceEquals(sender,DetailsMode))categoryDetailViews[Tag(Category)]=details;
        var previous=details?(ListViewBase)FilesGrid:FilesList;
        var next=details?(ListViewBase)FilesList:FilesGrid;
        var ranges=previous.SelectedRanges.ToArray();
        object? source=previous.ItemsSource??next.ItemsSource;
        if(browserGroups is not null&&groupedBrowserSource is not null&&ReferenceEquals(source,groupedBrowserSource.View))
        {
            // Native grouped adapters retain callbacks tied to the consuming
            // control. Transfer the group models, never the old notification
            // projection, to a different GridView/ListView consumer.
            bool prior=syncingBrowserSelection;syncingBrowserSelection=true;
            try
            {
                previous.ItemsSource=null;next.ItemsSource=null;
                groupedBrowserSource.Dispose();groupedBrowserSource=new(browserGroups);
                source=groupedBrowserSource.View;
            }
            finally{syncingBrowserSelection=prior;}
        }
        FilesGrid.Visibility=details?Visibility.Collapsed:Visibility.Visible;DetailsPane.Visibility=details?Visibility.Visible:Visibility.Collapsed;
        AttachBrowserView(source);
        if(results is null&&firstPageSequence.Length==0&&FolderCount(next)==0)return;
        syncingBrowserSelection=true;
        try
        {
            if(next.Items.Count>0)next.DeselectRange(new ItemIndexRange(0,(uint)next.Items.Count));
            foreach(var range in ranges)next.SelectRange(new ItemIndexRange(range.FirstIndex,range.Length));
            if(ranges.Length==0&&selected is not null)next.SelectedItem=selected;
        }
        finally{syncingBrowserSelection=false;}
        if(selected is not null)next.ScrollIntoView(selected);
    }
}
