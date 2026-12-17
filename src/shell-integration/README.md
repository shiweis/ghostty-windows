# Shell Integration Code

This is the shell-specific shell-integration code that is
used for the shell-integration feature set that Ghostty
supports.

This README is meant as developer documentation and not as
user documentation. For user documentation, see the main
README or [ghostty.org](https://ghostty.org/docs)

## Implementation Details

### Bash

Automatic [Bash](https://www.gnu.org/software/bash/) shell integration works by
starting Bash in POSIX mode and using the `ENV` environment variable to load
our integration script (`bash/ghostty.bash`). This prevents Bash from loading
its normal startup files, which becomes our script's responsibility (along with
disabling POSIX mode).

Bash shell integration can also be sourced manually from `bash/ghostty.bash`.
This also works for older versions of Bash.

```bash
# Ghostty shell integration for Bash. This must be at the top of your bashrc!
if [ -n "${GHOSTTY_RESOURCES_DIR}" ]; then
    builtin source "${GHOSTTY_RESOURCES_DIR}/shell-integration/bash/ghostty.bash"
fi
```

> [!NOTE]
>
> The version of Bash distributed with macOS (`/bin/bash`) does not support
> automatic shell integration. You'll need to manually source the shell
> integration script (as shown above). You can also install a standard
> version of Bash from Homebrew or elsewhere and set it as your shell.

### Elvish

For [Elvish](https://elv.sh), `$GHOSTTY_RESOURCES_DIR/src/shell-integration`
contains an `./elvish/lib/ghostty-integration.elv` file.

Elvish, on startup, searches for paths defined in `XDG_DATA_DIRS`
variable for `./elvish/lib/*.elv` files and imports them. They are thus
made available for use as modules by way of `use <filename>`.

Ghostty launches Elvish, passing the environment with `XDG_DATA_DIRS` prepended
with `$GHOSTTY_RESOURCES_DIR/src/shell-integration`. It contains
`./elvish/lib/ghostty-integration.elv`. The user can then import it
by `use ghostty-integration` every time after shell startup or
autostart integration in `$XDG_CONFIG_HOME/elvish/rc.elv`,
which will run the integration routines.

If you decide to autostart `ghostty-integration` with `rc.elv`, you should
detect whether the terminal is Ghostty or not. To do this, add this to the end
of your `rc.elv` file:

```elvish
if (eq $E:TERM "xterm-ghostty") {
  try { use ghostty-integration } catch { }
}
```

### Fish

For [Fish](https://fishshell.com/), Ghostty prepends to the
`XDG_DATA_DIRS` directory. Fish automatically loads configuration
files in `<XDG_DATA_DIR>/fish/vendor_conf.d/*.fish` on startup,
allowing us to automatically integrate with the shell. For details
on the Fish startup process, see the
[Fish documentation](https://fishshell.com/docs/current/language.html).

### Nushell

For [Nushell](https://www.nushell.sh/), Ghostty prepends to the
`XDG_DATA_DIRS` directory, making the `ghostty` module available through
Nushell's vendor autoload mechanism. Ghostty then automatically imports
the module using the `-e "use ghostty *"` flag when starting Nushell.

Nushell provides many shell features itself, such as `title` and `cursor`,
so our integration focuses on Ghostty-specific features like `sudo`,
`ssh-env`, and `ssh-terminfo`.

The shell integration is automatically enabled when running Nushell in Ghostty,
but you can also load it manually if shell integration is disabled.

Note that Nushell doesn't allow sourcing not _parse-time constants_,
so `GHOSTTY_RESOURCES_DIR` environment variable cannot be used.

Here is an example of `config.nu` with default `GHOSTTY_RESOURCES_DIR` for macOS:

```nushell
source /Applications/Ghostty.app/Contents/Resources/ghostty/shell-integration/nushell/vendor/autoload/ghostty.nu
use ghostty *
```

### PowerShell

The Windows runtime detects Windows PowerShell 5.1 (`powershell.exe`) and
PowerShell 7 (`pwsh.exe`). When shell integration is enabled, it adds
`-NoExit -Command` arguments that run the text of
`shell-integration/powershell/ghostty-shell-integration.ps1` from the discovered
resources directory. No profile edit is needed. In a portable package this
directory is `share/ghostty/` beside `ghostwin.exe`, not the configuration
directory under `%LOCALAPPDATA%`.

The text is read and run as a script block instead of dot-sourcing the file,
because the default execution policy of Windows PowerShell runs no script file,
and PowerShell 7 runs none that is marked as downloaded. The execution policy
of the session is not changed. Such a script has no `$PSScriptRoot`.

The added arguments follow the command's own switches, because PowerShell
reads everything after `-Command` as command text. Only switches that leave an
interactive session are accepted: `-ExecutionPolicy`, `-Login`, `-Mta`,
`-NoExit`, `-NoLogo`, `-NoProfile`, `-Sta`, `-WindowStyle` and
`-WorkingDirectory`, with their abbreviations. A command with any other
argument, such as `-File`, `-Command` or a script path, runs unchanged and
without integration.

The script wraps the existing `prompt` function and preserves its text and
`LASTEXITCODE`. It emits semantic prompt markers (OSC 133) and the working
directory (OSC 7). Cursor shape and title updates are controlled by
`GHOSTTY_SHELL_FEATURES`, which Ghostty sets from its shell-integration options.
If PSReadLine is loaded when the script starts, an Enter handler also emits
the command-start marker before accepting the line. The script does nothing
when `GHOSTTY_SHELL_FEATURES` is absent; sourcing it in unrelated shells is
not a substitute for Ghostty's integration setup.

The `path` feature appends `GHOSTTY_BIN_DIR` to the process PATH once. When
`ssh-env` or `ssh-terminfo` is enabled, the integration wraps `ssh` with
the application's `+ssh` action and passes the configured forwarding and
terminfo options. The application exports its executable name, without an
extension, as `GHOSTTY_BIN_NAME` (`ghostwin` in the Windows application);
each shell's wrapper runs that name from `GHOSTTY_BIN_DIR` and falls back to
`ghostty` when the variable is absent.
In PowerShell the wrapper is the script file `ssh.ps1`. Where the execution
policy does not allow that, its text becomes a function; `$LASTEXITCODE` is
then still right, but `$?` is true even when SSH fails. If Group Policy forbids
unsigned scripts, or the policy can't be read, `ssh` is not wrapped.
`ghostty-ssh.ps1` runs in a process of its own with the `Bypass` policy, which
it does not hand down to SSH, and waits for the Windows GUI-subsystem executable so the
terminal and PowerShell pipelines receive the SSH session's output and exit code.

Construct ESC with `[char]27`: Windows PowerShell 5.1 treats a backtick-e as
literal `e`, unlike PowerShell 7. Test the actual emitted control bytes under
both engines from the repository root:

```powershell
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_shell_integration.ps1
pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test/win32/test_shell_integration.ps1
```

The regression test captures output in memory and intercepts PSReadLine handler
registration. It does not launch a GUI, accept a console line, or inject input.

### Zsh

Automatic [Zsh](https://www.zsh.org/) integration works by temporarily setting
`ZDOTDIR` to our `zsh` directory. An existing `ZDOTDIR` environment variable
value will be retained and restored after our shell integration scripts are
run.

However, if `ZDOTDIR` is set in a system-wide file like `/etc/zshenv`, it will
override Ghostty's `ZDOTDIR` value, preventing the shell integration from being
loaded. In this case, the shell integration needs to be loaded manually.

To load the Zsh shell integration manually:

```zsh
if [[ -n $GHOSTTY_RESOURCES_DIR ]]; then
  source "$GHOSTTY_RESOURCES_DIR"/shell-integration/zsh/ghostty-integration
fi
```

Shell integration requires Zsh 5.1+.
