using System.Collections;
using System.Collections.Specialized;
using CommunityToolkit.Mvvm.ComponentModel;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace FolderLens.App;

// Directory rows are never submitted to the decoder, player or file operation pipeline.
public sealed class DirectoryCard : ObservableObject
{
    internal DirectoryPageSource Owner { get; }
    public int Index { get; }
    private string? path;
    public string? FullPath=>path;
    public string Name=>path is null?"正在读取…":Path.GetFileName(path);
    public string? RelativePath=>path is null?null:Path.GetFileName(path);
    private double width;
    private bool showPath;
    public double Width=>width;
    public double IconHeight=>Math.Round(width*.68);
    public double IconSize=>Math.Clamp(width*.35,24,84);
    public Visibility PathVisibility=>showPath?Visibility.Visible:Visibility.Collapsed;
    internal DirectoryCard(DirectoryPageSource owner,int index,double width,bool withPath)
        =>(Owner,Index,this.width,showPath)=(owner,index,width,withPath);
    internal void Present(double size,bool withPath)
    {
        if(SetProperty(ref width,size,nameof(Width))){OnPropertyChanged(nameof(IconHeight));OnPropertyChanged(nameof(IconSize));}
        SetProperty(ref showPath,withPath,nameof(PathVisibility));
    }
    internal void Bind(string value)
    {
        if(!SetProperty(ref path,value,nameof(FullPath)))return;
        OnPropertyChanged(nameof(Name));OnPropertyChanged(nameof(RelativePath));
    }
}

public sealed partial class DirectoryTemplateSelector : DataTemplateSelector
{
    public DataTemplate FileTemplate {get;set;}=null!;
    public DataTemplate DirectoryTemplate {get;set;}=null!;
    protected override DataTemplate SelectTemplateCore(object item)=>item is DirectoryCard?DirectoryTemplate:FileTemplate;
    protected override DataTemplate SelectTemplateCore(object item,DependencyObject container)=>SelectTemplateCore(item);
}

internal sealed class DirectoryPageSource : IAsyncDisposable
{
    private readonly DirectoryListing listing;
    private readonly Dictionary<int,WeakReference<DirectoryCard>> live=[];
    private readonly Dictionary<int,IReadOnlyList<string>> cache=[];
    private readonly CancellationTokenSource stop=new();
    private double width;
    private bool showPath;
    private int added;
    public int Count {get;}
    public string Key {get;}
    public DirectoryPageSource(DirectoryListing listing,string key,double width,bool showPath,IReadOnlyList<string> first)
    {
        this.listing=listing;Key=key;Count=checked((int)listing.Count);this.width=width;this.showPath=showPath;
        cache[0]=first;
    }
    public void Present(double size,bool withPath)
    {
        if(width==size&&showPath==withPath)return;
        width=size;showPath=withPath;
        foreach(var weak in live.Values)if(weak.TryGetTarget(out var row))row.Present(size,withPath);
    }
    private static int Page(int i)=>i-i%DirectoryListing.PageSize;
    public DirectoryCard At(int i)
    {
        if(live.TryGetValue(i,out var weak)&&weak.TryGetTarget(out var row))return row;
        if(++added%512==0&&live.Count>1024)
            foreach(var pair in live.Where(x=>!x.Value.TryGetTarget(out _)).ToArray())live.Remove(pair.Key);
        row=new(this,i,width,showPath);live[i]=new(row);
        if(cache.TryGetValue(Page(i),out var page))row.Bind(page[i-Page(i)]);
        return row;
    }
    private readonly Dictionary<int,Task<IReadOnlyList<string>>> pending=[];
    public async Task Load(DirectoryCard row)
    {
        if(row.FullPath is not null||stop.IsCancellationRequested)return;
        int start=Page(row.Index);
        if(!pending.TryGetValue(start,out var task))
            pending[start]=task=listing.ReadPage(start,stop.Token);
        try
        {
            var page=await task;
            if(stop.IsCancellationRequested||cache.ContainsKey(start))return;
            if(cache.Count>=8)cache.Remove(cache.Keys.First());
            cache[start]=page;
            for(int i=0;i<page.Count;i++)
                if(live.TryGetValue(start+i,out var weak)&&weak.TryGetTarget(out var item))item.Bind(page[i]);
        }
        finally{pending.Remove(start);}
    }
    public async Task<DirectoryCard?> Find(string path,CancellationToken token)
    {
        long? index=await listing.Find(path,token);
        if(index is null||stop.IsCancellationRequested)return null;
        var card=At(checked((int)index.Value));await Load(card);return card;
    }
    public async ValueTask DisposeAsync()
    {
        stop.Cancel();
        await listing.DisposeAsync();
        stop.Dispose();
    }
}

// Offset only the visible browser. The filmstrip and the catalog keep their file-only indexes.
internal sealed class DirectoryBrowserItems : IList,INotifyCollectionChanged
{
    internal DirectoryPageSource Folders {get;}
    internal VirtualRangeCollection<FileRow> Files {get;}
    public DirectoryBrowserItems(DirectoryPageSource folders,VirtualRangeCollection<FileRow> files)
    {
        Folders=folders;Files=files;
        files.CollectionChanged+=Changed;
    }
    public event NotifyCollectionChangedEventHandler? CollectionChanged;
    private void Changed(object? sender,NotifyCollectionChangedEventArgs e)
    {
        if(CollectionChanged is not {} notify)return;
        var translated=e.Action switch
        {
            NotifyCollectionChangedAction.Add=>new NotifyCollectionChangedEventArgs(e.Action,e.NewItems!,checked(e.NewStartingIndex+Folders.Count)),
            NotifyCollectionChangedAction.Remove=>new NotifyCollectionChangedEventArgs(e.Action,e.OldItems!,checked(e.OldStartingIndex+Folders.Count)),
            _=>new NotifyCollectionChangedEventArgs(NotifyCollectionChangedAction.Reset)
        };
        notify(this,translated);
    }
    public int Count=>checked(Folders.Count+Files.Count);
    public object? this[int i]
    {
        get=>i<0?throw new ArgumentOutOfRangeException(nameof(i)):i<Folders.Count?Folders.At(i):Files[i-Folders.Count];
        set=>throw new NotSupportedException();
    }
    public int IndexOf(object? value)
    {
        if(value is DirectoryCard directory)return ReferenceEquals(directory.Owner,Folders)?directory.Index:-1;
        int index=Files.IndexOf(value);
        return index<0?-1:checked(index+Folders.Count);
    }
    public bool Contains(object? value)=>IndexOf(value)>=0;
    public IEnumerator GetEnumerator(){for(int i=0;i<Count;i++)yield return this[i];}
    public void CopyTo(Array array,int index){for(int i=0;i<Count;i++)array.SetValue(this[i],index+i);}
    public bool IsReadOnly=>true;
    public bool IsFixedSize=>false;
    public bool IsSynchronized=>false;
    public object SyncRoot=>this;
    public int Add(object? value)=>throw new NotSupportedException();
    public void Clear()=>throw new NotSupportedException();
    public void Insert(int index,object? value)=>throw new NotSupportedException();
    public void Remove(object? value)=>throw new NotSupportedException();
    public void RemoveAt(int index)=>throw new NotSupportedException();
}
