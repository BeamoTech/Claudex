# Installation

Claudex installs a small launcher and private configuration around Codex and
Claude Code. When either CLI is missing, the installer installs it from its
official distribution. Users do not manually create provider keys or configure
model endpoints.

## Requirements

| Requirement | Purpose |
| --- | --- |
| Codex CLI | Supplies the user's ChatGPT/Codex sign in; installed automatically when missing |
| Claude Code | Supplies the terminal UI and tool protocol; installed automatically when missing |
| Node.js 18 or newer | Runs the skill bridge and helper scripts; installed automatically when missing or older |
| Internet connection during installation | Downloads or updates dependencies and verifies the model endpoint |
| Supported Codex account access | The signed in Codex account must advertise the configured managed GPT models |
| Supported Anthropic account access | Required only for native Claude selectors, Fableplan, and other first party Claude routes; available models remain account controlled |

The platform list describes supported installer and launcher paths, not a claim
that every CPU and operating system combination runs in hosted CI. The current
matrix exercises GitHub hosted macOS, Ubuntu, and x64 Windows, plus an Ubuntu
20.04 container. ARM64 and WSL paths do not currently have dedicated hosted
jobs; see the [platform evidence table](../README.md#supported-platforms).

The Unix installer also needs `curl`, `tar`, and a supported package manager if
`jq`, Node.js, or npm is missing. On legacy Linux distributions whose stock
repository is below Node.js 18, it installs the official Node.js 22.24.0 LTS
runtime under the private Claudex config directory after checking it against a
SHA-256 digest pinned in the installer. The Windows installer uses built in
PowerShell download and archive commands, can install Node.js through WinGet,
Chocolatey, or Scoop, and falls back to the same pinned Node.js release. Codex
CLI is installed from OpenAI's official `@openai/codex` npm package.

## Download

The shortest verified source installation is hosted on the Claudex website.

macOS, Linux, or WSL:

```bash
curl -fsSL --proto '=https' --tlsv1.2 https://claudex.work/install.sh | bash
```

Windows PowerShell:

```powershell
irm https://claudex.work/install.ps1 | iex
```

The website bootstrap verifies the latest stable GitHub release before running
its native installer. For package managed installation, see
[package manager guide](package-managers.md) for Homebrew and Scoop commands.
Package installs configure themselves on first use and refresh the managed
launcher after upgrades.

For the simplest verified source installation on macOS, Linux, or WSL:

```bash
curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
  --output /tmp/claudex-bootstrap.sh \
  https://raw.githubusercontent.com/BeamoTech/Claudex/main/bootstrap.sh
bash /tmp/claudex-bootstrap.sh
```

Windows PowerShell:

```powershell
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/BeamoTech/Claudex/main/bootstrap.ps1 -OutFile "$env:TEMP\claudex-bootstrap.ps1"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\claudex-bootstrap.ps1"
```

The bootstrap resolves the latest GitHub release, downloads only over HTTPS
from GitHub and its release asset hosts with at most five redirects, verifies
its SHA-256 entry, rejects unsafe archive paths, confirms the embedded package
version, and only then runs the platform installer. To inspect the installable runtime or obtain
a complete contributor checkout, choose the appropriate method:

1. Download the platform release archive from the
   [latest release](https://github.com/BeamoTech/Claudex/releases/latest) and
   extract it to inspect or run the shipped installer and runtime files. Release
   archives intentionally omit the repository's tests, CI configuration, and
   maintainer only development files.
2. Clone the complete repository for development, tests, or contributions:

   ```bash
   git clone https://github.com/BeamoTech/Claudex.git
   cd Claudex
   ```

Release archives are preferable for ordinary users. Contributors need a Git
clone so the full test and development toolchain is available; a clone also
makes source checkout updates with `git pull` straightforward.

## macOS, Linux, and WSL

From the extracted or cloned repository:

```bash
bash ./install.sh --login
```

`--login` always opens Codex's official ChatGPT sign in and requests file backed
credential storage, including when an existing session is valid and you want to
switch accounts. Omit it to reuse a valid standard Codex `auth.json`; an
interactive install still opens login automatically when authentication is
missing.

The installer:

1. checks required commands and installs `jq`, Node.js, and npm when needed,
   falling back to a private Node.js 22.24.0 runtime verified against a pinned
   SHA-256 digest when the platform package manager is unavailable,
   unprivileged, or unsuccessful;
2. installs Codex CLI from OpenAI's official npm package and Claude Code from Anthropic's installer when missing;
3. updates Claude Code on a best effort basis;
4. downloads the pinned CLIProxyAPI archive and verifies its SHA-256 digest;
5. generates a random localhost only proxy key;
6. creates private state in `~/.config/claudex`;
7. installs `claudex` into `~/.local/bin`;
8. opens the official Codex browser login when needed in an interactive terminal;
9. synchronizes the Codex login and runs `claudex --doctor`.

Transient Claude Code and compatibility service downloads use bounded retries
and timeouts. Reinstalls keep a private rollback generation until every managed
file, environment value, authentication step, and health check succeeds; a
later failure restores the complete prior managed installation. A restore
renames each previous file into place, so it also succeeds while the
compatibility service is running. Concurrent installers wait for one shared
lock, and an abandoned lock is reclaimed only after its owner has exited.

### Dependency versions

Claudex pins what it executes on the request path: CLIProxyAPI and the fallback
Node.js runtime are fixed releases verified against SHA-256 digests in both
installers. Claude Code and Codex CLI deliberately track their latest releases
instead. The launcher reads `claude --help` at every start and passes only
the flags the installed Claude Code supports, and Codex CLI handles login,
`claudex codex`, and the usage fallback, while managed model traffic goes
through the pinned CLIProxyAPI. A pinned Claude Code or Codex release would
age into an unsupported client without making Claudex safer.

Their installation is still constrained:

- Claude Code comes only from Anthropic's official installer at
  `https://claude.ai/install.sh` or `https://claude.ai/install.ps1`. The
  script is saved to a private temporary file, never piped into a shell, and
  every redirect must stay on HTTPS; the Windows installer refuses a download
  whose final address is not HTTPS. A failed download or a failing installer
  stops the installation with the failing step named and rolls back.
- Codex CLI comes only from the official `@openai/codex` npm package. The
  installer does not require a minimum Codex version, because no managed
  model request depends on the installed Codex release.

If `~/.local/bin` is not on `PATH`, add it to the shell profile:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Then open a new terminal and run:

```bash
claudex
```

## Native Windows

Open Windows PowerShell in the extracted or cloned repository:

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Login
```

The installer adds `%USERPROFILE%\.local\bin` to the user `PATH` and installs
the native PowerShell launcher plus a Command Prompt shim. Git Bash is not
required. Open a new terminal after the first installation so the updated user
`PATH` is visible.

If the PowerShell execution policy would block `claudex.ps1` in a new
terminal, the installer prints a notice. Run `claudex.cmd` in that case, or see
[Windows script execution is blocked](troubleshooting.md#windows-script-execution-is-blocked).

## Verify the installation

Run:

```text
claudex --auth-status
claudex --doctor
claudex --usage-limit
```

`--doctor` must report a healthy loopback proxy and advertise Astra, Sol, Terra,
and Luna. If the account does not provide one of those models, Claudex exits with
an actionable error instead of silently substituting a model.

Native Claude selectors use the caller owned Claude Code profile and do not
appear in the managed proxy health report. Test that optional route separately
with a model available to the signed in Anthropic account, for example
`claudex --fable --print "Reply with OK"`. A native Claude model and a managed
GPT model can run at the same time in separate terminals. Their accounts,
credentials, profiles, and billing remain independent.

## Update

Claudex checks its stable release channel once per day without blocking startup
and applies updates by default. Inspect, check immediately, or apply immediately
with:

```text
claudex self-update --status
claudex self-update --check
claudex self-update --apply
```

Package installations delegate to their recorded package manager without
requesting `sudo`. Release archive and source installs use an exact stable
GitHub release asset only after its version, checksum, and archive paths pass
validation. A failed or offline update keeps the installed release intact and
retries later with backoff; each update step has a time limit, described in
the [configuration guide](configuration.md#updates). The next `claudex` launch
prints one line when a background update was applied or failed. Sessions that are already running keep
working while an update replaces their files; new sessions use the new release.
See the [package manager guide](package-managers.md) and
[update troubleshooting](troubleshooting.md#automatic-updates).

For a Git checkout:

```bash
git pull --ff-only
./install.sh
```

On Windows:

```powershell
git pull --ff-only
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

For a release archive, download the latest archive, extract it to a new
directory, and rerun the installer. Existing private credentials and custom
environment entries are preserved. Replaced managed files are backed up under
`~/.config/claudex/backups`; the newest five backup generations are kept and
older ones are removed after a successful reinstall.

The separate Claude Code update check also runs every 24 hours by default. See
[configuration.md](configuration.md) to configure either update channel.

## Install on another machine

Install Codex and Claude Code, sign into Codex on that machine, download
Claudex, and run the platform installer. Do not copy `auth.json`,
`~/.config/claudex`, generated proxy keys, history, or session files between
machines. Re authentication is safer and keeps each installation independent.

## Remove Claudex

Claudex does not modify the normal Claude Code profile. To remove it, first
close active Claudex sessions. The local compatibility service keeps running
in the background after the last session ends, so stop the copy Claudex
installed before deleting its files. Back up any intentional custom settings,
then remove the Claudex launcher and its private config directory:

```bash
pkill -f "$HOME/.config/claudex/bin/cliproxyapi" || true
rm "$HOME/.local/bin/claudex"
rm -rf "$HOME/.config/claudex"
```

Windows PowerShell:

```powershell
Get-Process -Name 'cliproxyapi*' -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -like "$env:USERPROFILE\.config\claudex\*" } |
  Stop-Process -Force
Remove-Item "$env:USERPROFILE\.local\bin\claudex.cmd" -Force -ErrorAction SilentlyContinue
Remove-Item "$env:USERPROFILE\.local\bin\claudex.ps1" -Force -ErrorAction SilentlyContinue
Remove-Item "$env:USERPROFILE\.config\claudex" -Recurse -Force
```

If you installed with a custom `CLAUDEX_BIN_DIR` or `CLAUDEX_CONFIG_DIR`, use
those paths instead. For a Homebrew or Scoop installation, stop the service
the same way, run `brew uninstall claudex` or `scoop uninstall claudex`, and
then remove `~/.config/claudex`; see
the [package manager guide](package-managers.md#uninstall).

Removing Claudex does not uninstall Codex or Claude Code and does not delete
their normal profiles.
