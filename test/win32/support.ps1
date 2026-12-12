# Helpers shared by the Win32 app test scripts. Dot-source this file.

# Removes a test's directory or file under %TEMP% after a passing run. A
# failing run keeps it and prints its path, because its logs explain the
# failure. Call this after the test's Ghostty process has been stopped.
function Complete-TestArtifacts([string]$Path, [bool]$Passed) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    $full = [IO.Path]::GetFullPath($Path)
    $temp = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
    if (-not $full.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or
        -not [IO.Path]::GetFileName($full).StartsWith('ghostty-')) {
        throw "Refusing to remove '$full': it is not a Ghostty test path in %TEMP%."
    }
    if (-not $Passed) {
        Write-Host "Kept for diagnostics: $full"
        return
    }
    # A process that has just been stopped, or antivirus scanning, can hold a
    # file for a moment.
    for ($attempt = 1; Test-Path -LiteralPath $full; $attempt++) {
        try {
            Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop
        } catch {
            if ($attempt -ge 20) {
                Write-Warning "Could not remove ${full}: $($_.Exception.Message)"
                return
            }
            Start-Sleep -Milliseconds 250
        }
    }
}

# Exit status of a test that cannot run in the current environment. It is
# neither a pass nor a failure of the code under test.
$EnvironmentSkipExitCode = 77

# Ends the script with $EnvironmentSkipExitCode while the session shows the
# lock screen, where USER32 refuses focus and clipboard access. LogonUI.exe
# runs in the session then. OpenInputDesktop still reports "Default", so it
# cannot detect this state.
function Exit-IfSessionLocked([string]$Test) {
    $session = (Get-Process -Id $PID).SessionId
    $logon = @(Get-Process -Name LogonUI -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session })
    if ($logon.Count -gt 0) {
        Write-Output "SKIP=$Test needs an unlocked desktop, but LogonUI.exe is running in session $session."
        exit $EnvironmentSkipExitCode
    }
}
