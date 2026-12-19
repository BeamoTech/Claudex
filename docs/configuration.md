# Configuration

The installer writes private runtime configuration to
`~/.config/claudex/env` on every platform. Edit that file to persist supported
overrides, then start a new Claudex session. The repository's `env.example`
shows the most common values.

Do not commit the installed `env` file. It contains a generated local proxy
key.

## Env file format

On macOS and Linux the launcher sources the env file with Bash. On Windows the
launcher reads the same format without running it.

Two settings are read before the env file loads. `CLAUDEX_CONFIG_DIR` locates
the env file itself, and native Claude routes (`claudex claude`, `--fable`,
`--opus`, `--sonnet`, `--haiku`, `--claude-model`, and Claude hosted commands
such as `--remote-control`) start without the managed env file, so `CLAUDEX_CLAUDE_CONFIG_DIR` reaches them only
from your shell environment. Set those two in your shell profile instead.

The format:

- One `NAME=value` assignment per line, optionally prefixed with `export`.
- Blank lines and lines that start with `#` are ignored.
- A value in single or double quotes is taken literally and may be followed by
  a `# comment`.
- An unquoted value that starts with `~/` names the home directory, and `\ `
  stands for a space.

Claudex reads its `CLAUDEX_` settings from any line. Another name reaches
Claude Code only when its line starts with `export` or when the name is
already set in the environment, as Bash sourcing works. Windows reports a
plain line for a new name and skips it, so write `export NAME=value` for a
variable Claude Code needs.

Put a comment on its own line or after a quoted value. On Windows an unquoted
value runs to the end of the line so that Windows paths keep their
backslashes, and a broken quote stops the launch with the line number. Shell
expansion such as `$HOME` works only on macOS and Linux. Values are case
sensitive on every platform, so `CLAUDEX_USAGE_DISPLAY=ON` is rejected.

One Windows exception keeps older installs working: Windows releases before
1.7.0 read a `CLAUDEX_PROXY_TOKEN` line literally when its value started with
a quote but did not end with the same quote, such as
`CLAUDEX_PROXY_TOKEN="abc" # note`. The Windows installer keeps that literal
key and rewrites the line quoted, so the proxy key never changes on upgrade.
Write a comment for the token on its own line.

## Core runtime

| Variable | Default | Accepted values or purpose |
| --- | --- | --- |
| `CLAUDEX_CONFIG_DIR` | `~/.config/claudex` | Private config and state root |
| `CLAUDEX_SETTINGS_FILE` | `<config>/settings.json` | Alternate Claude settings file |
| `CLAUDEX_MODEL` | `gpt-6.3-astra` | Default model ID: `gpt-6.3-astra`, `gpt-6.2-sol`, `gpt-6.1-terra`, or `gpt-6-luna` |
| `CLAUDEX_PERMISSION_MODE` | `auto` | `manual`, `auto`, `acceptEdits`, `dontAsk`, or `plan` |
| `CLAUDEX_AUTO_MODE_MODEL` | `gpt-6.2-sol` | Auto mode classifier model; restricted to managed Codex GPT models |
| `CLAUDEX_BACKGROUND_MODEL` | `gpt-6-luna` | Background classifier model |
| `CLAUDEX_MAX_TOOL_USE_CONCURRENCY` | `3` | Integer from 1 through 2147483647 |
| `CLAUDEX_MAX_AGENT_CONCURRENCY` | `3` | Integer from 1 through 2147483647 |
| `CLAUDEX_MAX_RETRIES` | `15` | Integer from 0 through 15; the default covers the local bridge recovery window |
| `CLAUDEX_CONTEXT_WINDOW` | `272000` | Integer from 100000 through 1000000 |
| `CLAUDEX_AUTO_COMPACT_WINDOW` | `200000` | Integer from 100000 through the context window |
| `CLAUDEX_PLAN_MODE_POLICY` | `conservative` | `conservative` or `normal` |
| `CLAUDEX_MOUSE_POINTER_SHAPE` | `pointer` | `pointer`, `default`, or `off` |
| `CLAUDEX_CHROME_CONFIG_DIR` | normal Claude profile | Optional dedicated first party Claude profile |
| `CLAUDEX_SKILL_BRIDGE` | `on` | `on` discovers existing Claude and Codex skills; `off` disables the compatibility overlay |
| `CLAUDEX_INSTRUCTION_BRIDGE` | `on` | `on` snapshots Codex `AGENTS.md` instruction chains into the isolated Claude compatibility overlay; `off` disables only instruction translation |
| `CLAUDEX_SKILL_PLUGINS` | `on` | Include enabled Claude and Codex plugin skills in discovery |
| `CLAUDEX_SKILL_DOLLAR_REFERENCES` | `on` | Resolve Codex style `$skill` references through the isolated compatibility hook |
| `CLAUDEX_CLAUDE_CONFIG_DIR` | `~/.claude` | Normal Claude profile whose personal skills and legacy commands should be shared |
| `CLAUDEX_SKILL_EXTRA_DIRS` | unset | OS path list of additional Agent Skills roots |
| `CLAUDEX_CODEX_ADMIN_SKILLS_DIR` | platform admin root | Override Codex's admin skill directory |
| `CLAUDEX_NODE_BIN` | managed automatically | Private verified Node.js runtime path on legacy Linux distributions |
| `CLAUDEX_DISABLE_CAPABILITY_CACHE` | `0` | Set to `1` to bypass cached Claude Code capability and auto mode probes on launch |

Numeric settings accept plain decimal digits only. Both launchers reject a
sign, surrounding whitespace, or a leading zero (other than `0` itself), so a
value such as `0400000` fails clearly instead of being read differently by
Bash and PowerShell.

The concurrency values are Claudex safeguards, not promises that an upstream
account will always accept that many simultaneous requests. Lower them when an
account or provider has tighter capacity.

## Provider and model routing

`CLAUDEX_MODEL`, `CLAUDEX_AUTO_MODE_MODEL`, and `CLAUDEX_BACKGROUND_MODEL`
configure the managed Codex backed route only. They must remain managed Codex
GPT model IDs. Values from the retired GPT-5.6 family still start: Claudex
prints a notice and uses the successor with the same role (`gpt-5.6-sol` to
`gpt-6.3-astra`, `gpt-5.6-terra` to `gpt-6.2-sol`, and `gpt-5.6-luna` to
`gpt-6-luna`). Update the env file to keep a deliberate choice. An explicit
`--model gpt-5.6-*` is rejected with its successor named. The default context
window matches GPT-6.3 Astra's 272k token window. Raise
`CLAUDEX_CONTEXT_WINDOW` and `CLAUDEX_AUTO_COMPACT_WINDOW` only when the model
you route to is documented with a larger window; otherwise long sessions fail
upstream instead of compacting in time.

Native Claude selection is intentionally command scoped:

```text
claudex --fable
claudex --opus
claudex --sonnet
claudex --haiku
claudex --claude-model MODEL
claudex claude --model MODEL
```

The four short selectors pass their alias to the installed Claude Code CLI.
`--claude-model` and the explicit native route accept any alias or full model
ID that CLI and the caller's Anthropic account support. There is no Claudex
environment variable that stores a Claude credential or silently changes the
native profile's default model.

Managed GPT and native Claude sessions may run at the same time as separate
processes. Claudex scrubs its managed proxy URL, local proxy key, Codex bridge
state, and model routing before every native Claude launch. The managed process
does not receive the native Claude process's authentication state. Do not copy
provider variables or credentials between these routes.

`--fableplan` also preserves this boundary. Its native Fable planner and
managed Sol implementer use different process environments and configuration
roots. Claudex transfers the bounded plan through a private temporary file and
removes it when the workflow ends. The one mebibyte plan limit and validation
rules are security controls, not public configuration settings.

For proxied sessions, Claudex hides Claude Code's Anthropic only 1M model
variant and uses `CLAUDEX_CONTEXT_WINDOW` plus the managed compaction boundary
instead. Direct `--claude-chrome` and maintenance commands do not inherit that
override.

## Usage limit display

| Variable | Default | Accepted values or purpose |
| --- | --- | --- |
| `CLAUDEX_USAGE_DISPLAY` | `on` | `on` or `off` |
| `CLAUDEX_USAGE_REFRESH_SECONDS` | `300` | 60 through 3600 |
| `CLAUDEX_USAGE_TIMEOUT_SECONDS` | `8` | 1 through 30 |
| `CLAUDEX_USAGE_MAX_STALE_SECONDS` | `86400` | Refresh interval through 604800 |
| `CLAUDEX_USAGE_ALERT_PERCENT` | `20` | 0 through 100; 0 disables warnings |
| `CLAUDEX_USAGE_SOURCE` | `auto` | `auto`, `web`, or `app-server` |
| `CLAUDEX_USAGE_URL` | ChatGPT usage endpoint | Must remain the official HTTPS ChatGPT usage endpoint |

`auto` first reads the authenticated web usage endpoint and falls back to
Codex app server's `account/rateLimits/read` interface. The app server fallback
is disabled while a specific bridge account is selected because that process
may represent a different account.

Automated tests that supply a fake usage service may set
`CLAUDEX_INSECURE_TEST_ALLOW_USAGE_URL=1`; even then, `CLAUDEX_USAGE_URL` is
restricted to an HTTP(S) loopback address. This test only escape hatch must not
be enabled in production.

The status line detects the available terminal width and removes the usage,
effort, and finally excess model detail as space becomes tight. This keeps the
footer on one row while preserving the model and context percentage whenever
they fit.

## Authentication and local proxy

| Variable | Default | Purpose |
| --- | --- | --- |
| `CLAUDEX_PROXY_URL` | `http://127.0.0.1:8318` | Local compatibility endpoint |
| `CLAUDEX_ALLOW_REMOTE_PROXY` | `0` | Set to `1` only to allow an explicitly configured HTTPS remote proxy |
| `CLAUDEX_PROXY_TOKEN` | generated during install | Local service authentication key |
| `CLAUDEX_PROXY_CONFIG` | `<config>/cliproxyapi.yaml` | Generated service config |
| `CLAUDEX_PROXY_BIN` | installed managed binary | Compatibility executable path |
| `CLAUDEX_CODEX_AUTH_DIR` | `<config>/codex-accounts` | Private bridge credential directory |
| `CLAUDEX_CODEX_SOURCE_AUTH_FILE` | `$CODEX_HOME/auth.json` | Standard Codex source credential |
| `CLAUDEX_CODEX_AUTH_FILE` | automatic | Explicit credential for advanced usage selection |
| `CLAUDEX_DISABLE_INTERACTIVE_LOGIN` | `0` | Set to `1` to keep foreground startup browser free and require an explicit `claudex --login` |

Claudex rejects non loopback proxy URLs before sending credentials. Loopback
means exactly `localhost`, `127.0.0.1`, or `[::1]` with an optional port and
trailing slash; other `127.0.0.0/8` addresses and alternate address spellings
are treated as remote endpoints on every platform. A reviewed
remote deployment requires both an HTTPS URL and
`CLAUDEX_ALLOW_REMOTE_PROXY=1`; automatic local process recovery is disabled
for remote endpoints. Never share or commit `CLAUDEX_PROXY_TOKEN` or any Codex credential.
The generated config performs three bounded retries for transient upstream 5xx
responses plus two pre stream bootstrap retries, with short cooldowns so a
recovered blip does not flash as a user facing API error.

## Updates

| Variable | Default | Accepted values or purpose |
| --- | --- | --- |
| `CLAUDEX_AUTO_UPDATE` | `on` | `on` applies stable Claudex releases, `notify` checks and tells you at launch, `off` disables checks |
| `CLAUDEX_UPDATE_INTERVAL_SECONDS` | `86400` | 3600 through 2592000 |
| `CLAUDEX_CLAUDE_AUTO_UPDATE` | `on` | `on` or `off` |
| `CLAUDEX_CLAUDE_UPDATE_INTERVAL_SECONDS` | `86400` | 3600 through 2592000 |
| `CLAUDEX_SKIP_CLAUDE_UPDATE` | unset | Set to `1` to skip the install time Claude update |

Claudex and Claude Code use separate non blocking update state and stale lock
recovery guards. Update checks run in a detached process, so they never delay
startup. A background Claudex check is due one interval after the last
successful check, so a shorter `CLAUDEX_UPDATE_INTERVAL_SECONDS` takes effect
at the next launch. Failed or offline checks stay quiet in the background and
retry after one hour, doubling with each consecutive failure up to one day,
plus up to five minutes of random delay. With `CLAUDEX_AUTO_UPDATE=on`, a newer
release already found by an earlier check (for example in `notify` mode, or by
an update that was interrupted) is applied at the next launch. When the
GitHub API rate limit is reached (HTTP 403 or 429 without a token), the check
falls back to the public latest release redirect. `GITHUB_TOKEN` raises that
limit on every platform; it is sent only to `api.github.com`, never in a
command line, and a token containing a quote, backslash, or line break is
ignored with a warning. Drafts, prereleases, and releases older than the
installed one are never installed.

Each update step has a time limit on every platform: 900 seconds for a
Homebrew or Scoop upgrade, 600 seconds for the package setup that follows it,
and 1200 seconds for an archive install. A step that runs longer is stopped
together with its child processes, the installed release is kept, and the
failure is retried with the backoff above.

Background runs cannot print into a session, so the next launch in a terminal
prints one line about what the last run found: an applied update, a failed
update with its reason, or in `notify` mode a newer release. Each notice is
shown once.

Inspect or control the stable channel with `claudex self-update --status`,
`--check`, or `--apply`. `--status` shows the last check, the next scheduled
check, the last applied release, and the last error. A manual `--check` or
`--apply` reports when another update is already running instead of waiting.
Package installations delegate updates to their recorded package manager
without `sudo`; archive and source installations accept only checksum matched
stable GitHub release assets and restore the previous files when an install
fails. An explicit `claudex update` remains Claude Code's native update
command.

## Installer only overrides

These are primarily for packaging, CI, and advanced installations:

| Variable | Purpose |
| --- | --- |
| `CLAUDEX_BIN_DIR` | Alternate launcher installation directory (see below) |
| `CLAUDEX_PROXY_PORT` | Alternate generated loopback port |
| `CLAUDEX_SKIP_DEPENDENCY_INSTALL=1` | Skip dependency download and installation |
| `CLAUDEX_SKIP_SERVICE_START=1` | Install files without starting or verifying the service |

`CLAUDEX_SKIP_DEPENDENCY_INSTALL` and `CLAUDEX_SKIP_SERVICE_START` are intended
for controlled test or packaging environments. Ordinary users should not set
them.

The installers make the default launcher directory (`~/.local/bin`, or
`%USERPROFILE%\.local\bin` on Windows) private to your account, and do the
same for a `CLAUDEX_BIN_DIR` they create. An existing custom `CLAUDEX_BIN_DIR`
keeps its permissions, because other programs may share it. Such a directory
must belong to you (or to root or the system) and must not be writable by
other accounts; otherwise the installer stops before changing anything,
because another account could replace the launcher or place other programs on
your `PATH`.

Variables containing `CLAUDEX_TEST_`, `CLAUDEX_SESSION_MODE`,
`CLAUDEX_MODEL_MODE`, and helper binary overrides are internal implementation
details and are not a stable public interface.

## Installed files

| Path | Contents |
| --- | --- |
| `~/.local/bin/claudex` | Unix launcher |
| `~/.local/bin/claudex.ps1` and `claudex.cmd` | Windows launchers |
| `~/.config/claudex/env` | Private environment config and generated key |
| `~/.config/claudex/settings.json` | Isolated Claude Code settings |
| `~/.config/claudex/skill-bridge.cjs` | Cross platform skill discovery and compatibility helper |
| `~/.config/claudex/skill-bridge` | Content addressed, rebuildable views of existing Claude and Codex skills |
| `~/.config/claudex/skills/usage-limit` | Bundled platform native `/usage-limit` skill |
| `~/.config/claudex/codex-accounts` | Mode restricted local credential bridge |
| `~/.config/claudex/usage-cache` | Sanitized usage values only |
| `~/.config/claudex/statusline-cache` | Per session context percentages |
| `~/.config/claudex/backups` | Private transaction generations containing previous managed files, including env and proxy config, from successful reinstalls; the newest five are kept |

Run `claudex --doctor` after changing configuration. Invalid values fail fast
with the accepted range or enum.
