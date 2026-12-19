using FolderLens.Contracts;

namespace FolderLens.Infrastructure;

public readonly record struct TilePixels(PixelPayload Layout,byte[] Bytes)
{
    public static TilePixels[] Split(PixelPayload row,byte[] packed,int columns,CancellationToken token)
    {
        row.Validate(16L<<20);
        if(columns is <1 or >4||row.Height>1024||row.ByteLength!=packed.Length||(row.Width+1023)/1024!=columns)
            throw new InvalidDataException("Invalid original-pixel row.");
        token.ThrowIfCancellationRequested();
        if(columns==1)return [new(row,packed)];
        var parts=new TilePixels[columns];
        for(int col=0;col<columns;col++)
        {
            token.ThrowIfCancellationRequested();
            int width=Math.Min(1024,row.Width-col*1024),stride=width*4;
            byte[] bytes=GC.AllocateUninitializedArray<byte>(stride*row.Height);
            for(int y=0;y<row.Height;y++)
                packed.AsSpan(y*row.Stride+col*4096,stride).CopyTo(bytes.AsSpan(y*stride));
            parts[col]=new(new(width,row.Height,stride,bytes.Length),bytes);
        }
        return parts;
    }
}
