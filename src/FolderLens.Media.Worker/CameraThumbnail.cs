using System.Buffers;
using System.Buffers.Binary;
using Microsoft.Win32.SafeHandles;
using NetVips;
using VImage = NetVips.Image;

namespace FolderLens.Media.Worker;

/// Optional JPEG MPF large preview. Never used for fits, full pixels, or source metadata.
internal static class CameraThumbnail
{
    private const int HeaderLimit = 256 << 10;
    private const int PreviewLimit = 8 << 20;
    private readonly record struct Entry(long Offset, int Length);

    // Random reads do not disturb the stream backing the lazy full-resolution decoder.
    private static bool Read(SafeFileHandle file, Span<byte> bytes, long position)
    {
        while (!bytes.IsEmpty)
        {
            int n = RandomAccess.Read(file, bytes, position);
            if (n == 0) return false;
            position += n;
            bytes = bytes[n..];
        }
        return true;
    }

    private static Entry Find(SafeFileHandle file, long length)
    {
        byte[] buffer = ArrayPool<byte>.Shared.Rent(HeaderLimit);
        try
        {
            int filled = 0;
            bool Fill(int end)
            {
                if (end <= filled) return true;
                if (end > HeaderLimit) return false;
                int next = Math.Min(HeaderLimit, Math.Max(end, filled + 16384));
                if (!Read(file, buffer.AsSpan(filled, next - filled), filled)) return false;
                filled = next;
                return true;
            }
            // Only inspect marker segments before the first entropy-coded scan.
            for (int i = 2; Fill(i + 4);)
            {
                if (buffer[i] != 0xff) break;
                byte marker = buffer[i + 1];
                if (marker == 0xff) { i++; continue; }
                if (marker is 0 or 0xd8 or 0xd9 or 0xda) break;
                if (marker is 1 or (>= 0xd0 and <= 0xd7)) { i += 2; continue; }
                int size = BinaryPrimitives.ReadUInt16BigEndian(buffer.AsSpan(i + 2));
                int end = i + 2 + size;
                if (size < 2 || end > HeaderLimit) break;
                if (marker == 0xe2 && size >= 14 && Fill(end) && buffer.AsSpan(i + 4, 4).SequenceEqual("MPF\0"u8))
                    return Parse(buffer, i + 8, end, length);
                i = end;
            }
            return default;
        }
        finally { ArrayPool<byte>.Shared.Return(buffer); }
    }

    private static Entry Parse(byte[] bytes, int origin, int end, long length)
    {
        bool le = bytes[origin] == 'I';
        if ((!le && bytes[origin] != 'M') || bytes[origin + 1] != bytes[origin]) return default;
        int U16(int i) => le ? BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(i))
                             : BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(i));
        uint U32(int i) => le ? BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(i))
                              : BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(i));
        uint offset = U32(origin + 4);
        if (U16(origin + 2) != 42 || offset < 8 || offset > end - origin - 2) return default;
        int dir = origin + (int)offset, count = U16(dir);
        if (count > 32 || dir + 2 + 12 * count > end) return default;
        for (int i = dir + 2; i < dir + 2 + 12 * count; i += 12)
        {
            if (U16(i) != 0xb002 || U16(i + 2) != 7) continue;
            uint size = U32(i + 4), at = U32(i + 8);
            if (size % 16 != 0 || at < 8 || (long)at + size > end - origin) return default;
            Entry best = default;
            for (int j = 0; j < Math.Min(size / 16, 16); j++)
            {
                int record = origin + (int)at + 16 * j;
                // Low 24 bits are MP type, next 3 bits are format (0 = JPEG).
                uint kind = U32(record) & 0x07ffffff;
                if (kind is not (0x010001 or 0x010002)) continue;
                uint n = U32(record + 4);
                long position = origin + (long)U32(record + 8);
                if (n is >= 4 and <= PreviewLimit && n > best.Length && position >= end && position + n <= length)
                    best = new Entry(position, (int)n);
            }
            return best;
        }
        return default;
    }

    internal static byte[]? Profile(VImage image) =>
        image.GetTypeOf("icc-profile-data") == 0 ? null : (byte[])image.Get("icc-profile-data");

    internal static VImage? TryRead(FileStream source, int width, int height, int orientation, byte[]? profile, int edge)
    {
        if (source.Length < 1 << 20 || orientation is < 1 or > 8 ||
            (orientation != 1 && Math.Abs(width - height) * 100L <= Math.Max(width, height))) return null;
        byte[] data;
        try
        {
            var entry = Find(source.SafeFileHandle, source.Length);
            if (entry.Length == 0) return null;
            data = new byte[entry.Length];
            if (!Read(source.SafeFileHandle, data, entry.Offset) ||
                data[0] != 255 || data[1] != 216 || data[^2] != 255 || data[^1] != 217) return null;
        }
        catch (IOException error) { throw new IOException("SourceIoError", error); }
        try
        {
            using var encoded = VImage.JpegloadBuffer(data, autorotate: false, failOn: Enums.FailOn.Warning);
            int w = encoded.Width, h = encoded.Height;
            if (encoded.Bands != 3 || encoded.Interpretation != Enums.Interpretation.Srgb ||
                (long)w * h > 8_000_000 || Math.Max(w, h) < 2 * edge ||
                Math.Abs((long)w * height - (long)h * width) * 100 > Math.Max((long)w * height, (long)h * width) ||
                (encoded.GetTypeOf("orientation") != 0 && (int)encoded.Get("orientation") != orientation) ||
                !Profile(encoded).AsSpan().SequenceEqual(profile)) return null;

            using var tagged = encoded.Mutate(img => img.Set(GValue.GIntType, "orientation", orientation));
            using var upright = StaticDecoder.PrepareDisplay(tagged);
            using var reduced = upright.Resize((double)edge / Math.Max(w, h), kernel: Enums.Kernel.Lanczos3);
            // Force decoding here so a bad auxiliary JPEG falls back before any output is written.
            return reduced.CopyMemory();
        }
        catch (VipsException) { return null; }
    }
}
