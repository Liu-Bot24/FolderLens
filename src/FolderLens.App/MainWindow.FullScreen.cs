using System.Numerics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.System;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private bool fullScreen,wasMaximized,viewerPanelsVisible;
    private double browserOffset;
    private long browserEntryOrdinal;
    private string? browserAnchorPath;
    private string wheelBehavior="next";
    private int wheelRemainder;
    private Border? viewerTop,viewerBottom,viewerLeft,viewerRight;
    private TextBlock? viewerCaption,viewerInformation,viewerPosition;
    private ListView? viewerStrip;
    private ComboBox? viewerWheelSelector;
    private Button? viewerExternalPlayer;
    private ToggleButton? viewerLockToggle;
    private long viewerModeRevision;
    private readonly List<(Button Button,ViewerAction Action)> viewerActionButtons=[];
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? viewerIdleTimer;
    private readonly Windows.UI.ViewManagement.AccessibilitySettings accessibility=new();

    private void InitializeFullScreen()
    {
        viewerCaption=new TextBlock{FontSize=13,TextTrimming=TextTrimming.CharacterEllipsis,Margin=new Thickness(10,5,10,2)};
        viewerStrip=new ListView{Height=124,SelectionMode=ListViewSelectionMode.Single,IsItemClickEnabled=true,Padding=new Thickness(8,0,8,3)};
        viewerStrip.ItemsPanel=(ItemsPanelTemplate)XamlReader.Load("<ItemsPanelTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'><ItemsStackPanel Orientation='Horizontal'/></ItemsPanelTemplate>");
        viewerStrip.ItemTemplate=(DataTemplate)XamlReader.Load("<DataTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'><StackPanel Width='108' Spacing='3'><Image Source='{Binding Thumbnail}' Height='76' Stretch='Uniform'/><TextBlock Text='{Binding Name}' FontSize='10' TextTrimming='CharacterEllipsis'/></StackPanel></DataTemplate>");
        ScrollViewer.SetHorizontalScrollBarVisibility(viewerStrip,ScrollBarVisibility.Auto);ScrollViewer.SetVerticalScrollBarVisibility(viewerStrip,ScrollBarVisibility.Disabled);
        ScrollViewer.SetHorizontalScrollMode(viewerStrip,ScrollMode.Enabled);ScrollViewer.SetVerticalScrollMode(viewerStrip,ScrollMode.Disabled);
        viewerStrip.SelectionChanged+=SelectFile;viewerStrip.ContainerContentChanging+=ContainerChanged;
        var topContent=new StackPanel();topContent.Children.Add(viewerCaption);topContent.Children.Add(viewerStrip);viewerTop=ViewerPanel(topContent,HorizontalAlignment.Stretch,VerticalAlignment.Top);
        viewerPosition=new TextBlock{VerticalAlignment=VerticalAlignment.Center,MinWidth=100,FontSize=12};
        var controls=new StackPanel{Orientation=Orientation.Horizontal,Spacing=8,Padding=new Thickness(12,8,12,8)};
        AddViewerActionButton(controls,"◀ 上一张",ViewerAction.Previous);AddViewerActionButton(controls,"幻灯片",ViewerAction.Slideshow);AddViewerActionButton(controls,"下一张 ▶",ViewerAction.Next);viewerExternalPlayer=AddViewerButton(controls,"使用本地播放器打开",ExternalOpen);controls.Children.Add(viewerPosition);
        AddAnimationMirror(controls,AnimationButton,ToggleAnimation);AddAnimationMirror(controls,ReplayAnimationButton,ReplayAnimation);
        AddViewerActionButton(controls,"适应屏幕",ViewerAction.ToggleFit);AddViewerActionButton(controls,"100%",ViewerAction.Actual);AddViewerActionButton(controls,"适合宽度",ViewerAction.FitWidth);AddViewerActionButton(controls,"适合高度",ViewerAction.FitHeight);AddViewerActionButton(controls,"旋转",ViewerAction.Rotate);
        viewerWheelSelector=new ComboBox{MinWidth=148,SelectedIndex=-1};foreach(var option in new[]{("滚轮：切图 / 长图平移","next"),("滚轮：上下平移","pan"),("滚轮：缩放","zoom")})viewerWheelSelector.Items.Add(new ComboBoxItem{Content=option.Item1,Tag=option.Item2});viewerWheelSelector.SelectedIndex=0;
        viewerWheelSelector.SelectionChanged+=(_,_)=>{if(!viewerPreferencesLoading)SetViewerWheelBehavior(Tag(viewerWheelSelector));};controls.Children.Add(viewerWheelSelector);InitializePressZoomSelector(controls);AddViewerButton(controls,"返回列表 · Esc",ExitFullScreen);
        viewerBottom=ViewerPanel(new ScrollViewer{Content=controls,HorizontalScrollBarVisibility=ScrollBarVisibility.Auto,VerticalScrollBarVisibility=ScrollBarVisibility.Disabled},HorizontalAlignment.Stretch,VerticalAlignment.Bottom);
        viewerInformation=new TextBlock{TextWrapping=TextWrapping.Wrap,FontSize=13,Width=270,Margin=new Thickness(16)};viewerRight=ViewerPanel(new ScrollViewer{Content=viewerInformation,MaxHeight=720},HorizontalAlignment.Right,VerticalAlignment.Center);
        var commands=new StackPanel{Spacing=8,Padding=new Thickness(12),Width=170};viewerLockToggle=new ToggleButton{Content="锁定缩放比例",HorizontalAlignment=HorizontalAlignment.Stretch};viewerLockToggle.Click+=async(_,_)=>await RunViewerAction(ViewerAction.LockSizing);commands.Children.Add(viewerLockToggle);AddViewerButton(commands,FileCommandLabels.CopyPath,CopyPath);AddViewerButton(commands,FileCommandLabels.CopyFileReference,CopyFileReference);AddViewerButton(commands,FileCommandLabels.Reveal,Reveal);AddViewerButton(commands,FileCommandLabels.ExternalOpen,ExternalOpen);AddViewerActionButton(commands,"窗口查看 · F11",ViewerAction.ToggleFullScreen);AddViewerButton(commands,"返回列表",ExitFullScreen);viewerLeft=ViewerPanel(commands,HorizontalAlignment.Left,VerticalAlignment.Center);
        Shell.PointerMoved+=ViewerPointerMoved;
        InitializeViewerInput();
        InitializeGroupNotice();
        viewerIdleTimer=DispatcherQueue.CreateTimer();viewerIdleTimer.Interval=TimeSpan.FromMilliseconds(1600);viewerIdleTimer.IsRepeating=false;
        viewerIdleTimer.Tick+=(_,_)=>{if(fullScreen&&!viewerPanelsVisible)PreviewSurface.SetCursorHidden(true);};
        ApplyViewerOverlayAppearance();
    }
    private Border ViewerPanel(UIElement content,HorizontalAlignment horizontal,VerticalAlignment vertical)
    {
        var border=new Border{Child=content,Style=(Style)Shell.Resources["ViewerPanelStyle"],HorizontalAlignment=horizontal,VerticalAlignment=vertical,Visibility=Visibility.Collapsed};
        Grid.SetRow(border,0);Grid.SetRowSpan(border,5);Shell.Children.Add(border);return border;
    }
    private static Button AddViewerButton(Panel panel,string label,RoutedEventHandler action){var button=new Button{Content=label};ToolTipService.SetToolTip(button,label);button.Click+=action;panel.Children.Add(button);return button;}
    private static void AddAnimationMirror(Panel panel,Button source,RoutedEventHandler action)
    {
        var button=new Button();button.SetBinding(Button.ContentProperty,new Microsoft.UI.Xaml.Data.Binding{Source=source,Path=new PropertyPath("Content")});button.SetBinding(UIElement.VisibilityProperty,new Microsoft.UI.Xaml.Data.Binding{Source=source,Path=new PropertyPath("Visibility")});button.Click+=action;panel.Children.Add(button);
    }
    private void AddViewerActionButton(Panel panel,string label,ViewerAction action)
    {
        var button=new Button{Content=label};ToolTipService.SetToolTip(button,label);
        button.Click+=async(_,_)=>await RunViewerAction(action);panel.Children.Add(button);viewerActionButtons.Add((button,action));
    }
    private void ViewerPointerMoved(object sender,PointerRoutedEventArgs e)
    {
        if(!fullScreen)return;PreviewSurface.SetCursorHidden(false);viewerIdleTimer?.Stop();
        var (top,bottom,left,right)=ViewerPanelZones(e.GetCurrentPoint(Shell).Position);
        viewerTop!.Visibility=top?Visibility.Visible:Visibility.Collapsed;viewerBottom!.Visibility=bottom?Visibility.Visible:Visibility.Collapsed;viewerLeft!.Visibility=left?Visibility.Visible:Visibility.Collapsed;viewerRight!.Visibility=right?Visibility.Visible:Visibility.Collapsed;
        if(top&&!viewerPanelsVisible&&selected is not null&&viewerStrip is not null){viewerStrip.SelectedItem=selected;viewerStrip.ScrollIntoView(selected);}
        viewerPanelsVisible=top||bottom||left||right;if(!viewerPanelsVisible)viewerIdleTimer?.Start();
    }
    private (bool Top,bool Bottom,bool Left,bool Right) ViewerPanelZones(Point p)
    {
        // Floating appearances inset the panels; the inset counts as part of the panel.
        bool top=p.Y<=5||(viewerTop!.Visibility==Visibility.Visible&&p.Y<=viewerTop.ActualHeight+viewerTop.Margin.Top+6);
        bool bottom=p.Y>=Shell.ActualHeight-5||(viewerBottom!.Visibility==Visibility.Visible&&p.Y>=Shell.ActualHeight-viewerBottom.ActualHeight-viewerBottom.Margin.Bottom-6);
        bool left=p.X<=5||(viewerLeft!.Visibility==Visibility.Visible&&p.X<=viewerLeft.ActualWidth+viewerLeft.Margin.Left+6&&Math.Abs(p.Y-Shell.ActualHeight/2)<=viewerLeft.ActualHeight/2+6);
        bool right=p.X>=Shell.ActualWidth-5||(viewerRight!.Visibility==Visibility.Visible&&p.X>=Shell.ActualWidth-viewerRight.ActualWidth-viewerRight.Margin.Right-6&&Math.Abs(p.Y-Shell.ActualHeight/2)<=viewerRight.ActualHeight/2+6);
        return (top,bottom,left,right);
    }
    private void UpdateViewerLockToggle()
    {
        if(viewerLockToggle is null)return;viewerLockToggle.IsChecked=viewerSizing==ViewerSizing.Locked;
        viewerLockToggle.Visibility=selected?.Kind=="image"?Visibility.Visible:Visibility.Collapsed;
        viewerLockToggle.IsEnabled=selected?.Kind=="image"&&fitBitmap is not null&&!previewLoading;
    }
    private void UpdateViewerInformation()
    {
        UpdateCommandAvailability();
        UpdateGroupNotice();SyncPressZoomSelector();
        PreviewFilePath.Text=selected?.RelativePath??"";
        PreviewFilePath.Visibility=selected is null?Visibility.Collapsed:Visibility.Visible;
        CopyPreviewNameButton.IsEnabled=selected is not null;
        CopyPreviewPathButton.Visibility=PreviewFilePath.Visibility;
        bool video=selected?.Kind=="video",picture=selected?.Kind=="image";
        UpdateViewerLockToggle();
        PreviewReturn.Visibility=Visibility.Collapsed;
        WindowPreviewButton.Content=immersive||fullScreen?"返回列表":"窗口预览";
        ToolTipService.SetToolTip(WindowPreviewButton,immersive||fullScreen?"返回当前文件列表（Esc）":"在当前窗口内查看所选文件");
        UpdateNavigationButtons();
        bool document=selected?.Kind is "text" or "markdown";
        PreviewActions.Visibility=fullScreen||document?Visibility.Collapsed:Visibility.Visible;
        PreviewFit.Visibility=PreviewActual.Visibility=PreviewRotate.Visibility=picture?Visibility.Visible:Visibility.Collapsed;
        PreviewExternalPlayer.Visibility=video?Visibility.Visible:Visibility.Collapsed;
        VideoExternalOpen.Visibility=PreviewExternalPlayer.Visibility;
        UpdateVideoPlaybackUi();
        foreach(var item in viewerActionButtons)
        {
            item.Button.Visibility=IsImageViewerAction(item.Action)
                ?picture?Visibility.Visible:Visibility.Collapsed:Visibility.Visible;
            if(item.Action is ViewerAction.Previous or ViewerAction.Next)
            {
                string label=item.Action==ViewerAction.Previous?(picture?"◀ 上一张":"◀ 上一个文件"):(picture?"下一张 ▶":"下一个文件 ▶");
                item.Button.Content=label;ToolTipService.SetToolTip(item.Button,label);
            }
        }
        if(viewerExternalPlayer is not null)viewerExternalPlayer.Visibility=video?Visibility.Visible:Visibility.Collapsed;
        if(viewerWheelSelector is not null)viewerWheelSelector.Visibility=video?Visibility.Collapsed:Visibility.Visible;
        if(selected is null){if(viewerCaption is not null)viewerCaption.Text="未选择文件";if(viewerPosition is not null)viewerPosition.Text="";if(viewerInformation is not null)viewerInformation.Text="请选择当前结果中的文件。";return;}
        string position=resultHandle is {Count:>0} handle&&results?.Contains(selected)==true
            ?$"{selected.Ordinal+1:N0} / {handle.Count:N0}"
            :firstPageRows.Contains(selected)
                ?$"第 {selected.Ordinal+1:N0} 项 · 已加载 {firstPageSequence.Length:N0} 项，完整列表{(queryBusy?"整理中":"尚未就绪")}"
                :"完整列表尚未就绪";
        string groupCaption=selected.Item?.Group is {} group?$"    文件夹：{(group.RelativePath.Length==0?"本目录文件":group.RelativePath)}    {FileRow.FormatBytes(group.Bytes)}{(group.ScanState=="ready"?"":" · 部分统计")}":"";
        if(viewerCaption is not null)viewerCaption.Text=$"{position}    {selected.Name}    {selected.Detail}{groupCaption}";
        if(viewerPosition is not null)viewerPosition.Text=position;
        string help=video?"视频预览\n滚轮 / ← → / PageUp、PageDown：切换文件\n单击画面：播放 / 暂停\n外部播放：使用已配置的播放器\nEsc：返回列表\nF11：全屏 / 窗口查看"
            :$"滚轮：{(EffectiveViewerWheelBehavior()=="next"?"切换图片":EffectiveViewerWheelBehavior()=="pan"?"平移阅读":"缩放")}\n短击：100% / 适应屏幕\n按住：{(viewerPressZoom.UsesWholeImage(immersive||fullScreen)?"整图临时放大":"局部放大镜")} · {viewerPressZoom.Percent}%\n放大后拖动：平移\n双击 / Esc：返回列表\nF11：全屏 / 窗口查看\n锁定缩放：{(viewerSizing==ViewerSizing.Locked?"已开启":"已关闭")}";
        string exif=selected.Kind=="image"&&selectedProperties?.EntryId==selected.Item?.EntryId&&selectedProperties?.Version==selected.Item?.Version?FormatViewerExif(selectedProperties?.Details):"";
        if(viewerInformation is not null)SetViewerInformation(selected.Name,exif.Length>0?[selected.Detail,selected.RelativePath,QualityLabel.Text,exif,help]:[selected.Detail,selected.RelativePath,QualityLabel.Text,help]);
    }
    private void SetViewerInformation(string title,string[] sections)
    {
        object? muted=null;
        if(!GlassAppearanceActive||accessibility.HighContrast||Application.Current.Resources.MergedDictionaries[1].ThemeDictionaries.TryGetValue("Dark",out var dark)&&dark is ResourceDictionary darkColors&&!darkColors.TryGetValue("TextFillColorSecondaryBrush",out muted))
        {viewerInformation!.Text=title+"\n\n"+string.Join("\n\n",sections);return;}
        // Glass: same text, set as a title plus "label：value" rows with muted labels.
        var inlines=viewerInformation!.Inlines;inlines.Clear();
        inlines.Add(new Microsoft.UI.Xaml.Documents.Run{Text=title,FontSize=15,FontWeight=Microsoft.UI.Text.FontWeights.SemiBold});
        foreach(string section in sections)
        {
            inlines.Add(new Microsoft.UI.Xaml.Documents.LineBreak());
            foreach(string line in section.Split('\n'))
            {
                inlines.Add(new Microsoft.UI.Xaml.Documents.LineBreak());
                int colon=line.IndexOf('：');
                if(colon>0&&colon<line.Length-1)
                {
                    inlines.Add(new Microsoft.UI.Xaml.Documents.Run{Text=line[..(colon+1)],Foreground=muted as Microsoft.UI.Xaml.Media.Brush});
                    inlines.Add(new Microsoft.UI.Xaml.Documents.Run{Text=line[(colon+1)..]});
                }
                else inlines.Add(new Microsoft.UI.Xaml.Documents.Run{Text=line});
            }
        }
    }
    private void SetFullScreenChrome(bool enabled)
    {
        AppTitleBar.Visibility=MainMenu.Visibility=AddressToolbar.Visibility=Status.Visibility=enabled?Visibility.Collapsed:Visibility.Visible;
        PreviewHeader.Visibility=PreviewActions.Visibility=PreviewExtras.Visibility=enabled?Visibility.Collapsed:Visibility.Visible;
        if(enabled)
        {
            PreviewPane.Margin=PreviewPane.Padding=PreviewPane.BorderThickness=new Thickness(0);
            PreviewPane.CornerRadius=new CornerRadius(0);
        }
        else
        {
            // Restore the style's live ThemeResource values, not a snapshot that
            // would pin the previous appearance after a later theme switch.
            PreviewPane.ClearValue(FrameworkElement.MarginProperty);
            PreviewPane.ClearValue(Grid.PaddingProperty);
            PreviewPane.ClearValue(Grid.BorderThicknessProperty);
            PreviewPane.ClearValue(Grid.CornerRadiusProperty);
        }
        foreach(var panel in new[]{viewerTop,viewerBottom,viewerLeft,viewerRight})if(panel is not null)panel.Visibility=Visibility.Collapsed;
        PreviewSurface.SetCursorHidden(false);viewerPanelsVisible=false;
        if(enabled){UpdateViewerInformation();viewerIdleTimer?.Start();}else{viewerIdleTimer?.Stop();UpdateGroupNotice();}
    }
    private async Task EnterFullScreen()
    {
        if(fullScreen)return;long revision=++viewerModeRevision;
        if(SelectedDirectory(ActiveBrowser) is not null)return;
        if(selected is null&&results?.Count>0)ActiveBrowser.SelectedIndex=FolderCount(ActiveBrowser);
        if(selected is null)return;
        wasMaximized=directImage?.Maximized??(AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter p&&p.State==Microsoft.UI.Windowing.OverlappedPresenterState.Maximized);
        fullScreen=true;var entering=SetImmersive(true);SetFullScreenChrome(true);
        if(directImage is null){SetContentInTitleBar(false);AppWindow.SetPresenter(Microsoft.UI.Windowing.AppWindowPresenterKind.FullScreen);}
        FocusIfForeground(ImageCanvas,FocusState.Programmatic);
        await entering;if(revision!=viewerModeRevision||!fullScreen)return;ApplyViewerSizing();
        await RefreshFullScreenFit(revision);
    }
    private async Task RefreshFullScreenFit(long revision)
    {
        if(selected is null||previewLoading||zoom!=0)return;
        long current=selection,layout=previewLayoutRevision;var token=selectionStop.Token;
        try{await EnsureFitResolution(selected,current,token);}
        catch(OperationCanceledException){}catch(Exception ex){if(!closing&&current==selection&&revision==viewerModeRevision&&layout==previewLayoutRevision&&!token.IsCancellationRequested)ShowPreviewError(ex);}
    }
    private async void ExitFullScreen(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.ReturnBrowser);
    private async Task LeaveFullScreen(bool toBrowser=true)
    {
        directoryStep?.Cancel();++viewerModeRevision;ResetViewerGesture();slideShow=false;slideTimer?.Stop();fullScreen=false;SetFullScreenChrome(false);
        if(directImage is null)RestoreBrowserPresenter(wasMaximized);
        if(toBrowser)await SetImmersive(false);else{await SetImmersive(true);FocusIfForeground(ImageCanvas,FocusState.Programmatic);ApplyViewerSizing();}
    }
    private void RestoreBrowserPresenter(bool maximized)
    {
        AppWindow.SetPresenter(Microsoft.UI.Windowing.AppWindowPresenterKind.Default);SetContentInTitleBar(true);
        if(maximized)
        {
            if(WindowFocus.IsForeground(this)&&AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter p)p.Maximize();
            else maximizeOnActivation=true;
        }
    }
    private void CaptureBrowserPosition()
    {
        browserEntryOrdinal=selected?.Ordinal??-1;browserOffset=FindScrollViewer(DetailsMode.IsChecked==true?FilesList:FilesGrid)?.VerticalOffset??0;
        browserAnchorPath=VisibleBrowserPath();
    }
    private void RestoreBrowserPosition()
    {
        BeginBrowserMovement();
        var list=DetailsMode.IsChecked==true?(ListViewBase)FilesList:FilesGrid;list.UpdateLayout();
        if(selected is not null){RevealBrowserRow(selected);list.SelectedItem=selected;}
        if(selected is not null&&selected.Ordinal==browserEntryOrdinal)FindScrollViewer(list)?.ChangeView(null,browserOffset,null,true);
        else if(selected is not null)list.ScrollIntoView(selected);
        FocusIfForeground(list,FocusState.Programmatic);
    }
    private static ScrollViewer? FindScrollViewer(DependencyObject parent)
    {
        if(parent is ScrollViewer viewer)return viewer;
        for(int i=0;i<VisualTreeHelper.GetChildrenCount(parent);i++){var found=FindScrollViewer(VisualTreeHelper.GetChild(parent,i));if(found is not null)return found;}return null;
    }
    private async void FitWidth(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.FitWidth);
    private void ClampPan()
    {
        if(sourceWidth<=0||sourceHeight<=0||Shell.XamlRoot is null)return;
        double scale=EffectiveScale(),width=(rotation%2==0?sourceWidth:sourceHeight)*scale,height=(rotation%2==0?sourceHeight:sourceWidth)*scale;
        var screen=Vector2.TransformNormal(pan,Matrix3x2.CreateRotation(rotation*(float)Math.PI/2));
        screen.X=(float)Math.Clamp(screen.X,-Math.Max(0,(width-ImageCanvas.ActualWidth)/2),Math.Max(0,(width-ImageCanvas.ActualWidth)/2));
        screen.Y=(float)Math.Clamp(screen.Y,-Math.Max(0,(height-ImageCanvas.ActualHeight)/2),Math.Max(0,(height-ImageCanvas.ActualHeight)/2));
        pan=Vector2.TransformNormal(screen,Matrix3x2.CreateRotation(-rotation*(float)Math.PI/2));
    }
}
