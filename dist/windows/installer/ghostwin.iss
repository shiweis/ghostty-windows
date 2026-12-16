; The per-user GhostWin installer, compiled by dist/windows/package.ps1.
;
; Installed layout:
;   ghostwin.exe       the stable path for shortcuts, PATH and taskbar pins
;   app-<version>\     conpty.dll, OpenConsole.exe, share\ and LICENSE
;
; Windows cannot overwrite a running executable but can rename it. Setup
; writes the new app-<version>\ first, renames the old ghostwin.exe aside and
; then writes the new one, so an update never closes a terminal session.
;
; build-installer.ps1 passes the required defines: AppVersion (full),
; NumericVersion (X.Y.Z.0), SourceDir (the staged portable files) and IconFile.
; The optional ones let tests install beside a real GhostWin without touching
; its registration.

#ifndef AppVersion
  #error AppVersion is not defined
#endif
#ifndef NumericVersion
  #error NumericVersion is not defined
#endif
#ifndef SourceDir
  #error SourceDir is not defined
#endif
; Never change this: updates, winget and the uninstall entry find the
; installation by it.
#ifndef AppGuid
  #define AppGuid "5AE9D390-71CC-4D51-9D5B-29D1AE546650"
#endif
#ifndef DisplayName
  #define DisplayName "GhostWin"
#endif
#ifndef EnvironmentKey
  #define EnvironmentKey "Environment"
#endif
#ifndef ClassesKey
  #define ClassesKey "Software\Classes"
#endif

[Setup]
AppId={{{#AppGuid}}
AppName={#DisplayName}
AppVersion={#AppVersion}
AppVerName={#DisplayName} {#AppVersion}
AppPublisher=GhostWin
AppPublisherURL=https://ghostwin.dev
AppSupportURL=https://github.com/shiweis/ghostwin/issues
AppUpdatesURL=https://github.com/shiweis/ghostwin/releases
VersionInfoVersion={#NumericVersion}
VersionInfoProductTextVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\{#DisplayName}
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
; With the default, a silent run closes every application that has one of its
; files open, which would end terminal sessions.
CloseApplications=no
RestartApplications=no
SetupMutex=GhostWinSetup-{#AppGuid}
ChangesEnvironment=yes
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern dynamic
SetupIconFile={#IconFile}
UninstallDisplayIcon={app}\ghostwin.exe

[Tasks]
Name: addtopath; Description: "Add GhostWin to PATH"
Name: contextmenu; Description: "Add ""Open GhostWin here"" to the folder menu in File Explorer"
Name: desktopicon; Description: "Create a desktop shortcut"; Flags: unchecked

; Order matters: the executable comes last, once everything it needs is there.
; replacesameversion leaves an identical file alone, so that reinstalling the
; running version does not try to replace its loaded console runtime.
[Files]
Source: "{#SourceDir}\conpty.dll"; DestDir: "{app}\app-{#AppVersion}"; Flags: replacesameversion uninsneveruninstall; BeforeInstall: NoteVersionDir
Source: "{#SourceDir}\OpenConsole.exe"; DestDir: "{app}\app-{#AppVersion}"; Flags: replacesameversion uninsneveruninstall
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}\app-{#AppVersion}"; Flags: ignoreversion uninsneveruninstall
Source: "{#SourceDir}\share\*"; DestDir: "{app}\app-{#AppVersion}\share"; Flags: ignoreversion recursesubdirs uninsneveruninstall
Source: "{#SourceDir}\ghostwin.exe"; DestDir: "{app}"; Flags: ignoreversion; BeforeInstall: MoveOldExecutable
; Lets the test make an update fail after the executable was replaced.
#ifdef TestLockedFile
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}\locked"; Flags: ignoreversion
#endif

[Icons]
Name: "{autoprograms}\{#DisplayName}"; Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"
Name: "{autodesktop}\{#DisplayName}"; Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"; Tasks: desktopicon

; "%V." instead of "%V": for a drive root %V ends in a backslash, which would
; escape the closing quote. Windows ignores the trailing dot.
[Registry]
#define MenuEntry(str Parent) \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin"; ValueType: string; ValueData: "Open GhostWin here"; Flags: uninsdeletekey; Tasks: contextmenu' + NewLine + \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\ghostwin.exe"; Tasks: contextmenu' + NewLine + \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin\command"; ValueType: string; ValueData: """{app}\ghostwin.exe"" --working-directory=""%V."""; Tasks: contextmenu' + NewLine + \
  'Root: HKCU; Subkey: "' + ClassesKey + '\' + Parent + '\shell\GhostWin"; Flags: deletekey dontcreatekey; Tasks: not contextmenu'
#emit MenuEntry("Directory")
#emit MenuEntry("Directory\Background")
#emit MenuEntry("Drive")

[Run]
Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"; Description: "Start GhostWin"; Flags: nowait postinstall skipifsilent

[Code]
var
  MovedTo: String;
  Installed: Boolean;
  CreatedVersionDir: Boolean;

{ Runs before the first file is written. Setup's own rollback skips files that
  are marked uninsneveruninstall, so DeinitializeSetup removes a new version
  directory itself; one that was already there must stay. }
procedure NoteVersionDir;
begin
  if not FileExists(ExpandConstant('{app}\app-{#AppVersion}\share\terminfo\ghostty.terminfo')) then
    CreatedVersionDir := True;
end;

procedure MoveOldExecutable;
var
  Current, Target: String;
  N: Integer;
begin
  Current := ExpandConstant('{app}\ghostwin.exe');
  if not FileExists(Current) then
    exit;
  N := 0;
  repeat
    N := N + 1;
    Target := ExpandConstant('{app}\ghostwin-') + IntToStr(N) + '.old.exe';
  until not FileExists(Target);
  if RenameFile(Current, Target) then begin
    MovedTo := Target;
    Log('Moved the old executable to ' + Target);
  end else
    { Setup then tries to replace the file itself and reports the failure. }
    Log('Could not rename the old executable');
end;

{ Deletes renamed executables. Windows refuses to delete one that is running,
  so False means an older GhostWin is still open. }
function DeleteOldExecutables: Boolean;
var
  Find: TFindRec;
  Dir: String;
begin
  Result := True;
  Dir := ExpandConstant('{app}\');
  if FindFirst(Dir + 'ghostwin-*.old.exe', Find) then
    try
      repeat
        if not DeleteFile(Dir + Find.Name) then begin
          Log('Still running: ' + Find.Name);
          Result := False;
        end;
      until not FindNext(Find);
    finally
      FindClose(Find);
    end;
end;

{ Removes every app-* directory except Keep. Only call this when no older
  GhostWin runs: a directory can be renamed and its files deleted while a
  process still needs them. }
procedure DeleteVersionDirs(const Keep: String);
var
  Find: TFindRec;
  Dir: String;
begin
  Dir := ExpandConstant('{app}\');
  if FindFirst(Dir + 'app-*', Find) then
    try
      repeat
        if (Find.Attributes and FILE_ATTRIBUTE_DIRECTORY <> 0) and
           (CompareText(Find.Name, Keep) <> 0) then begin
          if DelTree(Dir + Find.Name, True, True, True) then
            Log('Removed ' + Find.Name)
          else
            Log('Could not remove all of ' + Find.Name);
        end;
      until not FindNext(Find);
    finally
      FindClose(Find);
    end;
end;

{ Adds the install directory to the user's PATH once, or removes it. }
procedure UpdatePath(const Add: Boolean);
var
  Old, New, App: String;
  Parts: TArrayOfString;
  I: Integer;
begin
  App := ExpandConstant('{app}');
  if not RegQueryStringValue(HKEY_CURRENT_USER, '{#EnvironmentKey}', 'Path', Old) then
    Old := '';
  New := '';
  Parts := StringSplit(Old, [';'], stExcludeEmpty);
  for I := 0 to GetArrayLength(Parts) - 1 do
    if CompareText(RemoveBackslashUnlessRoot(Parts[I]), App) <> 0 then
      New := New + Parts[I] + ';'
    else if Add then
      exit;
  if Add then
    New := New + App
  else if Pos(';' + Lowercase(App), ';' + Lowercase(Old)) = 0 then
    exit
  else if New <> '' then
    Delete(New, Length(New), 1);
  if not RegWriteExpandStringValue(HKEY_CURRENT_USER, '{#EnvironmentKey}', 'Path', New) then
    Log('Could not update PATH');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep <> ssPostInstall then
    exit;
  Installed := True;
  UpdatePath(WizardIsTaskSelected('addtopath'));
  if DeleteOldExecutables then
    DeleteVersionDirs('app-{#AppVersion}');
end;

{ Runs after any rollback. A failed update must leave the old version usable. }
procedure DeinitializeSetup;
var
  Current: String;
begin
  if Installed then
    exit;
  if CreatedVersionDir then
    DelTree(ExpandConstant('{app}\app-{#AppVersion}'), True, True, True);
  if MovedTo = '' then
    exit;
  Current := ExpandConstant('{app}\ghostwin.exe');
  if FileExists(Current) then
    DeleteFile(Current);
  if RenameFile(MovedTo, Current) then
    Log('Put the old executable back')
  else
    Log('Could not put the old executable back');
end;

{ Windows refuses to open a running executable for writing. }
function IsRunning(const Path: String): Boolean;
var
  Attempt: Integer;
  Stream: TFileStream;
begin
  Result := False;
  for Attempt := 1 to 5 do begin
    try
      Stream := TFileStream.Create(Path, fmOpenReadWrite or fmShareDenyNone);
      Stream.Free;
      Result := False;
      exit;
    except
      Result := True;
      Sleep(200);
    end;
  end;
end;

function InitializeUninstall: Boolean;
var
  Find: TFindRec;
  Dir: String;
begin
  Result := True;
  Dir := ExpandConstant('{app}\');
  if FindFirst(Dir + 'ghostwin*.exe', Find) then
    try
      repeat
        if IsRunning(Dir + Find.Name) then begin
          Log('Running: ' + Find.Name);
          Result := False;
        end;
      until not FindNext(Find);
    finally
      FindClose(Find);
    end;
  if not Result then
    SuppressibleMsgBox('GhostWin is running. Close all of its windows, then uninstall it again.',
      mbError, MB_OK, IDOK);
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep <> usUninstall then
    exit;
  UpdatePath(False);
  if DeleteOldExecutables then
    DeleteVersionDirs('');
end;
