using System.Diagnostics;
using System.Numerics;
using System.Text.Json;
using FolderLens.Contracts;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.Storage.Pickers;
using Windows.System;
using Windows.Media.Core;
using Windows.Media.Playback;
using Microsoft.Web.WebView2.Core;

namespace FolderLens.App;

public sealed partial class MainWindow : Window
{
    internal SingleInstanceBroker? InstanceBroker {get;set;}
    internal string? InitialDataDirectory {get;set;}
    internal ActivationRequest InitialActivation {get;init;}=new(null,null);
    private readonly SemaphoreSlim rootChangeGate=new(1,1);
    private readonly WorkRetirement browserWork=new();
    private FilterSpec? scannedPolicy,lastAppliedFilter;
    private long rootChangeVersion;
    private bool replacingRoot;
    private CatalogStore? catalog;
    private WorkerClient? previewWorker,thumbnailWorker,secondThumbnailWorker,metadataWorker;
    private readonly Queue<WorkerClient> thumbnailPool=[];
    private ThumbnailCache? thumbnailCache;
    private string providerIdentity="";
    private Task? metadataTask;
    private VirtualResults? results;
    private ResultHandle? resultHandle;
    private CancellationTokenSource scanStop=new(),queryStop=new(),selectionStop=new(),lifetime=new();
    private Task? scanTask;
    private string root="",rootId="",dataDirectory="";
    private BrowsingSessionStorage? browsingStorage;
    private string RuntimeDataDirectory=>browsingStorage?.DirectoryPath??dataDirectory;
    private long epoch,generation,selection,queryRequest;
    private bool updatingBrowser;
    private FileRow? selected;
    private CanvasBitmap? fitBitmap;
    private readonly Dictionary<(int,int),CanvasBitmap> tiles=[];
    private const long TileBitmapLimit=256L*1024*1024;
    private readonly SemaphoreSlim tileGate=new(1,1);
    private bool tileReloadPending;
    private double sourceWidth,sourceHeight,zoom;
    private Vector2 pan;
    private int rotation;
    private long textStart,textNext;
    private bool closing,queryBusy;
    private readonly ScanPreviewRefresh scanPreviewRefresh=new();
    private bool rawPreviewOnly;
    private readonly HashSet<FileRow> visible=[];
    private MediaPlayer? audio;
    private MediaTools? media;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? animationTimer,audioTimer;
    private bool animationRunning,audioUpdating;
    private bool animationLoading;
    private TaskCompletionSource? animationIdle;
    private bool animationNeedsOpen=true;
    private int animationFrameIndex;
    private int animationNextFrame;
    private long animationCompletedLoops,animationRevision;
    private bool animationCompleted;
    private long animationDeadline;
    private CanvasBitmap? pendingAnimationBitmap;
    private JsonElement pendingAnimationData;
    private int imagePage,imagePageCount=1;
    private int? requestedImagePage;
    private WorkerClient? contentWorker,classificationWorker;
    private WebView2? markdown;
    private readonly Dictionary<string,byte[]> markdownImages=[];
    private string? textEncoding;
    private FilterSpec? advanced;
    private AtomicSettings? settings;
    private RootChangeMonitor? monitor;
    private bool reconcilePending;
    private readonly List<string> webviewEvents=[];
    private TaskCompletionSource<bool>? navigationComplete;
    private string markdownDocumentUrl="";
    private byte[] markdownDocument=[];
    private ulong markdownNavigationId;

    public MainWindow():this(new(null,null),null){}
    internal MainWindow(ActivationRequest activation,string? directory)
    {
        InitialActivation=activation;InitialDataDirectory=directory;
        StartStartupMeasurements();
        // An Explorer image starts without constructing the directory browser.
        if(directory is not null&&IsExplorerPicture(activation))
        {
            var screen=Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(AppWindow.Id,Microsoft.UI.Windowing.DisplayAreaFallback.Primary).OuterBounds;
            previewWorker=new(Path.Combine(AppContext.BaseDirectory,"workers","FolderLens.Media.Worker.exe"),Path.Combine(directory,"temp","direct-preview"));
            startupOrder=ExplorerSort.Read(activation.RequestedForeground,activation.File!);
            startupDecode=ReadDirectImage(activation.File!,screen.Width,screen.Height,false,lifetime.Token);
        }
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory,"Assets","FolderLens.ico"));
        AppWindow.Closing+=OnClosing;
        if(startupDecode is null)BuildBrowser();
    }
    private bool browserBuilt;
    private void BuildBrowser()
    {
        if(browserBuilt)return;
        if(Content is not null)Content=null;
        InitializeComponent();
        if(directImage is {} active)WindowHost.Children.Add(active.Surface);
        browserBuilt=true;
        InitializeWindowChrome();
        InitializeDesktop();
        ObserveThumbnailViewport(FilesGrid);ObserveThumbnailViewport(FilesList);
        InitializeBrowserEmptyState();
        if(initialFrame is null)Shell.Loaded+=async(_,_)=>await Initialize();
        animationTimer=DispatcherQueue.CreateTimer();animationTimer.IsRepeating=false;animationTimer.Tick+=async(_,_)=>await AdvanceAnimation(false);
        AppWindow.Changed+=(_,_)=>{if(!AppWindow.IsVisible||AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter {State:Microsoft.UI.Windowing.OverlappedPresenterState.Minimized})PauseAnimationForDetail();};
        InitializeAudio();
        InitializeVideoInteraction();
        InitializeMarquee();
        WorkerResources.Shared.MemoryPressure+=OnPrefetchMemoryPressure;
        StartupStage("constructWindow");
    }
    private TaskCompletionSource<bool> browserRuntimeReady=new(TaskCreationOptions.RunContinuationsAsynchronously);
    private long directoryEntryRequest;
    private async Task Initialize()
    {
        var startupImage=initialFrame;
        if(startupClock is not null)startupShellLoadedAt=startupClock.Elapsed.TotalMilliseconds;
        using var initialization=browserWork.Enter();if(initialization is null||closing)return;
        try
        {
            string[] args=Environment.GetCommandLineArgs();bool deployedVerification=args.Contains("--verify-refresh")&&args.Contains("--verify-deployed");dataDirectory=InitialDataDirectory??await AppPaths.DataDirectory(args);
            string worker=Path.Combine(AppContext.BaseDirectory,"workers","FolderLens.Media.Worker.exe");
            if(!deployedVerification&&!File.Exists(worker))
            {
                var current=new DirectoryInfo(AppContext.BaseDirectory);
                while(current is not null && !File.Exists(Path.Combine(current.FullName,"FolderLens.slnx")))current=current.Parent;
                if(current is not null)worker=Path.Combine(current.FullName,"src","FolderLens.Media.Worker","bin","Release","net10.0-windows10.0.26100.0","win-x64","FolderLens.Media.Worker.exe");
            }
            verificationComponents["media"]=Path.GetRelativePath(AppContext.BaseDirectory,worker);
            await InitializeNavigationTree();
            StartupStage("navigation");
            if(args.Contains("--verify-refresh")&&args.Contains("--verify-navigation-roots"))VerifyInitialNavigation();
            browsingStorage=await BrowsingSessionStorage.Open(dataDirectory,lifetime.Token);
            catalog=browsingStorage.Catalog;
            if(closing)return;
            StartupStage("catalog");
            settings=new AtomicSettings(Path.Combine(dataDirectory,"config"));InitializeScanDiagnostics();
            await RestoreAppearance();
            await RefreshCollectionsTree();
            await RestoreDesktop();
            await RestoreDirectoryMode();
            StartupStage("desktopAndCollections");
            quickPictureWorker=new(worker,Path.Combine(RuntimeDataDirectory,"temp","quick-image"),WorkerPriority.Visible);
            previewWorker??=new(worker,Path.Combine(RuntimeDataDirectory,"temp","preview"));thumbnailWorker=new(worker,Path.Combine(RuntimeDataDirectory,"temp","thumbnails"),WorkerPriority.Visible);metadataWorker=new(worker,Path.Combine(RuntimeDataDirectory,"temp","metadata"),WorkerPriority.Metadata);prefetchWorker??=new(worker,Path.Combine(RuntimeDataDirectory,"temp","prefetch"),WorkerPriority.Prefetch);
            secondThumbnailWorker=new(worker,Path.Combine(RuntimeDataDirectory,"temp","thumbnails-2"),WorkerPriority.Visible);
            thumbnailPool.Enqueue(thumbnailWorker);thumbnailPool.Enqueue(secondThumbnailWorker);
            for(int i=2;i<WorkerResources.Shared.ThumbnailConcurrency;i++)
            {
                var extra=new WorkerClient(worker,Path.Combine(RuntimeDataDirectory,"temp","thumbnails-"+(i+1)),WorkerPriority.Visible);
                extraThumbnailWorkers.Add(extra);thumbnailPool.Enqueue(extra);
            }
            // The decoder identity is read in parallel with opening the thumbnail cache.
            thumbnailWorker.ProviderIdentityCachePath=Path.Combine(dataDirectory,"cache","provider-identity.json");
            var identity=thumbnailWorker.GetProviderIdentity(lifetime.Token);
            thumbnailCache=new(Path.Combine(dataDirectory,"cache","thumbnails"));
            try{await thumbnailCache.Initialize(lifetime.Token);}
            catch{_=identity.ContinueWith(task=>_=task.Exception,TaskScheduler.Default);throw;}
            StartupStage("workersAndCache");
            providerIdentity=await identity;
            StartupStage("providerIdentity");
            capabilityTask=ReadRuntimeCapabilities();
            string contentExecutable=Path.Combine(AppContext.BaseDirectory,"content-worker","FolderLens.Content.Worker.exe");var contentRoot=new DirectoryInfo(AppContext.BaseDirectory);while(contentRoot is not null&&!File.Exists(Path.Combine(contentRoot.FullName,"FolderLens.slnx")))contentRoot=contentRoot.Parent;if(!deployedVerification&&!File.Exists(contentExecutable)&&contentRoot is not null)contentExecutable=Path.Combine(contentRoot.FullName,"src","FolderLens.Content.Worker","bin","Release","net10.0-windows10.0.26100.0","win-x64","FolderLens.Content.Worker.exe");contentWorker=new(contentExecutable,Path.Combine(RuntimeDataDirectory,"temp","markdown"));textThumbnailWorker=new(contentExecutable,Path.Combine(RuntimeDataDirectory,"temp","text-thumbnails"),WorkerPriority.Visible);
            quickDocumentWorker=new(contentExecutable,Path.Combine(RuntimeDataDirectory,"temp","quick-document"),WorkerPriority.Visible);
            classificationWorker=new(contentExecutable,Path.Combine(RuntimeDataDirectory,"temp","classification"),WorkerPriority.Metadata);
            verificationComponents["content"]=Path.GetRelativePath(AppContext.BaseDirectory,contentExecutable);
            verificationComponents["scan"]=Path.GetRelativePath(AppContext.BaseDirectory,ScanWorkerClient.FindExecutable()??Path.Combine(AppContext.BaseDirectory,"scan-worker","FolderLens.Scan.Worker.exe"));
            string native=Path.Combine(AppContext.BaseDirectory,"native","ffmpeg");var project=new DirectoryInfo(AppContext.BaseDirectory);while(project is not null&&!File.Exists(Path.Combine(project.FullName,"FolderLens.slnx")))project=project.Parent;if(!deployedVerification&&!Directory.Exists(native)&&project is not null)native=Path.Combine(project.FullName,"native","ffmpeg");media=new(Path.Combine(native,"ffprobe.exe"),Path.Combine(native,"ffmpeg.exe"));
            verificationComponents["ffprobe"]=Path.GetRelativePath(AppContext.BaseDirectory,Path.Combine(native,"ffprobe.exe"));
            browserRuntimeReady.TrySetResult(true);
            if(InstanceBroker is not null)_=ReceiveActivations();
            StartupStage("runtimeSetup");
            if(args.Contains("--verify-refresh")){initialization.Dispose();await VerifyRefresh();return;}
            // An address/tree request made during initialization owns startup.
            // Restoring the last session must not replace that newer user intent.
            if(directoryEntryRequest>0||pendingFileOpen is not null)return;
            if(InitialActivation.File is not null||InitialActivation.Root is not null)await OpenActivation(InitialActivation,startupImage);
            else
            {
                var session=await settings.Load<SavedView>("last-session.json");
                if(directoryEntryRequest>0||pendingFileOpen is not null||closing)return;
                if(session is not null)await RestoreSavedView(session with{SelectedPath=null,ScrollAnchorPath=null,ScrollOffset=0,Preview=null});
                else
                {
                    var last=await settings.Load<string>("last-root.json");
                    if(directoryEntryRequest==0&&pendingFileOpen is null&&!closing&&last is not null)await OpenRoot(last);
                }
            }
        }
        catch(Exception ex)
        {
            browserRuntimeReady.TrySetResult(false);
            if(Environment.GetCommandLineArgs().Contains("--verify-refresh"))
            {
                initialization.Dispose();
                await FailVerificationInitialization(ex);
            }
            else ShowBrowserError(ex);
        }
        finally{if(startupImage is not null)FinishDirectImage(startupImage);}
    }
    private static string Tag(ComboBox box)=>((ComboBoxItem)box.SelectedItem).Tag.ToString()!;
    private FilterSpec CurrentFilter(bool navigationDraft=false)
    {
        var ranges=BasicFilterRanges.MergeExactDimensions(advanced?.Ranges,MinSize.Value,MaxSize.Value,MinWidth.Text,MinHeight.Text);
        string category=Tag(Category);
        var filter=(advanced??new FilterSpec()) with{RootId=rootId,ObservedRootEpoch=activeCollectionId is null?epoch:null,CollectionId=activeCollectionId,IncludeCollections=includedCollectionIds.ToArray(),ExcludeCollections=excludedCollectionIds.ToArray(),Kinds=FileCategories.Kinds(category),Extensions=FileCategories.Extensions(category),IncludePending=PendingView.IsChecked==true,Recursive=true,MaxFolderLevels=activeCollectionId is null?browseDepth:null,Raw=Tag(RawMode),HidePairedRaw=HidePairedRaw.IsChecked==true,Animation=Tag(AnimationMode),ShowHidden=ShowHidden.IsChecked==true,NamePathQuery=Search.Text,SearchScope="name",Formats=savedContentFormats.ToArray(),FileExtensions=selectedFileExtensions.ToArray(),Ranges=ranges,Grouping=folderGrouping,Sort=new(Tag(SortField),sortDescending?"desc":"asc")};
        if(activeCollectionId is not null)filter=filter with{SchemaVersion=2};
        // First navigation has no catalog root yet. Validate every control in a
        // temporary scope, but return the unbound draft; OpenRoot must bind the
        // accepted identity before assigning it as a submitted query.
        if(navigationDraft&&filter.RootId.Length==0)(filter with{RootId="navigation-draft"}).Validate();else filter.Validate();
        return filter;
    }
    private bool TryCurrentFilter(out FilterSpec filter)
    {
        bool valid=TryCurrentFilter(out filter,out var error);if(!valid)ShowError(error!);return valid;
    }
    private bool TryCurrentFilter(out FilterSpec filter,out Exception? failure,bool navigationDraft=false)
    {
        try{filter=CurrentFilter(navigationDraft);failure=null;return true;}
        catch(Exception error) when(error is ArgumentException or OverflowException or FormatException)
        {
            filter=null!;failure=error;return false;
        }
    }
    private async void PickRoot(object sender,RoutedEventArgs e)
    {
        try{var picker=new FolderPicker();picker.FileTypeFilter.Add("*");WinRT.Interop.InitializeWithWindow.Initialize(picker,WinRT.Interop.WindowNative.GetWindowHandle(this));var folder=await picker.PickSingleFolderAsync();if(folder is not null){RootPath.Text=folder.Path;await OpenRoot(folder.Path);}}
        catch(Exception ex){ShowError(ex);}
    }
    private async void RootPathKeyDown(object sender,KeyRoutedEventArgs e)
    {
        if(e.Key!=VirtualKey.Enter)return;e.Handled=true;
        try{await NavigateFolderPath(RootPath.Text);}
        catch(OperationCanceledException){}catch(Exception error){ShowError(error);}
    }
    private async void RefreshRoot(object sender,RoutedEventArgs e)
    {
        await RefreshCurrentRoot();
    }
    private async Task RefreshCurrentRoot()
    {
        try
        {
            await OpenRoot(activeCollectionId is {} collection?"collection:"+collection:root,true,recordHistory:false,preserveDirectoryScope:true);
        }
        catch(OperationCanceledException){}
        catch(Exception error){ShowError(error);}
    }
    private long scanCancelRevision;
    private void CancelScan(object sender,RoutedEventArgs e)
    {
        CancelPendingFileOpen();
        scanCancelRevision++;activeBackgroundScan?.Cancel();scanStop.Cancel();Status.Text="正在停止扫描…";
        if(browserRootReady&&!replacingRoot)_=PublishStoppedScan(scanTask,scanStop,rootChangeVersion,directoryNavigationRequest,scanCancelRevision);
    }
    private async Task PublishStoppedScan(Task? task,CancellationTokenSource stopped,long version,long navigation,long revision)
    {
        using var operation=browserWork.Enter();if(operation is null)return;
        try
        {
            await StoppedScanPublication.Run(task,lifetime.Token,
                ()=>!closing&&!replacingRoot&&browserRootReady&&!BrowserSequenceLocked&&version==rootChangeVersion&&navigation==directoryNavigationRequest&&revision==scanCancelRevision&&ReferenceEquals(stopped,scanStop),
                ()=>RefreshQuery(preserveViewport:true));
        }
        catch(OperationCanceledException){}
        catch(Exception error){if(version==rootChangeVersion&&!closing)ShowScanError(error);}
    }
    private async Task OpenRoot(string path,bool forceRefresh=false,bool recordHistory=true,SavedView? previousView=null,bool preserveDirectoryScope=false,SavedView? restoredView=null,Action? onAccepted=null,Func<bool>? canAccept=null,PendingFileOpen? fileOpen=null,PreparedDirectory? sibling=null)
    {
        if(!ReferenceEquals(pendingFileOpen,fileOpen))CancelPendingFileOpen();
        using var operation=browserWork.Enter();if(operation is null||closing)return;
        long entryRequest=++directoryEntryRequest;
        try{if(!await browserRuntimeReady.Task.WaitAsync(lifetime.Token))return;}
        catch(OperationCanceledException) when(lifetime.IsCancellationRequested){return;}
        if(closing||catalog is null||entryRequest!=directoryEntryRequest)return;
        // Validate the draft before retiring work or recording navigation history.
        FilterSpec requestedFilter;
        if(sibling is not null)requestedFilter=sibling.Filter;
        else if(restoredView is not null){requestedFilter=restoredView.Filter;requestedFilter.Validate();}
        else if(!TryCurrentFilter(out requestedFilter,out var draftError,navigationDraft:true)){ShowError(draftError!);return;}
        long navigation=++directoryNavigationRequest;
        bool OwnsAdmission()=>!closing&&navigation==directoryNavigationRequest&&(canAccept?.Invoke()??true);
        CancelIncomingPreparation();
        CancelPendingSearch();
        SavedView? acceptedView=null;
        var requestedAdvanced=restoredView?.Filter??advanced;
        try
        {
        acceptedView=previousView??CaptureAcceptedView();
        if(!forceRefresh&&!preserveDirectoryScope&&!path.StartsWith("collection:",StringComparison.Ordinal))
        {
            path=PathRules.ValidateSource(path);
            if(await TryBrowseCurrentRoot(path,navigation,requestedFilter))return;
            if(!OwnsAdmission())return;
        }
        // Refuse a scan that cannot start before cancelling the current view or
        // clearing its rows. Existing scope queries remain available at the limit.
        if(!path.StartsWith("collection:",StringComparison.Ordinal))
        {
            if(verifyRootPreflightBarrier is not null)await verifyRootPreflightBarrier(lifetime.Token);
            await catalog.EnsureBrowsingBudget(lifetime.Token);
        }
        if(!OwnsAdmission())return;
        }
        catch(OperationCanceledException){return;}
        catch(Exception error){if(OwnsAdmission())ShowScanError(error);return;}
        long requested=++rootChangeVersion;
        if(!preserveDirectoryScope||pendingViewRestore?.RootVersion!=requested)
        {
            pendingViewRestore=null;pendingPreviewRestore=null;
        }
        // The capacity window belongs to the previous browse root. Closing it
        // cancels its independent traversal before the new root starts scanning.
        if(capacityWindow is {IsClosing:false} oldCapacity)oldCapacity.Close();
        RetireShellRefreshView();
        // Each producer owns its cancellation source. Signal them all before
        // waiting for any decoder or previous navigation to finish retiring.
        foreach(var scan in backgroundScans.ToArray())scan.Cancel();
        scanStop.Cancel();queryStop.Cancel();selectionStop.Cancel();
        physicalTreeStop.Cancel();treeRefreshPending=false;
        bool acquired=false,accepted=false;
        try
        {
            bool collectionScope=path.StartsWith("collection:",StringComparison.Ordinal)&&Guid.TryParseExact(path[11..],"N",out _);
            if(!collectionScope)path=PathRules.ValidateSource(path);
            // Keep the accepted rows, snapshot and root until admission succeeds.
            // Another scan can exhaust the budget during the identity probe.
            replacingRoot=true;
            await rootChangeGate.WaitAsync(lifetime.Token);acquired=true;if(requested!=rootChangeVersion||!OwnsAdmission())return;
            if(sibling is null)await ReturnToBrowser();
            if(requested!=rootChangeVersion||!OwnsAdmission())return;
            bool ownedScan=backgroundScans.Any(s=>ReferenceEquals(s.Completion,scanTask));
            await RootTaskRetirement.Wait(ownedScan?null:scanTask,metadataTask,scanStop.Token,lifetime.Token,RecordRetiredRootFailure);scanTask=null;metadataTask=null;
            await StopScansForNavigation();
            if(requested!=rootChangeVersion||!OwnsAdmission())return;
            scanStop.Dispose();scanStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            if(collectionScope)
            {
                root=path;rootId=path;epoch=requested;activeBackgroundScan=null;
            }
            else
            {
                if(verifyRootAdmissionBarrier is not null)await verifyRootAdmissionBarrier(scanStop.Token);
                var opened=sibling?.Root??await new RootIdentityResolver(catalog,verifyScanWorkerExecutable??ScanWorkerClient.FindExecutable(ScanWorkerDirectory)).Open(path,scanStop.Token);
                if(requested!=rootChangeVersion||!OwnsAdmission())return;root=path;rootId=opened.RootId;epoch=opened.Epoch;activeBackgroundScan=null;
            }
            accepted=true;
            if(fileOpen?.ShowImageViewer==true)externalImageSession??=new(acceptedView);
            explorerOrder=fileOpen?.FirstFrame?.Order;
            if(restoredView is not null)
            {
                if(!collectionScope&&restoredView.Ordinary is {} mode)directoryMode=directoryMode with{Ordinary=mode};
                ApplySavedFilter(restoredView.Filter);DetailsMode.IsChecked=restoredView.Details;UpdatePathPresentationControl();
            }
            monitor?.Dispose();monitor=null;
            scanProgress.Clear();
            if(recordHistory&&acceptedView is not null&&!string.Equals(acceptedView.Root,path,StringComparison.Ordinal))navigationHistory.VisitFrom(previousView??acceptedView);
            advanced=requestedAdvanced;
            if(!preserveDirectoryScope&&acceptedView?.Root!=path&&advanced is not null)advanced=advanced with{DirectoryScope="",ScopeDirectFiles=false};
            DirectoryScopePanel.Visibility=Visibility.Collapsed;
            activeCollectionId=collectionScope?path[11..]:null;GroupingButton.IsEnabled=BrowseDepthButton.IsEnabled=!collectionScope;RootPath.IsReadOnly=collectionScope;
            UpdateBrowseDepthLabel();
            if(!collectionScope&&advanced is not null)advanced=advanced with{CollectionId=null};
            RootPath.Text=collectionScope?"收藏夹："+CollectionLabel(activeCollectionId!):Path.Combine(path,advanced?.DirectoryScope??"");if(!collectionScope)ShowTreeRoot(path);else{ResetTreeWork();activeTreeRoot=null;}SyncCollectionTreeSelection();UpdateNavigationButtons();
            if(sibling is not null)
            {
                var publish=PublishPreparedDirectory(sibling);
                rootChangeGate.Release();acquired=false;
                await publish;
                return;
            }
            browserScanError=null;browserEmptyError=null;generation++;queryBusy=false;ClearResultSelection();CancelThumbnails();results?.Dispose();results=null;
            firstPageSequence=[];firstPageFilter=null;firstPageRows.Clear();FilesGrid.ItemsSource=null;FilesList.ItemsSource=null;if(viewerStrip is not null)viewerStrip.ItemsSource=null;ResultSummary.Text="正在读取文件夹当前内容…";
            browserRootReady=true;
            var acceptedFilter=requestedFilter with{RootId=rootId,ObservedRootEpoch=collectionScope?null:epoch,CollectionId=activeCollectionId,
                DirectoryScope=advanced?.DirectoryScope??"",ScopeDirectFiles=advanced?.ScopeDirectFiles??false};
            submittedBrowserFilter=acceptedFilter;
            onAccepted?.Invoke();
            if(pendingViewRestore is null)ResetBrowserStart();
            if(activeTreeRoot is {} treeRoot)treeRoot.Content=new FolderNode(path,(treeRoot.Content as FolderNode)?.Label??FolderLabel(path),rootId,"",path,Icon:(treeRoot.Content as FolderNode)?.Icon);
            QueueTreeRefresh();
            var oldHandle=resultHandle;resultHandle=null;
            await ReleaseDirectoryPages();
            if(oldHandle is not null)await catalog.ReleaseSnapshot(oldHandle.Id);
            if(requested!=rootChangeVersion||closing)return;
            prefetchStop.Cancel();ClearPrefetchedImages();prefetchedDetails.Clear();prefetchedDetailBytes=0;CancelThumbnails();selected=null;resultHandle=null;scanPreviewRefresh.Reset();results?.Dispose();FilesGrid.ItemsSource=null;FilesList.ItemsSource=null;if(viewerStrip is not null)viewerStrip.ItemsSource=null;ClearImage();replacingRoot=false;
            if(collectionScope)
            {
                // Root ownership is established before slow source validation.
                // Releasing the admission gate lets navigation cancel this work.
                rootChangeGate.Release();acquired=false;
                var collectionToken=scanStop.Token;long nextPublication=0;
                if(verifyCollectionRefreshBarrier is {} collectionBarrier)await collectionBarrier(collectionToken);
                await foreach(var _ in catalog.RefreshPlaylistBatches(activeCollectionId!,collectionToken))
                {
                    if(requested!=rootChangeVersion||closing||collectionToken.IsCancellationRequested)return;
                    if(Stopwatch.GetTimestamp()>=nextPublication)
                    {
                        await RefreshQuery(preserveViewport:true,scanPreview:true);
                        nextPublication=Stopwatch.GetTimestamp()+Stopwatch.Frequency;
                    }
                }
                if(requested!=rootChangeVersion||closing||collectionToken.IsCancellationRequested)return;
                await RefreshQuery(preserveViewport:true,scanPreview:true);
                if(requested!=rootChangeVersion||closing||collectionToken.IsCancellationRequested)return;
                if(!slideShow)Status.Text="";
                _=StartMetadataRefresh();
                return;
            }
            string activeRoot=root,activeId=rootId;long activeEpoch=epoch;scanScheduler.Prefer(activeId);
            RootChangeMonitor CreateScanMonitor()=>MonitorOpenedDirectory(activeRoot,activeId,activeEpoch);
            // Entering a viewer freezes its sequence. For an Explorer image,
            // publish all siblings together, not the first scan packet.
            var siblings=fileOpen is {ShowImageViewer:true}?new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously):null;
            var report=new Progress<ScanProgress>(p=>
            {
                if(activeId!=rootId || activeEpoch!=epoch || replacingRoot || closing)return;scanProgress[activeId]=(p,DateTimeOffset.UtcNow);
                Status.Text=(advanced?.DirectoryScope is {Length:>0}?"后台根目录扫描：":"")+$"已发现 {p.Files:N0} 个文件 · {p.Directories:N0} 个目录 · {p.Errors:N0} 个错误 · {p.State switch{"ready"=>"扫描完成","partial"=>"部分目录未完成","cancelled"=>"已取消",_=>"正在扫描"}}";
                if(Stopwatch.GetTimestamp()>=nextTreeRefresh){nextTreeRefresh=Stopwatch.GetTimestamp()+Stopwatch.Frequency;QueueTreeRefresh();_=RefreshCollectionsAfterScan();}
                if(siblings is not null&&pendingFileOpen is {ShowImageViewer:true})return;
                bool fileAwaitingPublication=p.Files>0&&pendingFileOpen is {Failure:null} requestedFile&&OwnsFileOpen(requestedFile);
                if(fileAwaitingPublication&&queryBusy)automaticQueryPending=true;
                else if(fileAwaitingPublication||scanPreviewRefresh.TryBegin(p.Files,resultHandle is not null,queryBusy,BrowserSequenceLocked,Stopwatch.GetElapsedTime(0)))
                {
                    _=RefreshQuery(preserveViewport:true,scanPreview:true);
                }
            });
            Status.Text="正在查找文件…";
            bool recursive=!OrdinaryDirectory;scannedPolicy=acceptedFilter;
            ExclusionSpec[] exclusions=ScanExclusions(acceptedFilter);
            string? scanWorker=verifyScanWorkerExecutable??ScanWorkerClient.FindExecutable(ScanWorkerDirectory);
            var rootToken=scanStop.Token;
            var indexer=new DirectoryIndexer(catalog,scanWorker){Scheduler=scanScheduler,
                RootDirectoryScanned=siblings is null?null:()=>siblings.TrySetResult()};
            activeBackgroundScan=new(activeId,activeRoot,activeEpoch,scannedPolicy,indexer.Priority,scanScheduler,lifetime.Token,
                // Re-enumeration does not invalidate unchanged media metadata.
                async token=>{var result=await indexer.Scan(activeId,activeRoot,activeEpoch,recursive,exclusions,report,token);if(verifyBackgroundScanCompletionBarrier is {} barrier)await barrier(token);return result;},CreateScanMonitor);
            backgroundScans.Add(activeBackgroundScan);
            _=ObserveBackgroundCompletion(activeBackgroundScan);
            scanTask=activeBackgroundScan!.Completion;
            var openedScanTask=activeBackgroundScan.Completion;
            PreferScanDirectory(activeId,acceptedFilter.DirectoryScope);
            UpdateBrowserEmptyState();
            rootChangeGate.Release();acquired=false;
            if(siblings is not null)
            {
                await Task.WhenAny(siblings.Task,openedScanTask);
                if(requested!=rootChangeVersion||closing||rootToken.IsCancellationRequested)return;
            }
            await RefreshQuery(preserveViewport:true,scanPreview:true);
            var completedScan=await openedScanTask;
            if(verifyScanBarrier is not null)await verifyScanBarrier(rootToken);
            if(requested!=rootChangeVersion||closing||rootToken.IsCancellationRequested)return;
            if(completedScan.State=="missing")
            {
                await RefreshQuery();
                if(requested==rootChangeVersion&&!closing&&!rootToken.IsCancellationRequested)ShowScanError(new DirectoryNotFoundException("文件夹已不存在，请选择其他文件夹。"));
                return;
            }
            if(completedScan.BudgetLimited)
            {
                await RefreshQuery(preserveViewport:true,scanPreview:true);
                if(requested==rootChangeVersion&&!closing)ShowScanError(new BrowsingBudgetException());
                return;
            }
            if(completedScan.State=="partial"&&completedScan.Files==0){ShowScanError(new IOException("无法读取此文件夹，请检查磁盘连接和访问权限后刷新。"));return;}
            if(activeId==rootId){QueueTreeRefresh();if(!BrowserSequenceLocked)await RefreshQuery(preserveViewport:true,scanPreview:true);else Status.Text+=" · 发现更多文件，点击“应用筛选”查看。";}
            if(externalImageSession is null&&settings is not null)await settings.Save("last-root.json",activeRoot);
            if(activeId==rootId&&!scanStop.IsCancellationRequested)_=StartMetadataRefresh();
            if(reconcilePending)_=Reconcile();
        }
        catch(OperationCanceledException){}
        catch(Exception ex){if(requested==rootChangeVersion&&(accepted||OwnsAdmission()))ShowScanError(ex);}
        finally
        {
            if(acquired){if(requested==rootChangeVersion)replacingRoot=false;rootChangeGate.Release();}
            if(requested==rootChangeVersion)
            {
                replacingRoot=false;
                if(!accepted&&!closing){ResetTreeWork();QueueTreeRefresh();}
                if(!accepted&&acceptedView is not null)
                {
                    if(scanStop.IsCancellationRequested){scanStop.Dispose();scanStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);}
                    scanTask=activeBackgroundScan?.Completion;
                    RootPath.Text=activeCollectionId is null?Path.Combine(acceptedView.Root,acceptedView.Filter.DirectoryScope):"收藏夹："+CollectionLabel(activeCollectionId);
                    queryBusy=false;UpdateNavigationButtons();
                }
                UpdateBrowserEmptyState();
            }
            if(!closing)await RefreshCollectionsAfterScan();
        }
    }
    private async Task Reconcile(bool force=false)
    {
        using var operation=browserWork.Enter();if(operation is null)return;
        if(closing||replacingRoot||scanStop.IsCancellationRequested||catalog is null||scanTask is {IsCompleted:false}||!reconcilePending)return;reconcilePending=false;
        string activeRoot=root,activeId=rootId;long activeEpoch=epoch;scanScheduler.Prefer(activeId);bool recursive=!OrdinaryDirectory;var exclusions=ScanExclusions();
        var rootToken=scanStop.Token;long rootVersion=rootChangeVersion;
        try
        {
            if(force)Status.Text="正在刷新文件列表…";
            string? executable=verifyScanWorkerExecutable??ScanWorkerClient.FindExecutable(ScanWorkerDirectory);
            var task=Task.Run(async ()=>
            {
                var token=rootToken;if(verifyReconcileBarrier is not null)await verifyReconcileBarrier(token);
                return await (force?new DirectoryIndexer(catalog,executable){Scheduler=scanScheduler}.Scan(activeId,activeRoot,activeEpoch,recursive,exclusions,null,token):new DirectoryIndexer(catalog,executable){Scheduler=scanScheduler}.ReconcileDirty(activeId,activeRoot,activeEpoch,recursive,exclusions,null,token));
            });
            scanTask=task;var report=await task;
            if(rootVersion!=rootChangeVersion||activeId!=rootId||activeEpoch!=epoch||closing||rootToken.IsCancellationRequested)return;
            if(OrdinaryDirectory)directoryRevision++;
            if(report.BudgetLimited){await RefreshQuery(preserveViewport:true,scanPreview:true);if(rootVersion==rootChangeVersion&&!closing)ShowScanError(new BrowsingBudgetException());return;}
            // A successful query or a dirty-subdirectory scan does not prove that a
            // previous root scan failure recovered. F5 performs the complete scope.
            if(force&&report.State=="ready")ClearScanError();
            if(report.State is "ready" or "missing" or "partial")
            {
                await RefreshQuery(preserveViewport:true,scanPreview:!force);
                if(rootVersion!=rootChangeVersion||closing||rootToken.IsCancellationRequested)return;
                if(report.State=="missing"){ShowScanError(new DirectoryNotFoundException("文件夹已不存在，请选择其他文件夹。"));return;}
            }
            _=StartMetadataRefresh();
            // Successful background reconciliation does not own a newer playback
            // status. Keep scan failures visible even while playback is active.
            if(!slideShow||report.State!="ready")Status.Text=report.State=="ready"?"":"部分文件夹暂时无法读取，稍后会自动重试。";
        }
        catch(OperationCanceledException) when(rootToken.IsCancellationRequested){}
        catch(Exception ex){if(rootVersion==rootChangeVersion)ShowScanError(ex);}
        finally{if(!closing)await RefreshCollectionsAfterScan();if(reconcilePending&&!closing&&rootVersion==rootChangeVersion&&!rootToken.IsCancellationRequested)_=Reconcile();}
    }
    private async void ApplyFilters(object sender,RoutedEventArgs e){FilterFlyout?.Hide();searchTimer?.Stop();await ApplyBrowserFilters();}
    private async Task ApplyBrowserFilters()
    {
        CancelPendingFileOpen();
        if(rootId.Length==0)return;
        // An invalid Apply draft has not changed the visible category or the
        // accepted query. Keep it usable. Immediate category changes still use
        // RefreshQuery's rejection path to retire mismatched rows.
        if(!TryCurrentFilter(out var filter,out var error)){ShowError(error!);return;}
        if(activeCollectionId is null&&(scannedPolicy is null||!scannedPolicy.HasSameScanPolicy(filter)))
            await OpenRoot(root,true,recordHistory:false,preserveDirectoryScope:true);
        else await RefreshQuery();
    }
    private async Task RefreshQuery(bool preserveViewport=false,bool scanPreview=false)
    {
        if(!scanPreview)CancelPendingFileOpen();
        if(!scanPreview)CancelPendingSearch();
        using var operation=browserWork.Enter();if(operation is null||closing||catalog is null||string.IsNullOrEmpty(rootId)||replacingRoot)return;
        if(!browserRootReady)return;
        // Database cost only (snapshot through change matching); waiting on input is excluded.
        TimeSpan snapshotCost=default;
        FilterSpec filter;
        if(scanPreview)
        {
            // A scan or metadata completion publishes the accepted query. It
            // must not parse or submit controls the user is still editing.
            if(!TrySubmittedBrowserFilter(out filter))return;
        }
        else
        {
            if(!TryCurrentFilter(out filter,out var error)){await RejectBrowserFilter(error!);return;}
            submittedBrowserFilter=filter;
        }
        var unscopedFilter=filter;
        filter=directoryMode.Files(filter);
        if(!scanPreview)submittedSearch=Search.Text;
        CancelStaleIncomingPreparation();
        string previousSummary=ResultSummary.Text;bool published=false,failed=false;string? candidateLease=null;string queryPhase="firstPage";
        if(scanPreview&&queryBusy){automaticQueryPending=true;await queryCompletion;return;}
        if(!scanPreview)automaticQueryPending=false;
        long queryInteraction=browserInteractionVersion;
        bool PreviewInterrupted()
        {
            // The original explicit query can still be promoting a first page
            // the user has already started browsing. Its late promotion is now
            // background work too, and must yield while that gesture is moving.
            if(!scanPreview&&!(resultHandle is null&&FirstPageMatches(filter)&&browserInteractionVersion!=queryInteraction))return false;
            if(BrowserSequenceLocked)return true;
            if(!browserMovementPending)return false;
            viewportPublicationPending=true;return true;
        }
        if(PreviewInterrupted())return;
        var completion=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);queryCompletion=completion.Task;
        queryStop.Cancel();queryStop.Dispose();queryStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);var queryToken=queryStop.Token;long gen=scanPreview?generation:++generation,request=++queryRequest;queryBusy=true;
        var attempt=new QueryAttempt(request,gen,epoch,rootId,scanPreview);
        bool IsCurrent()=>gen==generation&&request==queryRequest;
        browserEmptyError=null;UpdateViewerInformation();
        try
        {
            await PrepareDirectoryRows(unscopedFilter,queryToken);
            if(!IsCurrent()||closing)return;
            string? retired=RetireMismatchedResults(filter);UpdateBrowserEmptyState();
            if(retired is not null)await catalog.ReleaseSnapshot(retired);
            if(!IsCurrent()||closing)return;
            if(!scanPreview){metadataDemandStop.Cancel();metadataDemandStop.Dispose();metadataDemandStop=new();_=StartMetadataRefresh();}if(!scanPreview)PreferScanDirectory(rootId,filter.DirectoryScope);attempt=attempt with{FilterHash=QueryFilterHash(filter)};ShowActiveFilters(filter);if(!scanPreview)ResultSummary.Text="正在更新浏览结果…";string? previousPath=BrowserPath(selected);long restoreSelectionRequest=browserSelectionRequest;
            var activeList=DetailsMode.IsChecked==true?(ListViewBase)FilesList:FilesGrid;

            if(explorerOrder?.Sort!=filter.Sort||!OrdinaryDirectory||filter.DirectoryScope.Length>0)explorerOrder=null;
            var order=explorerOrder;
            if(order is null&&resultHandle is null&&!FirstPageMatches(filter))
            {
                var first=await catalog.ReadFirstPage(filter,queryToken,deferGrouping:filter.Grouping.Enabled);if(!IsCurrent()||closing||PreviewInterrupted())return;
                PublishFirstPage(filter,first.Items);
                ResultSummary.Text=filter.Grouping.Enabled?$"已显示 {first.Items.Count:N0} 个文件，正在整理文件夹分组和顺序…":$"已显示前 {first.Items.Count:N0} 个文件，正在整理完整列表…";
                await TryConsumeFileOpen();
                if(!IsCurrent()||closing)return;
                if(verifyFirstPageBarrier is not null)await verifyFirstPageBarrier(queryToken);
            }
            queryPhase="createSnapshot";long snapshotStarted=Stopwatch.GetTimestamp();var handle=await catalog.CreateSnapshot(filter,epoch,gen,queryToken,order?.Names);
            if(!IsCurrent() || closing){await catalog.ReleaseSnapshot(handle.Id);return;}
            // The most recently built candidate is not necessarily the one displayed.
            // Hold a real lease until replacement/close, including across discarded builds.
            if(!await catalog.RetainSnapshot(handle.Id))throw new InvalidOperationException("文件列表已变化，请刷新后重试。");
            candidateLease=handle.Id;
            if(verifyCandidateBarrier is not null)await verifyCandidateBarrier(queryToken);
            if(!IsCurrent()||closing||PreviewInterrupted())return;
            queryPhase="readSnapshot";IReadOnlyList<SnapshotGroup> groups=filter.Grouping.Enabled?await catalog.ReadGroups(handle.Id,queryToken):Array.Empty<SnapshotGroup>();
            if(!IsCurrent()||closing||PreviewInterrupted())return;
            var previousHandle=resultHandle;var previousResults=results;
            bool promoting=previousHandle is null&&FirstPageMatches(filter);
            bool incremental=scanPreview&&previousHandle is not null&&previousResults is not null&&((browserGroups is not null)==(groups.Count>0));
            IReadOnlyDictionary<string,SnapshotSplice>? edits=null;IReadOnlyList<SnapshotItem> matching=Array.Empty<SnapshotItem>();
            IReadOnlyDictionary<string,IReadOnlyList<RangeEdit>?>? refined=null;
            var previousGroups=browserGroups?.Select(group=>group.Info).ToArray()??Array.Empty<SnapshotGroup>();
            if(incremental)
            {
                edits=await catalog.CompareSnapshots(previousHandle!,handle,previousGroups,groups,queryToken);
                refined=await catalog.RefineSnapshotChanges(previousHandle!,handle,previousGroups,groups,edits,queryToken);
                var ids=(selected is {} selectedRow?new[]{selectedRow}:Array.Empty<FileRow>()).Concat(visible).Concat(previousResults!.CachedRows()).Where(row=>row.Item is not null).Select(row=>row.Item!.EntryId).Distinct().Take(8192).ToArray();
                matching=await catalog.ReadSnapshotEntries(handle.Id,ids,queryToken);
                if(!IsCurrent()||closing||PreviewInterrupted())return;
                previousPath=BrowserPath(selected);restoreSelectionRequest=browserSelectionRequest;
            }
            else if(promoting)
            {
                matching=await catalog.ReadSnapshotEntries(handle.Id,firstPageSequence.Select(row=>row.Item!.EntryId).ToArray(),queryToken);
                if(!IsCurrent()||closing)return;
                previousPath=BrowserPath(selected);restoreSelectionRequest=browserSelectionRequest;
            }
            snapshotCost=Stopwatch.GetElapsedTime(snapshotStarted);
            // All preparation branches can await database work. A wheel/drag
            // arriving during first-page matching must postpone publication too.
            if(!IsCurrent()||closing||PreviewInterrupted())return;
            // Restore the pre-drag selection while the old ordinals still refer
            // to the old files. Incremental publication may reuse ItemsSource.
            CancelMarquee();previousPath=BrowserPath(selected);restoreSelectionRequest=browserSelectionRequest;
            var capturedSelection=CapturePublicationSelection(ActiveBrowser);
            SnapshotSelection? mappedSelection=null;
            if(capturedSelection is not null)
            {
                mappedSelection=previousHandle is not null
                    ?await catalog.MapSnapshotSelection(previousHandle,handle,capturedSelection.Ranges,capturedSelection.PreviewOrdinal,queryToken)
                    :MapFirstPageSelection(capturedSelection,matching);
                if(verifySelectionMapBarrier is {} mappingBarrier)await mappingBarrier(queryToken);
                if(!IsCurrent()||closing||PreviewInterrupted())return;
                if(!OwnsPublicationSelection(capturedSelection)){automaticQueryPending=true;return;}
            }
            var nextResults=new VirtualResults(catalog,handle,DispatcherQueue);nextResults.SetPresentation(GridCardWidth,gridShowPaths);
            bool replaceFolders=directoryPages!=((activeList.ItemsSource as DirectoryBrowserItems)?.Folders)
                &&(directoryPages?.Count>0||FolderCount(activeList)>0);
            string? selectedDirectory=replaceFolders?SelectedDirectory(activeList)?.FullPath:null;
            bool adopted=false,selectionRestored=false;
            activeList=ActiveBrowser;
            long publicationInteraction=browserInteractionVersion;
            double publicationOffset=preserveViewport||scanPreview?CapturePublicationViewport(activeList):0;
            var publicationAnchor=scanPreview||promoting&&browserInteractionVersion!=queryInteraction?CapturePublicationAnchor(activeList):null;
            if(incremental||promoting)publicationRows=visible.ToHashSet();
            queryPhase="publish";updatingBrowser=true;
            long publicationStart=Stopwatch.GetTimestamp();
            Dictionary<string,double>? publicationStages=verifyPublicationStages is null?null:[];
            long stageStart=publicationStart;
            void Stage(string name){if(publicationStages is null)return;publicationStages[name]=Stopwatch.GetElapsedTime(stageStart).TotalMilliseconds;stageStart=Stopwatch.GetTimestamp();}
            try
            {
                if(incremental)
                {
                    var rows=(selected is {} selectedRow?new[]{selectedRow}:Array.Empty<FileRow>()).Concat(visible).Concat(previousResults!.CachedRows().Take(4096)).Where(row=>previousResults.IndexOf(row)>=0).DistinctBy(row=>previousResults.IndexOf(row)).ToArray();
                    var stableChanges=PreserveVisibleRanges(rows,previousGroups,groups,edits!,matching)
                        .ToDictionary(pair=>pair.Key,pair=>refined![pair.Key]??pair.Value);
                    Stage("ranges");
                    RetainBrowserRows(previousResults,nextResults,rows,previousGroups,groups,edits!,matching);
                    Stage("retain");
                    var sharedRanges=VirtualResults.SharedRanges(previousResults.Count,nextResults.Count,previousGroups,groups,stableChanges);
                    Stage("sharedRanges");
                    long identityAllocated=publicationStages is null?0:GC.GetAllocatedBytesForCurrentThread();
                    int identityGc0=publicationStages is null?0:GC.CollectionCount(0),identityGc1=publicationStages is null?0:GC.CollectionCount(1),identityGc2=publicationStages is null?0:GC.CollectionCount(2);
                    using var identities=previousResults.ShareUnchangedRowsWith(nextResults,sharedRanges);
                    Stage("identities");
                    if(publicationStages is not null)
                    {
                        publicationStages["identityAllocatedBytes"]=GC.GetAllocatedBytesForCurrentThread()-identityAllocated;
                        publicationStages["identityGc0"]=GC.CollectionCount(0)-identityGc0;publicationStages["identityGc1"]=GC.CollectionCount(1)-identityGc1;publicationStages["identityGc2"]=GC.CollectionCount(2)-identityGc2;
                        publicationStages["identityLiveRows"]=previousResults.CachedRows().Count();publicationStages["sharedRangeCount"]=sharedRanges.Count;
                        Stage("diagnostics");
                    }
                    CancelObsoleteThumbnails(nextResults);resultHandle=handle;results=nextResults;candidateLease=null;adopted=true;
                    Stage("cancel");
                    long notificationAllocated=publicationStages is null?0:GC.GetAllocatedBytesForCurrentThread();
                    int notificationGc0=publicationStages is null?0:GC.CollectionCount(0),notificationGc1=publicationStages is null?0:GC.CollectionCount(1),notificationGc2=publicationStages is null?0:GC.CollectionCount(2);
                    if(replaceFolders)BindBrowserResults(nextResults,groups);
                    else UpdateBrowserResults(nextResults,groups,stableChanges,publicationStages);
                    RestorePublicationViewport(activeList,publicationOffset,RebindPublicationAnchor(publicationAnchor,nextResults,matching));
                    Stage("notifications");
                    if(publicationStages is not null)
                    {
                        publicationStages["notificationAllocatedBytes"]=GC.GetAllocatedBytesForCurrentThread()-notificationAllocated;
                        publicationStages["notificationGc0"]=GC.CollectionCount(0)-notificationGc0;publicationStages["notificationGc1"]=GC.CollectionCount(1)-notificationGc1;publicationStages["notificationGc2"]=GC.CollectionCount(2)-notificationGc2;
                        publicationStages["notificationAdded"]=stableChanges.Values.Sum(edits=>edits.Sum(edit=>(long)edit.Added));
                        publicationStages["notificationRemoved"]=stableChanges.Values.Sum(edits=>edits.Sum(edit=>(long)edit.Removed));
                        publicationStages["notificationLiveRows"]=nextResults.CachedRows().Count();
                        Stage("notificationDiagnostics");
                    }
                    foreach(var item in visibleContainers.ToArray())if(nextResults.IndexOf(item.Value)>=0)_=LoadThumbnail(item.Key.View,item.Value);
                    Stage("visible");
                }
                else if(promoting)
                {
                    var changes=PromoteFirstPage(nextResults,matching);
                    CancelObsoleteThumbnails(nextResults);resultHandle=handle;results=nextResults;candidateLease=null;adopted=true;
                    if(groups.Count==0)UpdatePromotedFirstPage(nextResults,changes);else BindPromotedFirstPage(nextResults,groups);
                    RestorePublicationViewport(activeList,publicationOffset,RebindPublicationAnchor(publicationAnchor,nextResults,matching));
                    foreach(var item in visibleContainers.ToArray())if(nextResults.IndexOf(item.Value)>=0)_=LoadThumbnail(item.Key.View,item.Value);
                }
                else{ClearResultSelection();CancelThumbnails();resultHandle=handle;results=nextResults;candidateLease=null;adopted=true;BindBrowserResults(results,groups);RestorePublicationViewport(ActiveBrowser,publicationOffset);}
                // A native reset may clear the highlight even when the selected
                // row survived. Restore it before yielding for old-source cleanup;
                // a later database lookup must not leave a visible selection gap.
                if(mappedSelection is not null)
                {
                    RestorePublicationSelection(ActiveBrowser,mappedSelection.Ranges);
                    selectionRestored=true;
                }
                else if((incremental||promoting)&&selected is {} retainedSelection&&nextResults.Contains(retainedSelection)&&ActiveBrowser.Items.IndexOf(retainedSelection)>=0)
                {
                    RestoreBrowserSelection(ActiveBrowser,retainedSelection);selectionRestored=true;
                }
                if(viewerStrip is not null)viewerStrip.ItemsSource=results;
                verifyPublishFault?.Invoke();
                lastAppliedFilter=filter;
            }
            catch(Exception publicationError)
            {
                verifyPublicationFailure?.Invoke(publicationError);
                if(adopted)
                {
                    // A failed notification may leave an intermediate collection exposed.
                    // Finish binding the owned new source before retiring the old source.
                    try{ClearResultSelection();CancelThumbnails();BindBrowserResults(nextResults,groups);if(viewerStrip is not null)viewerStrip.ItemsSource=nextResults;lastAppliedFilter=filter;}
                    catch{FilesGrid.ItemsSource=null;FilesList.ItemsSource=null;if(viewerStrip is not null)viewerStrip.ItemsSource=null;results=null;resultHandle=null;candidateLease=handle.Id;nextResults.Dispose();throw;}
                }
                throw;
            }
            finally
            {
                verifyPublicationDuration?.Invoke(Stopwatch.GetElapsedTime(publicationStart).TotalMilliseconds);
                if(publicationStages is not null)verifyPublicationStages?.Invoke(publicationStages);
                updatingBrowser=false;
                try{ApplyBrowserOffset();}
                finally
                {
                    try{ReleasePublicationRows();UpdateBrowserEmptyState();}
                    finally
                    {
                        if(adopted)
                        {
                            try{previousResults?.Dispose();}
                            finally{if(previousHandle is not null)await catalog.ReleaseSnapshot(previousHandle.Id);}
                        }
                        else nextResults.Dispose();
                    }
                }
                if(verifyRetirementBarrier is not null)await verifyRetirementBarrier();
            }
            published=true;
            if(!IsCurrent()||closing||!ReferenceEquals(results,nextResults)||!ReferenceEquals(resultHandle,handle))return;
            UpdateViewerInformation();
            UpdateDirectoryScopeBanner(unscopedFilter);
            UpdateDirectorySummary(handle);
            if(verifySelectionRestoreBarrier is not null)await verifySelectionRestoreBarrier();
            if(mappedSelection is not null&&IsCurrent()&&!closing&&ReferenceEquals(results,nextResults)
                &&restoreSelectionRequest==browserSelectionRequest&&publicationInteraction==browserInteractionVersion)
            {
                long? ordinal=mappedSelection.PreviewOrdinal??(mappedSelection.Ranges.Count>0?mappedSelection.Ranges[0].Start:null);
                if(ordinal is {} position)
                {
                    var row=(FileRow)nextResults[checked((int)position)]!;
                    if(!ReferenceEquals(selected,row))_=SelectPreview(row,preserveViewportIntent:true);
                }
                else if(selected is not null)ClearResultSelection();
            }
            else if(previousPath is not null&&!selectionRestored)
            {
                var ordinal=await catalog.FindOrdinal(handle.Id,previousPath,queryToken);
                if(IsCurrent()&&!closing&&restoreSelectionRequest==browserSelectionRequest&&publicationInteraction==browserInteractionVersion)
                {
                    if(ordinal is {} position){var restored=(FileRow)results[(int)position]!;if(!incremental&&!promoting)RevealBrowserRow(restored);RestoreBrowserSelection(ActiveBrowser,restored);}
                    else{ActiveBrowser.SelectedItem=null;ClearResultSelection();}
                }
            }
            if(selectedDirectory is not null&&selected is null&&publicationInteraction==browserInteractionVersion&&IsCurrent()&&!closing)
                await RestoreDirectoryCard(selectedDirectory,false);
            if(IsCurrent()&&!closing){RestoreBrowserStart(ActiveBrowser);await TryRestoreBrowserView();await TryConsumeFileOpen();QueueThumbnailViewport();}
        }
        catch(OperationCanceledException ex){await RecordQueryFailure(ex,queryPhase,attempt,candidateLease);}
        catch(Exception ex){failed=true;await RecordQueryFailure(ex,queryPhase,attempt,candidateLease);if(IsCurrent()&&!closing)ShowBrowserError(ex);}
        finally
        {
            try
            {
                if(candidateLease is not null)await catalog.ReleaseSnapshot(candidateLease);
                if(IsCurrent()){queryBusy=false;if(!closing)UpdateViewerInformation();if(scanPreview){scanPreviewRefresh.Complete(Stopwatch.GetElapsedTime(0),snapshotCost);if(!published&&!failed&&resultHandle is not null)ResultSummary.Text=previousSummary;}UpdateBrowserEmptyState();
                    if(automaticQueryPending&&!closing){automaticQueryPending=false;await RefreshQuery(scanPreview:true);}}
            }
            finally{completion.TrySetResult();}
        }
    }
    private async void SelectFile(object sender,SelectionChangedEventArgs e)
    {
        if(!closing&&!updatingBrowser&&!syncingBrowserSelection)CancelIncomingPreparation();
        if(closing||updatingBrowser||syncingBrowserSelection||sender is not ListViewBase view)return;
        if(view==ActiveBrowser&&SelectedDirectory(view) is {} directory){await SelectDirectoryCard(directory);return;}
        if(SelectionPreview(view) is not FileRow row||ReferenceEquals(selected,row))return;
        await SelectPreview(row,preserveViewportIntent:restoringBrowserSelection);
    }
    private async Task SelectPreview(FileRow row,bool preserveViewportIntent=false,PendingFileOpen? fileOpen=null)
    {
        verifyPreviewStage?.Invoke("selection");
        using var operation=browserWork.Enter();if(operation is null||closing)return;
        if(!preserveViewportIntent)AcceptBrowserInteraction();
        long interaction=browserInteractionVersion,viewerRevision=viewerModeRevision;
        browserSelectionRequest++;
        ResetViewerGesture();
        rawPreviewOnly=false;
        AnimationButton.Visibility=ReplayAnimationButton.Visibility=Visibility.Collapsed;
        pendingAnimationBitmap?.Dispose();pendingAnimationBitmap=null;animationFrameIndex=animationNextFrame=0;animationNeedsOpen=true;animationDeadline=0;animationCompletedLoops=0;animationCompleted=false;animationRevision++;
        TrackPrefetchDirection(row);
        if(!CanAdoptPrefetch(row))prefetchStop.Cancel();slideTimer?.Stop();animationTimer?.Stop();animationRunning=false;StopVideo();StopAudio();AudioState.Text="";AudioTools.Visibility=Visibility.Collapsed;FrameTools.Visibility=Visibility.Collapsed;imagePage=0;imagePageCount=1;
        MarkdownHost.Visibility=Visibility.Collapsed;markdownImages.Clear();
        selected=row;requestedImagePage=null;selectionStop.Cancel();selectionStop.Dispose();selectionStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);var token=selectionStop.Token;long current=++selection;PreparePreview();FileTitle.Text=row.Name;QualityLabel.Text="正在读取…";
        UpdateViewerInformation();BeginPreviewDiagnostics(current);bool rendered=false;
        try
        {
            if(verifyPreviewBarrier is not null)await verifyPreviewBarrier(token);
            if(animationIdle is {} retiringAnimation)await retiringAnimation.Task.WaitAsync(token);
            await ResetTextSession();verifyPreviewStage?.Invoke("resetText");await EnsureCurrentRowLoaded(row,token,foreground:true);if(current!=selection)return;
            UpdateViewerInformation();
            RecordPreviewStage(current,"properties");
            var properties=await ResolveRow(row,rootId,token);if(current!=selection)return;selectedProperties=properties;FileTitle.Text=row.Name;offlinePreview=false;
            verifyPreviewStage?.Invoke("properties");
            bool cloud=selectedProperties.HydrationState=="placeholder"&&!approvedCloud.Contains(CloudKey(row));cloudPreviewButton!.Visibility=cloud?Visibility.Visible:Visibility.Collapsed;
            if(cloud){QualityLabel.Text="此文件仅在线，读取前需要确认。";ClearImage();return;}
            if(row.Kind=="other"&&!Path.HasExtension(row.Name)&&properties.HydrationState=="local"&&
                !properties.FieldStates.ContainsKey("identity")&&Stamp(row) is {} inputStamp)
            {
                // Opening an extensionless file from All Files must not require
                // a detour through the Text category or a global content scan.
                try
                {
                    var context=new RequestContext(SourceRootId(row),SourceRootEpoch(row),generation,current,row.Item!.Version,1);
                    if(await ExtensionlessText.Probe(catalog!,textThumbnailWorker!,context,row.Item.EntryId,SourcePath(row),inputStamp,prefetchSourceProbe,token))
                    {
                        var updated=await ResolveRow(row,rootId,token);
                        if(current==selection)selectedProperties=updated;
                    }
                }
                catch(InvalidDataException){ /* Unrecognized binary content stays in Other. */ }
                if(current!=selection||token.IsCancellationRequested)return;
            }
            await RenderSelectedContent(row,current,token,fileOpen?.FirstFrame);
            rendered=current==selection&&!token.IsCancellationRequested&&previewReadySelection==current;
            UpdateViewerInformation();
            if(slideShow&&current==selection&&row.Kind=="image")slideTimer?.Start();
        }
        catch(OperationCanceledException){RecordPreviewStage(current,"cancelled");if(current==selection&&!token.IsCancellationRequested&&!closing){ClearImage();ShowPreviewError(new IOException("文件列表已变化，请重新选择此文件。"));}}
        catch(Exception ex){if(current==selection&&!closing){ClearImage();ShowPreviewError(ex);}}
        finally{if(current==selection&&!closing){FinishPreview();if(previewStage is not ("failed" or "cancelled"))RecordPreviewStage(current,"finished");verifyPreviewStage?.Invoke("finished");}}
        // Explorer opens the requested image in the same viewer as a double
        // click. A newer selection, request, or viewer action owns the window.
        if(rendered&&fileOpen is {ShowImageViewer:true}&&current==selection&&!closing&&
            !token.IsCancellationRequested&&!fileOpen.Cancellation.IsCancellationRequested&&
            fileOpen.RootVersion==rootChangeVersion&&fileOpen.Navigation==directoryNavigationRequest&&pendingFileOpen is null&&
            interaction==browserInteractionVersion&&viewerRevision==viewerModeRevision&&
            ReferenceEquals(row,selected)&&row.Kind=="image"&&fitBitmap is not null&&previewFailure is null&&
            string.Equals(SourcePath(row),fileOpen.Path,StringComparison.OrdinalIgnoreCase))
        {
            if(fileOpen.FirstFrame is not {Dismissed:true})
            {
                await EnterFullScreen();
                if(fileOpen.FirstFrame is {} first&&first==directImage&&fullScreen)
                {
                    FinishDirectImage(first);
                    if(first.Wheel!=0)await NavigateViewerWheel(first.Wheel);
                }
            }
        }
        if(rendered)await CompleteStaticPreviewPixels(row,current,token);
        if(current==selection&&!closing&&!offlinePreview&&row.Kind=="image")await LoadSelectedExif(row,current,token);
    }
    private async Task RenderSelectedContent(FileRow row,long current,CancellationToken token,DirectImage? direct=null)
    {
        string path=SourcePath(row),kind=row.Kind;
        var bookmark=TakePreviewBookmark(row);
        TextScroll.Visibility=kind is "text" or "markdown"?Visibility.Visible:Visibility.Collapsed;TextTools.Visibility=TextScroll.Visibility;UpdateReaderControls();ImageCanvas.Visibility=kind=="image"?Visibility.Visible:Visibility.Collapsed;
        if(kind=="image")
        {
            try{await LoadImage(row,current,token,direct);}catch(Exception ex) when(IsSourceUnavailable(ex)){if(!await ShowOfflineThumbnail(row,current,token))throw;}
            if(current==selection&&!token.IsCancellationRequested&&bookmark is {ImagePage:>0}&&!offlinePreview)await ImagePage(bookmark.ImagePage-imagePage);
        }
        else if(kind is "text" or "markdown")
        {
            RecordPreviewStage(current,"textRead");
            if(bookmark is not null)
            {
                restoringTextEncoding=true;
                try{textEncoding=bookmark.Encoding;SelectTag(TextEncoding,textEncoding??"auto");}
                finally{restoringTextEncoding=false;}
            }
            await LoadText(bookmark?.TextOffset??0,current,token);if(current!=selection||token.IsCancellationRequested)return;
            await StartTextIndex(current,token);
            if(kind=="markdown"&&row.Item!.Bytes<=8*1024*1024&&(bookmark is null||bookmark.RenderedMarkdown))await LoadMarkdown(current,token);
            if(bookmark is not null&&current==selection&&TextScroll.Visibility==Visibility.Visible){TextScroll.UpdateLayout();TextScroll.ChangeView(null,bookmark.TextScroll,null,true);}
        }
        else if(kind is "video" or "audio")await LoadMedia(path,kind,current,token);
        else QualityLabel.Text=$"{row.Detail} · {row.RelativePath}";
        if(current==selection&&!token.IsCancellationRequested)previewReadySelection=current;
    }
    private RequestContext Context(FileRow row,long current)=>new(rootId,epoch,generation,current,row.Item!.Version,1,resultHandle?.Id);
    private async Task LoadImage(FileRow row,long current,CancellationToken cancellation,DirectImage? direct)
    {
        string path=SourcePath(row);int width=Math.Max(256,(int)(ImageCanvas.ActualWidth*Shell.XamlRoot.RasterizationScale)),height=Math.Max(256,(int)(ImageCanvas.ActualHeight*Shell.XamlRoot.RasterizationScale));
        RecordPreviewStage(current,"prefetch");
        bool raw=FileKinds.Raw.Contains(Path.GetExtension(path));var message=AdoptDirectImage(row,current,direct);
        var cached=message is null?await FindPrefetched(row,width,height,cancellation):null;
        bool startedPrefetch=false;
        verifyPreviewStage?.Invoke(cached is null?"prefetchMiss":"prefetchHit");
        if(current!=selection||cancellation.IsCancellationRequested)return;
        if(cached is not null)
        {
            bool presented=await PresentPrefetched(cached,current,cancellation);
            if(current!=selection||cancellation.IsCancellationRequested)return;
            if(presented)message=cached.Message;else cached=null;
        }
        if(message is null)
        {
            RecordPreviewStage(current,"decode");
            long start=Stopwatch.GetTimestamp();
            var request=raw
                ?RawPreview.Open(operation=>previewWorker!.RequestPixels(path,operation,Context(row,current),new(width,height),cancellation,Stamp(row),approvedCloud.Contains(CloudKey(row))))
                :previewWorker!.RequestPixels(path,"fit",Context(row,current),new(width,height),cancellation,Stamp(row),approvedCloud.Contains(CloudKey(row)));
            // The visible request always enters the foreground lane first.
            // Use the existing lower-priority worker to overlap the next JPEG.
            if((immersive||fullScreen)&&directionalRun>0&&Path.GetExtension(path).ToLowerInvariant() is ".jpg" or ".jpeg"&&
                WorkerResources.Shared.Snapshot is {UnderPressure:false,CpuThreads:>=6}&&fitLatencyMs<600)
            {
                SchedulePrefetch(current,loadingTarget:true);startedPrefetch=true;
            }
            var reply=await request;
            if(current==selection)ObserveFitLatency(start);
            message=reply.Message;
            verifyPreviewStage?.Invoke("workerFit");
            var decoded=message.Metadata!.Value;
            if(decoded.GetProperty("pages").GetInt32()>1&&!decoded.GetProperty("isAnimated").GetBoolean()&&!decoded.GetProperty("isRaw").GetBoolean())
            {
                // Classification must finish before presenting a static multipage
                // file; an asynchronous metadata update could briefly expose page UI.
                try{await RecordMetadata(row,reply,cancellation);}
                finally{await previewWorker!.ReleaseAsset(reply);}
                if(current==selection&&!cancellation.IsCancellationRequested)
                {
                    ClearImage();ImageCanvas.Visibility=FrameTools.Visibility=Visibility.Collapsed;
                    QualityLabel.Text=$"{row.Detail} · 请用其他应用打开此文件。";
                }
                return;
            }
            // Display first. Metadata writes do not gate the loading indicator.
            await PresentFit(reply,current,cancellation);
            if(current!=selection||cancellation.IsCancellationRequested)return;
            verifyPreviewStage?.Invoke("presented");
            _=RecordPreviewMetadata(row,reply,current,cancellation);
        }
        if(current==selection){await EnsureFitResolution(row,current,cancellation);if(current!=selection||cancellation.IsCancellationRequested)return;QualityLabel.Text=$"{sourceWidth:N0} × {sourceHeight:N0} · {(rawPreviewOnly?"相机预览":message!.Quality=="rawDeveloped"?"RAW 原图 · 适应窗口":"清晰适应屏幕")}";}
        if(current==selection)
        {
            var metadata=message!.Metadata!.Value;bool animated=metadata.GetProperty("isAnimated").GetBoolean();imagePageCount=animated?1:metadata.GetProperty("pages").GetInt32();FrameTools.Visibility=animated||imagePageCount>1?Visibility.Visible:Visibility.Collapsed;AnimationButton.Visibility=ReplayAnimationButton.Visibility=animated?Visibility.Visible:Visibility.Collapsed;PreviousPageButton.Visibility=NextPageButton.Visibility=ImagePageLabel.Visibility=animated?Visibility.Collapsed:Visibility.Visible;ImagePageLabel.Text=$"1 / {imagePageCount}";
            if(animated){animationRunning=true;await AdvanceAnimation(true);}
            if(!startedPrefetch&&current==selection)SchedulePrefetch(current,yieldToInput:cached is {WasDisplayed:false}&&directionalRun>=2);
        }
    }
    private static bool CanRetainRawPreview(Exception error)=>MediaPreviewFallback.CanRetainRawPreview(error);
    private async Task RecordPreviewMetadata(FileRow row,ImageReply reply,long current,CancellationToken token)
    {
        using var work=browserWork.Enter();if(work is null||closing)return;
        try
        {
            await RecordMetadata(row,reply,token);
            if(current==selection&&row.Kind!="image")
            {ClearImage();ImageCanvas.Visibility=Visibility.Collapsed;QualityLabel.Text=$"{row.Detail} · 请用其他应用打开此文件。";}
        }
        catch(OperationCanceledException){}
        catch(Exception error){if(current==selection&&!closing)ShowError(error);}
    }
    private async Task EnsureEmbeddedRawResolution(FileRow row,long current,CancellationToken token,bool nativeSize=false,Func<bool>? canPresent=null)
    {
        if(!rawPreviewOnly||fitBitmap is null)return;
        double scale=nativeSize||zoom>0?1:EffectiveScale()*Shell.XamlRoot.RasterizationScale;
        int width=Math.Clamp((int)Math.Ceiling(sourceWidth*Math.Min(1,scale)),1,16384);
        int height=Math.Clamp((int)Math.Ceiling(sourceHeight*Math.Min(1,scale)),1,16384);
        if(fitBitmap.SizeInPixels.Width+1>=width&&fitBitmap.SizeInPixels.Height+1>=height)return;
        var reply=await previewWorker!.RequestPixels(SourcePath(row),"rawEmbedded",Context(row,current),new(width,height),token,Stamp(row),approvedCloud.Contains(CloudKey(row)));
        await PresentFit(reply,current,token,canPresent);
    }
    private async Task AdvanceAnimation(bool open)
    {
        if(!animationRunning||selected is null||closing)return;long current=selection,revision=animationRevision;var token=selectionStop.Token;
        open|=animationNeedsOpen;
        if(animationLoading){if(open){animationTimer!.Interval=TimeSpan.FromMilliseconds(25);animationTimer.Start();}return;}
        animationLoading=true;var completed=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);animationIdle=completed;
        try
        {
            CanvasBitmap frame;JsonElement data;
            if(pendingAnimationBitmap is {} pending){frame=pending;pendingAnimationBitmap=null;data=pendingAnimationData;}
            else
            {
                ImageReply reply;
                try{reply=await previewWorker!.RequestPixels(SourcePath(selected),open?"animationOpen":"animationFrame",Context(selected,current),open?new(1280,1280,FrameIndex:animationNextFrame,CompletedLoops:animationCompletedLoops):new(1280,1280),token,Stamp(selected),approvedCloud.Contains(CloudKey(selected)));}
                catch(InvalidDataException ex) when(!open&&ex.Message=="AnimationSessionLost"&&current==selection&&revision==animationRevision)
                {reply=await previewWorker!.RequestPixels(SourcePath(selected),"animationOpen",Context(selected,current),new(1280,1280,FrameIndex:animationNextFrame,CompletedLoops:animationCompletedLoops),token,Stamp(selected),approvedCloud.Contains(CloudKey(selected)));animationDeadline=0;}
                frame=await LoadRenderedBitmap(reply);data=reply.Message.Metadata!.Value;
            }
            if(current!=selection||revision!=animationRevision||token.IsCancellationRequested){frame.Dispose();return;}
            animationNeedsOpen=false;
            if(!animationRunning){pendingAnimationBitmap?.Dispose();pendingAnimationBitmap=frame;pendingAnimationData=data;return;}
            fitBitmap?.Dispose();fitBitmap=frame;animationFrameIndex=data.GetProperty("frameIndex").GetInt32();
            int frameCount=data.GetProperty("frameCount").GetInt32();long totalPlays=data.GetProperty("totalPlays").GetInt64();animationCompletedLoops=data.GetProperty("completedLoops").GetInt64();animationCompleted=data.GetProperty("completed").GetBoolean();animationNextFrame=(animationFrameIndex+1)%frameCount;
            foreach(var tile in tiles.Values)tile.Dispose();tiles.Clear();ImageCanvas.Invalidate();
            QualityLabel.Text=$"动图 · {animationFrameIndex+1} / {frameCount} 帧 · {(totalPlays==0?"无限循环":$"共 {totalPlays} 次播放")}";AnimationButton.Content="暂停动图";
            if(animationCompleted){animationRunning=false;AnimationButton.Content="重播动图";QualityLabel.Text+=" · 播放完毕";return;}
            long now=Stopwatch.GetTimestamp();if(open||animationDeadline==0)animationDeadline=now;
            animationDeadline+=checked((long)(data.GetProperty("durationMs").GetInt32()*(double)Stopwatch.Frequency/1000));
            animationTimer!.Interval=TimeSpan.FromSeconds(Math.Max(.001,(animationDeadline-now)/(double)Stopwatch.Frequency));animationTimer.Start();
        }
        catch(OperationCanceledException){}catch(Exception ex){if(current==selection&&revision==animationRevision){animationRunning=false;AnimationButton.Content="播放动图";ShowPreviewError(ex);}}
        finally{animationLoading=false;completed.TrySetResult();}
    }
    private void PauseAnimationForDetail()
    {if(AnimationButton.Visibility!=Visibility.Visible)return;animationRunning=false;animationTimer?.Stop();animationDeadline=0;AnimationButton.Content="播放动图";}
    private async void ToggleAnimation(object sender,RoutedEventArgs e)
    {
        if(animationRunning){PauseAnimationForDetail();return;}
        if(animationCompleted){RestartAnimation();return;}
        ResetViewerGesture();animationRunning=true;animationDeadline=0;foreach(var tile in tiles.Values)tile.Dispose();tiles.Clear();await AdvanceAnimation(false);
    }
    private void RestartAnimation()
    {
        ResetViewerGesture();animationTimer?.Stop();pendingAnimationBitmap?.Dispose();pendingAnimationBitmap=null;animationRevision++;animationNextFrame=0;animationCompletedLoops=0;animationCompleted=false;animationNeedsOpen=true;animationDeadline=0;animationRunning=true;_=AdvanceAnimation(true);
    }
    private void ReplayAnimation(object sender,RoutedEventArgs e)=>RestartAnimation();
    private async Task<long?> ImagePage(int delta)
    {
        using var operation=browserWork.Enter();if(operation is null||closing)return null;
        if(selected is null||imagePageCount<=1)return null;
        int basis=requestedImagePage??imagePage,page=Math.Clamp(basis+delta,0,imagePageCount-1);if(page==basis)return null;
        requestedImagePage=page;var row=selected;ResetViewerGesture();prefetchStop.Cancel();
        selectionStop.Cancel();selectionStop.Dispose();selectionStop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);var token=selectionStop.Token;long current=++selection;
        viewerSizedSelection=current;
        PreparePreview();
        try
        {
            if(verifyPageBarrier is not null)await verifyPageBarrier(token);
            var reply=await previewWorker!.RequestPixels(SourcePath(row),"page",Context(row,current),new(1600,1200,PageIndex:page),token,Stamp(row),approvedCloud.Contains(CloudKey(row)));
            await PresentFit(reply,current,token);if(current!=selection||token.IsCancellationRequested)return null;
            imagePage=page;ImagePageLabel.Text=$"{page+1} / {imagePageCount}";previewReadySelection=current;FinishPreview();
            if(zoom>0)await LoadVisibleTiles();
        }
        catch(OperationCanceledException){}catch(Exception ex){if(current==selection)ShowPreviewError(ex);}
        finally{if(current==selection){requestedImagePage=null;FinishPreview();}}
        return current==selection&&!token.IsCancellationRequested&&imagePage==page?current:null;
    }
    private async void PreviousImagePage(object sender,RoutedEventArgs e)=>await ImagePage(-1);
    private async void NextImagePage(object sender,RoutedEventArgs e)=>await ImagePage(1);
    private async Task LoadMedia(string path,string kind,long current,CancellationToken token)
    {
        if(kind=="video"&&videoPresentationSelection==current)return;
        using var request=CancellationTokenSource.CreateLinkedTokenSource(token);
        mediaCoverStop=request;token=request.Token;
        try
        {
        if(verifyMediaCoverBarrier is not null)await verifyMediaCoverBarrier(token);
        token.ThrowIfCancellationRequested();
        long resources=imageResourceRevision;
        string signature=selectedProperties?.SourceSignature??throw new IOException("缺少文件版本信息。");
        bool allowCloud=selected is {} row&&approvedCloud.Contains(CloudKey(row));
        AudioTools.Visibility=kind=="audio"?Visibility.Visible:Visibility.Collapsed;
            string folder=Path.Combine(RuntimeDataDirectory,"temp","covers");Directory.CreateDirectory(folder);string output=Path.Combine(folder,Guid.NewGuid().ToString("N")+".png");
            int edge=kind=="video"?1024:512;
            try
            {
                var info=await media!.ReadCover(path,output,signature,prefetchSourceProbe,token,edge,allowCloud,WorkerPriority.Foreground);
                if(current!=selection||token.IsCancellationRequested||resources!=imageResourceRevision)return;
                string description=$"{info.VideoCodec??info.AudioCodec??"编码未知"} · {(info.DurationMs is {} ms?TimeSpan.FromMilliseconds(ms).ToString():"时长未知")}";
                if(info.VideoStream is null&&!info.HasCover){QualityLabel.Text="仅音频 · 无视频画面 · "+description;return;}
                var bitmap=await LoadLocalBitmap(output);
                try{await MediaTools.VerifySource(prefetchSourceProbe,path,signature,token,allowCloud);}
                catch{bitmap.Dispose();throw;}
                if(current!=selection||token.IsCancellationRequested||resources!=imageResourceRevision){bitmap.Dispose();return;}
                fitBitmap?.Dispose();fitBitmap=bitmap;
                sourceWidth=bitmap.SizeInPixels.Width;sourceHeight=bitmap.SizeInPixels.Height;
                zoom=0;pan=Vector2.Zero;rotation=0;
                QualityLabel.Text=(kind=="video"?"视频封面 · ":"")+description;
                ImageCanvas.Visibility=Visibility.Visible;ImageCanvas.Invalidate();UpdateViewerCursor();
            }
            finally{if(File.Exists(output))File.Delete(output);}
        }
        catch(Exception error) when(request.IsCancellationRequested)
        {
            // Playing or switching superseded this cover request. Its result
            // (including decoder failure) no longer owns the preview surface.
            if(error is not OperationCanceledException)scanLog?.Write("cancelled-cover-cleanup-error",new{request=current,type=error.GetType().FullName,error.HResult,message=error.Message});
            RecordPreviewStage(current,"coverCancelled");
        }
        finally{if(ReferenceEquals(mediaCoverStop,request))mediaCoverStop=null;}
    }
    private async Task<CanvasBitmap> LoadRenderedBitmap(ImageReply reply)
    {
        CanvasBitmap? bitmap=null;
        try
        {
            // This is the worker-owned local output, never the original source.
            // Close the native stream before releasing the worker asset. The path
            // overload retains a file lock; the managed adapter adds measured cost.
            verifyPreviewStage?.Invoke("bitmapLoadStart");
            bitmap=reply.Message.Pixels is {} pixels
                ?CreatePixelBitmap(pixels,reply.TakePixels())
                :await LoadLocalBitmap(reply.AssetPath!);verifyPreviewStage?.Invoke("bitmapLoadDone");
            return bitmap;
        }
        finally
        {
            try{if(previewWorker is not null)await previewWorker.ReleaseAsset(reply);verifyPreviewStage?.Invoke("assetReleased");}
            catch{bitmap?.Dispose();throw;}
        }
    }
    private async Task<CanvasBitmap> LoadLocalBitmap(string path,ICanvasResourceCreator? device=null)
    {
        using var stream=await Windows.Storage.Streams.FileRandomAccessStream.OpenAsync(path,Windows.Storage.FileAccessMode.Read);
        return await CanvasBitmap.LoadAsync(device??ImageCanvas,stream);
    }
    private CanvasBitmap CreatePixelBitmap(PixelPayload layout,byte[] pixels,ICanvasResourceCreator? device=null)
    {
        layout.Validate();
        if(pixels.Length!=layout.ByteLength)throw new InvalidDataException("Invalid bitmap payload length.");
        return CanvasBitmap.CreateFromBytes(device??ImageCanvas,pixels,layout.Width,layout.Height,
            Windows.Graphics.DirectX.DirectXPixelFormat.R8G8B8A8UIntNormalized,96,CanvasAlphaMode.Premultiplied);
    }
    private async Task PresentFit(ImageReply reply,long current,CancellationToken cancellation,Func<bool>? canPresent=null)
    {
        if(current!=selection||cancellation.IsCancellationRequested||canPresent?.Invoke()==false){await previewWorker!.ReleaseAsset(reply);cancellation.ThrowIfCancellationRequested();return;}
        RecordPreviewStage(current,"bitmap");
        var bitmap=await LoadRenderedBitmap(reply);if(current!=selection || cancellation.IsCancellationRequested||canPresent?.Invoke()==false){bitmap.Dispose();return;}
        DisplayFit(bitmap,reply.Message,current);
    }
    private void DisplayFit(CanvasBitmap bitmap,WorkerEnvelope message,long current)
    {
        ReplaceDisplayedBitmap(bitmap);verifyBitmapSelection=current;sourceWidth=message.Metadata!.Value.GetProperty("width").GetInt32();sourceHeight=message.Metadata.Value.GetProperty("height").GetInt32();rawPreviewOnly=message.Quality=="rawEmbedded";TrackDisplayedFit(message);ImageCanvas.Opacity=1;ApplyViewerSizing();
        RecordPreviewStage(current,"presented");
    }
    private void DrawImage(CanvasControl sender,CanvasDrawEventArgs args)
    {
        // Match the surface behind the canvas, which follows the active appearance.
        args.DrawingSession.Clear(PreviewSurface.Background is Microsoft.UI.Xaml.Media.SolidColorBrush surface?surface.Color:Microsoft.UI.ColorHelper.FromArgb(255,32,36,43));if(fitBitmap is null || sourceWidth<=0)return;
        double scale=EffectiveScale();Vector2 origin=new((float)((sender.ActualWidth-sourceWidth*scale)/2)+pan.X,(float)((sender.ActualHeight-sourceHeight*scale)/2)+pan.Y);
        var center=new Vector2((float)sender.ActualWidth/2,(float)sender.ActualHeight/2);args.DrawingSession.Transform=Matrix3x2.CreateRotation(rotation*(float)Math.PI/2,center);
        args.DrawingSession.DrawImage(fitBitmap,new Rect(origin.X,origin.Y,sourceWidth*scale,sourceHeight*scale));
        foreach(var pair in tiles){var size=pair.Value.SizeInPixels;args.DrawingSession.DrawImage(pair.Value,new Rect(origin.X+pair.Key.Item1*1024*scale,origin.Y+pair.Key.Item2*1024*scale,size.Width*scale,size.Height*scale));}
        args.DrawingSession.Transform=Matrix3x2.Identity;
        RecordPreviewDraw();
        if(verifyBitmapSelection==selection)verifyImageDrawn?.Invoke(selection);
    }
    private double EffectiveScale()
    {
        if(zoom>0)return zoom;
        double fit=Math.Min(ImageCanvas.ActualWidth/(rotation%2==0?sourceWidth:sourceHeight),ImageCanvas.ActualHeight/(rotation%2==0?sourceHeight:sourceWidth));
        return viewerScaleIntent==ViewerScaleIntent.Default?Math.Min(1/(Shell.XamlRoot?.RasterizationScale??1),fit):fit;
    }
    private bool FitContainsOriginalPixels()=>!rawPreviewOnly&&sourceWidth>0&&sourceHeight>0&&fitBitmap is {} bitmap
        &&bitmap.SizeInPixels.Width>=sourceWidth&&bitmap.SizeInPixels.Height>=sourceHeight;
    private async Task<TilePixels[]> ReadTileRun(FileRow row,TileRun run,int frame,long current,CancellationToken token,bool magnifier=false)
    {
        token.ThrowIfCancellationRequested();
        string path=SourcePath(row);
        verifyFullTileRequested?.Invoke(current,path);
        var reply=await previewWorker!.RequestPixels(path,"fullTile",Context(row,current),
            new(1024,1024,FrameIndex:frame,TileX:run.X,TileY:run.Y,PageIndex:imagePage,TileColumns:run.Columns),
            token,Stamp(row),approvedCloud.Contains(CloudKey(row)));
        try
        {
            if(!magnifier&&verifyTileReplyBarrier is {} barrier)await barrier(current,token);
            token.ThrowIfCancellationRequested();
            var layout=reply.Message.Pixels??throw new InvalidDataException("Missing original pixels.");
            var bytes=reply.TakePixels();
            return run.Columns==1?TilePixels.Split(layout,bytes,1,token):
                await Task.Run(()=>TilePixels.Split(layout,bytes,run.Columns,token),token);
        }
        finally{await previewWorker.ReleaseAsset(reply);}
    }
    private void PresentTileRun(Dictionary<(int,int),CanvasBitmap> target,TileRun run,TilePixels[] parts,TileRange? desired=null)
    {
        for(int i=0;i<parts.Length;i++)
        {
            var key=(run.X+i,run.Y);
            if(desired?.Contains(key.Item1,key.Item2)!=false&&!target.ContainsKey(key))target.Add(key,CreatePixelBitmap(parts[i].Layout,parts[i].Bytes));
        }
    }
    private async Task LoadVisibleTiles()
    {
        using var operation=browserWork.Enter();if(operation is null||closing)return;
        if(selected?.Item is null || selected.Kind!="image"||sourceWidth<=0 || zoom<=0||previewLoading||offlinePreview)return;long current=selection;var token=selectionStop.Token;
        bool animated=AnimationButton.Visibility==Visibility.Visible;if(animated)PauseAnimationForDetail();int frameIndex=animationFrameIndex;
        if(!await tileGate.WaitAsync(0)){tileReloadPending=true;return;}tileReloadPending=false;
        try
        {
            if(rawPreviewOnly){await EnsureEmbeddedRawResolution(selected,current,token);if(current==selection)QualityLabel.Text=$"相机预览 · {zoom*Shell.XamlRoot.RasterizationScale:P0} · {sourceWidth:N0} × {sourceHeight:N0}";return;}
            if(current!=selection||token.IsCancellationRequested)return;
            if(!animated&&FitContainsOriginalPixels())
            {
                foreach(var old in tiles.Values)old.Dispose();tiles.Clear();ImageCanvas.Invalidate();
                QualityLabel.Text=$"原始分辨率 · {zoom*Shell.XamlRoot.RasterizationScale:P0} · {sourceWidth:N0} × {sourceHeight:N0}";return;
            }
            tileReloadPending=false; // The range below includes any viewport changes during RAW development.
            var range=ImageViewport.VisibleTiles(sourceWidth,sourceHeight,ImageCanvas.ActualWidth,ImageCanvas.ActualHeight,EffectiveScale(),pan.X,pan.Y,rotation);
            int firstX=range.FirstX,firstY=range.FirstY,lastX=range.LastX,lastY=range.LastY;
            if(range.PixelBytes(checked((int)sourceWidth),checked((int)sourceHeight))>TileBitmapLimit)
            {
                foreach(var old in tiles.Values)old.Dispose();tiles.Clear();ImageCanvas.Invalidate();
                QualityLabel.Text="当前缩放使用适屏预览；放大后读取原始像素。";return;
            }
            QualityLabel.Text="正在读取原始分辨率…";
            foreach(var key in tiles.Keys.Where(k=>k.Item1<firstX || k.Item1>lastX || k.Item2<firstY || k.Item2>lastY).ToArray()){tiles[key].Dispose();tiles.Remove(key);}
            var visible=ImageViewport.VisibleTiles(sourceWidth,sourceHeight,ImageCanvas.ActualWidth,ImageCanvas.ActualHeight,EffectiveScale(),pan.X,pan.Y,rotation,padding:0);
            long device=imageResourceRevision;
            foreach(var run in ImageViewport.MissingRuns(range,visible,(x,y)=>tiles.ContainsKey((x,y)),animated||imagePageCount!=1?1:4))
            {
                var parts=await ReadTileRun(selected,run,animated?frameIndex:0,current,token);
                if(current!=selection||token.IsCancellationRequested||tileReloadPending||device!=imageResourceRevision||
                    zoom<=0||animated&&(animationRunning||frameIndex!=animationFrameIndex))return;
                PresentTileRun(tiles,run,parts);
                ImageCanvas.Invalidate();
            }
            QualityLabel.Text=$"原始分辨率 · {zoom*Shell.XamlRoot.RasterizationScale:P0} · {sourceWidth:N0} × {sourceHeight:N0}";
        }
        catch(OperationCanceledException){}
        catch(Exception ex){if(current==selection)ShowPreviewError(ex);}
        finally{tileGate.Release();if(tileReloadPending&&!closing){tileReloadPending=false;_=LoadVisibleTiles();}}
    }
    private async void Fit(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.ToggleFit);
    private async void Actual(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.Actual);
    private async void Rotate(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.Rotate);
    private void ContainerChanged(ListViewBase sender,ContainerContentChangingEventArgs e)
    {
        if(e.InRecycleQueue)
        {
            BindVisibleContainer(sender,e.ItemContainer,null);
            return;
        }
        if(!closing&&e.Item is DirectoryCard card){BindVisibleContainer(sender,e.ItemContainer,null);DemandDirectory(card);return;}
        if(closing||e.Item is not FileRow row||(!firstPageRows.Contains(row)&&(results is not {} source||source.IndexOf(row)<0)))return;
        BindVisibleContainer(sender,e.ItemContainer,row);ObserveThumbnailViewport(sender);QueueThumbnailViewport();
    }
    private void BindVisibleContainer(ListViewBase view,DependencyObject container,FileRow? row)
    {
        var key=(view,container);
        if(visibleContainers.TryGetValue(key,out var old))
        {
            if(ReferenceEquals(old,row))return;
            visibleContainers.Remove(key);
            if(--visibleConsumerCounts[old]==0)
            {
                verifyRowRecycling?.Invoke(old,"last-consumer");
                visibleConsumerCounts.Remove(old);visible.Remove(old);TrimTextExcerpts();
                // A group move temporarily recycles containers before the same
                // visible rows are realized at their restored scroll position.
                if(publicationRows?.Contains(old)!=true&&!IsProtectedPublicationRow(old))
                {
                    if(!IsDecodingThumbnail(old)&&thumbnailRequests.Remove(old,out var request)){request.Cancel();request.Dispose();}
                    if(propertyCancellations.TryGetValue(old,out var propertyCancellation))propertyCancellation.Cancel();
                    old.Thumbnail=null;
                }
            }
        }
        if(row is null)return;
        visibleContainers[key]=row;visibleConsumerCounts[row]=visibleConsumerCounts.GetValueOrDefault(row)+1;visible.Add(row);
    }
    private async Task LoadThumbnail(ListViewBase sender,FileRow row)
    {
        if(closing)return;
        if(sender==FilesList){await LoadRowProperties(row);return;}
        if(row.Thumbnail is null&&row.ThumbnailRetryPending)
        {
            if(thumbnailRequests.ContainsKey(row)||!IsThumbnailInViewport(sender,row)||!row.BeginThumbnailRetry(ThumbnailRetryNow))return;
        }
        if(row.Thumbnail is not null||row.ThumbnailError.Length>0||thumbnailRequests.ContainsKey(row)
            ||row.ThumbnailState==ThumbnailLoadState.Complete&&!(row.IsTextCard&&row.NeedsTextExcerpt)
            ||row.ThumbnailState==ThumbnailLoadState.Deferred&&(row.Item is null||!approvedCloud.Contains(CloudKey(row))))return;
        row.SetThumbnailState(ThumbnailLoadState.Queued);
        thumbnailWorkCount++;var request=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);thumbnailRequests[row]=request;var token=request.Token;string activeRoot=root,activeId=rootId;long activeEpoch=epoch,activeGeneration=generation;bool slot=false;ThumbnailCacheLease? cacheLease=null;ImageReply? produced=null;WorkerClient? decoder=null;string? coverAsset=null;
        long stageStart=verifyThumbnailStage is null?0:Stopwatch.GetTimestamp();
        bool pipeline=false;ImageReply? metadataReply=null;MediaMetadata? mediaMetadata=null;int excerptRequestedBytes=0;
        SnapshotItem? requestedItem=null;
        bool OwnsRequest()=>!closing&&activeId==rootId&&activeEpoch==epoch&&!token.IsCancellationRequested
            &&visible.Contains(row)&&(firstPageRows.Contains(row)||results?.Contains(row)==true)
            &&thumbnailRequests.TryGetValue(row,out var owner)&&ReferenceEquals(owner,request);
        bool OwnsRow()=>OwnsRequest()&&requestedItem is {} expected&&SameThumbnailObservation(expected,row.Item);
        void ReturnDecoder(){if(decodingThumbnails.TryGetValue(row,out var decoderOwner)&&ReferenceEquals(decoderOwner,request))decodingThumbnails.Remove(row);if(decoder is not null){thumbnailPool.Enqueue(decoder);decoder=null;}if(slot){thumbnailSlots.Release();slot=false;}}
        void ReturnPipeline(){if(pipeline){pipeline=false;thumbnailPipelines.Release();}}
        void Mark(string stage){if(verifyThumbnailStage is {} record){record(stage,Stopwatch.GetElapsedTime(stageStart).TotalMilliseconds);stageStart=Stopwatch.GetTimestamp();}}
        bool InViewport()=>IsThumbnailInViewport(sender,row);
        try
        {
            await thumbnailPipelines.WaitAsync(InViewport,token);pipeline=true;
            await EnsureCurrentRowLoaded(row,token);requestedItem=row.Item;Mark("page");
            if(!visible.Contains(row)||thumbnailWorker is null||!OwnsRow())return;
            var properties=await ResolveRow(row,activeId,token);Mark("properties");
            string kind=row.Kind,source=SourcePath(row),asset;
            if(row.IsTextCard)
            {
                ReturnDecoder();
                if(row.HasTextExcerpt)RememberTextExcerpt(row);
                if(properties.HydrationState=="placeholder"&&!approvedCloud.Contains(CloudKey(row))){row.SetThumbnailState(ThumbnailLoadState.Deferred);return;}
                if(!row.NeedsTextExcerpt)return;
                await textThumbnailSlot.WaitAsync(token);
                try
                {
                    if(!OwnsRow()||!row.NeedsTextExcerpt)return;
                    excerptRequestedBytes=row.TextLayout.ReadBytes;
                    var client=new RemoteTextClient(textThumbnailWorker!,source,new(activeId,activeEpoch,activeGeneration,1,row.Item!.Version,1),sourceStamp:Stamp(row),allowCloud:approvedCloud.Contains(CloudKey(row)));
                    verifyTextExcerptRead?.Invoke(row,excerptRequestedBytes);
                    var page=await client.ReadExcerpt(excerptRequestedBytes,token);
                    if(OwnsRow()){row.SetTextExcerpt(page.Text,excerptRequestedBytes,page.AtEnd);RememberTextExcerpt(row);}
                }
                finally{textThumbnailSlot.Release();}
                return;
            }
            if(kind is not ("image" or "video" or "audio"))return;
            var imageCache=thumbnailCache??throw new InvalidOperationException("缩略图缓存尚未初始化。");
            int edge=kind=="image"?ThumbnailCache.SelectEdge(ThumbnailSize.Value*Shell.XamlRoot.RasterizationScale):ThumbnailSize.Value*Shell.XamlRoot.RasterizationScale>512?1024:512;
            var stat=(Length:properties.LogicalBytes,Modified:properties.ModifiedUtcTicks);
            if(stat.Length!=row.Item!.Bytes)throw new IOException("文件已变化，请刷新目录。");
            string representation=kind=="video"?"videoCover":kind=="audio"?"audioCover":FileKinds.Raw.Contains(Path.GetExtension(source))?"rawEmbedded":"thumbnail";
            var cacheKey=new ThumbnailCacheKey(row.Item.EntryId,row.Item.Version,stat.Modified,stat.Length,edge,kind is "video" or "audio"?providerIdentity+"/"+MediaTools.CoverStrategyVersion:providerIdentity,representation,SourceSignature:properties.SourceSignature);
            if(verifyThumbnailReadBarrier is not null)await verifyThumbnailReadBarrier(row,token);
            var cached=FindThumbnailBitmap(cacheKey)??await imageCache.TryLoad(cacheKey,async lease=>
            {using var stream=lease.OpenRead();var image=new BitmapImage();await image.SetSourceAsync(stream.AsRandomAccessStream());return image;},token);Mark("cacheLookup");
            if(cached is not null)
            {
                if(OwnsRow()){row.Thumbnail=cached;RememberThumbnailBitmap(cacheKey,cached);row.SetThumbnailState(ThumbnailLoadState.Complete);ReturnPipeline();QueueThumbnailMetadata(row);}return;
            }
            if(properties.HydrationState=="placeholder"&&!approvedCloud.Contains(CloudKey(row))){row.SetThumbnailState(ThumbnailLoadState.Deferred);return;}
            ReturnPipeline();
            await thumbnailSlots.WaitAsync(InViewport,token);slot=true;Mark("queue");
            if(!OwnsRow())return;
            if(!HasThumbnailViewport(row)){request.Cancel();return;}
            decoder=thumbnailPool.Dequeue();decodingThumbnails[row]=request;row.SetThumbnailState(ThumbnailLoadState.Loading);
            if(kind=="image")
            {
                var reply=await decoder.Request(source,representation,new(activeId,activeEpoch,activeGeneration,1,row.Item!.Version,1),new(edge,edge,CompactThumbnail:true),token,Stamp(row),approvedCloud.Contains(CloudKey(row)));produced=reply;asset=reply.AssetPath!;Mark("decode");
                metadataReply=reply;if(!OwnsRow())return;var info=reply.Message.Metadata!.Value;row.DescribeImage(info.GetProperty("width").GetInt32(),info.GetProperty("height").GetInt32(),Path.GetExtension(source).TrimStart('.'));
            }
            else if(kind is "video" or "audio")
            {
                string directory=Path.Combine(RuntimeDataDirectory,"temp","covers");Directory.CreateDirectory(directory);asset=coverAsset=Path.Combine(directory,Guid.NewGuid().ToString("N")+".png");
                bool allowCloud=approvedCloud.Contains(CloudKey(row));
                var info=await media!.ReadCover(source,asset,properties.SourceSignature,prefetchSourceProbe,token,edge,allowCloud);
                if(!OwnsRow())return;
                mediaMetadata=info;
                if(info.VideoStream is null&&!info.HasCover)
                {
                    row.SetThumbnailState(ThumbnailLoadState.Complete);ReturnDecoder();ReturnPipeline();
                    QueueThumbnailMetadata(row,media:info);return;
                }
                await MediaTools.VerifySource(prefetchSourceProbe,source,properties.SourceSignature,token,allowCloud);
            }
            else return;
            var bitmap=new BitmapImage();using(var imageStream=File.OpenRead(asset)){await bitmap.SetSourceAsync(imageStream.AsRandomAccessStream());}
            if(!OwnsRow())return;
            row.Thumbnail=bitmap;RememberThumbnailBitmap(cacheKey,bitmap);
            Mark("bitmap");
            // Publishing does not wait for the optional disk cache. The decoder
            // retains its asset until the bounded cache copy has finished.
            var cacheWrite=await imageCache.StoreOptional(cacheKey,asset,token);cacheLease=cacheWrite.Lease;Mark("cacheStore");
            if(cacheWrite.Warning is not null)RecordWebView("ThumbnailCache: "+cacheWrite.Warning);
            // Decode/asset ownership ends before optional catalog enrichment.
            if(produced is not null){await decoder!.ReleaseAsset(produced);produced=null;}
            ReturnDecoder();ReturnPipeline();
            if(OwnsRow()){row.SetThumbnailState(ThumbnailLoadState.Complete);QueueThumbnailMetadata(row,metadataReply,mediaMetadata);}
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){}
        catch(Exception ex)
        {
            if(OwnsRow()||(requestedItem is null&&OwnsRequest()))
            {
                // An inner source-read deadline is a failure, not a navigation
                // cancellation. It must back off rather than immediately requeue.
                var failure=ex is OperationCanceledException?new TimeoutException("文件读取超时。",ex):ex;
                row.FailThumbnail(failure,row.Thumbnail is null&&ThumbnailRecovery.CanRetry(failure),ThumbnailRetryNow);
            }
        }
        finally
        {
            try
            {
                cacheLease?.Dispose();
                if(coverAsset is not null&&File.Exists(coverAsset))File.Delete(coverAsset);
                if(produced is not null)await decoder!.ReleaseAsset(produced);
                if(verifyThumbnailCleanupBarrier is not null)await verifyThumbnailCleanupBarrier(row);
            }
            catch(Exception ex){if(OwnsRequest())ShowError(ex);else RecordWebView($"Retired thumbnail cleanup failed: {ex.GetType().Name} 0x{ex.HResult:X8}");}
            finally
            {
                ReturnDecoder();ReturnPipeline();
                if(thumbnailRequests.TryGetValue(row,out var value)&&ReferenceEquals(value,request))
                {
                    thumbnailRequests.Remove(row);
                    if(row.ThumbnailState is ThumbnailLoadState.Queued or ThumbnailLoadState.Loading)
                    {
                        bool settled=!token.IsCancellationRequested&&(row.Thumbnail is not null||row.ThumbnailError.Length>0
                            ||row.IsTextCard&&!row.NeedsTextExcerpt||row.Item is not null&&row.Kind is not ("image" or "video" or "audio" or "text" or "markdown"));
                        row.SetThumbnailState(settled?ThumbnailLoadState.Complete:ThumbnailLoadState.None);
                    }
                    request.Dispose();
                    if(row.ThumbnailError.Length==0&&row.ThumbnailState==ThumbnailLoadState.Complete)row.CompleteThumbnailRecovery();
                    if(row.ThumbnailState==ThumbnailLoadState.None&&HasThumbnailViewport(row))QueueThumbnailViewport();
                }
                ScheduleThumbnailRecovery();
                if(--thumbnailWorkCount==0&&closing)thumbnailsIdle.TrySetResult();
                if(excerptRequestedBytes>0&&!closing&&!token.IsCancellationRequested&&visible.Contains(row)&&row.NeedsTextExcerpt&&row.ThumbnailError.Length==0)_=LoadThumbnail(sender,row);
            }
        }
    }
    private async Task LoadRowProperties(FileRow row,bool refresh=false)
    {
        using var operation=browserWork.Enter();
        if(operation is null||closing||!refresh&&(row.DemandedPropertiesLoaded||row.DemandedPropertiesFailed))return;
        string id=rootId;long requestedRoot=rootChangeVersion;
        do
        {
        if(refresh)propertyRefreshPending.Add(row);
        if(!propertyRequests.Add(row)){if(propertyCancellations.TryGetValue(row,out var pending)&&pending.IsCancellationRequested)propertyRetryPending.Add(row);return;}
        row.DemandedPropertiesLoaded=false;row.DemandedPropertiesFailed=false;
        using var request=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        propertyCancellations[row]=request;
        var token=request.Token;bool slot=false;
        try
        {
            await EnsureCurrentRowLoaded(row,token);
            await propertySlots.WaitAsync(()=>HasThumbnailViewport(row),token);slot=true;
            do
            {
                propertyRefreshPending.Remove(row);
                if(!visible.Contains(row)||id!=rootId||!(firstPageRows.Contains(row)||results?.Contains(row)==true))break;
                token.ThrowIfCancellationRequested();
                await ResolveRow(row,id,token);
                await ReadDemandedMetadata(row,token);
                if(!token.IsCancellationRequested)await ResolveRow(row,id,token);
                if(verifyVideoPropertiesRead is not null)await verifyVideoPropertiesRead(token);
                row.DemandedPropertiesLoaded=true;
            }while(propertyRefreshPending.Contains(row));
        }
        catch(OperationCanceledException){}
        catch(Exception ex){if(!token.IsCancellationRequested){row.DemandedPropertiesFailed=true;ShowError(ex);}}
        finally
        {
            propertyCancellations.Remove(row);propertyRequests.Remove(row);propertyRefreshPending.Remove(row);if(slot)propertySlots.Release();
            refresh=propertyRetryPending.Remove(row);
            if(token.IsCancellationRequested&&HasThumbnailViewport(row))QueueThumbnailViewport();
        }
        // The per-attempt CTS leaves scope before another attempt starts. One
        // owned operation covers the loop and shutdown waits for that owner.
        }
        while(refresh&&!closing&&requestedRoot==rootChangeVersion&&id==rootId&&visible.Contains(row)&&(firstPageRows.Contains(row)||results?.Contains(row)==true));
    }
    private void CancelObsoleteThumbnails(VirtualResults next)
    {
        foreach(var (row,request) in thumbnailRequests.ToArray())
        {
            // A loaded, unchanged row owns its decode independently of the retired
            // snapshot. Only unfinished page reads need rebinding to the new page cache.
            if(next.Contains(row))continue;
            thumbnailRequests.Remove(row);request.Cancel();request.Dispose();
        }
    }
    private void CancelThumbnails()
    {
        thumbnailRetryTimer?.Stop();
        CancelThumbnailMetadata();
        ClearTextExcerpts();
        firstPageRows.Clear();
        firstPageSequence=[];firstPageFilter=null;
        foreach(var token in thumbnailRequests.Values){token.Cancel();token.Dispose();}
        thumbnailRequests.Clear();
        propertyRetryPending.Clear();foreach(var request in propertyCancellations.Values)request.Cancel();
        foreach(var row in visible){row.Thumbnail=null;row.SetThumbnailState(ThumbnailLoadState.None);}
        visible.Clear();visibleContainers.Clear();visibleConsumerCounts.Clear();
    }
    private void ClearImage(){displayedFit=null;pendingAnimationBitmap?.Dispose();pendingAnimationBitmap=null;fitBitmap?.Dispose();fitBitmap=null;foreach(var tile in tiles.Values)tile.Dispose();tiles.Clear();sourceWidth=sourceHeight=0;zoom=0;pan=Vector2.Zero;ImageCanvas.Invalidate();}
    private async Task RecordMetadata(FileRow row,ImageReply reply,CancellationToken cancellation)
    {
        if(reply.Message.Quality=="rawEmbedded" || catalog is null || row.Item is not {} item)return;
        var data=reply.Message.Metadata!.Value;var context=reply.Message.Context!;
        int pages=data.GetProperty("pages").GetInt32();
        bool applied=await catalog.ApplyImageMetadata(item.EntryId,item.Version,SourceRootId(row),SourceRootEpoch(row),data.GetProperty("width").GetInt32(),data.GetProperty("height").GetInt32(),data.GetProperty("format").GetString()!,data.GetProperty("isRaw").GetBoolean(),data.GetProperty("isAnimated").GetBoolean(),data.GetProperty("provider").GetString()!,cancellation,pages);
        if(applied&&SameThumbnailObservation(item,row.Item)&&pages>1&&!data.GetProperty("isRaw").GetBoolean()&&!data.GetProperty("isAnimated").GetBoolean()&&rootId==context.RootId&&epoch==context.RootEpoch)
        {
            var properties=await ResolveRow(row,context.RootId,cancellation);
            if(!SameThumbnailObservation(item,row.Item))return;
            row.Thumbnail=null;
            if(ReferenceEquals(row,selected))selectedProperties=properties;
        }
    }
    private Task LoadText(long offset,long current,CancellationToken cancellation)
    {
        if(selected is null||current!=selection||closing)return Task.CompletedTask;
        return ReadTextWindow(offset,current,BeginTextNavigation(cancellation));
    }
    private async Task ReadTextWindow(long offset,long current,TextNavigation navigation)
    {
        if(selected is null||current!=selection||!OwnsTextNavigation(navigation))return;
        long sessionVersion=textSessionGeneration,windowVersion=navigation.Generation;var client=CurrentTextClient();var token=navigation.Token;
        if(verifyTextWindowBarrier is not null)await verifyTextWindowBarrier(token);
        var page=await client.ReadWindow(offset,32*1024,token);
        if(verifyTextWindowReadBarrier is not null)await verifyTextWindowReadBarrier(token);
        if(current!=selection||sessionVersion!=textSessionGeneration||windowVersion!=textWindowGeneration||token.IsCancellationRequested)return;previousSearch=null;displayedText=page;textStart=page.Start;textNext=page.Next;TextContent.Text=page.Text;MarkdownHost.Visibility=Visibility.Collapsed;TextScroll.Visibility=Visibility.Visible;TextOffset.Value=page.Start;TextScroll.ChangeView(0,0,null,true);QualityLabel.Text=$"{page.Encoding} · 字节 {page.Start:N0}–{page.Next:N0} / {page.Length:N0}";UpdateReaderControls();
        previewFailure=null;if(!previewLoading&&loadingBadge is not null)loadingBadge.Visibility=Visibility.Collapsed;
        RecordPreviewStage(current,"textPresented");scanLog?.Write("text-window",new{request=current,encoding=page.Encoding,page.Start,page.Next,page.Length});
    }
    private async void TextNext(object sender,RoutedEventArgs e)=>await PageReader(1);
    private async void TextPrevious(object sender,RoutedEventArgs e)=>await PageReader(-1);
    private async void TextJump(object sender,RoutedEventArgs e)
    {
        long current=selection,sessionVersion=textSessionGeneration,windowVersion=textWindowGeneration;
        try{var jump=LoadText(checked((long)TextOffset.Value),current,selectionStop.Token);windowVersion=textWindowGeneration;await jump;}
        catch(OperationCanceledException){}
        catch(Exception ex){if(current==selection&&sessionVersion==textSessionGeneration&&windowVersion==textWindowGeneration&&!closing)ShowPreviewError(ex);}
    }
    private async void TextSearch(object sender,RoutedEventArgs e)=>await SearchNextText();
    private async Task SearchNextText()
    {
        long current=selection,sessionVersion=textSessionGeneration;CancellationToken presentation=textPresentationStop.Token;
        try{var search=FindText();presentation=textPresentationStop.Token;await search;}
        catch(OperationCanceledException){}catch(Exception ex){if(current==selection&&sessionVersion==textSessionGeneration&&!presentation.IsCancellationRequested&&!closing)ShowPreviewError(ex);}
    }
    private async void ChangeTextEncoding(object sender,SelectionChangedEventArgs e)
    {
        if(TextEncoding.SelectedItem is not ComboBoxItem item||restoringTextEncoding)return;textEncoding=item.Tag.ToString()=="auto"?null:item.Tag.ToString();
        if(selected?.Item is null||selected.Kind is not ("text" or "markdown"))return;long current=selection,offset=textStart,sessionVersion=textSessionGeneration+1;bool rendered=MarkdownPresentationRequested||MarkdownHost.Visibility==Visibility.Visible;
        try{await ResetTextSession();await LoadText(offset,current,selectionStop.Token);if(current!=selection||sessionVersion!=textSessionGeneration)return;await StartTextIndex(current,selectionStop.Token);if(rendered)await LoadMarkdown(current,selectionStop.Token);}
        catch(OperationCanceledException){}catch(Exception ex){if(current==selection&&sessionVersion==textSessionGeneration&&!closing)ShowPreviewError(ex);}
    }
    private async void ToggleMarkdown(object sender,RoutedEventArgs e)
    {
        if(MarkdownPresentationRequested||MarkdownHost.Visibility==Visibility.Visible)
        {BeginOriginalTextPresentation();}
        else if(selected is not null&&selected.Kind=="markdown")await LoadMarkdown(selection,selectionStop.Token);
        UpdateReaderControls();
    }
    private async Task LoadMarkdown(long current,CancellationToken token)
    {
        if(selected?.Item is null||contentWorker is null||current!=selection||closing||token.IsCancellationRequested)return;
        var documentRow=selected;string document=SourcePath(documentRow),documentRoot=SourceRootPath(documentRow),documentRootId=SourceRootId(documentRow);long documentEpoch=SourceRootEpoch(documentRow);
        // A newly requested rendered view owns presentation from this point;
        // older original-text reads must not restore their window afterwards.
        CancelOriginalTextPresentation();
        CancelMarkdownPresentation();
        var presentation=CancellationTokenSource.CreateLinkedTokenSource(token,textSessionStop.Token,lifetime.Token);
        markdownPresentationStop=presentation;token=presentation.Token;UpdateReaderControls();
        bool OwnsPresentation()=>!closing&&current==selection&&!token.IsCancellationRequested&&ReferenceEquals(markdownPresentationStop,presentation);
        ImageReply? reply=null;bool entered=false,initializing=false;string markdownStage="render";
        try
        {
            await markdownLoadGate.WaitAsync(token);entered=true;if(!OwnsPresentation())return;
            markdownLoading=true;ScheduleMarkdownRelease();
            reply=await contentWorker.RenderMarkdown(document,Context(documentRow,current),token,textEncoding,Stamp(documentRow),approvedCloud.Contains(CloudKey(documentRow)));if(!OwnsPresentation())return;
            ResetMarkdownResources();
            foreach(var resource in reply.Message.Metadata!.Value.GetProperty("resources").EnumerateArray())
            {
                string key=resource.GetProperty("token").GetString()!;
                markdownResources.Add(key,new(documentRoot,document,resource.GetProperty("relativeUrl").GetString()!,resource.GetProperty("kind").GetString()=="video",new(documentRootId,documentEpoch,generation,current,1,1),current,token));
            }
            if(markdown is null)
            {
                initializing=true;markdown=new WebView2();markdown.PreviewKeyDown+=MarkdownPreviewKeyDown;var view=markdown;verifyMarkdownViewCreated?.Invoke(view);MarkdownHost.Content=markdown;MarkdownHost.Visibility=Visibility.Visible;
                markdownStage="environment";var environment=await CreateMarkdownEnvironment(token);if(!OwnsPresentation())return;
                if(Environment.GetCommandLineArgs().Contains("--diagnostic-ui"))
                {
                    view.CoreWebView2Initialized+=(_,e)=>RecordWebView($"MarkdownController initialized time={DateTimeOffset.UtcNow:O} error={e.Exception?.GetType().Name} hresult={e.Exception?.HResult:X8} message={e.Exception?.Message}");
                    RecordWebView($"MarkdownController begin time={DateTimeOffset.UtcNow:O} loaded={view.IsLoaded} rooted={view.XamlRoot is not null} hostVisibility={MarkdownHost.Visibility}");
                }
                markdownStage="controller";markdownControllerInitialization=view.EnsureCoreWebView2Async(environment).AsTask();await markdownControllerInitialization.WaitAsync(TimeSpan.FromSeconds(5),token);
                token.ThrowIfCancellationRequested();var core=markdown.CoreWebView2;
                if(Environment.GetCommandLineArgs().Contains("--diagnostic-ui"))RecordWebView($"MarkdownController ready time={DateTimeOffset.UtcNow:O} pid={core.BrowserProcessId}");
                ConfigureMarkdownView(view,environment);
                initializing=false;
            }
            if(verifyMarkdownNavigationBarrier is not null)await verifyMarkdownNavigationBarrier(token);
            if(!OwnsPresentation())return;
            markdownStage="navigation";var documentBytes=await File.ReadAllBytesAsync(reply.AssetPath!,token);if(!OwnsPresentation())return;
            markdownDocument=documentBytes;markdownDocumentUrl="https://folderlens.local/document/"+Guid.NewGuid().ToString("N");navigationComplete=new(TaskCreationOptions.RunContinuationsAsynchronously);
            markdown.CoreWebView2.Navigate(markdownDocumentUrl);MarkdownHost.Visibility=Visibility.Visible;TextScroll.Visibility=Visibility.Collapsed;QualityLabel.Text="正在显示 Markdown…";
            if(!await navigationComplete.Task.WaitAsync(TimeSpan.FromSeconds(5),token))throw new IOException("Markdown 导航失败。");
            if(!OwnsPresentation())return;await ApplyMarkdownTextSize();if(!OwnsPresentation())return;
            await markdown.CoreWebView2.ExecuteScriptAsync(MarkdownViewportScript);if(OwnsPresentation())QualityLabel.Text="Markdown 排版 · 未加载网络资源";
        }
        catch(OperationCanceledException){}
        catch(Exception ex)
        {
            bool currentPresentation=OwnsPresentation();
            RecordWebView($"MarkdownFailure stage={markdownStage} type={ex.GetType().Name}");scanLog?.Write("markdown-failure",new{stage=markdownStage,type=ex.GetType().Name,ex.HResult,current,stillSelected=current==selection,currentPresentation});
            if(entered){ReleaseMarkdownView();initializing=false;}
            if(currentPresentation){CancelMarkdownPresentation();MarkdownHost.Visibility=Visibility.Collapsed;TextScroll.Visibility=Visibility.Visible;QualityLabel.Text=$"无法按排版显示，已改为纯文本。{UserMessages.Error(ex)}";}
        }
        finally
        {
            try{if(entered&&initializing)ReleaseMarkdownView();if(reply is not null)await contentWorker.ReleaseAsset(reply);}
            finally{if(entered){markdownLoading=false;UpdateReaderControls();ScheduleMarkdownRelease();markdownLoadGate.Release();}}
        }
    }
    private void RecordWebView(string message){if(!DevelopmentDiagnostics.Enabled)return;if(webviewEvents.Count>=128)webviewEvents.RemoveAt(0);webviewEvents.Add(message);}
    private void Navigate(int delta){AcceptBrowserInteraction(changesViewport:true);int count=results?.Count??firstPageSequence.Length;if(count==0)return;int index=selected is null?(delta<0?count-1:0):Math.Clamp((int)selected.Ordinal+delta,0,count-1);var row=results is not null?(FileRow)results[index]!:firstPageSequence[index];RevealBrowserRow(row);ActiveBrowser.SelectedItem=row;if(!immersive)ActiveBrowser.ScrollIntoView(row);if(viewerTop?.Visibility==Visibility.Visible&&viewerStrip is not null){viewerStrip.SelectedIndex=index;viewerStrip.ScrollIntoView(row);}}
    private async void Previous(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.Previous);
    private async void Next(object sender,RoutedEventArgs e)=>await RunViewerAction(ViewerAction.Next);
    private void CopyPath(object sender,RoutedEventArgs e){if(selected is null)return;try{writePreviewClipboard(SourcePath(selected));}catch(Exception error){ShowError(error);}}
    private async void Reveal(object sender,RoutedEventArgs e)
    {
        if(selected is not {} row)return;
        long current=selection;var token=selectionStop.Token;
        try{await ShellFileLocation.Reveal(SourcePath(row),token);}
        catch(OperationCanceledException){}
        catch(Exception ex)
        {
            scanLog?.Write("reveal-error",new{type=ex.GetType().Name,ex.HResult,current,stillSelected=current==selection});
            if(current==selection&&!closing)ShowError(ex);
        }
    }
    private async void ExternalOpen(object sender,RoutedEventArgs e)
    {
        if(selected is not {Item:not null} row||catalog is not {} store)return;
        long current=selection,sourceEpoch=epoch;string sourceRoot=root,sourceId=rootId;var token=selectionStop.Token;
        try
        {
            await ResolveRow(row,sourceId,token);
            if(current!=selection||sourceEpoch!=epoch||sourceId!=rootId||closing||token.IsCancellationRequested)return;
            if(!await EnsureCloudRead(row,current)||closing)return;
            var target=await ExternalFileLaunch.Resolve(store,prefetchSourceProbe,SourceRootPath(row),SourceRootId(row),row.Item.EntryId,row.Item.Version,approvedCloud.Contains(CloudKey(row)),token);
            if(current!=selection||sourceEpoch!=epoch||sourceId!=rootId||sourceRoot!=root||closing||token.IsCancellationRequested)return;
            if(target.Kind is "video" or "audio")StartPlayer(target.Path);
            else Process.Start(ExternalFileLaunch.CreateStartInfo(target.Path,null));
        }
        catch(OperationCanceledException){}
        catch(Exception ex){if(current==selection&&!closing)ShowError(ex);}
    }
    private async void OpenSelected(object sender,DoubleTappedRoutedEventArgs e)
    {
        if(sender is ListViewBase view&&SelectedDirectory(view) is {} directory)
        {
            e.Handled=true;
            await ActivateDirectoryAt(view,e.OriginalSource as DependencyObject,directory);
            return;
        }
        if(selected is null)return;if(selected.Kind=="image")await EnterFullScreen();else if(selected.Kind is "text" or "markdown")await SetImmersive(true);else if(selected.Kind=="audio")PlayAudio(sender,new());else if(selected.Kind=="video"&&internalVideoByDefault){await SetImmersive(true);await PlayVideoCore();}else ExternalOpen(sender,new RoutedEventArgs());}
    private async void SaveView(object sender,RoutedEventArgs e)
    {
        try
        {
            var filter=CurrentFilter();var views=await settings!.Load<Dictionary<string,SavedView>>("views.json")??[];var name=new TextBox{Header="浏览设置名称",Text="我的浏览设置",MaxLength=100};var dialog=new ContentDialog{XamlRoot=Shell.XamlRoot,Title="保存浏览设置",Content=name,PrimaryButtonText="保存",CloseButtonText="取消"};if(await dialog.ShowAsync()!=ContentDialogResult.Primary||string.IsNullOrWhiteSpace(name.Text))return;
            if(views.ContainsKey(name.Text)){var confirm=new ContentDialog{XamlRoot=Shell.XamlRoot,Title="替换同名浏览设置？",Content=name.Text,PrimaryButtonText="替换",CloseButtonText="取消"};if(await confirm.ShowAsync()!=ContentDialogResult.Primary)return;}
            var captured=CaptureView();await settings.Update<Dictionary<string,SavedView>>("views.json",latest=>
            {
                latest??=[];
                if(views.TryGetValue(name.Text,out var expected))RequireUnchangedSavedView(latest,name.Text,expected);
                else if(latest.ContainsKey(name.Text))throw new InvalidOperationException("同名浏览设置刚刚被保存，请重新确认是否替换。");
                latest[name.Text]=captured;return latest;
            });Status.Text="浏览设置已保存。";
        }catch(Exception ex){ShowError(ex);}
    }
    private async void RestoreView(object sender,RoutedEventArgs e)
    {
        try{await ManageViews();}catch(Exception ex){ShowError(ex);}
    }
    private static void SelectTag(ComboBox box,string tag){foreach(ComboBoxItem item in box.Items)if(item.Tag.ToString()==tag){box.SelectedItem=item;break;}}
    public sealed record SavedView(string Root,FilterSpec Filter,string? SelectedPath=null,double ScrollOffset=0,bool Details=false,string? ScrollAnchorPath=null,PreviewBookmark? Preview=null)
    {
        public bool? Ordinary {get;init;}
        public string? SelectedDirectoryPath {get;init;}
    }
    private void ShowError(Exception ex){if(!closing)Status.Text=$"操作未完成：{UserMessages.Error(ex)}";}
    private void ShowPreviewError(Exception ex)
    {
        RecordPreviewFailure(ex);
        if(!closing&&ReportDeviceLoss(ex))return;
        if(closing)return;
        if(ex is CloudFileRequiresApprovalException&&cloudPreviewButton is not null)cloudPreviewButton.Visibility=Visibility.Visible;
        previewFailure=$"无法预览：{UserMessages.Error(ex)}";QualityLabel.Text=previewFailure;
        if(loadingBadge is not null){loadingText!.Text=previewFailure;loadingBadge.Visibility=Visibility.Visible;}
    }
    private bool finalWindowClose;
    private Task? shutdownTask;
    private void OnClosing(Microsoft.UI.Windowing.AppWindow sender,Microsoft.UI.Windowing.AppWindowClosingEventArgs args)
    {
        if(finalWindowClose)return;
        args.Cancel=true;
        if(!browserBuilt){lifetime.Cancel();return;}
        _=RequestShutdown();
    }
    private Task RequestShutdown()=>shutdownTask??=Shutdown();
    private async Task Shutdown()
    {
        closing=true;controlsReady=false;scanLogTimer?.Stop();DatabaseExecutor.OperationMeasured=null;WorkerResources.Shared.MemoryPressure-=OnPrefetchMemoryPressure;var retired=browserWork.Stop();
        async Task Cleanup(Func<Task> action){try{await action();}catch(OperationCanceledException){}catch(Exception ex){RecordWebView("ShutdownError "+ex.GetType().Name+" "+ex.HResult);}}
        try
        {
            SavedView? lastSession=null;await Cleanup(()=>{lastSession=CaptureClosingView();return Task.CompletedTask;});
            foreach(Action action in new Action[]{()=>lifetime.Cancel(),()=>scanStop.Cancel(),()=>queryStop.Cancel(),()=>selectionStop.Cancel(),()=>prefetchStop.Cancel(),()=>physicalTreeStop.Cancel(),()=>ResetViewerGesture(),()=>fitResizeTimer?.Stop(),()=>viewerIdleTimer?.Stop(),()=>viewerGroupTimer?.Stop(),CancelThumbnails,DetachThumbnailViewports,()=>textThumbnailResizeTimer?.Stop(),()=>searchTimer?.Stop(),()=>slideTimer?.Stop(),()=>monitor?.Dispose(),()=>animationTimer?.Stop(),StopVideo,StopAudio})
                await Cleanup(()=>{action();return Task.CompletedTask;});
            await Cleanup(CloseCapacityWindow);
            if(lastSession is not null)await Cleanup(()=>SaveLastSession(lastSession));if(settings is not null)await Cleanup(()=>settings.Save("desktop.json",new DesktopState(ThumbnailSize.Value,gridShowPaths,PreviewColumn.Width.Value,DetailsMode.IsChecked==true,treeFraction)));
            await Cleanup(()=>retired);
            await Cleanup(ReleaseDirectoryPages);
            await Cleanup(RetireBackgroundScans);if(scanLog is not null)await Cleanup(()=>scanLog.DisposeAsync().AsTask());
            await Cleanup(DisposeMarkdownView);await Cleanup(DisposeTextSession);
            foreach(var task in new[]{scanTask,metadataTask,prefetchTask,capabilityTask,treeRefreshTask,physicalTreeTask,driveLabelsTask})if(task is not null)await Cleanup(()=>task);
            if(thumbnailWorkCount>0)await Cleanup(()=>thumbnailsIdle.Task);
            PruneTreeRequests(all:true);
            await Cleanup(()=>{results?.Dispose();results=null;ClearPrefetchedImages();ClearImage();ImageCanvas.RemoveFromVisualTree();return Task.CompletedTask;});
            if(catalog is not null&&resultHandle is {} displayed){resultHandle=null;await Cleanup(()=>catalog.ReleaseSnapshot(displayed.Id));}
            if(verifyClosingState is not null)await Cleanup(verifyClosingState);
            await Cleanup(()=>prefetchSourceProbe.DisposeAsync().AsTask());
            foreach(var worker in new[]{prefetchWorker,previewWorker,thumbnailWorker,secondThumbnailWorker,metadataWorker,contentWorker,textThumbnailWorker,classificationWorker,quickPictureWorker,quickDocumentWorker}.Concat(extraThumbnailWorkers))if(worker is not null)await Cleanup(()=>worker.DisposeAsync().AsTask());
            if(thumbnailCache is not null)await Cleanup(()=>thumbnailCache.DisposeAsync().AsTask());
            if(browsingStorage is not null&&markdownRuntimeRetirement.IsCompletedSuccessfully)await Cleanup(()=>browsingStorage.DisposeAsync().AsTask());
            else if(catalog is not null){await Cleanup(()=>catalog.DisposeAsync().AsTask());if(browsingStorage is not null)RecordWebView("MarkdownRuntime not retired; retaining temporary session directory");}
        }
        finally{try{if(DevelopmentDiagnostics.Enabled&&Environment.GetCommandLineArgs().Contains("--diagnostic-ui"))await File.WriteAllLinesAsync(Path.Combine(dataDirectory,"webview-events.log"),webviewEvents);}finally{if(InstanceBroker is not null)await InstanceBroker.DisposeAsync();finalWindowClose=true;Close();Application.Current.Exit();}}
    }
}
