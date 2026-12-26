[Setup]
AppName=FolderLens
AppVersion=0.1.0
AppVerName=FolderLens Portable
SetupIconFile=..\src\FolderLens.App\Assets\FolderLens.ico
OutputDir={#OutputRoot}
OutputBaseFilename=Prepare-FolderLens
DefaultDirName={src}\app
DisableDirPage=yes
DisableProgramGroupPage=yes
UsePreviousAppDir=no
DirExistsWarning=no
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.22000
Uninstallable=no
CreateUninstallRegKey=no
CloseApplications=no
RestartApplications=no
WizardStyle=modern

[Files]
#include SourceFileList

[Code]
function InitializeSetup(): Boolean;
begin
  Result := FileExists(ExpandConstant('{src}\app\FolderLens.App.exe')) and
            FileExists(ExpandConstant('{src}\app\portable.json'));
  if not Result then
    SuppressibleMsgBox('Extract the whole FolderLens ZIP before preparing it.', mbError, MB_OK, IDOK);
end;
#include "OnlineComponents.iss"
