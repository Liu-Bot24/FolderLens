using FolderLens.Core;

namespace FolderLens.Infrastructure;

// File ordinals and selection identities always address the original file
// snapshot. A folder is never a synthetic file, even in the details view.
public abstract record FolderRow
{
    public sealed record Directory(string Path) : FolderRow;
    public sealed record File(SnapshotItem Item) : FolderRow;
}

/// Optional physical folder view. The original penetration depth, grouping and
/// collection scope belong to the caller and remain available when leaving it.
public sealed record FolderBrowsing(bool Ordinary = false, bool CrossFolders = true)
{
    private bool Enabled(FilterSpec view) => Ordinary && view.CollectionId is null;

    // The switch controls what happens at an edge, not the order within a directory.
    public bool UsesFullScreenMedia(FilterSpec view, bool fullScreen, string currentKind) =>
        fullScreen && Enabled(view) && PreviewSequence.IsMedia(currentKind);

    public FilterSpec Files(FilterSpec view) => !Enabled(view) ? view :
        view with { ScopeDirectFiles = true, MaxFolderLevels = 1, Grouping = new() };

    public async Task<DirectoryListing?> Children(string root, FilterSpec view, string storage,
        CancellationToken cancellation = default)
    {
        if (!Enabled(view)) return null;
        view.Validate();
        string folder = Current(root, view);
        return await List(folder, folder, view.DirectoryScope, view, storage, cancellation).ConfigureAwait(false);
    }

    private static string Current(string root, FilterSpec view) =>
        Path.TrimEndingDirectorySeparator(PathRules.ValidateSource(Path.Combine(PathRules.ValidateSource(root), view.DirectoryScope)));

    private static Task<DirectoryListing> List(string parent, string current, string scope,
        FilterSpec view, string storage, CancellationToken token)
    {
        var rules = new DirectoryRuleSet(view.DirectoryRules);
        var excluded = view.Exclusions.Select(item => item.RelativePath.Replace('/', '\\')).ToArray();
        string relative = scope.Replace('/', '\\');
        return FolderChildren.Read(parent, storage, token, entry =>
        {
            if (entry.SkipReason is not null || entry.Hydration == "placeholder") return false;
            var path = Path.Combine(parent, entry.Name);
            // Keep the current folder as an anchor even if it no longer
            // passes a filter. It cannot be returned as a destination.
            if (path == current) return true;
            if (!view.ShowHidden && (entry.Attributes & (long)FileAttributes.Hidden) != 0) return false;
            var child = Path.Combine(relative, entry.Name);
            return !excluded.Any(dir => PathRules.IsWithinRelative(child, dir)) && rules.IsVisible(child, path);
        });
    }

    /// Combine at most one page. Both sources must be retained for the lifetime
    /// of the view. Folder entries do not consume any file ordinals.
    public static async Task<IReadOnlyList<FolderRow>> Page(DirectoryListing? folders,
        CatalogStore catalog, ResultHandle files, long start, int count = DirectoryListing.PageSize,
        CancellationToken cancellation = default)
    {
        cancellation.ThrowIfCancellationRequested();
        long leading = folders?.Count ?? 0;
        if (start < 0 || start > checked(leading + files.Count)) throw new ArgumentOutOfRangeException(nameof(start));
        if (count is < 1 or > DirectoryListing.PageSize) throw new ArgumentOutOfRangeException(nameof(count));
        var result = new List<FolderRow>(count);
        if (start < leading)
        {
            var page = await folders!.ReadPage(start, cancellation).ConfigureAwait(false);
            foreach (var path in page.Take(count)) result.Add(new FolderRow.Directory(path));
        }
        long offset = Math.Max(0, start - leading);
        int needed = (int)Math.Min(count - result.Count, files.Count - offset);
        if (needed > 0)
        {
            var rows = await catalog.ReadPage(files.Id, offset, needed, cancellation).ConfigureAwait(false);
            if (rows.Count != needed) throw new IOException("文件列表已更新，请刷新。");
            foreach (var row in rows) result.Add(new FolderRow.File(row));
        }
        cancellation.ThrowIfCancellationRequested();
        return result;
    }

    /// Resolve a filtered, ordered sibling snapshot. A missing candidate is
    /// different from a cancelled, stale or unavailable list.
    public static async Task<string?> MediaEdge(CatalogStore catalog, ResultHandle files, bool last,
        CancellationToken cancellation = default)
    {
        cancellation.ThrowIfCancellationRequested();
        if (files.CollectionId is not null) throw new ArgumentException("收藏夹没有同级目录。");
        string? NoMatch()
        {
            if (!files.IsPendingView && (files.Pending != 0 || files.Unresolvable != 0))
                throw new IOException("仍有文件无法判断是否符合筛选条件。");
            return null;
        }

        // Reuse the same immutable media order as the viewer. Very large
        // snapshots may omit it, in which case we walk bounded pages.
        long cursor = last ? files.Count : 0;
        bool indexed = false;
        if (files.Navigation is { } nav && nav.Count == files.Count)
        {
            int outside = last ? nav.Count : -1;
            int target = nav.Move(outside, last ? -1 : 1);
            if (target == outside) return NoMatch();
            cursor = last ? target + 1 : target;
            indexed = true;
        }
        while (last ? cursor > 0 : cursor < files.Count)
        {
            int length = (int)Math.Min(indexed ? 1 : DirectoryListing.PageSize, last ? cursor : files.Count - cursor);
            long start = last ? cursor - length : cursor;
            var page = await catalog.ReadPage(files.Id, start, length, cancellation).ConfigureAwait(false);
            if (page.Count != length) throw new IOException("文件列表已更新，请刷新。");
            for (int i = 0; i < length; i++)
            {
                var row = page[last ? length - i - 1 : i];
                if (!PreviewSequence.IsMedia(row.Kind))
                {
                    if (indexed) throw new IOException("文件列表已更新，请刷新。");
                    continue;
                }
                if (row.SourceRootPath is null || row.SourceRootId != files.RootId || row.SourceRootEpoch != files.Epoch)
                    throw new IOException("目录已变化，请刷新。");
                return Path.Combine(row.SourceRootPath, row.RelativePath);
            }
            cursor = last ? start : cursor + length;
        }
        return NoMatch();
    }

    /// Called only on an explicit step past an end. Resolve one sibling at a
    /// time using the caller's normal query (including file sort and filters).
    /// null means a successfully inspected directory with no eligible files.
    public async Task<string?> Cross(string root, FilterSpec view, int direction, string storage,
        bool fullScreen, string currentKind,
        Func<string, bool, CancellationToken, Task<string?>> resolve, CancellationToken cancellation = default)
    {
        if (!CrossFolders || !UsesFullScreenMedia(view, fullScreen, currentKind)) return null;
        if (direction is not (-1 or 1)) throw new ArgumentOutOfRangeException(nameof(direction));
        cancellation.ThrowIfCancellationRequested();
        view.Validate();
        string current = Current(root, view);
        string? parent = Path.GetDirectoryName(current);
        if (string.IsNullOrEmpty(parent)) return null;
        var scope = Path.GetDirectoryName(view.DirectoryScope) ?? "";
        await using var siblings = await List(parent, current, scope, view, storage, cancellation).ConfigureAwait(false);
        long? origin = await siblings.Find(current, cancellation).ConfigureAwait(false);
        if (origin is null) throw new IOException("当前目录已不在上级目录中。");
        long i = origin.Value + direction;
        while (i >= 0 && i < siblings.Count)
        {
            long start = direction > 0 ? i : Math.Max(0, i - DirectoryListing.PageSize + 1);
            var page = await siblings.ReadPage(start, cancellation).ConfigureAwait(false);
            if (page.Count <= i - start) throw new IOException("目录列表已失效。");
            while (i >= start && i < start + page.Count)
            {
                cancellation.ThrowIfCancellationRequested();
                string dir = page[(int)(i - start)];
                string? target = await resolve(dir, direction < 0, cancellation).ConfigureAwait(false);
                cancellation.ThrowIfCancellationRequested();
                if (target is not null)
                {
                    string path = PathRules.ValidateSource(target);
                    if (Path.GetDirectoryName(path) != dir || Path.GetFileName(path).Length == 0)
                        throw new InvalidDataException("候选文件不属于目标目录。");
                    if (!PreviewSequence.IsMedia(FileKinds.Candidate(path)))
                        throw new InvalidDataException("跨目录浏览仅支持图片和视频。");
                    return path;
                }
                i += direction;
            }
        }
        return null;
    }
}
