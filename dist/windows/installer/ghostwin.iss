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
#define UninstallKey "Software\Microsoft\Windows\CurrentVersion\Uninstall\{" + AppGuid + "}_is1"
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
; The test leaves the executable out as "Skip this file" does, either because
; the old one could not be renamed, or after it was.
#ifndef TestSkipExecutable
Source: "{#SourceDir}\ghostwin.exe"; DestDir: "{app}"; Flags: ignoreversion; BeforeInstall: MoveOldExecutable
#elif TestSkipExecutable == "renamed"
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}\app-{#AppVersion}"; Flags: ignoreversion uninsneveruninstall; BeforeInstall: MoveOldExecutable
#endif
; The test makes an update fail after the executable was replaced.
#ifdef TestLockedFile
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}\locked"; Flags: ignoreversion
#endif

[Run]
Filename: "{app}\ghostwin.exe"; WorkingDir: "{%USERPROFILE}"; Description: "Start GhostWin"; Flags: nowait postinstall skipifsilent

; Shortcuts, PATH and the folder menu are made in CurStepChanged instead of
; [Icons] and [Registry]. When an update fails late, Setup's rollback deletes
; what those sections wrote, including what the old version already had.
[Code]
var
  MovedTo: String;
  Installed: Boolean;
  CreatedVersionDir: Boolean;
  HadDesktopIcon: Boolean;
  OldVersion: String;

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

{ /DIR can name a directory with other things in it. }
function IsVersionDir(const Path: String): Boolean;
begin
  Result := FileExists(Path + '\OpenConsole.exe') or FileExists(Path + '\conpty.dll') or
    FileExists(Path + '\share\terminfo\ghostty.terminfo');
end;

{ Removes every version directory except Keep. Only call this when no older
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
           (CompareText(Find.Name, Keep) <> 0) and
           IsVersionDir(Dir + Find.Name) then begin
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
  if not RegQueryStringValue(HKEY_CURRENT_USER, '{#EnvironmentKey}', 'Path', Old) then begin
    if RegValueExists(HKEY_CURRENT_USER, '{#EnvironmentKey}', 'Path') then begin
      Log('PATH cannot be read; leaving it alone');
      exit;
    end;
    Old := '';
  end;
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

{ "%V." instead of "%V": for a drive root %V ends in a backslash, which would
  escape the closing quote. Windows ignores the trailing dot. }
procedure UpdateFolderMenu(const Parent: String; const Add: Boolean);
var
  Key, Exe: String;
begin
  Key := '{#ClassesKey}\' + Parent + '\shell\GhostWin';
  if not Add then begin
    RegDeleteKeyIncludingSubkeys(HKEY_CURRENT_USER, Key);
    exit;
  end;
  Exe := ExpandConstant('{app}\ghostwin.exe');
  if not (RegWriteStringValue(HKEY_CURRENT_USER, Key, '', 'Open GhostWin here') and
          RegWriteStringValue(HKEY_CURRENT_USER, Key, 'Icon', Exe) and
          RegWriteStringValue(HKEY_CURRENT_USER, Key + '\command', '',
            '"' + Exe + '" --working-directory="%V."')) then
    Log('Could not write the folder menu entry of ' + Parent);
end;

procedure UpdateFolderMenus(const Add: Boolean);
begin
  UpdateFolderMenu('Directory', Add);
  UpdateFolderMenu('Directory\Background', Add);
  UpdateFolderMenu('Drive', Add);
end;

procedure CreateShortcut(const Path: String);
begin
  try
    CreateShellLink(Path, '', ExpandConstant('{app}\ghostwin.exe'), '', ExpandConstant('{%USERPROFILE}'), '', 0, SW_SHOWNORMAL);
  except
    Log('Could not create ' + Path + ': ' + GetExceptionMessage);
  end;
end;

function StartMenuShortcut: String;
begin
  Result := ExpandConstant('{autoprograms}\{#DisplayName}.lnk');
end;

function DesktopShortcut: String;
begin
  Result := ExpandConstant('{autodesktop}\{#DisplayName}.lnk');
end;

{ Recorded so that only a desktop shortcut made here is ever removed. }
procedure RegisterPreviousData(PreviousDataKey: Integer);
begin
  if WizardIsTaskSelected('desktopicon') then
    SetPreviousData(PreviousDataKey, 'DesktopShortcut', 'yes');
end;

{ False when the user chose to skip the executable after an error. An antivirus
  scan can hold a new file for a moment, so a failed read is tried again. }
function HasNewExecutable: Boolean;
var
  Current, Hash: String;
  Attempt: Integer;
begin
  Result := False;
  Current := ExpandConstant('{app}\ghostwin.exe');
  for Attempt := 1 to 10 do begin
    if not FileExists(Current) then
      exit;
    try
      Hash := GetSHA256OfFile(Current);
      Result := CompareText(Hash, '{#GetSHA256OfFile(SourceDir + "\ghostwin.exe")}') = 0;
      exit;
    except
      Log('Could not read the new executable: ' + GetExceptionMessage);
      Sleep(200);
    end;
  end;
end;

{ Setup has registered the new version by the time it finds that the
  executable was skipped. }
procedure RestoreOldRegistration;
var
  Key: String;
begin
  if OldVersion = '' then
    exit;
  Key := '{#UninstallKey}';
  RegWriteStringValue(HKEY_CURRENT_USER, Key, 'DisplayVersion', OldVersion);
  RegWriteStringValue(HKEY_CURRENT_USER, Key, 'DisplayName', '{#DisplayName} ' + OldVersion);
  if HadDesktopIcon then
    RegWriteStringValue(HKEY_CURRENT_USER, Key, 'Inno Setup CodeFile: DesktopShortcut', 'yes');
end;

{ True when the old executable is in place. Runs a second time at the end of
  Setup when the executable was skipped, and then has nothing to do. }
function RestoreOldExecutable: Boolean;
var
  Current: String;
  Attempt: Integer;
begin
  Current := ExpandConstant('{app}\ghostwin.exe');
  for Attempt := 1 to 10 do begin
    if MovedTo = '' then
      break;
    if Attempt > 1 then
      Sleep(200);
    { Only delete the new executable while the old one is there to replace it. }
    if FileExists(MovedTo) then begin
      DeleteFile(Current);
      if RenameFile(MovedTo, Current) then begin
        Log('Put the old executable back');
        MovedTo := '';
      end;
    end;
  end;
  Result := MovedTo = '';
  if not Result then
    Log('Could not put the old executable back');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then begin
    HadDesktopIcon := GetPreviousData('DesktopShortcut', '') = 'yes';
    if not RegQueryStringValue(HKEY_CURRENT_USER, '{#UninstallKey}', 'DisplayVersion', OldVersion) then
      OldVersion := '';
  end;
  if CurStep <> ssPostInstall then
    exit;
  if not HasNewExecutable then begin
    Log('The new executable was not installed; keeping the old version');
    RestoreOldExecutable;
    RestoreOldRegistration;
    SuppressibleMsgBox('GhostWin was not updated because ghostwin.exe could not be replaced. Run Setup again.',
      mbError, MB_OK, IDOK);
    exit;
  end;
  Installed := True;
  UpdatePath(WizardIsTaskSelected('addtopath'));
  UpdateFolderMenus(WizardIsTaskSelected('contextmenu'));
  CreateShortcut(StartMenuShortcut);
  if WizardIsTaskSelected('desktopicon') then
    CreateShortcut(DesktopShortcut)
  else if HadDesktopIcon then
    DeleteFile(DesktopShortcut);
  if DeleteOldExecutables then
    DeleteVersionDirs('app-{#AppVersion}');
end;

{ Setup's own code when the executable was skipped, as for a locked file. }
function GetCustomSetupExitCode: Integer;
begin
  if Installed then
    Result := 0
  else
    Result := 5;
end;

{ Runs after any rollback. A failed update must leave the old version usable. }
procedure DeinitializeSetup;
begin
  if Installed then
    exit;
  if RestoreOldExecutable and CreatedVersionDir then
    DelTree(ExpandConstant('{app}\app-{#AppVersion}'), True, True, True);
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

procedure RemoveShortcut(const Path: String);
begin
  UnpinShellLink(Path);
  DeleteFile(Path);
end;

function CanUninstall: Boolean;
var
  Find: TFindRec;
  Dir: String;
begin
  Result := not CheckForMutexes('GhostWinSetup-{#AppGuid}');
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
    SuppressibleMsgBox('GhostWin or its installer is running. Close all GhostWin windows, then uninstall it again.',
      mbError, MB_OK, IDOK);
end;

function InitializeUninstall: Boolean;
begin
  Result := CanUninstall;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  { Again after the confirmation, which can stay open for any time. }
  if (CurUninstallStep = usAppMutexCheck) and not CanUninstall then
    Abort;
  if CurUninstallStep <> usUninstall then
    exit;
  UpdatePath(False);
  UpdateFolderMenus(False);
  RemoveShortcut(StartMenuShortcut);
  if GetPreviousData('DesktopShortcut', '') = 'yes' then
    RemoveShortcut(DesktopShortcut);
  if DeleteOldExecutables then
    DeleteVersionDirs('');
end;
