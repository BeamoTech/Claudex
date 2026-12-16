# Troubleshooting

Start with:

```text
claudex --auth-status
claudex --doctor
```

Do not paste real credentials, `auth.json`, generated proxy keys, prompts,
session IDs, or unsanitized private paths into an issue.

## `claudex: missing .../env`

The launcher is installed without its matching private configuration. Rerun the
installer from the latest release. Do not create a token by hand unless you are
developing a controlled custom installation.

## Codex is logged out

Run:

```text
claudex --login
```

Claudex uses Codex's official ChatGPT sign in. Claudex reads only the file
backed Codex login, so a plain `codex login` that stores credentials in the OS
keyring leaves Claudex logged out. `claudex --login` requests file backed
credential storage. Claudex does not scrape the OS keyring.

If Claudex reports that the Codex access token has expired and Codex could not
refresh it, run `claudex --login`. Claudex asks Codex to refresh a token that
expires within 48 hours and retries a failed refresh at most every 30 minutes.

When a normal interactive Claudex launch detects that this session is missing,
it explains the problem, opens Codex's official browser sign in once, and
retries synchronization. CI, redirected/noninteractive launches, and background
recovery watchers never open a browser; use `claudex --login` interactively
before rerunning those jobs.

If the Codex CLI itself is missing, rerun the Claudex installer. It installs
Node.js/npm through a supported system package manager when necessary and then
installs OpenAI's official `@openai/codex` package into the user launcher
directory. Noninteractive installations never start a browser login; run
`claudex --login` afterward.

## Model is not advertised

A launch that stops with `does not advertise any requested model route` names
the model IDs it asked for. Run `claudex --doctor`. The signed in account must
advertise Astra, Sol, Terra, and Luna. ChatGPT Free accounts do not include
GPT-6.3 Astra or GPT-6.2 Sol; start them with `claudex --luna`, or add both
`export CLAUDEX_MODEL=gpt-6-luna` and `export CLAUDEX_AUTO_MODE_MODEL=gpt-6-luna`
to `~/.config/claudex/env` so the default session and auto mode both use Luna.
Astraplan, Fableplan, and the `Sol (high)` agent still need Sol. Sign into the
intended Codex account, update Codex and Claudex, and try again. Claudex will
not silently map an unavailable model to a different one.

Temporary provider outages and cooldowns are upstream conditions. Claudex
bounds retries and agent concurrency to avoid turning them into retry storms.
The managed bridge retries transient upstream 500/502/503/504 responses before
Claude Code sees them, including failures before the first stream byte. A red
API error that remains after those bounded retries is a persistent failure and
is intentionally still shown.
When Codex reports an exhausted model quota, run `/usage-limit` to inspect the
reset window or select another signed in account. Claudex deliberately leaves
terminal and machine output byte for byte native, so the bridge's technical
cooldown wording can remain visible for a genuine quota exhaustion. If you sign
into another account in Codex Desktop or the Codex CLI, the running Claudex
session follows that account automatically; press Continue after the new
sign in completes.

## Native Claude model is unavailable

`--fable`, `--opus`, `--sonnet`, and `--haiku` use the installed Claude Code
CLI and caller owned Claude profile. Check the direct route without Claudex model
translation:

```bash
claudex claude --model fable --print "Reply with OK"
```

If the CLI rejects that alias or model ID, update Claude Code and verify the
Anthropic sign in, plan, region, and model entitlement. Claudex forwards exact
IDs through `--claude-model MODEL` but never substitutes another Claude model.
Codex authentication and `claudex --doctor` do not prove native Claude access.

## Fableplan does not start Sol

Fableplan fails closed when native Fable exits unsuccessfully or returns an
empty, oversized, invalid UTF-8, or NUL containing plan. Read the planner error,
then verify native Fable with `claudex --fable --print "Plan this task"`.
Fableplan requires one quoted nonempty task string. Sol does not start after
a planning failure, and the private transfer file is removed during cleanup.

## Local proxy does not become healthy

An open Claudex session automatically restarts a proxy that exits unexpectedly.
The recovery is shared across tabs and normally completes within the client's
bounded retry window. If `ConnectionRefused` persists:

1. Confirm no unrelated process is using port 8318.
2. Rerun the installer so the pinned compatibility binary and config are
   restored.
3. Check the sanitized logs under `~/.config/claudex/logs`.
4. Run `claudex --doctor` again.

Do not expose the generated proxy port to the network.

## Automatic updates

Start with:

```text
claudex self-update --status
```

It shows the installed release, the install method, the last check, the next
scheduled check, the last applied release, and the last error with the release
it applies to. Background logs are in `~/.config/claudex/update/claudex`:
`background.log` on macOS and Linux, `background.stdout.log` and
`background.stderr.log` on Windows.

- **Could not reach GitHub (offline or rate limited).** The check retries with
  backoff. Without a token the GitHub API allows 60 requests an hour per
  address, which shared networks can use up; Claudex then falls back to the
  public release page, so this error means both were unreachable. Run
  `claudex self-update --check` once the network is back.
- **Another Claudex update is already running.** A background update holds the
  lock. Wait for it to finish, then retry. A lock left by a process that no
  longer exists is reclaimed automatically.
- **Checksum mismatch or unsafe archive.** The download did not match the
  release `SHA256SUMS`, usually because it was truncated. Nothing was changed;
  the next attempt downloads it again.
- **Installer failed; restored the previous managed files.** The new release
  did not install, and the previous files were put back. Run
  `claudex self-update --apply` to see the installer output.
- **Package manager does not offer the release yet.** Homebrew and Scoop
  publish a new release shortly after GitHub does. This is not counted as a
  failure: the current installation is kept, `--status` shows the release as
  waiting for the package manager, and the update is retried at the normal
  interval. An error from the package manager itself is still a failure.
- **Tap or bucket still fetches from the former BeamoINT owner.** The update
  stops before running Homebrew or Scoop and prints the command that points
  the tap or bucket at BeamoTech, as described in the
  [package manager guide](package-managers.md#taps-and-buckets-added-before-the-beamotech-move).
  Run it, then `claudex self-update --apply`.
- **Update command timed out.** A package manager upgrade, the package setup
  after it, or an archive install ran past its time limit and was stopped. The
  installed release is kept and the update is retried later with backoff.
- **WinGet is not a supported Claudex update channel.** Reinstall Claudex with
  the bootstrap installer from the [installation guide](installation.md).

To stop automatic installs, set `CLAUDEX_AUTO_UPDATE=notify` to be told about
new releases instead, or `off` to disable checks.

### Sessions from Claudex 1.7.0 during an upgrade on macOS

Since 1.7.1, Claudex records lock owners on macOS and BSD with a start time in
UTC and still accepts owners written by older releases. A session that still
runs 1.7.0 cannot read the new form, so in a time zone other than UTC it can
treat a live lock from a newer session as abandoned and take it over. This
lasts only while 1.7.0 sessions are open; Linux and Windows are not affected.
Restart any Claudex session that was open before the upgrade.

## Compatibility service version after an update

An update installs the newly pinned compatibility service, but a service that an
earlier release already started keeps serving open sessions until it stops.
`claudex --doctor` reports the installed binary. To switch right away, close
every Claudex session and stop the old service; the next `claudex` starts the
pinned version. These commands stop only the copy Claudex installed, so a
CLIProxyAPI you run for something else keeps running. With a custom
`CLAUDEX_CONFIG_DIR`, use that path instead.

```bash
pkill -f "$HOME/.config/claudex/bin/cliproxyapi" || true
```

```powershell
Get-Process -Name 'cliproxyapi*' -ErrorAction SilentlyContinue |
  Where-Object { $_.Path -like "$env:USERPROFILE\.config\claudex\*" } |
  Stop-Process -Force
```

## `jq` is missing

Rerun `./install.sh`; it supports Homebrew, apt, dnf, yum, zypper, pacman, and
apk. If the package manager requires elevation, the installer uses `sudo`.

## The model picker has duplicates or stale labels

Close Claudex and start a new session. The launcher reconciles managed entries
in its isolated `.claude.json` on every launch. If the issue persists, update
Claudex and rerun the installer.

## The status line briefly shows no context percentage

A brand new session intentionally omits a zero value until Claude Code reports
real usage. During compaction, Claudex retains the last trustworthy value for
that session. It should never flash a misleading `0%` and then jump back.

## Usage limits are missing or stale

Run:

```text
claudex --usage-limit
```

If the live request fails, Claudex displays a recent sanitized cache when it is
within the configured maximum age. Check `CLAUDEX_USAGE_SOURCE`, network
connectivity, and Codex login. Selecting another account clears the old cache.

## Claude in Chrome does not connect

Use `claudex --claude-chrome`, not a model selector combined with `--chrome`.
The direct command intentionally uses the normal first party Claude profile.
Browser support, extension versions, subscription plans, and sign in are
controlled by Anthropic. WSL and unsupported Chromium variants may not work.

## Launch command remains visible or the terminal flickers

Confirm that the terminal supports alternate screen/fullscreen applications
and that accessibility or reduced motion settings are not forcing a different
rendering mode. Run the latest Claude Code and Claudex releases. Include the
terminal name and version in a sanitized bug report.

Claudex leaves interactive fullscreen cursor and redraw frames byte for byte
native. If the bottom input or status area is clipped after upgrading, close
the older running session and start a new `claudex` session so the updated
preload is active. On narrow terminals, the status line intentionally removes
lower priority quota and effort details rather than wrapping into the input
area.

## Windows script execution is blocked

Run the documented installer command from Windows PowerShell:

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

This applies only to that process and does not change the machine wide policy.
If organizational policy still blocks scripts, consult the machine
administrator.

Typing `claudex` in PowerShell runs `claudex.ps1`, which a `Restricted` or
`AllSigned` execution policy blocks. The installer checks the policy a new
terminal gets and prints a notice when it blocks the launcher. Either run
`claudex.cmd`, which works in PowerShell and Command Prompt under any policy,
or allow local scripts for your account:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

When Group Policy sets the policy, the per user setting has no effect, so use
`claudex.cmd` or ask the administrator.

## Arguments change when Claudex starts through claudex.cmd

`claudex.cmd` passes its arguments to PowerShell through `cmd.exe`, which
rewrites some of them before Claudex sees them:

- `cmd.exe` expands `%NAME%` to the value of that environment variable, and a
  value with spaces becomes several arguments;
- a `^` outside double quotes is removed;
- an `&`, `|`, `<`, or `>` outside double quotes ends the argument list and
  starts another command;
- an argument cannot contain a line break.

PowerShell callers are not affected, because `claudex` there runs
`claudex.ps1` directly. A program that needs exact arguments, such as a script
that passes a multi line prompt or JSON, can start the PowerShell launcher
itself instead of the batch file:

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.local\bin\claudex.ps1" --print "..."
```

Use `pwsh.exe` with the same arguments for PowerShell 7.

## Windows reports a missing Codex PowerShell shim

The official Codex npm installation provides `codex.cmd` and `codex.ps1`
together. The authentication and usage helpers do not run a batch shim by
itself because Windows PowerShell 5.1 can change quoted Codex configuration
arguments at that boundary. Rerun the documented Claudex installer so it
repairs the official `@openai/codex` installation, then retry the command.

The `claudex claude ...` and `claudex codex ...` routes, and managed sessions,
read the target that an npm `claude.cmd` or `codex.cmd` shim names and start it
through Node.js directly, so the harness receives the exact arguments on
Windows PowerShell 5.1 and PowerShell 7. A Claude Code batch file that is not
an npm shim runs through `cmd.exe`. Claudex then passes its own multi line
instructions as a file, and stops with an error instead of passing an argument
that contains a line break, because `cmd.exe` would drop every argument after
it. Install Claude Code with its native installer or npm to avoid that limit.

## Still stuck

Read [SUPPORT.md](../SUPPORT.md) and open the appropriate discussion or issue.
Include a minimal reproduction and sanitized `claudex --doctor` output.
