# PowerShell does not wait for a GUI-subsystem executable in an
# interactive invocation. A console host gives both interactive SSH
# and pipelines normal native command semantics.
#
# This runs as a script file, or as a function where the execution policy
# does not let the session run one.
$engine = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' }
$engine = Join-Path $PSHOME $engine
$launcher = Join-Path $GhosttyIntegrationDir 'ghostty-ssh.ps1'
# The policy is only for that process, which runs nothing but our own script.
# PowerShell hands it down in a variable, so the launcher gets the session's
# value to restore for SSH.
$hostArgs = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
    '-File', $launcher, "policy=$env:PSExecutionPolicyPreference")
$flags = @('+ssh')
if ($GhosttyFeatures -notcontains 'ssh-env') { $flags += '--forward-env=false' }
if ($GhosttyFeatures -notcontains 'ssh-terminfo') { $flags += '--terminfo=false' }
$flags += '--'
if ($MyInvocation.ExpectingInput) { $input | & $engine @hostArgs @flags @args }
else { & $engine @hostArgs @flags @args }
if ($MyInvocation.MyCommand.CommandType -eq 'ExternalScript') { exit $LASTEXITCODE }
