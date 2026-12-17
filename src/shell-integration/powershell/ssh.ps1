# PowerShell does not wait for a GUI-subsystem executable in an
# interactive invocation. A console host gives both interactive SSH
# and pipelines normal native command semantics.
#
# This runs as a script file, or as a function where the execution policy
# does not let the session run one.
$engine = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' }
$engine = Join-Path $PSHOME $engine
$launcher = Join-Path $GhosttyIntegrationDir 'ghostty-ssh.ps1'
$hostArgs = @('-NoLogo', '-NoProfile', '-NonInteractive')
# Only for that process, which runs nothing but our own script. The launcher
# does not pass the policy on to SSH.
if ($env:PSExecutionPolicyPreference -ne 'Bypass') { $hostArgs += '-ExecutionPolicy', 'Bypass' }
$hostArgs += '-File', $launcher
$flags = @('+ssh')
if ($GhosttyFeatures -notcontains 'ssh-env') { $flags += '--forward-env=false' }
if ($GhosttyFeatures -notcontains 'ssh-terminfo') { $flags += '--terminfo=false' }
$flags += '--'
if ($MyInvocation.ExpectingInput) { $input | & $engine @hostArgs @flags @args }
else { & $engine @hostArgs @flags @args }
if ($MyInvocation.MyCommand.CommandType -eq 'ExternalScript') { exit $LASTEXITCODE }
