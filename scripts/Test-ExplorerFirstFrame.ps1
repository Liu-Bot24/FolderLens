[CmdletBinding()]
param([Parameter(Mandatory)][string]$AppRoot,[Parameter(Mandatory)][string]$EvidenceRoot)
# Only sample our test window. Ignore DWM-cloaked frames which cannot reach the desktop.
$ErrorActionPreference='Stop'
$exe=(Resolve-Path (Join-Path $AppRoot 'FolderLens.App.exe')).Path
$folder=[IO.Path]::GetFullPath($EvidenceRoot)
if(Test-Path -LiteralPath $folder){throw 'Use a new folder'}
$d=Join-Path $folder 'data'
$images=Join-Path $folder 'pictures'
$null=New-Item -ItemType Directory -Path $images
$target=Join-Path $images '999.png'
Add-Type -AssemblyName System.Drawing
$bitmap=[Drawing.Bitmap]::new(640,360)
$g=[Drawing.Graphics]::FromImage($bitmap)
try{
 $g.Clear([Drawing.Color]::Maroon)
 $bitmap.Save($target,[Drawing.Imaging.ImageFormat]::Png)
 $g.Clear([Drawing.Color]::Teal)
 $bitmap.Save("$images/1.png",[Drawing.Imaging.ImageFormat]::Png)
}finally{$g.Dispose();$bitmap.Dispose()}
foreach($i in 2..477){[IO.File]::Copy("$images/1.png","$images/$i.png")}
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DirectCheck {
 [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hwnd,int attr,out uint value,int size);
 [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h,out int id);
 [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
 [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h,IntPtr dc);
 [DllImport("gdi32.dll")] static extern uint GetPixel(IntPtr dc,int x,int y);
 [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h,out Rect r);
 [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h,ref Point p);
 struct Rect{public int X,Y,W,H;}
 struct Point{public int X,Y;}
 [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr h,IntPtr dc,uint flags);
 [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr h);
 [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleBitmap(IntPtr h,int w,int height);
 [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr dc,IntPtr b);
 [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr b);
 [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);
 [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
 public static string Check(int pid, IntPtr h) {
  if(h==IntPtr.Zero)return "waiting";
  int id;
  GetWindowThreadProcessId(h,out id);
  if(id!=pid)return "inactive"; if(DwmGetWindowAttribute(h,14,out uint cloak,4)==0&&cloak!=0)return "cloaked";
  Rect r;Point p=new Point();
  if(!GetClientRect(h,out r)||!ClientToScreen(h,ref p)||r.W<300||r.H<200)return "small";
  IntPtr window=GetDC(h),dc=CreateCompatibleDC(window),b=CreateCompatibleBitmap(window,r.W,r.H),old=SelectObject(dc,b);
  p.X=p.Y=0;
  PrintWindow(h,dc,3);
  try{
    uint rgb=GetPixel(dc,p.X+r.W/2,p.Y+r.H/2);
    uint edge=GetPixel(dc,p.X+r.W*3/4,p.Y+r.H/3);

    var state=Math.Abs((int)(rgb&255)-128)<22 && (rgb>>8&255)<23 && (rgb>>16&255)<23 ? "target" : (edge&255)>220&&(edge>>8&255)>220&&(edge>>16&255)>220?"bright":"other";
    return r.W+"x"+r.H+" "+rgb.ToString("x6")+" "+edge.ToString("x6")+" "+state;
  }finally{SelectObject(dc,old);DeleteObject(b);DeleteDC(dc);ReleaseDC(h,window);}
 }
}
'@
$null=[DirectCheck]::SetThreadDpiAwarenessContext([IntPtr](-4))
$events=@()
$clock=[Diagnostics.Stopwatch]::StartNew()
$p=Start-Process -FilePath $exe -ArgumentList @('--data-dir',('"'+$d+'"'),('"'+$target+'"')) -WindowStyle Normal -PassThru
try{
 $last=''
 $first=$null
 $cache=$null
 $root=$null
 while(!$p.HasExited -and $clock.Elapsed.TotalSeconds -lt 8){
  $now=$clock.ElapsedMilliseconds
  $p.Refresh();$state=[DirectCheck]::Check($p.Id,$p.MainWindowHandle)
  if($last -ne $state){$last=$state;$events+="$now $state"}
  if(!$first -and $state -like '* target'){$first=$now}
  if(!$cache -and (Test-Path "$d/cache/thumbnails")){$cache=$now}
  if(!$root -and (Test-Path "$d/runtime")){$root=$now}
  if($first -and ($now-$first) -gt 2450){break}
  Start-Sleep -Milliseconds 4
 }
}finally{
 $p.Refresh()
 if(!$p.HasExited -and $p.Path -eq $exe -and $p.MainWindowHandle){
  if(!$p.CloseMainWindow() -or !$p.WaitForExit(35000)){throw "Test window $($p.Id) still open"}
 }
}
$proof=[pscustomobject]@{events=$events;first=$first;runtime=$root;cache=$cache;exit=$p.ExitCode}
$proof|ConvertTo-Json|Tee-Object -FilePath "$folder/timing.json"
if(!$first -or $p.ExitCode -ne 0 -or ($events -match ' (bright|other)$')){throw 'Unexpected visible frame during Explorer activation'}
