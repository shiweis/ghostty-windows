param(
    [string]$BuildDir = (Join-Path $PSScriptRoot '..\..\zig-out'),
    # Staged portable files to use instead of staging -BuildDir.
    [string]$StageDir = '',
    [string]$Iscc = '',
    # Also update under a real GhostWin window. Needs a desktop and a GPU;
    # sends no input.
    [switch]$Live
)

# Installs, updates and uninstalls a test edition of the installer in a
# temporary directory. It has its own AppId, shortcut name and registry keys,
# so a real GhostWin, the user's PATH and the real folder menu are untouched.
$ErrorActionPreference = 'Stop'
$windowsDir = Join-Path $PSScriptRoot '..\..\dist\windows'
$compile = Join-Path $windowsDir 'installer\build-installer.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostwin-installer-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$app = Join-Path $root 'installed app'
$title = 'GhostWin Installer Test'
$guid = '5B0D3F0A-9C39-4B0B-A6E4-3D1C7F2E8A10'
$testKey = 'HKCU:\Software\GhostWinInstallerTest'
$uninstallKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{$guid}_is1"
$startLink = Join-Path ([Environment]::GetFolderPath('Programs')) "$title.lnk"
$desktopLink = Join-Path ([Environment]::GetFolderPath('Desktop')) "$title.lnk"
$define = @{
    AppGuid = $guid; DisplayName = $title
    EnvironmentKey = 'Software\GhostWinInstallerTest\Environment'
    ClassesKey = 'Software\GhostWinInstallerTest\Classes'
}
$oldVersion = '0.0.1-old.1+abc'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class InstallerTestProcess {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StartupInfo { public int cb; public string a, b, c; public int x, y, xs, ys, xc, yc, fill, flags; public short show, r; public IntPtr r2, i, o, e; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Info { public IntPtr Process, Thread; public int Pid, Tid; }
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref StartupInfo si, out Info pi);
    [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32")] public static extern bool FreeLibrary(IntPtr h);
    // A suspended process maps its executable exactly as a running one does
    // and needs no window.
    public static Info StartSuspended(string path) {
        var si = new StartupInfo(); si.cb = Marshal.SizeOf(si); Info pi;
        if (!CreateProcess(path, new StringBuilder("\"" + path + "\""), IntPtr.Zero, IntPtr.Zero, false, 0x08000004, IntPtr.Zero, null, ref si, out pi))
            throw new System.ComponentModel.Win32Exception();
        return pi;
    }
    public static bool IsAlive(Info p) { return WaitForSingleObject(p.Process, 0) == 258; }
    public static void Stop(Info p) { TerminateProcess(p.Process, 0); WaitForSingleObject(p.Process, 5000); CloseHandle(p.Thread); CloseHandle(p.Process); }
}
'@

$held = New-Object System.Collections.ArrayList
$modules = New-Object System.Collections.ArrayList
function Use-Version([string]$Version) {
    # What a running GhostWin of this version holds.
    [void]$held.Add([InstallerTestProcess]::StartSuspended("$app\ghostwin.exe"))
    [void]$held.Add([InstallerTestProcess]::StartSuspended("$app\app-$Version\OpenConsole.exe"))
    $module = [InstallerTestProcess]::LoadLibraryEx("$app\app-$Version\conpty.dll", [IntPtr]::Zero, 0x900)
    if ($module -eq [IntPtr]::Zero) { throw "Could not load conpty.dll of $Version." }
    [void]$modules.Add($module)
}
function Stop-Held {
    foreach ($process in $held) { [InstallerTestProcess]::Stop($process) }
    foreach ($module in $modules) { [void][InstallerTestProcess]::FreeLibrary($module) }
    $held.Clear(); $modules.Clear()
}
function Assert-True($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ("$Expected" -cne "$Actual") { throw "${Message}: expected '$Expected', got '$Actual'" }
}
function Invoke-Setup([string]$Path, [int]$ExitCode, [string[]]$Extra = @()) {
    $log = Join-Path $root 'setup.log'
    $arguments = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"") + $Extra
    $process = Start-Process -FilePath $Path -ArgumentList $arguments -PassThru
    $null = $process.Handle
    if (-not $process.WaitForExit(180000)) {
        # Setup runs as a child of the file that was started.
        & taskkill.exe /F /T /PID $process.Id | Out-Null
        throw "$Path timed out."
    }
    if ($process.ExitCode -ne $ExitCode) {
        throw "$(Split-Path -Leaf $Path) exited with $($process.ExitCode), expected ${ExitCode}:`n$(Get-Content -LiteralPath $log -Tail 40 | Out-String)"
    }
}
function Get-Hash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Get-TestPath { (Get-Item -LiteralPath "$testKey\Environment").GetValue('Path', $null, 'DoNotExpandEnvironmentNames') }
function Get-VersionDirs { (Get-ChildItem -LiteralPath $app -Directory -Filter 'app-*' | Where-Object Name -ne 'app-data' | Sort-Object Name | ForEach-Object Name) -join ',' }
function Get-OldExecutables { @(Get-ChildItem -LiteralPath $app -Filter 'ghostwin-*.old.exe').Count }
function Get-MenuCommands {
    foreach ($parent in 'Directory', 'Directory\Background', 'Drive') {
        $key = Get-Item -LiteralPath "$testKey\Classes\$parent\shell\GhostWin\command" -ErrorAction SilentlyContinue
        if ($key) { $key.GetValue('') }
    }
}
function Remove-TestEntries {
    Remove-Item -LiteralPath $startLink, $desktopLink -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $uninstallKey, $testKey -Recurse -Force -ErrorAction SilentlyContinue
}
function Assert-Unchanged([string]$Hash, [string]$What) {
    Assert-Equal $Hash (Get-Hash "$app\ghostwin.exe") "$What replaced the executable"
    Assert-Equal "app-$oldVersion" (Get-VersionDirs) "$What changed the version directories"
    Assert-Equal 0 (Get-OldExecutables) "$What left a renamed executable"
    Assert-True (Test-Path -LiteralPath $startLink) "$What removed the Start menu shortcut."
    Assert-Equal 3 @(Get-MenuCommands).Count "Folder menu entries. $What changed them"
    Assert-Equal "C:\Foo;C:\Bar;$app" (Get-TestPath) "$What changed PATH"
}

function Assert-SkipIsSafe([string]$When) {
    foreach ($setup in $skippedSetups) {
        Invoke-Setup $setup 5
        $what = "Skipping the executable $When ($(Split-Path -Leaf $setup))"
        Assert-Unchanged $oldHash $what
        Assert-Equal $oldVersion (Get-ItemProperty -LiteralPath $uninstallKey).DisplayVersion "Version in the uninstall entry. $what"
    }
}

try {
    # Left by an interrupted run; Setup would take its options from them.
    Remove-TestEntries
    New-Item -ItemType Directory -Path $root | Out-Null
    if (-not $StageDir) {
        & (Join-Path $windowsDir 'package.ps1') -BuildDir $BuildDir -OutDir "$root\package" -WorkDir "$root\work" -Stage stage | Out-Null
        $StageDir = "$root\work\ghostwin"
    }
    $reported = & (Join-Path $StageDir 'ghostwin.exe') --version | Out-String
    $version = [regex]::Match($reported, '(?m)^GhostWin ([^\r\n]+)').Groups[1].Value
    Assert-True $version 'The staged executable reports no version.'

    # The older version is the same build under another name, with a byte
    # added to the executable so that the two can be told apart.
    $oldStage = Join-Path $root 'old-stage'
    Copy-Item -LiteralPath $StageDir -Destination $oldStage -Recurse
    $stream = [System.IO.File]::Open("$oldStage\ghostwin.exe", 'Append')
    try { $stream.WriteByte(0) } finally { $stream.Dispose() }
    $oldHash = Get-Hash "$oldStage\ghostwin.exe"
    $newHash = Get-Hash "$StageDir\ghostwin.exe"

    $common = @{ OutDir = "$root\setup"; Iscc = $Iscc; Required = $true }
    $oldSetup = & $compile @common -SourceDir $oldStage -Version $oldVersion -FileName old -Define $define
    $newSetup = & $compile @common -SourceDir $StageDir -Version $version -FileName new -Define $define
    $lockedSetup = & $compile @common -SourceDir $StageDir -Version $version -FileName locked -Define ($define + @{ TestLockedFile = 1 })
    $skippedSetups = foreach ($case in 'locked', 'renamed') {
        & $compile @common -SourceDir $StageDir -Version $version -FileName "skipped-$case" -Define ($define + @{ TestSkipExecutable = $case })
    }

    New-Item -Path "$testKey\Environment" -Force | Out-Null
    New-ItemProperty -LiteralPath "$testKey\Environment" -Name Path -PropertyType String -Value 'C:\Foo;C:\Bar;' | Out-Null

    # First install, with the default options. The directory has something
    # else in it whose name looks like a version directory.
    New-Item -ItemType Directory -Path "$app\app-data" -Force | Out-Null
    Set-Content -LiteralPath "$app\app-data\mine.txt" 'mine'
    Invoke-Setup $oldSetup 0 @("/DIR=`"$app`"")
    Assert-Equal $oldHash (Get-Hash "$app\ghostwin.exe") 'Installed executable'
    Assert-Equal "app-$oldVersion" (Get-VersionDirs) 'Version directories after the first install'
    foreach ($name in 'conpty.dll', 'OpenConsole.exe', 'LICENSE', 'share\terminfo\ghostty.terminfo', 'share\licenses\conpty\LICENSE.txt') {
        Assert-Equal (Get-Hash "$StageDir\$name") (Get-Hash "$app\app-$oldVersion\$name") "Installed $name"
    }
    Assert-Equal "C:\Foo;C:\Bar;$app" (Get-TestPath) 'PATH after the first install'
    $commands = @(Get-MenuCommands)
    Assert-Equal 3 $commands.Count 'Folder menu entries'
    Assert-Equal "`"$app\ghostwin.exe`" --working-directory=`"%V.`"" $commands[0] 'Folder menu command'
    Assert-True (Test-Path -LiteralPath $startLink) 'No Start menu shortcut.'
    Assert-True (-not (Test-Path -LiteralPath $desktopLink)) 'A desktop shortcut was made without being asked for.'
    Assert-Equal $oldVersion (Get-ItemProperty -LiteralPath $uninstallKey).DisplayVersion 'Version in the uninstall entry'

    # Windows protects a running executable from mistakes in these cases, so
    # try them with nothing running too.
    Assert-SkipIsSafe 'with nothing running'

    Use-Version $oldVersion

    # A failed update leaves the old version as it was.
    New-Item -ItemType Directory -Path "$app\app-$version" | Out-Null
    $lock = [System.IO.File]::Open("$app\app-$version\OpenConsole.exe", 'Create', 'ReadWrite', 'None')
    try { Invoke-Setup $newSetup 5 } finally { $lock.Dispose() }
    Assert-Equal 'OpenConsole.exe' ((Get-ChildItem -LiteralPath "$app\app-$version" -Recurse -File | ForEach-Object Name) -join ',') 'Files left by a failed update'
    Remove-Item -LiteralPath "$app\app-$version" -Recurse -Force
    Assert-Unchanged $oldHash 'A failure while writing the new version'

    New-Item -ItemType Directory -Path "$app\locked" | Out-Null
    $lock = [System.IO.File]::Open("$app\locked\LICENSE", 'Create', 'ReadWrite', 'None')
    try { Invoke-Setup $lockedSetup 5 } finally { $lock.Dispose() }
    Remove-Item -LiteralPath "$app\locked" -Recurse -Force -ErrorAction SilentlyContinue
    Assert-Unchanged $oldHash 'A failure after the executable was replaced'

    $lock = [System.IO.File]::Open("$app\ghostwin.exe", 'Open', 'Read', 'Read')
    try { Invoke-Setup $newSetup 5 } finally { $lock.Dispose() }
    Assert-Unchanged $oldHash 'A failure to rename the executable'

    # "Skip this file" on the executable must not clean up the old version.
    Assert-SkipIsSafe 'while the old version runs'

    # Update while the old version runs.
    Invoke-Setup $newSetup 0
    Assert-Equal $newHash (Get-Hash "$app\ghostwin.exe") 'Executable after the update'
    Assert-Equal 1 (Get-OldExecutables) 'Renamed executables while the old version runs'
    Assert-Equal "app-$oldVersion,app-$version" (Get-VersionDirs) 'Version directories while the old version runs'
    Assert-Equal @(Get-ChildItem -LiteralPath $StageDir\share -Recurse -File).Count `
        @(Get-ChildItem -LiteralPath "$app\app-$oldVersion\share" -Recurse -File).Count 'Files of the running version'
    Assert-Equal "C:\Foo;C:\Bar;$app" (Get-TestPath) 'PATH after the update'

    # The installed executable uses its own version directory, even when a
    # shell of another copy passes on that copy's resources.
    $env:GHOSTTY_RESOURCES_DIR = "$app\app-$oldVersion\share\ghostty"
    try { $themes = & "$app\ghostwin.exe" +list-themes --plain --path | Out-String }
    finally { Remove-Item Env:GHOSTTY_RESOURCES_DIR }
    Assert-True ($themes.Replace('/', '\').Contains("app-$version\share\ghostty\themes")) 'The installed executable does not use its own resources.'

    # Reinstall the running version, with options turned off.
    Use-Version $version
    Invoke-Setup $newSetup 0 @('/TASKS=desktopicon')
    Assert-Equal 2 (Get-OldExecutables) 'Renamed executables after a reinstall'
    Assert-Equal 'C:\Foo;C:\Bar' (Get-TestPath) 'PATH after turning it off'
    Assert-Equal 0 @(Get-MenuCommands).Count 'Folder menu entries after turning them off'
    Assert-True (Test-Path -LiteralPath $desktopLink) 'No desktop shortcut.'
    foreach ($process in $held) { Assert-True ([InstallerTestProcess]::IsAlive($process)) 'An installer run ended a running process.' }

    # No uninstall while any version runs.
    Invoke-Setup "$app\unins000.exe" 1
    Assert-Equal $newHash (Get-Hash "$app\ghostwin.exe") 'Executable after a refused uninstall'

    # The next run cleans up, and keeps the options chosen last.
    Stop-Held
    Invoke-Setup $newSetup 0
    Assert-Equal 0 (Get-OldExecutables) 'Renamed executables after the cleanup'
    Assert-Equal "app-$version" (Get-VersionDirs) 'Version directories after the cleanup'
    Assert-Equal 'C:\Foo;C:\Bar' (Get-TestPath) 'PATH option after an update'
    Assert-True (Test-Path -LiteralPath $desktopLink) 'An update removed the desktop shortcut.'

    # A user without a PATH value, and the desktop shortcut turned off again.
    Remove-ItemProperty -LiteralPath "$testKey\Environment" -Name Path
    Invoke-Setup $newSetup 0 @('/TASKS=addtopath,contextmenu')
    Assert-Equal $app (Get-TestPath) 'PATH made by the installer'
    Assert-True (-not (Test-Path -LiteralPath $desktopLink)) 'The desktop shortcut is still there after turning it off.'
    # Every update adds to the uninstall log, so it must not list each file.
    Assert-True ((Get-Item -LiteralPath "$app\unins000.dat").Length -lt 200KB) 'The uninstall log lists the version files.'

    if ($Live) {
        $beat = Join-Path $root 'beat.txt'
        $script = Join-Path $root 'beat.ps1'
        Set-Content -LiteralPath $script "while (`$true) { [IO.File]::WriteAllText('$beat', [DateTime]::UtcNow.Ticks); Start-Sleep -Milliseconds 200 }"
        $terminal = Start-Process -FilePath "$app\ghostwin.exe" -PassThru -ArgumentList @(
            '--config-default-files=false', '--auto-update=off', '--shell-integration=none', '-e', 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script)
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path -LiteralPath $beat)) {
                Assert-True ([DateTime]::UtcNow -lt $deadline) 'The session did not start.'
                Start-Sleep -Milliseconds 200
            }
            $console = ($terminal.Modules | Where-Object ModuleName -eq 'conpty.dll').FileName
            Assert-Equal "$app\app-$version\conpty.dll" $console 'Console runtime of the installed GhostWin'
            Invoke-Setup $oldSetup 0
            $after = [DateTime]::UtcNow.Ticks
            Start-Sleep -Seconds 2
            Assert-True (-not $terminal.HasExited) 'The update closed GhostWin.'
            Assert-True ([long][System.IO.File]::ReadAllText($beat) -gt $after) 'The session stopped during the update.'
            Assert-True (Test-Path -LiteralPath $console) 'The update removed the running console runtime.'
        } finally {
            if (-not $terminal.HasExited) { $terminal.Kill(); $terminal.WaitForExit() }
        }
    }

    # Uninstall, with a desktop shortcut to remove.
    Invoke-Setup $newSetup 0 @('/TASKS=addtopath,contextmenu,desktopicon')
    Assert-True (Test-Path -LiteralPath $desktopLink) 'No desktop shortcut before the uninstall.'
    Invoke-Setup "$app\unins000.exe" 0
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while ((Test-Path -LiteralPath "$app\unins000.exe") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 200 }
    Assert-Equal 'app-data' ((Get-ChildItem -LiteralPath $app | ForEach-Object Name) -join ',') 'What is left after the uninstall'
    Assert-True (Test-Path -LiteralPath "$app\app-data\mine.txt") 'The uninstaller removed a file that is not ours.'
    Assert-Equal '' (Get-TestPath) 'PATH after the uninstall'
    Assert-Equal 0 @(Get-MenuCommands).Count 'Folder menu entries after the uninstall'
    Assert-True (-not (Test-Path -LiteralPath $startLink) -and -not (Test-Path -LiteralPath $desktopLink)) 'The uninstaller left a shortcut.'
    Assert-True (-not (Test-Path -LiteralPath $uninstallKey)) 'The uninstaller left its registry entry.'
    Write-Output "PASS: installer $version"
} finally {
    Stop-Held
    if (Test-Path -LiteralPath "$app\unins000.exe") {
        $process = Start-Process -FilePath "$app\unins000.exe" -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES' -PassThru
        if (-not $process.WaitForExit(60000)) { & taskkill.exe /F /T /PID $process.Id | Out-Null }
    }
    Remove-TestEntries
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
