using FolderLens.Core;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class FirstPagePrefixTests
{
    [Fact]
    public async Task CategoryPageAgreesWithFrozenOrderAcrossDensityAndNameTies()
    {
        string directory=Path.Combine(Path.GetTempPath(),"FolderLens-prefix",Guid.NewGuid().ToString("N"));
        await using var catalog=new CatalogStore(directory);
        await catalog.Initialize();
        await catalog.SeedBenchmark(1_024);
        int generation=0;
        foreach (int names in new[] { 1, 2, 31, 1_024 })
        foreach (int stride in new[] { 1, 2, 5, 2_048 })
        {
            await catalog.Write(c =>
            {
                using var cmd=c.CreateCommand();
                cmd.CommandText="""
                    UPDATE Files SET name_sort_key=CAST(printf('%04d',CAST(entry_id AS INTEGER)%$names) AS BLOB),
                    kind=CASE WHEN CAST(entry_id AS INTEGER)%$stride=0 THEN 'image' ELSE 'text' END
                    """;
                cmd.Parameters.AddWithValue("$names",names);
                cmd.Parameters.AddWithValue("$stride",stride);
                return cmd.ExecuteNonQuery();
            });
            var filter=new FilterSpec { RootId="benchmark", Kinds=["image"] };
            var page=await catalog.ReadFirstPage(filter);
            var snapshot=await catalog.CreateSnapshot(filter,1,++generation);
            var expected=await catalog.ReadPage(snapshot.Id,0,256);
            Assert.Equal(expected.ToArray(),page.Items.ToArray());
        }
    }
}
