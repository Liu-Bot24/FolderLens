# Build online Windows preview packages from a verified Production publish tree.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ArtifactRoot,
    [Parameter(Mandatory)][string]$OutputRoot,
    [Parameter(Mandatory)][ValidatePattern('^[0-9][0-9A-Za-z.-]+$')][string]$Version,
    [string]$Compiler
)
. "$PSScriptRoot/Common.ps1"
$root = Resolve-ProjectPath $ArtifactRoot
$app = Join-Path $root 'app'
$out = Resolve-ProjectPath $OutputRoot
if (Test-Path -LiteralPath $out) {throw 'Choose a new output directory.'}
$null = New-Item -ItemType Directory -Path $out
if (!$Compiler) {$Compiler = Join-Path $script:ProjectRoot '.tools/inno/ISCC.exe'}
$manifest = Get-Content -LiteralPath "$root/release-manifest.json" -Raw | ConvertFrom-Json
if ($manifest.buildFlavor -ne 'Production' -or $manifest.developmentDiagnostics -or
    $manifest.buildId -notmatch '^[0-9A-Za-z.-]+$') {throw 'Expected a production candidate.'}
$all = @(Get-PackageFiles $app $manifest)
$providers = Get-Content "$script:ProjectRoot/installer/online-components.json" -Raw | ConvertFrom-Json
$external = @{}
$downloads = @()
$extract = @()
$checks = @()
$lines = @()
foreach ($source in $providers) {
    if ($source.url -cnotmatch '^https://(github\.com/GyanD/codexffmpeg/releases/download/|api\.nuget\.org/v3-flatcontainer/|www\.libraw\.org/data/)[A-Za-z0-9_./-]+$' -or
        $source.name -notmatch '^[A-Za-z0-9_.-]+$' -or $source.sha256 -notmatch '^[a-f0-9]{64}$' -or
        !$source.url.EndsWith('/'+$source.name)) {throw 'Invalid provider entry.'}
    $members = @()
    foreach ($file in $source.files) {
        $relative = $file.path
        if ($file.member -notmatch '^[a-z0-9_][a-z0-9_./-]+$' -or $file.member.Contains('..') -or
            [IO.Path]::GetFileName($relative) -cne [IO.Path]::GetFileName($file.member) -or $external.ContainsKey($relative)) {
            throw 'Invalid provider file.'
        }
        $item = @($all | Where-Object path -ceq $relative)
        if ($item.Count -ne 1 -or $item[0].sha256 -notmatch '^[a-f0-9]{64}$') {throw "Missing $relative"}
        $external[$relative] = $true
        $members += $file.member
        $member = $file.member.Replace('/','\')
        $folder = (Split-Path $relative -Parent).Replace('/','\')
        $lines += 'Source: "{tmp}\'+$member+'"; DestDir: "{app}\'+$folder+'"; ExternalSize: '+$item[0].bytes+'; Flags: external ignoreversion'
        $checks += "VerifyComponent('$member', '$($item[0].sha256)');"
    }
    $downloads += "QueueProvider('$($source.url)', '$($source.name)', '$($source.sha256)');"
    $extract += "UnpackProvider('$($source.name)', '$($source.sha256)', '$($members -join ' ')');"
}
$required = @('native/ffmpeg/ffmpeg.exe','native/ffmpeg/ffprobe.exe','workers/Magick.Native-Q16-x64.dll','workers/libraw.dll','workers/libvips-42.dll')
if (Compare-Object $required @($external.Keys)) {throw 'Unexpected native components.'}
$included = @($all | Where-Object { !$external.ContainsKey($_.path) })
$build = $manifest.buildId
$steps = Join-Path $out 'steps.iss'
$downloads + @('Providers.Download;') + $extract + $checks | Set-Content -LiteralPath $steps -Encoding UTF8
function Build-Wizard([string]$Name, [string[]]$Entries) {
    $inc = Join-Path $out "$Name-files.iss"
    $Entries | Set-Content -LiteralPath $inc -Encoding UTF8
    & $Compiler /Q "/DOnlineSteps=$steps" "/DAppSource=$app" "/DSourceFileList=$inc" "/DOutputRoot=$out" "/DBuildId=$build" "$script:ProjectRoot/installer/$Name.iss"
    if ($LASTEXITCODE -ne 0) {throw "Compile failed: $Name"}
}
Build-Wizard 'PreparePortable' $lines
$destination = '{app}\versions\{#BuildId}'
$installed = @($lines | ForEach-Object {$_.Replace('{app}', $destination)})
Build-Wizard 'FolderLens' (@(Get-InnoPackageFileLines $included) + $installed)
$base = "FolderLens-$Version-win-x64"
$setup = Join-Path $out "$base-setup.exe"
Move-Item -LiteralPath "$out/FolderLens-$build-win-x64-setup-unsigned.exe" -Destination $setup
$portable = Join-Path $out "$base-portable.zip"
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::Open($portable,[IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($file in $included) {
        $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$file.fullPath,('app/'+$file.path),[IO.Compression.CompressionLevel]::Optimal)
    }
    foreach ($source in @("$root/release-manifest.json","$out/Prepare-FolderLens.exe","$script:ProjectRoot/installer/online-components.json")) {
        $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$source,[IO.Path]::GetFileName($source))
    }
} finally { $zip.Dispose() }
Get-FileHash -Algorithm SHA256 -LiteralPath $setup,$portable
