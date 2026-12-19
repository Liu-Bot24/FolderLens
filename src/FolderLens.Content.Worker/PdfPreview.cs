using System.Text.Json;
using FolderLens.Contracts;
using Windows.Data.Pdf;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace FolderLens.Content.Worker;

internal static class PdfPreview
{
    public static async Task<JsonElement> Render(ApprovedInput input,PdfPreviewParameters parameters,string output,DateTimeOffset deadline)
    {
        parameters.Validate();
        if(!Path.IsPathFullyQualified(input.Path)||!Path.GetExtension(input.Path).Equals(".pdf",StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("PdfInvalidPath");
        ApprovedInput.CheckAccess(File.GetAttributes(input.Path),input.AllowCloud);
        input=input.Observe(FileReadObservation.Read(input.Path));
        if(input.Length>256L<<20)throw new InvalidDataException("PdfPreviewLimit");
        using var file=new FileStream(input.Path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete,64*1024,FileOptions.Asynchronous|FileOptions.RandomAccess);
        input.Observe(FileReadObservation.Read(file.SafeFileHandle));
        TimeSpan remaining=deadline-DateTimeOffset.UtcNow;
        if(remaining<=TimeSpan.Zero)throw new TimeoutException();
        using var stop=new CancellationTokenSource(remaining);
        using var source=file.AsRandomAccessStream();
        var document=await PdfDocument.LoadFromStreamAsync(source).AsTask(stop.Token);
        if(parameters.PageIndex>=document.PageCount)throw new InvalidDataException("PdfPageMissing");
        using var page=document.GetPage((uint)parameters.PageIndex);
        double w=page.Size.Width,h=page.Size.Height;
        if(!double.IsFinite(w)||!double.IsFinite(h)||w<=0||h<=0)throw new InvalidDataException("PdfPreviewBounds");
        double scale=Math.Min(parameters.MaxWidth/w,parameters.MaxHeight/h);
        uint width=(uint)Math.Clamp(Math.Round(w*scale),1,parameters.MaxWidth);
        uint height=(uint)Math.Clamp(Math.Round(h*scale),1,parameters.MaxHeight);
        using var png=new InMemoryRandomAccessStream();
        var options=new PdfPageRenderOptions{DestinationWidth=width,DestinationHeight=height,BitmapEncoderId=BitmapEncoder.PngEncoderId};
        await page.RenderToStreamAsync(png,options).AsTask(stop.Token);
        if(png.Size is 0 or >64*1024*1024)throw new InvalidDataException("PdfPreviewLimit");
        // Windows may multiply DestinationWidth/Height by a display scale
        // factor. The requested bounds are physical pixels on our pipe.
        png.Seek(0);
        var decoded=await BitmapDecoder.CreateAsync(BitmapDecoder.PngDecoderId,png).AsTask(stop.Token);
        if(decoded.PixelWidth==0||decoded.PixelHeight==0||(ulong)decoded.PixelWidth*decoded.PixelHeight>48_000_000)
            throw new InvalidDataException("PdfPreviewLimit");
        using var resized=new InMemoryRandomAccessStream();
        var result=png;
        if(decoded.PixelWidth>width||decoded.PixelHeight>height)
        {
            var encoder=await BitmapEncoder.CreateForTranscodingAsync(resized,decoded).AsTask(stop.Token);
            encoder.BitmapTransform.ScaledWidth=width;
            encoder.BitmapTransform.ScaledHeight=height;
            encoder.BitmapTransform.InterpolationMode=BitmapInterpolationMode.Fant;
            await encoder.FlushAsync().AsTask(stop.Token);
            result=resized;
        }
        else{width=decoded.PixelWidth;height=decoded.PixelHeight;}
        if(result.Size is 0 or >64*1024*1024)throw new InvalidDataException("PdfPreviewLimit");
        input.Observe(FileReadObservation.Read(file.SafeFileHandle));
        input.Observe(FileReadObservation.Read(input.Path));
        result.Seek(0);
        using var reader=result.AsStreamForRead();
        var sink=new FileStream(output,FileMode.CreateNew,FileAccess.Write,FileShare.None,65536,FileOptions.Asynchronous);
        try
        {
            await using(sink)await reader.CopyToAsync(sink,stop.Token);
        }
        catch
        {
            // An interrupted transfer can never become a viewable asset.
            if(File.Exists(output))File.Delete(output);
            throw;
        }
        return JsonSerializer.SerializeToElement(new{isFinal=true,pageIndex=parameters.PageIndex,pages=document.PageCount,width,height});
    }
}
