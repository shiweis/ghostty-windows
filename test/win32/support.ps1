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
