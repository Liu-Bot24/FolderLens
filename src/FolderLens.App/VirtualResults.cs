using System.Collections;
using FolderLens.Core;
using CommunityToolkit.Mvvm.ComponentModel;
using FolderLens.Infrastructure;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml;

namespace FolderLens.App;

public enum ThumbnailLoadState { None,Queued,Loading,Deferred,Complete,RetryWaiting }

public sealed class FileRow : ObservableObject
{
    internal bool DemandedPropertiesLoaded {get;set;}
    internal bool DemandedPropertiesFailed {get;set;}
    public long Ordinal {get;private set;}
    private string name="加载中…",path="",detail="",cardInfo="";
    private ImageSource? thumbnail;
    private ThumbnailLoadState thumbnailState;
    public ThumbnailLoadState ThumbnailState=>thumbnailState;
    public string ThumbnailStatus=>thumbnailState switch
    {
        ThumbnailLoadState.Queued=>"等待加载",
        ThumbnailLoadState.Loading=>"正在加载…",
        ThumbnailLoadState.Deferred=>"在线文件 · 打开后读取",
        ThumbnailLoadState.RetryWaiting=>"等待重试…",
        _=>""
    };
    public Visibility ThumbnailStatusVisibility=>Thumbnail is null&&ThumbnailError.Length==0&&ThumbnailStatus.Length>0?Visibility.Visible:Visibility.Collapsed;
    public void SetThumbnailState(ThumbnailLoadState state)
    {
        if(!SetProperty(ref thumbnailState,state))return;
        OnPropertyChanged(nameof(ThumbnailState));OnPropertyChanged(nameof(ThumbnailStatus));OnPropertyChanged(nameof(ThumbnailStatusVisibility));
    }
    private bool isCollected,quickCollectBusy;
    public bool IsCollected=>isCollected;
    public string CollectionGlyph=>isCollected?"\uE735":"\uE734";
    public string CollectionHint=>isCollected?"取消收藏（从所有收藏夹移除）":"快速收藏";
    public bool QuickCollectEnabled=>Item is not null&&!quickCollectBusy;
    public void SetCollected(bool value){if(SetProperty(ref isCollected,value)){OnPropertyChanged(nameof(IsCollected));OnPropertyChanged(nameof(CollectionGlyph));OnPropertyChanged(nameof(CollectionHint));}}
    public void SetQuickCollectBusy(bool value){quickCollectBusy=value;OnPropertyChanged(nameof(QuickCollectEnabled));}
    private string textExcerpt="";
    private int textExcerptBytes;
    private bool textExcerptAtEnd;
    public bool HasTextExcerpt=>textExcerptBytes>0;
    public bool IsTextCard=>Kind is "text" or "markdown";
    public TextThumbnailLayout TextLayout=>TextThumbnailLayout.ForWidth(CardWidth);
    public bool NeedsTextExcerpt=>IsTextCard&&TextLayout.ReadBytes>0&&!textExcerptAtEnd&&textExcerptBytes<TextLayout.ReadBytes;
    public string TextExcerpt=>TextLayout.Display(textExcerpt);
    public int TextExcerptLines=>Math.Max(1,TextLayout.Lines);
    public Visibility TextExcerptVisibility=>IsTextCard&&TextLayout.Lines>0&&textExcerpt.Length>0&&ThumbnailError.Length==0?Visibility.Visible:Visibility.Collapsed;
    public void SetTextExcerpt(string text,int bytes,bool atEnd)
    {textExcerpt=text;textExcerptBytes=bytes;textExcerptAtEnd=atEnd;NotifyTextExcerpt();}
    private void NotifyTextExcerpt()
    {OnPropertyChanged(nameof(TextExcerpt));OnPropertyChanged(nameof(TextExcerptLines));OnPropertyChanged(nameof(TextExcerptVisibility));OnPropertyChanged(nameof(FileIconVisibility));}
    private bool audioOnly;
    public bool IsAudioOnly {get=>audioOnly;private set{if(SetProperty(ref audioOnly,value)){OnPropertyChanged(nameof(AudioOnlyVisibility));OnPropertyChanged(nameof(FileIconVisibility));}}}
    public Visibility AudioOnlyVisibility=>IsAudioOnly&&Thumbnail is null&&ThumbnailError.Length==0?Visibility.Visible:Visibility.Collapsed;
    // The common row never needs a failure message, reason or retry timer.
    private sealed class ThumbnailFailure
    {
        public ThumbnailRecovery? Recovery;
        public string Reason="",Message="";
    }
    private ThumbnailFailure? failure;
    public string ThumbnailError
    {
        get=>failure?.Message??"";
        private set
        {
            if(failure is null&&value.Length==0)return;
            var state=failure??=new();
            if(!SetProperty(ref state.Message,value))return;
            OnPropertyChanged(nameof(AudioOnlyVisibility));OnPropertyChanged(nameof(TextExcerptVisibility));
            OnPropertyChanged(nameof(ThumbnailErrorVisibility));OnPropertyChanged(nameof(FileIconVisibility));OnPropertyChanged(nameof(VideoBadgeVisibility));
        }
    }
    public string ThumbnailErrorLabel=>ThumbnailRetryPending?"等待重试…":Kind=="video"?"视频封面不可用":"缩略图不可用";
    public Visibility ThumbnailErrorVisibility=>ThumbnailError.Length==0?Visibility.Collapsed:Visibility.Visible;
    internal bool ThumbnailRetryPending=>failure?.Recovery?.Pending==true;
    public void FailThumbnail(Exception error)=>FailThumbnail(error,false,TimeSpan.Zero);
    internal void FailThumbnail(Exception error,bool retryable,TimeSpan now)
    {
        var state=failure??=new();
        state.Reason=UserMessages.Error(error);
        if(!retryable)state.Recovery=null;
        bool retry=retryable&&(state.Recovery??=new(now)).Failed(now);
        ThumbnailError=state.Reason+(retry?" 每 5 秒自动重试，最长 3 分钟。":retryable?" 自动重试已停止。可按 F5 重试，或打开文件查看详情。":" 按 F5 刷新后重试，或打开文件查看详情。");
        SetThumbnailState(retry?ThumbnailLoadState.RetryWaiting:ThumbnailLoadState.Complete);
        OnPropertyChanged(nameof(ThumbnailErrorLabel));
        OnPropertyChanged(nameof(ThumbnailStatusVisibility));
    }
    internal bool BeginThumbnailRetry(TimeSpan now)
    {
        if(failure?.Recovery is not {} recovery||!recovery.Pending)return false;
        if(recovery.Expired(now))
        {
            recovery.Failed(now);ThumbnailError=failure.Reason+" 自动重试已停止。可按 F5 重试，或打开文件查看详情。";
            SetThumbnailState(ThumbnailLoadState.Complete);OnPropertyChanged(nameof(ThumbnailErrorLabel));return false;
        }
        if(!recovery.TryBegin(now))return false;
        ThumbnailError="";SetThumbnailState(ThumbnailLoadState.None);OnPropertyChanged(nameof(ThumbnailErrorLabel));return true;
    }
    internal void CompleteThumbnailRecovery()
    {
        if(failure is null)return;
        failure.Recovery=null;ThumbnailError="";failure=null;OnPropertyChanged(nameof(ThumbnailErrorLabel));
    }
    private string resolution="未知",allocation="未知",modified="",duration="",format="";
    public string Resolution {get=>resolution;private set=>SetProperty(ref resolution,value);}
    public string AllocatedText {get=>allocation;private set=>SetProperty(ref allocation,value);}
    public string ModifiedText {get=>modified;private set=>SetProperty(ref modified,value);}
    public string DurationText {get=>duration;private set{if(SetProperty(ref duration,value)){OnPropertyChanged(nameof(VideoDurationText));OnPropertyChanged(nameof(VideoDescription));}}}
    public string VideoDurationText=>DurationText.Length==0?"时长未知":DurationText;
    public string VideoDescription=>"视频 · "+VideoDurationText;
    public Visibility VideoBadgeVisibility=>Kind=="video"&&ThumbnailError.Length==0?Visibility.Visible:Visibility.Collapsed;
    public string FormatText {get=>format;private set=>SetProperty(ref format,value);}
    private long modifiedTicks;
    private bool modifiedKnown;
    public long? ModifiedUtcTicks=>modifiedKnown?modifiedTicks:null;
    public string SourceSignature {get;private set;}="";
    public string? HydrationState {get;private set;}
    private string kind="other";
    public bool KindVerified {get;private set;}
    public string Kind {get=>kind;private set{if(SetProperty(ref kind,value)){if(value=="other")Thumbnail=null;NotifyTextExcerpt();OnPropertyChanged(nameof(VideoBadgeVisibility));OnPropertyChanged(nameof(ThumbnailErrorLabel));OnPropertyChanged(nameof(FileIconVisibility));OnPropertyChanged(nameof(FileTypeLabel));OnPropertyChanged(nameof(FileTypeBadge));}}}
    public string SizeText=>Item is {} item?FormatBytes(item.Bytes):"";
    private double cardWidth=144;
    private Visibility pathVisibility=Visibility.Collapsed;
    public double CardWidth {get=>cardWidth;private set{if(SetProperty(ref cardWidth,value)){OnPropertyChanged(nameof(ThumbnailHeight));NotifyTextExcerpt();}}}
    public double ThumbnailHeight=>Math.Round(CardWidth*0.68);
    public Visibility PathVisibility {get=>pathVisibility;private set=>SetProperty(ref pathVisibility,value);}
    public void SetPresentation(double width,bool showPath){CardWidth=width;PathVisibility=showPath?Visibility.Visible:Visibility.Collapsed;}
    public string Name {get=>name;private set=>SetProperty(ref name,value);}
    public string RelativePath {get=>path;private set=>SetProperty(ref path,value);}
    public string NavigationPath=>Item?.SourceRootPath is {} source?System.IO.Path.Combine(source,RelativePath):RelativePath;
    private bool collectionView;
    private enum Presence:byte { Present,Missing,Excluded }
    private Presence presence;
    public string DisplayPath=>collectionView?NavigationPath:RelativePath;
    public string DisplayName=>presence switch{Presence.Missing=>Name+"（未找到）",Presence.Excluded=>Name+"（未读取）",_=>Name};
    public void SetCollectionView(bool value){collectionView=value;OnPropertyChanged(nameof(DisplayPath));}
    public string Detail {get=>detail;private set=>SetProperty(ref detail,value);}
    public string CardInfo {get=>cardInfo;private set=>SetProperty(ref cardInfo,value);}
    public ImageSource? Thumbnail {get=>thumbnail;set{if(SetProperty(ref thumbnail,value)){OnPropertyChanged(nameof(FileIconVisibility));OnPropertyChanged(nameof(AudioOnlyVisibility));OnPropertyChanged(nameof(ThumbnailStatusVisibility));if(value is null)SetThumbnailState(ThumbnailLoadState.None);}}}
    public Visibility FileIconVisibility=>TextExcerptVisibility!=Visibility.Visible&&!IsAudioOnly&&Item is not null&&Kind is not ("image" or "video")&&Thumbnail is null&&ThumbnailError.Length==0?Visibility.Visible:Visibility.Collapsed;
    public string FileTypeLabel=>FileTypeDisplay.Label(Name,Kind);
    public string FileTypeBadge=>FileTypeDisplay.Badge(Name,Kind);
    public SnapshotItem? Item {get;private set;}
    public FileRow(long ordinal)=>Ordinal=ordinal;
    public void Relocate(long ordinal,SnapshotGroup? group){Ordinal=ordinal;if(Item is not null)Item=Item with{Ordinal=ordinal,Group=group};}
    internal void AdoptObservation(SnapshotItem item)
    {
        if(Item is not {} old||old.EntryId!=item.EntryId||old.Version!=item.Version||old.RelativePath!=item.RelativePath||old.Bytes!=item.Bytes||old.Allocated!=item.Allocated||old.Kind!=item.Kind)
            throw new InvalidOperationException("文件列表已变化，请刷新后重试。");
        Item=item;Ordinal=item.Ordinal;OnPropertyChanged(nameof(QuickCollectEnabled));
    }
    public void Fill(SnapshotItem item){bool replaced=Item is null||Item.EntryId!=item.EntryId||Item.Version!=item.Version;Item=item;if(replaced){KindVerified=false;modifiedKnown=false;presence=Presence.Present;SourceSignature="";HydrationState=null;CompleteThumbnailRecovery();DemandedPropertiesLoaded=false;DemandedPropertiesFailed=false;SetTextExcerpt("",0,false);IsAudioOnly=false;DurationText="";SetCollected(false);}OnPropertyChanged(nameof(QuickCollectEnabled));Name=System.IO.Path.GetFileName(item.RelativePath);RelativePath=item.RelativePath;if(!KindVerified)Kind=item.Kind;OnPropertyChanged(nameof(DisplayName));OnPropertyChanged(nameof(DisplayPath));OnPropertyChanged(nameof(NavigationPath));FormatText=System.IO.Path.GetExtension(Name).TrimStart('.').ToUpperInvariant();CardInfo=FormatText;Detail=$"{CardInfo} · {SizeText}";OnPropertyChanged(nameof(SizeText));OnPropertyChanged(nameof(FileIconVisibility));OnPropertyChanged(nameof(FileTypeLabel));OnPropertyChanged(nameof(FileTypeBadge));}
    public void Fail(Exception error){Name="加载失败";CardInfo="请刷新后重试";Detail=UserMessages.Error(error);}
    public void DescribeImage(int width,int height,string format){CardInfo=$"{width:N0} × {height:N0}  {format.ToUpperInvariant()}";Detail=$"{CardInfo} · {SizeText}";}
    public void UpdateProperties(FileProperties file,bool updateCollection=true)
    {
        if(Item is null||Item.EntryId!=file.EntryId||Item.Version!=file.Version)return;
        // Content probes can refine the kind without changing the file version.
        // A property read started before the probe cannot undo its result.
        if(KindVerified&&!file.KindVerified)return;
        KindVerified=file.KindVerified;
        SourceSignature=file.SourceSignature;
        IsAudioOnly=file.Kind=="audio"&&file.FieldStates.TryGetValue("media",out var mediaState)&&mediaState.State=="ready";
        if(updateCollection)SetCollected(file.IsCollected);OnPropertyChanged(nameof(QuickCollectEnabled));
        Name=file.Name;RelativePath=file.RelativePath;Kind=file.Kind;modifiedTicks=file.ModifiedUtcTicks;modifiedKnown=true;HydrationState=file.HydrationState;
        presence=file.EntryState switch{"missing"=>Presence.Missing,"excluded"=>Presence.Excluded,_=>Presence.Present};OnPropertyChanged(nameof(DisplayName));OnPropertyChanged(nameof(DisplayPath));OnPropertyChanged(nameof(NavigationPath));
        Resolution=file.Width is {} w&&file.Height is {} h?$"{w:N0} × {h:N0}":"未知";AllocatedText=file.AllocatedBytes is {} bytes?FormatBytes(bytes):"未知";
        ModifiedText=new DateTime(file.ModifiedUtcTicks,DateTimeKind.Utc).ToLocalTime().ToString("yyyy-MM-dd HH:mm");
        DurationText=file.DurationMs is {} ms?$"{ms/3600000}:{ms/60000%60:D2}:{ms/1000%60:D2}":"";FormatText=(file.Format??System.IO.Path.GetExtension(file.Name).TrimStart('.')).ToUpperInvariant();
        CardInfo=$"{(file.Width is not null?Resolution+"  ":"")}{FormatText}{(file.Animated==true?" · 动图":"")}{(file.PageCount>1?$" · {file.PageCount} 页":"")}{(file.HydrationState=="placeholder"?" · 在线":"")}";
        Detail=$"{CardInfo} · {SizeText}";OnPropertyChanged(nameof(SizeText));
    }
    public static string FormatBytes(long bytes)=>bytes>=1L<<30?$"{bytes/(double)(1L<<30):N2} GiB":bytes>=1<<20?$"{bytes/(double)(1<<20):N2} MiB":bytes>=1024?$"{bytes/1024.0:N1} KiB":$"{bytes} B";
}

public sealed partial class VirtualResults : IList,IDisposable
{
    private readonly DemandPageCache<SnapshotItem> data;
    private readonly Func<int,CancellationToken,Task<IReadOnlyList<SnapshotItem>>> foregroundRead;
    private readonly CancellationTokenSource stop=new();
    private readonly Dictionary<int,FileRow[]> pages=[];
    private readonly LinkedList<int> recent=[];
    private sealed record SourcePosition(int Index);
    private readonly System.Runtime.CompilerServices.ConditionalWeakTable<FileRow,SourcePosition> positions=new();
    private readonly Dictionary<int,WeakReference<FileRow>> identities=[];
    private readonly Dictionary<int,FileRow> retained=[];
    private int pagesCreated;
    public IEnumerable<FileRow> CachedRows()=>identities.Values.Select(reference=>reference.TryGetTarget(out var row)?row:null).OfType<FileRow>();
    private void Register(FileRow row,int index){positions.Remove(row);positions.Add(row,new(index));identities[index]=new(row);shareCreated?.Invoke(row,index);}
    public void Retain(FileRow row,long ordinal,SnapshotGroup? group){int index=checked((int)ordinal);row.Relocate(ordinal,group);Register(row,index);retained[index]=row;}
    internal void Retain(FileRow row,SnapshotItem item){row.AdoptObservation(item);Retain(row,item.Ordinal,item.Group);}
    private bool disposed;
    public int Count {get;}
    private double cardWidth=144;
    private bool showPaths;
    private readonly bool collectionView;
    public void SetPresentation(double width,bool paths){cardWidth=width;showPaths=paths;foreach(var row in CachedRows())row.SetPresentation(width,paths);}
    public MediaSequence? Navigation { get; }
    public VirtualResults(CatalogStore catalog,ResultHandle handle,DispatcherQueue dispatcher)
        :this(checked((int)handle.Count),(page,token)=>catalog.ReadPage(handle.Id,page*256,256,token),
            (page,token)=>catalog.ReadPage(handle.Id,page*256,256,token,foreground:true))
    {
        collectionView=handle.CollectionId is not null;
        Navigation=handle.Navigation;
    }
    internal VirtualResults(int count,Func<int,CancellationToken,Task<IReadOnlyList<SnapshotItem>>> readPage,
        Func<int,CancellationToken,Task<IReadOnlyList<SnapshotItem>>>? readForeground=null)
    {
        Count=count;
        async Task<IReadOnlyList<SnapshotItem>> Read(int page,CancellationToken token,bool foreground)
        {
            var items=await (foreground?readForeground??readPage:readPage)(page,token).ConfigureAwait(false);
            if(items.Count!=Math.Min(256,Count-page*256)||items.Where((item,index)=>item.Ordinal!=page*256L+index).Any())
                throw new InvalidDataException("结果页已不完整，请重新应用筛选。");
            return items;
        }
        data=new((page,token)=>Read(page,token,false));
        foregroundRead=(page,token)=>Read(page,token,true);
    }
    public object? this[int index]
    {
        get
        {
            if(index<0||index>=Count)throw new ArgumentOutOfRangeException(nameof(index));
            // A retiring WinUI adapter may finish reading its projection. These placeholders
            // cannot load: EnsureLoaded observes this source's canceled token before any I/O.
            if(disposed)return new FileRow(index);
            int page=index/256;
            if(!pages.TryGetValue(page,out var rows))
            {
                if(++pagesCreated%16==0)foreach(var key in identities.Where(pair=>!pair.Value.TryGetTarget(out _)).Select(pair=>pair.Key).ToArray())identities.Remove(key);
                rows=Enumerable.Range(page*256,Math.Min(256,Count-page*256)).Select(i=>
                {
                    retained.Remove(i,out var row);
                    if(row is null&&identities.TryGetValue(i,out var weak))weak.TryGetTarget(out row);
                    row??=resolveShared?.Invoke(i);
                    if(row is not null&&!positions.TryGetValue(row,out _))Register(row,i);
                    if(row is null){row=new FileRow(i);Register(row,i);}
                    row.SetCollectionView(collectionView);row.SetPresentation(cardWidth,showPaths);return row;
                }).ToArray();
                pages.Add(page,rows);recent.AddLast(page);
                // WinUI's grouped collection can retain a row after its cache page
                // is evicted. Row identity/lifetime must not depend on this LRU.
                while(pages.Count>16){int oldest=recent.First!.Value;recent.RemoveFirst();pages.Remove(oldest);}
            }
            else{recent.Remove(page);recent.AddLast(page);}
            // Enumeration is not a request to read/decode every file in a group.
            return rows[index%256];
        }
        set=>throw new NotSupportedException("Read-only results.");
    }
    public async Task EnsureLoaded(FileRow row,CancellationToken cancellation,bool foreground=false)
    {
        using var request=CancellationTokenSource.CreateLinkedTokenSource(stop.Token,cancellation);
        request.Token.ThrowIfCancellationRequested();
        if(row.Item is not null)return;
        try
        {
            int position=IndexOf(row);if(position<0)throw new InvalidOperationException("文件行不属于此结果源。");
            // The selected file must not wait for the thumbnail page cache's
            // admission slots. This is one bounded page on the priority DB lane.
            var page=await (foreground?foregroundRead(position/256,request.Token):data.Read(position/256,request.Token));
            request.Token.ThrowIfCancellationRequested();
            // A priority read can fill this same placeholder while a cached
            // page is pending. Keep the live properties of the winning read.
            if(row.Item is not null)return;
            row.SetPresentation(cardWidth,showPaths);
            row.Fill(page[position%256]);
        }
        catch(OperationCanceledException){throw;}
        catch(Exception error){row.Fail(error);throw;}
    }
    public bool IsReadOnly=>true;public bool IsFixedSize=>true;public bool IsSynchronized=>false;public object SyncRoot=>this;
    public int IndexOf(object? value)=>value is FileRow row&&positions.TryGetValue(row,out var position)?position.Index:-1;
    public bool Contains(object? value)=>IndexOf(value)>=0;
    public IEnumerator GetEnumerator(){for(int i=0;i<Count;i++)yield return this[i];}
    public void CopyTo(Array array,int index){for(int i=0;i<Count;i++)array.SetValue(this[i],index+i);}
    public int Add(object? value)=>throw new NotSupportedException();public void Clear()=>throw new NotSupportedException();public void Insert(int index,object? value)=>throw new NotSupportedException();public void Remove(object? value)=>throw new NotSupportedException();public void RemoveAt(int index)=>throw new NotSupportedException();
    public void Dispose(){if(disposed)return;disposed=true;stop.Cancel();data.Dispose();pages.Clear();recent.Clear();retained.Clear();identities.Clear();positions.Clear();}
}
