[CmdletBinding()]
param([string]$InstalledAppRoot)
. "$PSScriptRoot\Common.ps1"

# Check the associations against the same extension sets used by the viewer.
$source=Get-Content -LiteralPath (Join-Path $script:ProjectRoot 'src\FolderLens.Core\FileKinds.cs')
$imageSets=@($source|Where-Object {$_ -match 'HashSet<string> (Images|Raw)\s*='})
if($imageSets.Count -ne 2){throw 'Cannot find image and RAW extension sets.'}
$extensions=@([regex]::Matches(($imageSets -join ' '),'"(\.[a-z0-9]+)"')|ForEach-Object {$_.Groups[1].Value}|Sort-Object -Unique)
$setup=Get-Content -LiteralPath (Join-Path $script:ProjectRoot 'installer\FolderLens.iss') -Raw
$declared=[regex]::Match($setup,'(?m)^#define ImageTypes "([^"]+)"').Groups[1].Value
$types=@($declared.Split('|',[StringSplitOptions]::RemoveEmptyEntries))
if(!$types.Count -or $types.Count -ne $extensions.Count -or (Compare-Object $extensions $types)){throw 'The installer must register each image and RAW extension exactly once.'}
foreach($entry in @('ChangesAssociations=yes','Software\Classes\{#Ext}\OpenWithProgids','Applications\FolderLens.App.exe\SupportedTypes','FolderLens.Image\shell\open\command','Software\FolderLens\Capabilities\FileAssociations','Software\RegisteredApplications')){
    if(!$setup.Contains($entry)){throw "Missing Open With registration: $entry"}
}
if($setup -match '(?im)^Root:.*\\(UserChoice|OpenWithList)\b'){throw 'The setup must not change the default image viewer or edit user history.'}
Write-Host "PASS: installer lists all $($types.Count) image and RAW extensions."
if(!$InstalledAppRoot){return}

$exe=(Get-Item -LiteralPath (Join-Path $InstalledAppRoot 'FolderLens.App.exe')).FullName
$expected='"'+$exe+'" "%1"'
$classes='HKCU:\Software\Classes'
$application="$classes\Applications\FolderLens.App.exe"
$progId='FolderLens.Image'
$caps='Software\FolderLens\Capabilities'
if((Get-Item -LiteralPath $application).GetValue('FriendlyAppName') -ne 'FolderLens' -or
    [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileDescription -ne 'FolderLens' -or
    (Get-Item -LiteralPath 'HKCU:\Software\RegisteredApplications').GetValue('FolderLens') -ne $caps){throw 'Wrong application name or capabilities path.'}
foreach($handler in @($application,"$classes\$progId")){
    if((Get-Item -LiteralPath "$handler\shell\open\command").GetValue('') -ne $expected){throw "Unexpected image command in $handler"}
}
$supported=(Get-Item -LiteralPath "$application\SupportedTypes").GetValueNames()
$mapped=Get-Item -LiteralPath "HKCU:\$caps\FileAssociations"
foreach($ext in $extensions){
    $verbs=(Get-Item -LiteralPath "$classes\$ext\OpenWithProgids").GetValueNames()
    if($verbs -notcontains $progId -or $supported -notcontains $ext -or $mapped.GetValue($ext) -ne $progId){throw "Missing image registration: $ext"}
}
Write-Host "PASS: registered names, commands and all $($extensions.Count) per-user image types match the installed build."
