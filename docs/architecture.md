# Architecture

Claudex is a launcher and compatibility layer. It does not fork or patch the
signed Claude Code executable.

## Request flow

```text
User
  |
  |-- managed GPT route
  |     claudex -> isolated Claude Code profile
  |             -> CLIProxyAPI on 127.0.0.1:8318
  |             -> authenticated Codex account
  |
  |-- native Claude route
  |     claudex -> scrub managed routing and credentials
  |             -> caller owned Claude Code profile with requested model
  |             -> caller owned Anthropic authentication
  |
  `-- Fableplan route
        native Fable read only planner
             -> validated plan text in private temporary file
             -> isolated managed Sol implementer
```

Each running process belongs to one provider route. Native Claude and managed
GPT processes can run concurrently, but their provider environments,
credentials, profiles, sessions, and billing contexts are never combined.

The preload module runs inside Claude Code's JavaScript runtime only for Claudex
sessions backed by GPT models. It translates the exact `/model astraplan` and `/model solplan` input aliases
and performs one width preserving replacement of Claude Code's hardcoded
startup billing field with the account bound ChatGPT plan label. The native
stdout writer is restored before the next fullscreen frame; stderr, print
output, and machine output are never intercepted. Direct Claude in Chrome
sessions do not receive that preload or the GPT proxy environment.

Claude Code 2.1.339 and later are compiled ahead of time and ignore preloads
passed through `BUN_OPTIONS`. During capability discovery Claudex asks the
preload to write a private marker while `claude --help` runs. When no marker
appears, Claudex drops its preload, restores any `BUN_OPTIONS` the caller set,
and tells interactive users once per Claude Code build that the typed alias
and the banner plan label are unavailable. Astraplan itself still works
through the `/model` menu row and `--astraplan`.

Native model shortcuts (`--fable`, `--opus`, `--sonnet`, and `--haiku`) and
`--claude-model` enter the native route before the managed environment is
loaded. They are argument conveniences, not model remaps. The explicit
`claudex claude --model ...` route reaches the same boundary with complete
native argument control.

Fableplan enters a small coordinator before either provider starts. It launches
Fable through the native route with read only tools and captures a bounded plan
in a fresh private workspace. A nonempty valid UTF-8 plan without NUL bytes is
then exposed to a new Sol process through that workspace. Sol
receives an explicit instruction to treat the plan as untrusted guidance. If
the planner fails or validation fails, Sol does not start. Cleanup removes
the plan file and workspace after completion or interruption.

## Components

| Component | Unix | Windows | Responsibility |
| --- | --- | --- | --- |
| Launcher | `claudex` | `claudex.ps1`, `claudex.cmd` | Parse Claudex flags, negotiate Claude capabilities, configure the session, and launch Claude Code |
| Installer | `install.sh` | `install.ps1` | Install dependencies, private config, launchers, and verified compatibility binary |
| Auth bridge | `codex-session` | `codex-session.ps1` | Validate Codex login, ask Codex to refresh a token near expiry, and atomically synchronize the minimum credential fields |
| Usage helper | `usage-limit` | `usage-limit.ps1` | Fetch, sanitize, cache, and display usage limits |
| Status line | `statusline` | `statusline.ps1` | Render model, effort, stable context, and cached usage status |
| Terminal preload | `preload.cjs` | shared | Translate Astraplan input and replace only the interactive startup billing field without modifying Claude Code or machine output |
| Skill bridge | `skill-bridge.cjs` | shared | Discover existing Claude and Codex skills, preserve project scope, adapt provider specific policy/model metadata, and build an immutable private overlay |
| Settings template | `settings.json` | shared | Provide isolated default Claude Code settings |

## Authentication lifecycle

1. Codex owns the user facing login flow and is the only party that refreshes
   it.
2. Claudex verifies `codex login status`.
3. A file backed ChatGPT session is read from the standard Codex location.
4. When the access token expires within 48 hours, Claudex asks Codex to
   refresh its own login: it starts `codex app-server` and sends
   `account/read` with `refreshToken` set, then reads `auth.json` again. A
   refresh that does not help is retried at most once every 30 minutes. An
   expired token that Codex cannot refresh is never published; synchronization
   fails and asks for `claudex --login`.
5. The access token, ID token, account, email, and refresh time are written
   atomically into Claudex's private credential directory with restrictive
   permissions. The bridge never contains the refresh token. CLIProxyAPI never
   refreshes a Codex credential without one, so it cannot rotate the shared
   refresh token behind Codex, which would trigger Codex's reuse detection and
   sign the user out.
6. Any difference in the projected fields, a different account, a disabled or
   expired bridge, a newer source refresh time, or a bridge that still holds
   a refresh token causes a replacement.
7. While a proxied Claudex session is open, a lightweight watcher fingerprints
   the standard Codex credential file and checks the token expiry every minute,
   so a session that lasts several days stays signed in. A Codex Desktop or CLI
   account change is synchronized atomically without exposing token contents.
8. An account change clears the explicit usage account selection and sanitized
   quota cache so data from the previous account cannot appear in the footer.
9. Logout always removes the bridge and account scoped state, even if the
   upstream logout command fails or another synchronization holds the lock.

Claudex never places an OAuth token in process arguments or intended terminal
output. The repository contains no credentials.

## Usage limit flow

The status line never blocks on a network request. It reads a sanitized summary
and starts a bounded background refresh when needed. Detailed usage can come
from the authenticated web endpoint or Codex app server. Before a snapshot is
written, identity and credential fields are removed. Account selection clears
the prior snapshot.

## Context stabilization

Claude Code can briefly emit zero or missing context data during startup and
compaction. The status line stores the last trustworthy percentage per session
and uses it only for that same session. Real sub percent usage is shown as
`<1%`; a new session with no trustworthy data omits the percentage instead of
showing a false zero.

## Update and compatibility strategy

The installer performs a best effort Claude Code update. The launcher checks
again on a configurable interval without blocking startup, recovers stale lock
directories, and avoids racing explicit update commands. At every launch,
Claudex reads `claude --help` and injects optional switches only when supported.
Unknown arguments are forwarded exactly.

Before an ordinary GPT backed launch, the shared skill bridge discovers native
Claude personal skills, Codex personal and project skills, legacy locations,
admin skills, and enabled plugin skills. It creates immutable, content hashed
snapshots under the private Claudex configuration and injects standalone skills
with `--add-dir`. Validated plugin skills are rebuilt as inert generated
plugins and injected with `--plugin-dir`; the original plugin's hooks, MCP
servers, agents, and other executable components are not loaded. A separate
generated hook resolves explicit Codex `$skill` references without making
manual only skills implicitly invocable. Original skill and plugin trees are
read only inputs. Direct Chrome, safe, bare, and maintenance flows do not
receive the overlay.

Native plugin namespace reservation follows user, managed, project, and local
scope. Single skill plugins whose plugin and skill names match receive an
unqualified shortcut when that name is free. The canonical namespaced skill
remains available, and source runtime components are reported without being
activated.

For the lifetime of each proxied session, a lightweight watcher checks the
loopback listener without generating API traffic. If CLIProxyAPI exits, one
session acquires a shared startup lock and restores it while other open tabs
wait for the same healthy listener instead of launching competing processes.

The compatibility binary is pinned by version and SHA-256 for every supported
operating system and architecture pair. Changing that pin requires verifying
all asset digests and running the full platform matrix. The fallback Node.js
runtime is pinned the same way in both installers. Claude Code and Codex CLI
track their latest releases; see
[dependency versions](installation.md#dependency-versions).

## Trust boundaries

- **Trusted local inputs:** repository managed scripts, installed private
  configuration, standard Codex credentials, and supported command line flags.
- **Loopback boundary:** CLIProxyAPI binds to `127.0.0.1` and requires a random
  local key.
- **Provider process boundary:** a managed GPT process receives only Codex
  bridge routing, while a native Claude process receives only its caller owned
  profile. Concurrent processes do not imply shared credentials or sessions.
- **Fableplan transfer boundary:** only bounded validated plan text moves from
  the native planner to the managed implementer, through a private temporary
  file that is removed at workflow exit.
- **Third party boundary:** Codex, Claude Code, provider APIs, browser
  extensions, and CLIProxyAPI remain separately maintained software and
  services.
- **Public repository boundary:** no generated config, auth, prompts, history,
  sessions, or usage caches belong in Git.

See [SECURITY.md](../SECURITY.md) for reporting and supported versions.
