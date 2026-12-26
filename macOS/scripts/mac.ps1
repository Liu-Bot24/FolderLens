#requires -Version 7.4
<#
Edits happen on Windows; builds and runs happen on a Mac over SSH.

  mac.ps1 sync                      Copy the working tree to the Mac
  mac.ps1 build [debug|release]     Sync, then build FolderLens.app on the Mac
  mac.ps1 test                      Sync, then run the package tests on the Mac
  mac.ps1 fixtures [count]          Sync, then generate the fixture folder on the Mac
  mac.ps1 run [app args...]         Launch the built app in the Mac's GUI session
  mac.ps1 verify <scenario> [args]  Build, run a verification scenario, fetch its evidence
  mac.ps1 verify-all                Verify all scenarios, creating missing fixtures
  mac.ps1 benchmark [scan]          Profile tiny-100000, then both million-row loads unless scan only
  mac.ps1 check-data-dir            Check rejection of invalid startup paths
  mac.ps1 resolve                   Resolve dependencies and copy back Package.resolved
  mac.ps1 stop                      Quit a running FolderLens on the Mac

The Mac's SSH host comes from $env:FOLDERLENS_MAC_HOST or the first line of .mac-host
in the repository root (git-ignored). Everything on the Mac lives under ~/build/FolderLens-mac
and is disposable: it is a build directory, not a copy to keep.
#>
param(
    [Parameter(Position = 0, Mandatory)][ValidateSet('sync', 'status', 'check-data-dir', 'benchmark', 'resolve', 'build', 'test', 'fixtures', 'run', 'verify', 'verify-all', 'stop')][string]$Command,
    [Parameter(Position = 1, ValueFromRemainingArguments)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$RemoteBase = 'build/FolderLens-mac'
$RemoteSrc = "$RemoteBase/src"

function Get-MacHost {
    if ($env:FOLDERLENS_MAC_HOST) { return $env:FOLDERLENS_MAC_HOST }
    $file = Join-Path $Root '.mac-host'
    if (Test-Path $file) { return (Get-Content $file -TotalCount 1).Trim() }
    throw 'Set $env:FOLDERLENS_MAC_HOST or write the SSH host name into .mac-host.'
}
$MacHost = Get-MacHost

function Invoke-Mac([string]$Script) {
    $envScript = "export TMPDIR=~/$RemoteBase/tmp/ CLANG_MODULE_CACHE_PATH=~/$RemoteBase/cache/clang SWIFTPM_MODULECACHE_OVERRIDE=~/$RemoteBase/cache/swift; "
    ssh -o BatchMode=yes -o ConnectTimeout=10 $MacHost ($envScript + $Script)
    if ($LASTEXITCODE -ne 0) { throw "Remote command failed with exit code $LASTEXITCODE" }
}

function Sync-Source {
    $scratch = Join-Path $Root '.build'
    New-Item -ItemType Directory -Force $scratch | Out-Null
    $archive = Join-Path $scratch 'folderlens-mac.tgz'
    try {
        Push-Location $Root
        # Tracked and untracked files that git does not ignore.
        $files = git ls-files --cached --others --exclude-standard
        if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed' }
        $list = Join-Path $scratch 'folderlens-mac.lst'
        $files | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Set-Content -LiteralPath $list -Encoding utf8NoBOM
        tar -czf $archive -T $list
        if ($LASTEXITCODE -ne 0) { throw 'tar failed' }
    } finally { Pop-Location }
    Invoke-Mac "mkdir -p $RemoteBase/tmp $RemoteBase/cache"
    scp -q -o BatchMode=yes $archive "${MacHost}:$RemoteBase/source.tgz"
    if ($LASTEXITCODE -ne 0) { throw 'scp failed' }
    Invoke-Mac "set -e; rm -rf $RemoteSrc; mkdir -p $RemoteSrc; tar -xzf $RemoteBase/source.tgz -C $RemoteSrc; rm -f $RemoteBase/source.tgz; chmod +x $RemoteSrc/scripts/*.sh"
}

function Build-App([string]$Config = 'debug') {
    Sync-Source
    Invoke-Mac "bash $RemoteSrc/scripts/build-app.sh ~/$RemoteSrc ~/$RemoteBase $Config"
}

# Matches only instances started from the build directory, never a FolderLens the user
# runs from /Applications or elsewhere.
$BuildBinaryPattern = "^/[^ ]*/$RemoteBase/FolderLens[.]app/Contents/MacOS/FolderLens( |$)"

function Stop-App {
    ssh -o BatchMode=yes $MacHost "pkill -f '$BuildBinaryPattern' && sleep 1; true"
}

function Quote-Args([string[]]$Values) {
    ($Values | ForEach-Object { "'" + ($_ -replace "'", "'\''") + "'" }) -join ' '
}

switch ($Command) {
    'sync' { Sync-Source }
    'status' {
        Invoke-Mac "cd ~/$RemoteBase && ls -la evidence/`$(ls -t evidence | head -1); ls -la tmp/verify-data; pgrep -fl '$BuildBinaryPattern' || true"
        Invoke-Mac "cd ~/$RemoteBase && du -sk fixtures/tiny-100000 fixtures/anchor fixtures/photos; du -sk fixtures/permission/Open fixtures/navigation/Real/Open"
    }
    'resolve' {
        Sync-Source
        Invoke-Mac 'cd ~/build/FolderLens-mac/src && swift --version && swift package --scratch-path ../.build --cache-path ../cache --disable-dependency-cache resolve'
        scp -q -o BatchMode=yes "${MacHost}:$RemoteSrc/Package.resolved" $Root
        if ($LASTEXITCODE -ne 0) { throw 'Package.resolved copy failed' }
    }
    'build' { Build-App ($Rest | Select-Object -First 1) }
    'check-data-dir' {
        Build-App 'debug'
        $local = Join-Path $Root "evidence/$(Get-Date -Format yyyyMMdd-HHmmss)-check-data-dir"
        New-Item -ItemType Directory -Force $local | Out-Null
        Invoke-Mac 'cd ~/build/FolderLens-mac && bash src/scripts/check-data-dir.sh' |
            Tee-Object -FilePath (Join-Path $local 'result.log')
    }
    'benchmark' {
        Sync-Source
        $local = Join-Path $Root "evidence/$(Get-Date -Format yyyyMMdd-HHmmss)-benchmark"
        New-Item -ItemType Directory -Force $local | Out-Null
        $option = if ($Rest -and $Rest[0] -eq 'scan') { '--scan-only' } else { '' }
        Invoke-Mac "cd ~/$RemoteSrc && swift run -c release --scratch-path ../.build FolderLensBench ../tmp ../fixtures/tiny-100000 $option" |
            Tee-Object -FilePath (Join-Path $local 'result.json')
    }
    'test' {
        Sync-Source
        $local = Join-Path $Root "evidence/$(Get-Date -Format yyyyMMdd-HHmmss)-test"
        New-Item -ItemType Directory -Force $local | Out-Null
        Invoke-Mac "set -o pipefail; cd ~/$RemoteSrc && swift test --scratch-path ~/$RemoteBase/.build 2>&1 | grep -v '^\[' " |
            Tee-Object -FilePath (Join-Path $local 'test.log')
    }
    'fixtures' {
        Sync-Source
        # Whitelist modes before interpolating a disposable fixture path.
        $mode = if ($Rest) { $Rest[0] } else { '200' }
        if ($mode -notmatch '^(colors|navigation|permission|anchor|photos|tiny-(10000|100000)|[1-9][0-9]*)$') { throw 'Unknown fixture mode' }
        Invoke-Mac "set -o pipefail; cd ~/$RemoteSrc && swift run --scratch-path ~/$RemoteBase/.build FolderLensFixtures ~/$RemoteBase/fixtures/$mode $mode 2>&1 | grep -v '^\['"
    }
    'run' {
        Stop-App
        Invoke-Mac "open -n ~/$RemoteBase/FolderLens.app --args $(Quote-Args $Rest)"
    }
    'stop' { Stop-App }
    'verify' {
        if (-not $Rest) { throw 'verify needs a scenario name' }
        $scenario = $Rest[0]
        if ($scenario -notmatch '^[a-z-]+$') { throw 'Invalid scenario' }
        $extra = @($Rest | Select-Object -Skip 1)
        if ('--root' -notin $extra) {
            $default = @{
                'scan-anchor' = 'anchor'; 'switch-root' = 'tiny-100000'; 'scan-photos' = 'photos'; navigation = 'navigation'
                'scan-large' = 'tiny-100000'; 'permission' = 'permission'
            }[$scenario]
            if ($default) { $extra += @('--root', "fixtures/$default") }
        }
        Build-App 'debug'
        Stop-App
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $remoteHome = (ssh -o BatchMode=yes $MacHost 'printf %s "$HOME"')
        $remoteOut = "$RemoteBase/evidence/$stamp-$scenario"
        # Arguments like fixtures/colors refer to the fixture folders under the remote build directory.
        $extra = @($extra | ForEach-Object { if ($_ -match '^fixtures/') { "$remoteHome/$RemoteBase/$_" } else { $_ } })
        $argsText = Quote-Args (@('--verify', $scenario, '--out', "$remoteHome/$remoteOut", '--data-dir', "$remoteHome/$RemoteBase/tmp/verify-data") + $extra)
        # The scenario quits the app when it is done; give up after 180 seconds.
        $completion = Invoke-Mac @"
mkdir -p ~/$remoteOut && open -n ~/$RemoteBase/FolderLens.app --args $argsText || exit 1
sleep 2
for i in `$(seq 1 180); do pgrep -f '$BuildBinaryPattern' >/dev/null || break; sleep 1; done
if pgrep -f '$BuildBinaryPattern' >/dev/null; then
    echo 'verify: timed out, app killed'
    pkill -f '$BuildBinaryPattern'
elif test -n "`$(find ~/$RemoteBase/tmp/verify-data -name 'FolderLensRuntime-*' -print -quit)"; then
    echo 'verify: runtime directory left after exit'
else
    echo 'clean exit'
fi
"@
        $local = Join-Path $Root "evidence/$stamp-$scenario"
        New-Item -ItemType Directory -Force $local | Out-Null
        scp -q -r -o BatchMode=yes "${MacHost}:$remoteOut/*" $local
        Get-ChildItem $local | Select-Object Name, Length | Format-Table -AutoSize | Out-String | Write-Host
        $result = Join-Path $local 'result.json'
        if (Test-Path $result) { Get-Content $result -Raw | Write-Host } else { Write-Host 'no result.json' }
        Write-Host "evidence=$local"
        Write-Host $completion
        if ($completion -ne 'clean exit' -or $LASTEXITCODE -ne 0 -or !(Test-Path $result) -or (Get-Content $result -Raw | ConvertFrom-Json).status -ne 'PASS') { throw "$scenario failed" }
    }
    'verify-all' {
        $cases = [ordered]@{
            launch = ''; 'browse-preview' = 'colors'; 'browse-many' = '2000'
            'scan-large' = 'tiny-100000'; 'scan-anchor' = 'anchor'
            'switch-root' = 'tiny-100000'; permission = 'permission'; 'scan-photos' = 'photos'; navigation = 'navigation'
        }
        $summary = [ordered]@{}
        foreach ($name in $cases.Keys) {
            $mode = $cases[$name]
            $options = @()
            if ($mode) {
                $exists = ssh -o BatchMode=yes $MacHost "test -d $RemoteBase/fixtures/$mode && echo yes || echo no"
                if ($exists -eq 'no') {
                    pwsh -NoProfile -File $PSCommandPath fixtures $mode
                    if ($LASTEXITCODE -ne 0) { $summary[$name] = 'FAIL'; continue }
                }
                $options = @('--root', "fixtures/$mode")
            }
            pwsh -NoProfile -File $PSCommandPath verify $name @options
            $summary[$name] = if ($LASTEXITCODE -eq 0) { 'PASS' } else { 'FAIL' }
        }
        $summary.GetEnumerator() | Format-Table -AutoSize
        if ($summary.Values -contains 'FAIL') { throw 'Verification failed' }
    }
}
