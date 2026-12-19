namespace FolderLens.Core;

public static class PreviewSequence
{
    // Only predict the next few user actions. Never cross a video, even
    // though documents can be skipped by the wheel.
    public static IEnumerable<int> Prefetch(int origin, int count, MediaSequence? sequence, int direction,
        int width, int height, long budget, bool viewing, bool continuous)
    {
        if ((uint)origin >= count || direction is not (1 or -1) || width is < 1 or > 16384 ||
            height is < 1 or > 16384 || budget <= 0) yield break;
        int capacity = (int)Math.Min(7, budget / (4L * width * height));
        if (capacity == 0) yield break;
        int forward = !viewing || sequence is null ? 1 : continuous ? 5 : 3;
        int back = viewing && continuous && sequence is not null && capacity >= 7 ? 2 : 1;
        // Leave space for a reversal even when the viewport is very large.
        forward = Math.Min(forward, Math.Max(1, capacity - back));
        int ahead = origin, behind = origin;
        for (int step = 1; step <= Math.Max(forward, back); step++)
        {
            if (step <= forward && ahead >= 0 && (ahead = Next(ahead, direction)) >= 0)
            {
                yield return ahead;
                if (--capacity == 0) yield break;
            }
            if (step <= back && behind >= 0 && (behind = Next(behind, -direction)) >= 0)
            {
                yield return behind;
                if (--capacity == 0) yield break;
            }
        }
        int Next(int at, int delta)
        {
            if (sequence is null) return (uint)(at + delta) < count ? at + delta : -1;
            int i = sequence.Move(at, delta);
            return i != at && sequence.IsImage(i) ? i : -1;
        }
    }

    public static bool IsMedia(string kind)=>kind is "image" or "video";
    public static int Move(IReadOnlyList<string> kinds,int origin,int steps)
    {
        int target=origin,direction=Math.Sign(steps);long remaining=Math.Abs((long)steps);
        if(direction==0)return target;
        for(int index=origin+direction;index>=0&&index<kinds.Count;index+=direction)
            if(IsMedia(kinds[index])){target=index;if(--remaining==0)break;}
        return target;
    }
}
