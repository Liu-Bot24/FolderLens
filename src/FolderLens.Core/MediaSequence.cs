using System.Numerics;

namespace FolderLens.Core;

/// Two frozen bits per ordinal: wheel targets and slideshow targets. The builder
/// runs alongside snapshot insertion. It never materializes paths or FileRows.
public sealed class MediaSequence
{
    private readonly record struct Block(ulong Media, ulong Images);
    private readonly Block[] blocks;
    public int Count { get; }

    private MediaSequence(int count, Block[] blocks) => (Count, this.blocks) = (count, blocks);

    public sealed class Builder
    {
        // Bound the optional index to 2 MiB. Larger snapshots keep the SQL path.
        private const int Limit = 8 * 1024 * 1024;
        private readonly List<Block> blocks = [];
        private int count;

        public void Add(string kind)
        {
            if (count > Limit) return;
            if (count == Limit) { count++; return; }
            int offset = count++ & 63;
            if (offset == 0) blocks.Add(default);
            if (!PreviewSequence.IsMedia(kind)) return;
            var last = blocks[^1];
            ulong mask = 1UL << offset;
            blocks[^1] = new(last.Media | mask, kind == "image" ? last.Images | mask : last.Images);
        }

        public MediaSequence? Build() => count > Limit ? null : new(count, blocks.ToArray());
    }

    public bool IsImage(int ordinal) => (uint)ordinal < Count &&
        (blocks[ordinal >> 6].Images & (1UL << (ordinal & 63))) != 0;

    public int Move(int origin, int steps) => Find(origin, steps, false) ?? origin;

    public int? NextImage(int origin, bool repeat) =>
        Find(origin, 1, true) ?? (repeat ? Find(-1, 1, true) : null);

    // Stop on the last reachable target when a wheel burst crosses an end.
    private int? Find(int origin, int steps, bool imagesOnly)
    {
        if (steps == 0 || origin < -1 || origin > Count) return null;
        int direction = Math.Sign(steps);
        int start = origin + direction;
        if ((uint)start >= Count) return null;
        int offset = start & 63;
        ulong mask = direction > 0 ? ulong.MaxValue << offset : ulong.MaxValue >> (63 - offset);
        long remaining = Math.Abs((long)steps);
        int? last = null;
        for (int i = start >> 6; (uint)i < blocks.Length; i += direction)
        {
            ulong bits = mask & (imagesOnly ? blocks[i].Images : blocks[i].Media);
            mask = ulong.MaxValue;
            if (bits == 0) continue;
            int matches = BitOperations.PopCount(bits);
            if (remaining > matches)
            {
                last = (i << 6) + (direction > 0 ? BitOperations.Log2(bits) : BitOperations.TrailingZeroCount(bits));
                remaining -= matches;
                continue;
            }
            while (--remaining > 0)
                bits = direction > 0 ? bits & (bits - 1) : bits ^ (1UL << BitOperations.Log2(bits));
            return (i << 6) + (direction > 0 ? BitOperations.TrailingZeroCount(bits) : BitOperations.Log2(bits));
        }
        return last;
    }
}
