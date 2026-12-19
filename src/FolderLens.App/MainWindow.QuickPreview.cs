using FolderLens.Contracts;
using FolderLens.Core;
using FolderLens.Infrastructure;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Storage;
using Windows.Storage.Streams;
using Windows.System;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private WorkerClient? quickPictureWorker,quickDocumentWorker;
    private QuickPreviewDialog? quickPreview;
    private bool quickPreviewOpening;

    private FileRow? QuickPreviewTarget(DependencyObject? source,VirtualKeyModifiers modifiers)
    {
        if(modifiers!=VirtualKeyModifiers.None||closing||replacingRoot||updatingBrowser||immersive||fullScreen||
           quickPreviewOpening||quickPreview is not null||!IsInFileList(source)||ViewerEditorOwnsInput(source)||ViewerPopupOwnsInput(source))return null;
        for(var node=source;node is not null;node=VisualTreeHelper.GetParent(node))
        {
            if(node is ButtonBase or ScrollBar)return null;
            if(ReferenceEquals(node,ActiveBrowser))return SelectionPreview(ActiveBrowser);
        }
        return null;
    }

    private async void QuickPreviewKeyDown(object sender,KeyRoutedEventArgs e)
    {
        if(e.Handled||e.Key!=VirtualKey.Space||QuickPreviewTarget(e.OriginalSource as DependencyObject,ViewerModifiers()) is not {} row)return;
        e.Handled=true;
        if(!e.KeyStatus.WasKeyDown)await ShowQuickPreview(row);
    }

    private async Task ShowQuickPreview(FileRow row)
    {
        using var operation=browserWork.Enter();
        if(operation is null||closing||catalog is null||quickPreviewOpening||quickPreview is not null)return;
        long revision=rootChangeVersion,request=generation;
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token,selectionStop.Token);
        try
        {
            quickPreviewOpening=true;
            await EnsureCurrentRowLoaded(row,stop.Token,true);
            if(row.Item is not {} item||stop.IsCancellationRequested||revision!=rootChangeVersion||request!=generation||quickPreview is not null)return;
            var dialog=new QuickPreviewDialog(Shell,row.Name);
            quickPreview=dialog;
            try
            {
                var context=new RequestContext(SourceRootId(row),SourceRootEpoch(row),request,selection,item.Version,item.PathRevision,resultHandle?.Id);
                var path=SourcePath(row);
                bool cloud=approvedCloud.Contains(CloudKey(row));
                await dialog.Show(async(page,token)=>
                {
                    var file=await catalog.ResolveFileRead(context.RootId,item.EntryId,item.Version,prefetchSourceProbe,cloud,token,foreground:true);
                    token.ThrowIfCancellationRequested();
                    if(rootChangeVersion!=revision||generation!=request||row.Item?.EntryId!=item.EntryId||row.Item.Version!=item.Version||
                        file.RelativePath!=item.RelativePath||SourcePath(row)!=path)throw new IOException("FileChanged");
                    if(file.HydrationState=="placeholder"&&!cloud)
                        return new(null,"此文件仅在线。请关闭快速查看，在预览区确认读取。",row.SizeText);
                    var stamp=new SourceFileStamp(file.LogicalBytes,file.ModifiedUtcTicks,file.SourceSignature);
                    return await ReadQuickPage(dialog,row,file,path,context,stamp,cloud,page,token);
                },stop.Token);
            }
            finally{quickPreview=null;}
        }
        catch(OperationCanceledException) when(stop.IsCancellationRequested){ }
        catch(Exception error){if(!closing)ShowError(error);}
        finally{quickPreviewOpening=false;}
    }

    private async Task<QuickPage> ReadQuickPage(QuickPreviewDialog dialog,FileRow row,FileProperties file,string path,
        RequestContext context,SourceFileStamp stamp,bool cloud,int page,CancellationToken token)
    {
        int width=dialog.PixelWidth,height=dialog.PixelHeight;
        string ext=Path.GetExtension(path);
        static async Task<BitmapImage> Load(WorkerClient worker,ImageReply reply,CancellationToken token)
        {
            try
            {
                var view=new BitmapImage();
                using var stream=await FileRandomAccessStream.OpenAsync(reply.AssetPath!,FileAccessMode.Read).AsTask(token);
                await view.SetSourceAsync(stream).AsTask(token);
                return view;
            }
            finally{await worker.ReleaseAsset(reply);}
        }
        if(ext.Equals(".pdf",StringComparison.OrdinalIgnoreCase))
        {
            var reply=await quickDocumentWorker!.PreviewPdf(path,context,new(page,width,height),stamp,token,cloud);
            var bitmap=await Load(quickDocumentWorker,reply,token);
            var metadata=reply.Message.Metadata!.Value;
            int count=metadata.GetProperty("pages").GetInt32();
            if(page>=count||metadata.GetProperty("pageIndex").GetInt32()!=page)throw new InvalidDataException("PdfPageMissing");
            return new(bitmap,null,$"第 {page+1} / {count} 页 · {row.SizeText}",count);
        }
        if(file.Kind=="image")
        {
            Task<ImageReply> Read(string operation)=>quickPictureWorker!.Request(path,operation,context,new(width,height),token,stamp,cloud);
            var reply=FileKinds.Raw.Contains(ext)?await RawPreview.Open(Read):await Read("fit");
            var picture=await Load(quickPictureWorker!,reply,token);
            string label=reply.Message.Quality=="rawEmbedded"?"相机预览":ext.TrimStart('.').ToUpperInvariant();
            if(reply.Message.Metadata?.TryGetProperty("isAnimated",out var animated)==true&&animated.GetBoolean())label+=" · 首帧";
            return new(picture,null,label+" · "+row.SizeText);
        }
        if(file.Kind is "text" or "markdown"||file.Kind=="other"&&ext.Length==0)
        {
            var text=new RemoteTextClient(quickDocumentWorker!,path,context,sourceStamp:stamp,allowCloud:cloud);
            var excerpt=await text.ReadWindow(0,32*1024,token);
            if(file.Kind=="other"&&!ExtensionlessText.IsReadable(excerpt.Text))throw new InvalidDataException("UnsupportedCodec");
            string label=excerpt.AtEnd?excerpt.Encoding:excerpt.Encoding+" · 仅显示文档开头";
            return new(null,excerpt.Text.Length==0?"空文件":excerpt.Text,label+" · "+row.SizeText);
        }
        // A cover is enough for a quick check. Never start playback or an
        // external application when the user only asked to inspect a file.
        string details=row.FileTypeLabel+" · "+row.SizeText;
        if(row.Thumbnail is {} cover&&file.Kind is "audio" or "video")return new(cover,null,details);
        return new(null,file.RelativePath,details);
    }
}
