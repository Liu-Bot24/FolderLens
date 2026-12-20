using System.Runtime.InteropServices;
using System.Text;
using FolderLens.Core;

namespace FolderLens.App;

internal static class ExplorerSort
{
    [DllImport("user32.dll",CharSet=CharSet.Unicode)]
    private static extern int GetClassName(nint window,StringBuilder name,int capacity);
    private static int busy;

    // Only ask the Explorer window which launched this request. A slow or
    // disconnected shell extension cannot hold the image decoder or UI thread.
    internal sealed record Order(SortSpec Sort,Dictionary<string,int> Names);

    internal static Task<Order?> Read(long foreground,string file)
    {
        var name=new StringBuilder(64);
        if(foreground==0||GetClassName((nint)foreground,name,name.Capacity)==0||
            name.ToString()!="CabinetWClass"||Interlocked.Exchange(ref busy,1)!=0)
            return Task.FromResult<Order?>(null);
        var result=new TaskCompletionSource<Order?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread=new Thread(()=>
        {
            try{result.TrySetResult(FromWindow(foreground,file));}
            catch(Exception){result.TrySetResult(null);}
            finally{Volatile.Write(ref busy,0);}
        }){IsBackground=true};
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return WithDeadline(result.Task);
    }
    private static async Task<Order?> WithDeadline(Task<Order?> task)
    {
        try{return await task.WaitAsync(TimeSpan.FromMilliseconds(450)).ConfigureAwait(false);}
        catch(TimeoutException){return null;}
    }

    private static Order? FromWindow(long foreground,string file)
    {
        dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("Shell.Application")!)!;
        dynamic windows=shell.Windows();
        try
        {
            Order? found=null;
            for(int i=0;i<(int)windows.Count;i++)
            {
                dynamic window=windows.Item(i);
                if(window is null)continue;
                try
                {
                    if((long)window.HWND!=foreground)continue;
                    dynamic view=window.Document;
                    try
                    {
                        if(!string.Equals((string)view.Folder.Self.Path,Path.GetDirectoryName(file),StringComparison.OrdinalIgnoreCase))continue;
                        if(!string.Equals((string?)view.FocusedItem?.Path,file,StringComparison.OrdinalIgnoreCase))
                        {
                            dynamic selection=view.SelectedItems();
                            if(selection.Count!=1||!string.Equals((string?)selection.Item(0)?.Path,file,StringComparison.OrdinalIgnoreCase))continue;
                        }
                        if(found is not null)return null;
                        var names=ReadVisibleOrder((object)window,file);
                        if(names!=null)found=new(Parse((string)view.SortColumns),names);
                    }
                    finally{Marshal.ReleaseComObject(view);}
                }
                finally{Marshal.ReleaseComObject(window);}
            }
            return found;
        }
        finally{Marshal.ReleaseComObject(windows);Marshal.ReleaseComObject(shell);}
    }

    // Request a read-only data object in view order. Never change selection or
    // put anything on the clipboard. Accept only a bounded, single-directory view.
    private static Dictionary<string,int>? ReadVisibleOrder(object window,string file)
    {
        var service=new Guid("4C96BE40-915C-11CF-99D3-00AA004AE837");
        var iid=typeof(IShellBrowser).GUID;
        ((IServiceProvider)window).QueryService(ref service,ref iid,out var browser);
        try
        {
            browser.QueryActiveShellView(out var active);
            try
            {
                var view=(IFolderView)active;
                view.ItemCount(2,out int count);
                if(count is <1 or >16384)return null;
                iid=typeof(System.Runtime.InteropServices.ComTypes.IDataObject).GUID;
                view.Items(0x80000002,ref iid,out var items);
                try
                {
                    var format=new System.Runtime.InteropServices.ComTypes.FORMATETC
                    {
                        cfFormat=15,lindex=-1,dwAspect=System.Runtime.InteropServices.ComTypes.DVASPECT.DVASPECT_CONTENT,
                        tymed=System.Runtime.InteropServices.ComTypes.TYMED.TYMED_HGLOBAL
                    };
                    items.GetData(ref format,out var medium);
                    try
                    {
                        if(DragQueryFile(medium.unionmember,uint.MaxValue,null,0)!=count)return null;
                        var names=new Dictionary<string,int>(StringComparer.Ordinal);
                        var path=new StringBuilder(32768);
                        for(uint index=0;index<count;index++)
                        {
                            if(DragQueryFile(medium.unionmember,index,path,path.Capacity)==0)return null;
                            string entry=path.ToString();
                            if(!string.Equals(Path.GetDirectoryName(entry),Path.GetDirectoryName(file),StringComparison.OrdinalIgnoreCase)||
                                !names.TryAdd(Path.GetFileName(entry),(int)index))return null;
                        }
                        return names.ContainsKey(Path.GetFileName(file))?names:null;
                    }
                    finally{ReleaseStgMedium(ref medium);}
                }
                finally{Marshal.ReleaseComObject(items);}
            }
            finally{Marshal.ReleaseComObject(active);}
        }
        finally{Marshal.ReleaseComObject(browser);}
    }

    [DllImport("shell32.dll",CharSet=CharSet.Unicode)]
    private static extern uint DragQueryFile(nint drop,uint index,StringBuilder? path,int count);
    [DllImport("ole32.dll")] private static extern void ReleaseStgMedium(ref System.Runtime.InteropServices.ComTypes.STGMEDIUM medium);
    [ComImport,Guid("6D5140C1-7436-11CE-8034-00AA006009FA"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IServiceProvider{void QueryService(ref Guid service,ref Guid iid,out IShellBrowser browser);}
    [ComImport,Guid("000214E2-0000-0000-C000-000000000046"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellBrowser
    {
        void GetWindow();void ContextSensitiveHelp();void InsertMenusSB();void SetMenuSB();void RemoveMenusSB();
        void SetStatusTextSB();void EnableModelessSB();void TranslateAcceleratorSB();void BrowseObject();
        void GetViewStateStream();void GetControlWindow();void SendControlMsg();
        void QueryActiveShellView([MarshalAs(UnmanagedType.IUnknown)]out object view);
    }
    [ComImport,Guid("CDE725B0-CCC9-4519-917E-325D72FAB4CE"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IFolderView
    {
        void GetCurrentViewMode();void SetCurrentViewMode();void GetFolder();void Item();
        void ItemCount(uint flags,out int count);
        void Items(uint flags,ref Guid iid,out System.Runtime.InteropServices.ComTypes.IDataObject items);
    }

    internal static SortSpec Parse(string columns)
    {
        if(!columns.StartsWith("prop:",StringComparison.OrdinalIgnoreCase))return new();
        string key=columns[5..].TrimEnd(';');
        string direction=key.StartsWith('-')?"desc":"asc";
        return key.TrimStart('-').ToLowerInvariant() switch
        {
            "system.itemnamedisplay" or "system.filename"=>new("name",direction),
            "system.datemodified"=>new("modified",direction),
            "system.size"=>new("logicalBytes",direction),
            _=>new()
        };
    }
}
