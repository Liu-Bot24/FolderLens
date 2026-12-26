// Shared by the per-user installer and the portable preparation wizard.
// Only exact artifacts from the pinned vendors may supply these native files.
var
  Providers: TDownloadWizardPage;

procedure InitializeWizard;
begin
  Providers := CreateDownloadPage('FolderLens', 'Downloading and verifying media components...', nil);
  Providers.ShowBaseNameInsteadOfUrl := True;
end;

procedure QueueProvider(const Url, Archive, Hash: String);
var Local, Target: String;
begin
  Local := ExpandConstant('{src}\FolderLens-deps\') + Archive;
  Target := ExpandConstant('{tmp}\') + Archive;
  if FileExists(Local) then begin
    if not CopyFile(Local, Target, False) then
      RaiseException('Cannot read ' + Archive);
    if CompareText(GetSHA256OfFile(Target), Hash) <> 0 then
      RaiseException('SHA-256 mismatch in FolderLens-deps: ' + Archive);
  end else
    Providers.Add(Url, Archive, Hash);
end;

procedure UnpackProvider(const Archive, Hash, Members: String);
var Target: String;
    Code: Integer;
begin
  Target := ExpandConstant('{tmp}\') + Archive;
  if CompareText(GetSHA256OfFile(Target), Hash) <> 0 then
    RaiseException('Archive SHA-256 mismatch: ' + Archive);
  if not Exec(ExpandConstant('{sys}\tar.exe'), '-xf "' + Target + '" ' + Members,
              ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
    RaiseException('Extraction failed: ' + Archive);
end;

procedure VerifyComponent(const Member, Hash: String);
begin
  if CompareText(GetSHA256OfFile(ExpandConstant('{tmp}\') + Member), Hash) <> 0 then
    RaiseException('Component SHA-256 mismatch: ' + Member);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
  Providers.Clear;
  Providers.Show;
  try
    try
      #include OnlineSteps
    except
      Result := GetExceptionMessage + #13#10 +
        'Check your connection, or put the original archives into FolderLens-deps beside this program.';
    end;
  finally
    Providers.Hide;
  end;
end;
