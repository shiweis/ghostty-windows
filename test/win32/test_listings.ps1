# Check the winget and Scoop manifests.
#
# Without arguments: no network, GUI or installation. Validates the winget
# manifests if winget is there.
#
# With -PackageDir, installs and removes the packaged files through winget and
# Scoop. Only for a disposable machine: both change the user's PATH, and winget
# registers the real GhostWin. It needs administrator rights for winget's
# LocalManifestFiles setting, and downloads Scoop.
param(
    # The output directory of dist/windows/package.ps1.
    [string]$PackageDir = ''
)

$ErrorActionPreference = 'Stop'
$repo = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..\..')).FullName
$build = Join-Path $repo 'dist\windows\packaging\build-manifests.ps1'
$utf8 = New-Object System.Text.UTF8Encoding $false
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostwin-listings-' + [guid]::NewGuid().ToString('N'))
# Windows PowerShell does not resolve winget's alias in every session.
$winget = Get-Command winget.exe -ErrorAction SilentlyContinue
if ($PackageDir -and -not $winget) { throw 'winget is not installed.' }

function Assert-True($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }

# Run a program, show its output and return it. Windows PowerShell makes an
# error of every line on stderr under `Stop`.
function Invoke-Tool([string]$File, [string[]]$Arguments, [string]$Failure) {
    $ErrorActionPreference = 'Continue'
    # Shown as it comes, so that the log tells where a tool hangs.
    # winget draws a spinner also when nobody looks.
    $output = & $File @Arguments 2>&1 | Where-Object { "$_" -notmatch '^[\s\\|/-]*$' } |
        ForEach-Object { Write-Host $_; $_ } | Out-String
    $code = $LASTEXITCODE
    if ($Failure -and $code -ne 0) { throw "$Failure ($code)" }
    $output
}

function Test-Manifests([string]$UpdateJson, [string]$OutDir) {
    & $build -UpdateJson $UpdateJson -OutDir $OutDir
    $names = (Get-ChildItem -LiteralPath (Join-Path $OutDir 'winget') | Sort-Object Name | ForEach-Object Name) -join ' '
    Assert-True ($names -eq 'shiweis.GhostWin.installer.yaml shiweis.GhostWin.locale.en-US.yaml shiweis.GhostWin.yaml') "winget files: $names"
    if ($winget) {
        Invoke-Tool $winget.Source @('validate', '--manifest', (Join-Path $OutDir 'winget'), '--disable-interactivity') 'winget rejects the manifests' | Out-Null
    }
}

function Test-Generator {
    $hash = 'ab' * 32
    $release = @{
        schema = 1; channel = 'stable'; version = '9.8.7'; published_at = '2026-12-31T23:30:00Z'
        notes_url = 'https://github.com/shiweis/ghostwin/releases/tag/win-v9.8.7'
        assets = @{
            zip = @{ url = 'https://example.com/a.zip'; sha256 = $hash; size = 1 }
            installer = @{ url = 'https://example.com/a-setup.exe'; sha256 = $hash; size = 1 }
        }
    }
    $json = Join-Path $root 'update.json'
    [System.IO.File]::WriteAllText($json, ($release | ConvertTo-Json -Depth 5), $utf8)
    Test-Manifests $json (Join-Path $root 'made')

    $installer = [System.IO.File]::ReadAllText((Join-Path $root 'made\winget\shiweis.GhostWin.installer.yaml'))
    foreach ($line in 'PackageVersion: 9.8.7', 'ReleaseDate: 2026-12-31', 'InstallerUrl: https://example.com/a-setup.exe', "InstallerSha256: $($hash.ToUpper())") {
        Assert-True ($installer.Contains($line)) "The installer manifest has no '$line'"
    }
    # winget matches an installed copy by the ID that Setup registers.
    $setup = [System.IO.File]::ReadAllText((Join-Path $repo 'dist\windows\installer\ghostwin.iss'))
    Assert-True ($setup -match '#define AppGuid "([0-9A-F-]+)"') 'The installer script has no AppGuid'
    Assert-True ($installer.Contains("ProductCode: '{$($Matches[1])}_is1'")) 'The ProductCode is not the one of the installer'

    $scoop = [System.IO.File]::ReadAllText((Join-Path $root 'made\scoop\ghostwin.json')) | ConvertFrom-Json
    Assert-True ($scoop.version -ceq '9.8.7' -and $scoop.architecture.'64bit'.hash -ceq $hash) 'The Scoop manifest has other values'
    Assert-True ($scoop.architecture.'64bit'.url -ceq 'https://example.com/a.zip') 'The Scoop manifest has another address'

    foreach ($change in @{ channel = 'tip' }, @{ schema = 2 }, @{ assets = @{ zip = $release.assets.zip } }) {
        $other = $release.Clone()
        foreach ($name in $change.Keys) { $other[$name] = $change[$name] }
        [System.IO.File]::WriteAllText($json, ($other | ConvertTo-Json -Depth 5), $utf8)
        $refused = $false
        try { & $build -UpdateJson $json -OutDir (Join-Path $root 'refused') } catch { $refused = $true }
        Assert-True $refused "Made manifests for $($change.Keys)"
    }
    Assert-True (-not (Test-Path (Join-Path $root 'refused'))) 'Wrote manifests that were refused'
}

function Test-Winget([string]$Manifests, [string]$Version) {
    $app = Join-Path $env:LOCALAPPDATA 'Programs\GhostWin'
    Assert-True (-not (Test-Path $app)) 'GhostWin is already installed here.'
    Invoke-Tool $winget.Source @('settings', '--enable', 'LocalManifestFiles') 'Could not allow local manifests' | Out-Null
    # winget trusts installers of its own repository. For a local manifest,
    # Windows asks before it starts an unsigned file from the internet, and
    # nobody answers here.
    $env:SEE_MASK_NOZONECHECKS = '1'
    $common = '--disable-interactivity', '--accept-source-agreements'
    Invoke-Tool $winget.Source (@('install', '--manifest', $Manifests, '--silent', '--accept-package-agreements') + $common) 'winget install failed' | Out-Null
    $about = Invoke-Tool (Join-Path $app 'ghostwin.exe') @('--version') 'GhostWin does not start'
    Assert-True ($about.StartsWith("GhostWin $Version")) 'winget installed another version'
    # This finds the copy by the ProductCode, as an upgrade does.
    Invoke-Tool $winget.Source (@('uninstall', '--manifest', $Manifests, '--silent') + $common) 'winget uninstall failed' | Out-Null
    for ($i = 0; (Test-Path $app) -and $i -lt 100; $i++) { Start-Sleep -Milliseconds 200 }
    Assert-True (-not (Test-Path $app)) 'winget uninstall left files behind'
}

function Test-Scoop([string]$Manifest, [string]$Version) {
    $env:SCOOP = Join-Path $root 'scoop'
    $env:SCOOP_CACHE = Join-Path $root 'cache'
    # Where Scoop's own installer puts it.
    $source = Join-Path $env:SCOOP 'apps\scoop\current'
    Invoke-Tool 'git' @('-c', 'advice.detachedHead=false', 'clone', '--quiet', '--depth', '1', '--branch', 'v0.6.0', 'https://github.com/ScoopInstaller/Scoop', $source) 'Could not download Scoop' | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $env:SCOOP 'buckets') | Out-Null
    $scoop = Join-Path $source 'bin\scoop.ps1'
    $engine = (Get-Process -Id $PID).Path
    $run = '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $scoop
    Invoke-Tool $engine ($run + 'install', $Manifest, '--no-update-scoop') 'scoop install failed' | Out-Null
    $app = Join-Path $env:SCOOP 'apps\ghostwin\current'
    $about = Invoke-Tool (Join-Path $app 'ghostwin.exe') @('--version') 'GhostWin does not start'
    Assert-True ($about.StartsWith("GhostWin $Version")) 'Scoop installed another version'
    Assert-True (Test-Path (Join-Path $env:SCOOP 'shims\ghostwin.exe')) 'There is no ghostwin command'
    # The updater names the package manager and never replaces these files.
    Assert-True ([System.IO.File]::ReadAllText((Join-Path $app 'package-manager')).Trim() -ceq 'scoop') 'The copy is not marked as Scoop''s'
    $shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'Scoop Apps\GhostWin.lnk'
    Assert-True (Test-Path $shortcut) 'There is no Start menu entry'
    Invoke-Tool $engine ($run + 'uninstall', 'ghostwin') 'scoop uninstall failed' | Out-Null
    Assert-True (-not (Test-Path $app) -and -not (Test-Path $shortcut)) 'Scoop left GhostWin behind'
}

New-Item -ItemType Directory -Path $root | Out-Null
$server = $null
try {
    Test-Generator
    if ($PackageDir) {
        # The files are not published yet, so they come from this machine.
        $package = (Get-Item -LiteralPath $PackageDir).FullName
        $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
        $listener.Start(); $port = $listener.LocalEndpoint.Port; $listener.Stop()
        $server = Start-Process (Get-Command python).Source -PassThru -WindowStyle Hidden `
            -ArgumentList '-m', 'http.server', "$port", '--bind', '127.0.0.1', '--directory', "`"$package`""
        $release = [System.IO.File]::ReadAllText((Join-Path $package 'update.json')) | ConvertFrom-Json
        $text = [System.IO.File]::ReadAllText((Join-Path $package 'update.json'))
        $text = $text -replace '("channel":\s*)"[a-z]+"', '$1"stable"'
        $text = $text -replace 'https://github\.com/[^"]+/releases/download/[^/"]+/', "http://127.0.0.1:$port/"
        $json = Join-Path $root 'package.json'
        [System.IO.File]::WriteAllText($json, $text, $utf8)
        Test-Manifests $json (Join-Path $root 'package')
        Test-Winget (Join-Path $root 'package\winget') $release.version
        Test-Scoop (Join-Path $root 'package\scoop\ghostwin.json') $release.version
    }
} finally {
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
$scope = if ($PackageDir) { 'with installs' } else { 'without installs' }
Write-Output "PowerShell $($PSVersionTable.PSVersion) listing checks passed, $scope$(if (-not $winget) { ', without winget' })."
