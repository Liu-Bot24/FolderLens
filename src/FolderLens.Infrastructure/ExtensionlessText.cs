using FolderLens.Contracts;

namespace FolderLens.Infrastructure;

public static class ExtensionlessText
{
    // Only positively identify a readable sample. The content worker already
    // did strict encoding detection and a bounded read with a file stamp.
    public static bool IsReadable(string text)
    {
        if(string.IsNullOrWhiteSpace(text)||text.StartsWith("%PDF-",StringComparison.Ordinal)||
           text.StartsWith("{\\rtf",StringComparison.Ordinal)||text.StartsWith("GIF89a",StringComparison.Ordinal)||
           text.StartsWith("GIF87a",StringComparison.Ordinal))return false;
        bool words=false;
        foreach(char c in text)
        {
            if(c=='\uFFFD'||char.IsControl(c)&&c is not ('\n' or '\r' or '\t' or '\f'))return false;
            if(char.IsLetterOrDigit(c))words=true;
        }
        return words;
    }

    public static async Task<bool> Probe(CatalogStore catalog,WorkerClient worker,RequestContext context,string entryId,
        string path,SourceFileStamp expected,SourceFileProbe source,CancellationToken token)
    {
        if(expected.Length==0||Path.HasExtension(path))return false;
        var excerpt=await new RemoteTextClient(worker,path,context,sourceStamp:expected).ReadExcerpt(2048,token).ConfigureAwait(false);
        if(await source.Read(path,token).ConfigureAwait(false)!=expected)throw new IOException("FileChanged");
        bool readable=IsReadable(excerpt.Text);
        return await catalog.Write(c=>
        {
            using var t=c.BeginTransaction();
            int changed=DirectoryIndexer.Execute(c,t,"""
                UPDATE Files SET kind=$kind,kind_confidence='verified'
                WHERE entry_id=$entry AND root_id=$root AND file_version=$version AND entry_state='present'
                  AND kind='other' AND extension='' AND hydration_state='local'
                  AND EXISTS(SELECT 1 FROM Roots WHERE root_id=$root AND root_epoch=$epoch);
                """,("$kind",readable?"text":"other"),("$entry",entryId),("$root",context.RootId),
                    ("$version",context.FileVersion),("$epoch",context.RootEpoch));
            if(changed==1)
            {
                DirectoryIndexer.Execute(c,t,"""
                    INSERT INTO FieldStates(entry_id,field_group,source_version,state,provider_version,attempt_count)
                    VALUES($entry,'identity',$version,'ready','text-sample-v1',1)
                    ON CONFLICT(entry_id,field_group) DO UPDATE SET source_version=excluded.source_version,
                        state='ready',provider_version=excluded.provider_version,attempt_count=FieldStates.attempt_count+1,
                        error_code=NULL,retry_after_utc_ticks=NULL
                    """,("$entry",entryId),("$version",context.FileVersion));
                if(readable)DirectoryIndexer.Execute(c,t,"UPDATE SchemaInfo SET catalog_revision=catalog_revision+1");
            }
            t.Commit();
            return readable&&changed==1;
        },token).ConfigureAwait(false);
    }
}
