# Package manager installation

Claudex is currently distributed through the BeamoTech Homebrew tap and Scoop
bucket. It is not available from WinGet; see [WinGet](#winget) for why. The
checksum verified source installer remains available on every supported
platform; npm distribution is deliberately disabled.

Package manager installs expose the same `claudex` command as the source
installer. On first launch, a small cross platform bootstrap installs the
managed files into `~/.config/claudex`, downloads the checksum verified local
compatibility service, and then hands off to the normal launcher.

Codex and Claude Code are required at runtime, but the first run bootstrap now
installs either missing CLI. In an interactive terminal it opens Codex's
official browser sign in automatically when the standard file backed session is
not ready. `claudex --login` remains available to retry or switch accounts.

## Homebrew

Homebrew installs Node.js and `jq` as formula dependencies:

```bash
brew install BeamoTech/tap/claudex
claudex --login
```

Upgrade with `brew upgrade claudex`. The updated package refreshes the managed
Claudex files automatically on the next launch.

## Scoop on Windows

```powershell
scoop bucket add beamotech https://github.com/BeamoTech/scoop-bucket
scoop install beamotech/claudex
claudex --login
```

Scoop installs the Node.js runtime required by the package bootstrap. Upgrade
with `scoop update claudex`.

## Taps and buckets added before the BeamoTech move

Earlier instructions added the tap and bucket from the former BeamoINT owner.
GitHub only redirects that name while nobody else claims it, so point an
existing tap or bucket at BeamoTech directly. The local names stay the same,
so installed packages keep upgrading normally. Until you do,
`claudex self-update` refuses to run Homebrew or Scoop through a tap or bucket
whose Git origin still names BeamoINT, records the reason, and prints the
matching command below:

```bash
brew tap --custom-remote beamoint/tap https://github.com/BeamoTech/homebrew-tap
```

```powershell
$scoopRoot = if ($env:SCOOP) { $env:SCOOP } else { "$env:USERPROFILE\scoop" }
git -C "$scoopRoot\buckets\beamoint" remote set-url origin https://github.com/BeamoTech/scoop-bucket
```

## WinGet

Claudex is not available through WinGet. The community repository declined
the portable submission under its policy for scripted applications, because
Claudex ships PowerShell and command scripts rather than a compiled binary.
On Windows, use Scoop or the one command bootstrap in the
[installation guide](installation.md).

## Explicit setup

Package installations normally configure themselves on first use. To perform
setup without starting an interactive Claudex session, run:

```text
claudex --package-setup
claudex --package-setup --login
```

Package metadata contains no credentials or generated user state. The setup
command creates those files locally with the same restrictive permissions as
the source installer. Package setup installs files only: it skips the live
compatibility check that `claudex --doctor` runs, so setup after an upgrade
never starts the service.

On Windows the package ships two equivalent entry points:
`bin\claudex-package.ps1` and `claudex-package.cmd`. The Scoop manifest
`bin` entry should point at `bin\claudex-package.ps1`. Scoop runs a `.cmd`
target through `cmd.exe`, which expands `%NAME%` and treats `&`, `|`, `<` and
`>` inside arguments as commands, so a prompt such as `claudex "100% done & ok"`
would change on the way to Claudex. The PowerShell entry passes the arguments
it receives to Node exactly and returns its exit code. PowerShell itself
consumes a bare `--` and splits an option written as `-name:value` before any
script sees them, so put prompt text that starts with a dash in quotes. The
`.cmd` entry remains for existing manifests.

Node runs in the current PowerShell location. Its output goes to the console
in an interactive session, and to the pipeline when you capture or pipe it,
as with any native command: `$version = claudex --package-version` works,
and pipeline input such as `Get-Content prompt.txt | claudex -p` reaches
Claude Code on stdin. Two PowerShell rules apply to captured output. Windows
PowerShell decodes it with `[Console]::OutputEncoding`, so set that to UTF 8
to keep accented and other non ASCII text intact. Ctrl+C while output is
captured stops Node at once instead of letting it exit cleanly; an
interactive session is not affected.

The public `claudex` command remains owned by Homebrew or Scoop. Claudex keeps
its internal managed launcher under `~/.config/claudex/package-bin`, preventing
it from shadowing npm, Homebrew, or Scoop after a later upgrade. The
installer records the manager in a private install receipt, and
`claudex self-update --apply` delegates to that manager without invoking
`sudo`. If manager policy or permissions reject the update, the current release
is retained and the normal manual upgrade command above remains available.

## Uninstall

Remove the package with `brew uninstall claudex` or
`scoop uninstall claudex`.
Package managers intentionally leave `~/.config/claudex` in place so an
uninstall cannot destroy private settings or session state unexpectedly. After
closing all Claudex sessions, remove that directory manually if the data is no
longer needed.
