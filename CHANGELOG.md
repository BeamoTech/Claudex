# Changelog

All notable user facing changes to Claudex are documented here. The project
uses [Semantic Versioning](https://semver.org/) for tagged releases.

## [Unreleased]

## [1.8.0] - 2026-12-18

### Added

- Launchers on Unix and Windows now cache Claude Code capability probes,
  preload support checks, and composed auto mode defaults keyed on binary and
  settings fingerprints, skipping repeated subprocess startup on warm launches
  while always probing fresh in `claudex --doctor` (disable with
  `CLAUDEX_DISABLE_CAPABILITY_CACHE=1`).
- Windows `claudex.ps1` now queries the loopback compatibility proxy in memory
  via `.NET` `HttpWebRequest` (bypassing system proxy lookup and avoiding
  temporary bearer header files and `curl.exe` spawns) whenever
  `CLAUDEX_CURL_BIN` is not overridden.

### Changed

- Major startup and runtime performance improvements across Unix and Windows:
  - Fixed a Unix `fetch_models` timer subshell stall where orphaned `sleep`
    children held the command substitution stdout pipe open for 1 to 2 seconds
    on every launch, reused validated `/v1/models` responses across startup and
    `--doctor`, skipped redundant `brew` lookups, collapsed skill bridge `jq`
    passes, skipped preflight `node` spawns via an embedded Node 18 guard in
    `skill-bridge.cjs`, and used lock free freshness checks for `.claude.json`
    and deferred `self-update` checks.
  - Consolidated Unix `statusline` from dozens of per tick forks to 1 to 2
    `jq` invocations, skipped unchanged context cache writes and directory
    prunes on both platforms, and removed `statusline.ps1` shared refresh log
    lock contention.
  - Optimized `skill-bridge.cjs` with a persistent multi project file digest
    cache, single pass manifest validation, hardlinked duplicate standalone
    aliases, throttled generation touches, and lock free warm garbage
    collection prechecks.
  - Reduced overhead in `codex-session`, `codex-session.ps1`, `usage-limit`,
    `usage-limit.ps1`, `self-update`, `self-update.ps1`, `install.sh`, and
    `install.ps1` via cached `stat` and `date` probes, early private ACL
    verification before security descriptor allocation, deferred update fast
    paths before lock acquisition, in process zip extraction, and adaptive
    proxy watcher polling.
  - Eliminated unnecessary chunk copies in `preload.cjs` and capped line buffer
    growth in `InputAliasRewriter`.

### Fixed

- Fixed `preload.cjs` so SGR mouse events and cursor position reports in
  fullscreen terminal sessions no longer poison the `/model astraplan` and
  `/model solplan` input alias rewriter.
- Fixed `install.sh` and `install.ps1` so reinstalling or self updating
  preserves a custom loopback `CLAUDEX_PROXY_PORT` from `CLAUDEX_PROXY_URL`
  inside `cliproxyapi.yaml`, installs managed files atomically, clears Linux
  setgid bits on private directories, and validates HTTPS redirects per hop on
  Windows.
- Fixed `skill-bridge.cjs` concurrency races on live generation publication and
  atomic pointer updates, blocked sensitive symlink targets in legacy Claude
  commands, excluded `.cursor-plugin`, `.app.json`, and `.lsp.json` runtime
  files, and hardened TOML and YAML frontmatter parsing (bracketed project
  paths, multiline strings, block scalars, and exact `best` model matching).
- Fixed `bin/package-setup-lock.mjs` so timed out lock owners release their own
  lock directory, live waiters avoid reclaim intent churn, and retry attempts
  never deadlock on leftover intent files.
- Fixed `statusline.ps1` PowerShell 7 `PSModulePath` scrubbing and concurrent
  background refresh preservation, Fableplan `PSModulePath` restoration and
  implementer process tree cleanup in `claudex.ps1`, double signal `wait`
  handling in `claudex`, `CODEX_HOME` handling in the Windows env parser,
  `usage-limit` non JSON app server output tolerance, and clock skew guards on
  cached usage timestamps across both platforms.

## [1.7.4] - 2026-12-18

### Fixed

- On Windows, `claudex --login`, `claudex --logout`, and `claudex --auth-status`
  no longer fail with a PowerShell `ValidateSet` error on `Action` (a local
  variable was shadowed by the boundary wrapper's `-Action` parameter).
- On Windows PowerShell 5.1, `codex-session.ps1` no longer treats a signed in
  Codex session as logged out when `codex login status` writes its normal status
  line to stderr.
- On Windows PowerShell 5.1, `claudex --doctor`, `install.ps1`, `claudex.ps1`,
  and `usage-limit.ps1` no longer promote redirected native stderr to a
  terminating `NativeCommandError` under `$ErrorActionPreference = 'Stop'`,
  including the `CLIProxyAPI -version` probe that previously aborted `--doctor`
  and caused `install.ps1` to roll back or download the proxy again.
- On Windows with a Turkish (`tr-TR`) system locale, regex and prefix checks in
  `claudex.ps1`, `install.ps1`, `self-update.ps1`, `statusline.ps1`, and
  `usage-limit.ps1` now use case sensitive or culture invariant matching so
  managed env variables containing `I` (`CLAUDEX_PROXY_CONFIG`,
  `CLAUDEX_PROXY_BIN`, `CLAUDEX_CODEX_AUTH_DIR`), session IDs, lock tokens, the
  CLIProxyAPI token store environment scrub (`gitstore_*`), and the retired
  `BeamoINT` origin guard work reliably.
- On Windows, the PowerShell entry points strip inherited PowerShell 7
  `PSModulePath` directories under Windows PowerShell 5.1 before module
  autoloading (keeping `claudex.cmd` byte identical for live updates), and
  `bin/claudex-package.mjs`, `bootstrap.ps1`, `claudex.ps1`, and `install.ps1`
  clear `PSModulePath` before starting `powershell.exe` so launching Claudex
  from PowerShell 7 no longer collides with PowerShell 7 module type data.

### Changed

- Upgraded the verified CLIProxyAPI dependency to 8.1.31 with independently
  verified SHA-256 checksums for macOS, Linux, and Windows x64 and ARM64.

## [1.7.3] - 2026-12-15

### Fixed

- A Codex logout no longer leaves a bridged session behind when a
  synchronization that had stalled for more than five seconds resumes after
  it. The synchronization now checks the Codex login again after publishing,
  withdraws the session if Codex logged out meanwhile, and publishes the new
  token if Codex refreshed it.
- On Windows, a Codex app server that exits early now fails the usage refresh
  with the same clear message as on macOS and Linux instead of a raw "pipe is
  being closed" error.
- Codex skill rules now work as in Codex 0.178.0: `[[skills.config]]` can
  select a skill by `name`, including `plugin:skill` names; a `path` rule
  names the `SKILL.md` file and expands `~`, so a rule naming the skill folder
  no longer hides a skill that Codex shows (`claudex skills` reports such a
  rule); `config = [...]` inside `[skills]` is read; and a rule file Codex
  rejects is ignored as a whole.
- Codex skills inside another skill's folder, skills without a frontmatter
  `name`, and skills of Codex plugins with a `.cursor-plugin` manifest or
  `migrated-command-skills` folder now reach Claude Code. A linked
  `SKILL.md` file and names over 64 characters are skipped as in Codex, and
  `[skills.bundled] enabled = false` hides the bundled Codex skills.
- A Codex plugin `skills` path follows the Codex rules: it must start with
  `./`, replaces the default `skills/` folder, and falls back to it when no
  valid path remains.

### Changed

- The pull request labeler runs on pull requests from this repository only.

### Documentation

- Listed the remaining intentional differences from Codex skill discovery,
  and how to match a Windows administrator policy that Claude Code under WSL
  inherits.
- Described the lock owner transition for sessions still running Claudex
  1.7.0 on macOS during an upgrade.

## [1.7.2] - 2026-12-15

### Fixed

- The PowerShell package entry point used by Scoop now returns Node output
  to the caller in Windows PowerShell 5.1, so `$version = claudex --version`
  and `claudex -p ... | Select-String` capture it instead of writing straight
  to the console. An interactive session still gets the real console. The
  arguments still reach Node exactly, and the prepared command line no longer
  stays in the environment of the session or of Claude Code.
- Started Claude Code from a Scoop install in the current PowerShell location.
  In Windows PowerShell 5.1, `cd project; claudex` opened the folder where
  the PowerShell session started.
- Passed pipeline input such as `Get-Content prompt.txt | claudex -p` to
  Claude Code through the Scoop PowerShell entry point, as the earlier `.cmd`
  entry did.
- The PowerShell package entry point returns Node's exit code even when the
  caller redirects its stderr or sets
  `$PSNativeCommandUseErrorActionPreference`, uses only `node.exe` so a
  `node.cmd` earlier on PATH cannot reach `cmd.exe`, and gives each call
  its own command line variable so parallel runspaces cannot swap arguments.

## [1.7.1] - 2026-12-15

### Security

- Started the compatibility service from the private Claudex configuration
  folder with its token store, cloud deploy, and writable path variables
  removed in either letter case, so a `.env` file or shell setting in the
  project folder can no longer redirect where it stores credentials. A missing or unreadable service configuration now fails with a
  repair hint instead of starting with defaults.
- Enabled GitHub immutable releases, so the tag and assets of a published
  release can no longer be replaced.

### Added

- Added a PowerShell package entry point, `bin\claudex-package.ps1`, that
  passes every argument to Node exactly and returns its exit code. Scoop runs
  a `.cmd` target through `cmd.exe`, which expands `%NAME%` and runs text
  after `&` as a command; the Scoop manifest should point at the new entry.

### Changed

- The welcome screen plan label now covers Pro Lite, Pro Max and Academic
  plans, and shows a neutral `ChatGPT` label for an unknown plan.
- Aligned the update schedule on both platforms: a check is due one interval
  after the last successful check, so a shorter interval takes effect at the
  next launch; failures retry after one hour, doubling up to one day, plus up
  to five minutes of random delay; and with automatic updates on, a newer
  release found earlier (in `notify` mode or by an interrupted update) is
  applied at the next launch.
- Counted a package manager that does not offer the new release yet as
  pending rather than failed, so the update is retried at the normal interval
  and `--status` shows the release as waiting. Package manager errors are
  still failures.
- Sent `GITHUB_TOKEN` on macOS and Linux as on Windows: only to
  `api.github.com`, through curl's standard input instead of its command line,
  and never along a redirect. A token containing a quote, backslash, or line
  break is ignored with a warning on both platforms.
- Downloaded Windows update assets through their `releases/download` URLs,
  keeping the asset name allowlist and the `SHA256SUMS` check.
- Removed earlier managed compatibility service copies on Windows after a
  successful install, leaving any copy a running service still uses.
- Kept the permissions of an existing custom `CLAUDEX_BIN_DIR`. The installers
  now restrict only the default launcher directory or one they create, and
  refuse an existing directory that another account owns or can write.
- The Windows installer prints a notice when the PowerShell execution policy
  would block `claudex.ps1` in a new terminal, naming `claudex.cmd` and the per
  user policy change.

### Fixed

- Recognized the newer Claude Code options `--autocompact`,
  `--permission-prompts`, `--system-prompt-snapshot`, `--environment`,
  `--cloud`, `--teleport`, `--desktop`, `--allow-account-switch` and
  `--restricted`, so their values are never mistaken for a prompt and hosted
  session commands reach Claude Code unchanged.
- A Claudex model shortcut combined with a native Claude Code command such as
  `--remote-control` now stops with a clear message instead of silently
  dropping the shortcut.
- A Claudex session started from inside another managed session no longer
  inherits its model mode, effort, or extra instruction folders.
- The status line no longer shows Astraplan for a session started with another
  model just because an earlier session saved Astraplan as the default.
- The `/model astraplan` input alias stops rewriting after editing keys it
  cannot follow (such as `Ctrl-W`, `Ctrl-K`, Alt word keys and modified
  arrows), so a changed prompt is never replaced with a stray `opusplan`
  message.
- Lock and status line timestamps use GNU `stat` first in every helper, and
  lock files that disappear mid read no longer print shell errors.
- Started Codex for a token refresh or usage fallback without a byte order
  mark on Windows PowerShell 5.1 with a UTF-8 console, which Codex could not
  read.
- Kept error output from a bounded update step on macOS, where no `timeout`
  command exists, and stopped the step when the update is interrupted.
- Judged a symbolic link `CLAUDEX_BIN_DIR` by the directory it points to.
- Corrected the documented Windows command that stops the compatibility
  service before removal or after an update. It named `cliproxyapi` exactly,
  which matches no versioned `cliproxyapi-<version>.exe` process, so removing
  the private config directory failed on the running binary. The documented
  Unix and Windows commands now stop only the copy Claudex installed.
- `claudex doctor` shows the launch model and the last `/model` choice
  separately.
- Claude Code 2.1.339 and later ignore Claudex's terminal preload. Claudex now
  detects this, restores your own `BUN_OPTIONS`, and says once that typed
  `/model astraplan` and the welcome banner plan label are unavailable on that
  build; GPT-6.3 Astraplan remains in the `/model` menu and `--astraplan`.
- Release publication only marks a release as latest when its version is not
  older than the current latest release.
- Stopped Codex and the proxy from racing over one refresh token. The bridge
  credential no longer carries a refresh token, so the proxy never spends it,
  and an older bridge that still holds one is rewritten. Codex is now the only
  refresher: when the access token expires within 48 hours, Claudex asks
  `codex app-server` to refresh it through `account/read`, at launch and from
  the session watcher, at most once every 30 minutes and with a timeout. An
  expired token that Codex cannot refresh now stops the launch with a pointer
  to `claudex --login`; a token that is still valid continues.
- Read a time string in the bridge `expired` field as a timestamp on Windows,
  not as an expired credential, in the usage helper and the auth bridge.
- Kept the per model limit reached state from the Codex app server on
  Windows, so a model at its limit no longer shows as available.
- Recognized every current ChatGPT plan type, so an unfamiliar plan no longer
  forces a foreground usage refresh on every launch, and showed readable plan
  names in the detailed usage view instead of raw values such as
  `Hc_consumption`.
- Pointed users whose Codex login lives in the OS keyring at
  `claudex --login` instead of reporting them as logged out.
- Preserved `allowed: false` in the Unix usage helper JSON output.
- Failed promptly when the Codex app server answers a usage request with an
  error on Unix, instead of waiting for the full timeout.
- Cleared the bridge credential and account state on logout even when the
  synchronization lock cannot be taken.
- Restored error messages from the Unix usage helper after it releases its
  refresh lock; closing that descriptor had silenced every later message.
- Kept Claudex launching when all bridged skills together exceed one skill's
  limits. A snapshot now has its own bounds of 32,768 files and 512 MiB, and
  any skill beyond them is left out in precedence order with a warning instead
  of stopping the launch with "skill discovery failed".
- Treated a repository with no Codex trust entry as untrusted, as Codex does,
  so a cloned repository's `.codex/config.toml` no longer changes bridged
  instructions. Trust is matched on the folder, the repository root, or the
  main repository of a linked worktree. An explicitly untrusted project no
  longer contributes `AGENTS.md`, and an instruction file that looks like a
  credential store, such as a `.env` fallback name, is never copied.
- Applied Codex `[[skills.config]]` rules only from the Codex user config, as
  Codex does; system and project config files no longer enable or disable
  bridged skills.
- Bridged Codex plugin skills on every platform without running the Codex
  CLI. Claudex reads enabled plugins from Codex config and the plugin cache,
  picking the version folder Codex loads, so launches no longer wait about
  five seconds and Windows npm installs no longer lose every plugin skill.
- Reserved Claude Code administrator skill names on Windows. The managed
  folder is `C:\Program Files\ClaudeCode`, and managed skills and commands are
  read from its `.claude` folder on every platform.
- Stopped an imported skill from claiming the name of a native project skill
  or command. Claude Code keeps the project skill on its short name, so the
  imported skill now receives only its qualified alias, which matches what
  `claudex skills` reports.
- Named Claude skills by their frontmatter `name`, as Claude Code does.
- Found Codex skills in nested category folders up to six levels deep and
  skipped hidden folders, matching Codex.
- Kept the frontmatter valid when a `name-only` override removes a
  description that continues over several lines.
- Ignored a stray `SKILL.md` placed directly in a skill discovery root with a
  warning instead of hiding every skill beside it, and never bridged the
  Claude `skills/synced` account folder.
- Accepted a plugin `commands` object map and a `skills` path of `.` instead
  of rejecting the whole plugin.
- Read the Codex system config and admin skills on Windows from
  `%ProgramData%\OpenAI\Codex`, where Codex keeps them.
- Stopped cleanup from reading and hashing every snapshot of every project on
  each launch; only the snapshots a launch can use are verified in full.
- Stopped a hung Homebrew or Scoop upgrade (900 seconds), package setup
  (600 seconds), or archive install (1200 seconds) from blocking Unix updates
  forever. The step and its child processes are stopped and the update is
  retried with backoff, as on Windows.
- Refused to update through a Homebrew tap or Scoop bucket whose Git origin
  still names the former BeamoINT owner, with the command that repairs it,
  instead of fetching from a name anyone could claim.
- Skipped the live service check during package setup after an update, so a
  package upgrade no longer starts the compatibility service.
- Removed only the user PATH entries a failed Windows install added, instead
  of restoring the whole earlier PATH and losing changes another program made
  meanwhile.
- Read process start times with a fixed locale and time zone on Unix, so a
  lock or watcher owner is still recognized when the caller's locale or time
  zone differs. Owners recorded in the earlier format are still accepted.
- Checked out `self-update` and `env.example` with LF line endings on every
  platform, and made the documentation check require that for every script
  with a `#!` line.
- Limited bootstrap redirects to five HTTPS hops and refused a download whose
  final URL is not on GitHub or its release asset hosts. On Windows, a rate
  limited GitHub API now falls back to the public latest release redirect
  instead of stopping the bootstrap.
- Windows launches start Claude Code, Codex, and the Fableplan planner and
  implementer in the current PowerShell folder, including provider qualified
  paths, instead of the folder the PowerShell process started in.
- `claudex claude ...`, `claudex codex ...`, and managed sessions on Windows
  start npm installed Claude Code and Codex through Node.js directly, so
  quotes, empty arguments, JSON, and a trailing backslash arrive unchanged on
  Windows PowerShell 5.1.
- A Claude Code batch file that is not an npm shim receives the leader
  instructions as a file, and an argument with a line break fails clearly
  instead of silently dropping every later argument. The proxy health check
  no longer passes a line break to a `curl.cmd` wrapper.
- A Windows launch that fails or is interrupted with Ctrl+C restores the
  caller's environment, stops its watchers, and resets the mouse pointer.
- Refreshing the GPT model names in the managed `.claude.json` no longer
  replaces a file that is not a JSON object on any platform; it warns and
  leaves the file unchanged. On Windows it also keeps keys that differ only by
  case and rewrites the file only when the names are stale.
- The resume footer after `--fork-session` names the new forked session, and
  the Windows footer uses the same wording as Unix.
- `CLAUDEX_SETTINGS_FILE` set in the private env file is honored on Windows,
  and an invalid `CLAUDEX_ALLOW_REMOTE_PROXY` exits with status 2 as on Unix.
- The Fableplan implementer prompt uses LF line breaks on Windows, as on Unix.
- Fableplan cleanup on Windows never asks for confirmation, and stopping an
  oversized planner also stops the processes it started.


## [1.7.0] - 2026-12-14

### Changed

- Moved managed sessions to the GPT-6 model family. GPT-6.3 Astra is the new
  default and `--astra` selector, GPT-6.2 Sol backs `--sol`, auto mode, the
  Fableplan implementer and the `Sol (high)` agent, GPT-6.1 Terra backs
  `--terra`, and GPT-6 Luna backs `--luna`, the background classifier and the
  `Luna (medium)` agent.
- Renamed the combined plan mode to Astraplan (`--astraplan`), where Astra
  plans and Sol implements; `/model astraplan` selects it inside a session,
  and `--solplan` and `/model solplan` remain aliases.
- Lowered the default context window to 272k tokens with automatic compaction
  at 200k to match GPT-6.3 Astra.
- Retired GPT-5.6 model IDs in private configuration now move to their GPT-6
  successor with a notice, retired picker rows are removed, and an explicit
  `--model gpt-5.6-*` fails with the successor named.
- Upgraded the verified CLIProxyAPI dependency to 8.1.27 with independently
  hashed macOS, Linux, and Windows x64 and ARM64 assets.
- Fell back to the public latest release redirect when the GitHub API rate
  limit is reached, so update checks keep working on shared networks.
- Showed readable UTC times, the next scheduled check, the last applied
  release, and the release an error applies to in
  `claudex self-update --status` on both platforms.
- Pinned the fallback Node.js runtime to 22.24.0 with SHA-256 digests for every
  macOS, Linux, and Windows archive the installers download, instead of
  trusting a checksum file served from the same moving location as the archive.

### Fixed

- Kept automatic updates working for Windows installs of 1.6.4 and earlier.
  Their updater rejects a receipt that does not name `BeamoINT/Claudex` after
  it runs the new installer, so every update rolled back; installers now keep
  that receipt spelling when it is already present.
- Made `CLAUDEX_AUTO_UPDATE=notify` tell you about a newer release, and
  reported an applied or failed background update once at the next launch on
  both platforms. Background results were previously visible only through
  `--status`.
- Reported that another update is already running when
  `claudex self-update --check` or `--apply` finds the lock held on Unix,
  instead of exiting silently with success.
- Retried failed Unix update checks once their backoff expires instead of
  waiting a full day, and stopped the check before each apply from resetting
  the failure count, so repeated apply failures back off as intended.
- Recorded failed Homebrew, Scoop, package setup, and archive extraction steps
  on Unix with a clear message, instead of exiting without a recorded error
  and leaving staged files behind.
- Restored files after a failed update or install by renaming a complete copy
  into place, so a running Unix launcher is never rewritten in place.
- Stopped invoking WinGet for a WinGet receipt, which is not a Claudex channel;
  both platforms now fail with a clear message.
- Treated a stable release older than the installed one as nothing to install
  on Windows, as on Unix, instead of recording an error with backoff.

- Kept private Windows state repair working for non elevated users whose files
  already carry a protected access list.
- Kept only the newest five installer backup generations after a successful
  reinstall instead of letting them accumulate without bound.
- Stopped a second installer from deleting a newer live install lock when both
  judged the same abandoned lock stale. A stale lock is now removed only when it
  is exactly the lock that was judged stale.
- Made a Unix rollback rename each previous file into place, so restoring a
  running compatibility service no longer fails with a busy text file.
- Refused a Claude Code installer download on Windows whose redirects left
  HTTPS, and named the failing step when the Claude Code installer cannot be
  downloaded or exits with an error.
- Stopped the status line from showing the plan label after the model was
  switched away from the plan pair.
- Refreshed the managed compatibility service during archive self updates so a
  new pin is installed instead of leaving the previous binary in place, or on
  Windows, pointing the launcher at a missing versioned binary.
- Preserved expandable user PATH entries on Windows; installs no longer rewrite
  the user PATH as a literal string, and test runs no longer touch it.
- Recovered Windows installs interrupted under an earlier compatibility
  service pin instead of failing every later install.
- Recorded failed Unix update applies so `claudex self-update --status` shows
  the reason, matching Windows.
- Fixed skill bridge snapshot retention for live sessions, collision suffixes,
  frontmatter fences with trailing spaces, exact `SKILL.md` publication,
  locale dependent names under Turkish and other locales, and credential
  filtering through symbolic links.
- Kept typed input in sync after a lone Escape or application cursor keys, kept
  the welcome plan label intact across split writes, and stopped rewriting
  `/model solplan` on a continuation line.
- Kept the caller's umask for the Unix Fableplan planner and implementer, so
  files written in the project are no longer private to the user.
- Passed the Fableplan task after `--`, so a task that starts with a dash is
  never parsed as a Claude Code option, and validated the managed Unix
  configuration before the planner runs.
- Rejected numeric settings with leading zeros, signs, whitespace, or
  overflowing values on both platforms instead of accepting them on Unix.
- Rejected unmanaged `--fallback-model` values on Unix, as on Windows.
- Kept maintenance commands such as `claudex mcp add` on the isolated Claudex
  profile when they run from a shell inside a managed session.
- Stopped Windows proxy recovery and `--doctor` from requiring the configured
  default model, released the proxy startup lock after a failed recovery, and
  normalized a trailing slash in `CLAUDEX_PROXY_URL`.
- Applied the same exact loopback host allowlist on Windows as on Unix.
- Restored launch only environment variables after an in process PowerShell
  launch, suppressed the leader prompt for `--agent`, and routed
  `ultrareview` after global options to the first party profile on Windows.
- Passed literal percent signs to `.cmd` Claude Code shims unchanged, and
  preserved `--` and `-name:value` arguments when PowerShell starts the
  launcher directly.
- Stopped a usage refresh waiting on another one from restoring the other
  refresher's released lock, which left a stale lock behind and made the next
  refresh wait or give up.
- Kept Windows usage refreshes from the Codex app server when one window has
  no duration; that window is dropped, as on Unix, instead of discarding the
  whole snapshot.
- Passed literal percent signs unchanged to `.cmd` updater shims during
  Windows self update, matching the launcher.
- Stopped a credential synchronization waiting on another one from restoring
  the other owner's released lock, which kept the lock held by the auth
  watcher for the rest of the session and made later synchronizations time out.
- Accepted current Codex `auth.json` files that omit `auth_mode` or
  `tokens.account_id`; the account now comes from the ID token, while API key
  and malformed files, and files with no account in either place, are still
  rejected.
- Cleared cached usage and the usage account selection when a different member
  of the same ChatGPT workspace signs in, not only when the workspace changes.
- Retried an invalid `auth.json` with exponential backoff instead of
  resynchronizing it on every watcher poll.
- Kept `last_refresh` as its original text when PowerShell 7 synchronizes the
  bridge credential.
- Made `claudex --usage-limit --json`, `--cached`, and `--refresh` work on
  Windows; the options were bound to the wrong parameter.
- Computed the status line context fallback from the current request instead
  of the cumulative session input total.
- Showed a usage window without a reported percentage as unknown instead of
  100% left, and accepted code review or additional limits that report no
  windows on Windows.
- Returned from the Unix app server usage fallback as soon as its response
  arrives instead of after the full timeout.
- Kept Windows PowerShell 5.1 from garbling the usage summary separator and
  warning sign.
- Matched Claudex and Claude Code options case sensitively on Windows, as on
  Unix, so `--SOL` and other unknown spellings pass through to Claude Code
  unchanged, and uppercase model names and configuration values such as
  `CLAUDEX_USAGE_DISPLAY=ON` are rejected on both platforms.
- Classified Claude Code arguments with one shared grammar on Windows and Unix,
  including variadic options such as `--tools`, `--allowedTools`, and
  `--add-dir`, so values after them are no longer mistaken for maintenance
  commands or prompts on Windows.
- Read `export NAME=value`, quoted values followed by a comment, and a
  leading `~` in the Windows private configuration file, and named the line
  of an unterminated quote instead of reading the rest of the line as the
  value. The Windows installer now reads values the same way, so a reinstall
  replaces managed lines written with `export` instead of leaving a stale
  local key that overrides the new one, and quotes a proxy token that an
  earlier installer wrote with a leading quote, keeping the literal value
  earlier releases read, instead of writing a line the launcher rejects or
  reads differently. Any other unterminated quote stops the Windows install
  before any dependency step and names the line, so a self update keeps the
  working release; the Unix installer likewise stops when sourcing such a
  file fails.
- Gave the leader on Windows the same capacity, task, Codex, and plan guidance
  as on Unix, so Agent Teams and ordinary delegation behave alike on both
  platforms.
- Named the requested and fallback models when the signed in Codex account
  advertises none of them, and suggested a model to start with and
  `claudex --doctor`; missing compatibility service and `jq` errors now
  point to the installer, and Windows reports a missing Codex or Claude Code
  CLI with the same text as Unix.
- Stopped a usage refresh or credential synchronization from restoring a lock
  whose owner was still releasing it after a slow start, which left a stale
  lock behind on slower hosts.
- Found the resume summary for a Unix project whose path contains non ASCII
  characters, matching the folder name Claude Code uses.
- Kept Windows test runs from leaving a PowerShell module analysis cache in
  the checkout, and from failing when another Claudex test run on the same
  machine creates Fableplan workspaces in the shared temporary directory.
- Cleared cached usage and the usage account selection when switching between
  Codex credentials that carry no account or member identity.
- Kept a completed Unix credential synchronization successful when its lock
  cannot be released; the next synchronization recovers that lock as stale.
- Kept the reason an automatic update failed separate from later check
  errors, announced a failed update only when that release is newer than the
  installed one, kept an announced failure from hiding a newer release in
  notify mode, and never announced the same failure twice.
- Reported a retired model setting once during Fableplan instead of twice.

### Security

- Removed the bearer token curl configuration even when a Unix usage refresh is
  interrupted, and swept leftovers from a refresh that was killed outright.
- Resolved releases, receipts, and project links through the canonical
  BeamoTech repository. The former BeamoINT owner name is no longer
  controlled by the project; legacy receipts remain trusted but never select
  the release source, and Homebrew upgrades keep using an existing tap name.

## [1.6.4] - 2026-09-27

### Fixed

- Restored the verified source bootstrap after the GitHub repository moved to
  BeamoTech by resolving releases from the canonical repository on Unix and
  Windows.

## [1.6.3] - 2026-09-26

### Changed

- Reduced redundant pull request verification and repeated legacy Linux setup
  while retaining native platform, security, and release checks.

### Fixed

- Stabilized asynchronous status refresh and Windows self update lock test
  fixtures on slower CI hosts.

## [1.6.2] - 2026-07-22

### Added

- Added collision safe shortcuts for single skill plugins whose plugin and
  skill names match, while retaining the canonical namespaced invocation.
- Added skill diagnostics for source plugin MCP, app, hook, agent, language
  server, and settings components that remain on their native harness route.

### Fixed

- Stopped a native Claude plugin installed for one project from renaming an
  imported Codex plugin in every other project, and honored disabled native
  plugins when reserving namespaces.
- Made the PowerShell verification entrypoint run reliably under Windows
  PowerShell 5.1 and PowerShell 7.6 on macOS with platform specific process
  fixtures, isolated Unix state, and deterministic cache assertions.
- Made the PowerShell self update race suite portable across Windows and macOS,
  and added it to the macOS CI leg so both filesystem identity paths stay covered.
- Preserved the conventional signal exit status when an interactive package
  launcher traps a foreground group signal and exits before its wrapper callback.

## [1.6.1] - 2026-07-17

### Fixed

- Prevented account changes that overlap watcher startup or synchronization
  from becoming an unsynchronized baseline on Unix or Windows.
- Made usage refresh contention reject fresh ownerless locks promptly without
  preparing publication files or aging the lock into its own recovery window.
- Gave the complete Unix release suite enough hosted runner time to finish and
  enforced the workflow budget for both LF and CRLF checkouts.

## [1.6.0] - 2026-07-17

### Added

- Added direct native Claude model selectors for Fable, Opus, Sonnet, Haiku,
  and any alias or full model ID accepted by the installed Claude Code CLI.
- Added Fableplan, which captures a bounded read only plan from a native Fable
  process and gives that plan to an isolated managed Terra implementation
  process through a private temporary file.
- Documented safe concurrent Claude and GPT use in separate processes, with a
  strict provider and credential boundary between them.
- Kept authentication and proxy recovery watchers active for detached Claude
  Code background agents until the managed agent registry becomes empty.
- Added deterministic release archive generation with canonical gzip, tar, ZIP,
  line ending, permission, ordering, and timestamp metadata on every host.
- Added adversarial cross platform coverage for signals, process groups,
  concurrent state writers, prior release lock formats, private environments,
  installer rollback journals, and extracted release installations.

### Changed

- Made worktree skill discovery global only while retaining personal, managed,
  system, and installed plugin skills without importing the source repository.
- Improved Claude and Codex skill adaptation for nested commands, manifest
  discovery, policy precedence, TOML arrays and inline tables, quoted model
  metadata, collision aliases, and policy bound fallback generations.
- Made packaged launchers preserve interactive terminal job control while
  isolating noninteractive descendants and forwarding terminal signals.

### Fixed

- Prevented ABA races, PID reuse errors, stale owner theft, incomplete
  publication loss, and mixed release corruption in proxy startup, automatic
  updates, self updates, Codex session synchronization, usage refreshes, and
  other private state writers on Unix and Windows.
- Preserved Codex file credential lifecycle behavior, fractional refresh time
  ordering, exact account projection, and destructive session serialization
  without changing native Codex commands.
- Preserved native Claude provider, hosted, Chrome, remote control, debug,
  positional prompt, delimiter, model, and global flag semantics while keeping
  managed provider state isolated.
- Prevented update and status refresh helpers, plus unrelated Windows child
  processes, from inheriting proxy credentials, provider routing, or managed
  session secrets.
- Hardened terminal status text against OSC, CSI, C1, bidi, and semantic label
  injection while preserving benign Unicode and Claudex owned styling.
- Made source installers fail closed from deleted working directories, protect
  private directories and ACLs, canonicalize relative roots, sanitize journals,
  and roll back paths containing newlines or tabs safely.
- Made package bootstrap wrappers propagate normal and signal exits, resize and
  job control events, and descendant cleanup without orphaning processes.
- Fixed deterministic release checks for quoted checkout paths, CRLF source
  trees, Windows execute bits, source links, unsupported files, and untracked
  release directory contents.

## [1.5.8] - 2026-07-16

### Fixed

- Preserved the native Claude Code `--` delimiter through the PowerShell host
  process and exercised it through the installed launcher's process boundary.
- Preferred sibling PowerShell shims for Windows Claude and Codex launchers so
  long managed arguments do not hit the batch command length ceiling.
- Kept empty Windows launcher argument collections as arrays so proxy recovery
  and zero argument entry points remain valid under strict mode.

## [1.5.7] - 2026-07-16

### Fixed

- Preserved native Claude Code global flags such as `--verbose` on Windows by
  keeping them outside PowerShell's common parameter binder.

## [1.5.6] - 2026-07-16

### Fixed

- Cleared inherited managed session credentials and routing state before
  maintenance commands reach Claude Code on Windows, macOS, and Linux while
  preserving caller owned Bun options.

## [1.5.5] - 2026-07-16

### Fixed

- Updated the Windows command boundary regression to verify decoded argument
  slots, preserving exact command arguments without treating required batch
  quoting as part of an argument value.

## [1.5.4] - 2026-07-16

### Added

- Added explicit `claudex codex` and `claudex claude` routes so harness specific
  policy, plugins, MCP, sessions, tools, and output protocols remain available
  without unsafe cross protocol emulation.
- Added a bounded, immutable Codex `AGENTS.md` instruction bridge alongside the
  existing Claude and Codex skill compatibility overlay.

### Changed

- Preserved Claude Code's native per agent model routing, explicit model
  selection, literal arguments after `--`, restricted tool surfaces, and
  no session persistence behavior.
- Adjusted the injected capacity guidance so explicitly requested native Agent
  Teams remain permitted without claiming to implement or emulate that
  upstream runtime.
- Replaced broad compatibility claims with a tested native/translated/
  pass through capability matrix and documented harness boundaries.
- Rechecked the documented command surfaces with live safe `--help` and
  `--version` probes against Claude Code 2.1.211 and Codex CLI 0.144.4.
- Reworked repository prose and injected agent guidance to use plain punctuation
  and open compounds while preserving required command, file, URL, and schema
  syntax.

### Fixed

- Fixed direct Claude/Chrome environment leakage, Windows watcher output,
  typed credential validation, mutable auth snapshot races, usage refresh lock
  ownership, and native PowerShell shim exit code propagation.
- Fixed skill snapshots that could include credential stores, remap nested
  model metadata, or import malformed plugin manifests.
- Fixed Codex bundled/system skills being omitted from Claudex discovery and
  bounded `$skill` expansion to Claude Code's direct hook context limit.

### Security

- Pinned authenticated usage refreshes to the exact official HTTPS ChatGPT
  endpoint before loading credentials; test overrides are loopback only.

## [1.5.3] - 2026-07-16

### Added

- Added code ownership, maintainer and roadmap documentation, a dedicated
  documentation issue form, component aware pull request labeling, Dependabot,
  dependency review, and CodeQL scanning for a clearer and safer contributor
  workflow.
- Added public triage targets, label guidance, contribution discovery links,
  responsible AI assisted contribution expectations, security response targets,
  and a good faith research safe harbor policy.

### Changed

- Expanded repository governance, support expectations, contributor recognition,
  and maintainer release policy while keeping the project lightweight and
  volunteer friendly.

### Security

- Replaced ambiguous YAML plain scalar comment stripping with bounded linear
  parsing so a large imported skill cannot stall startup with polynomial regex
  backtracking.

## [1.5.1] - 2026-07-16

### Added

- Added transactional, retrying source installers with automatic Node.js 22,
  Claude Code, and Codex CLI provisioning, explicit Codex browser login, safe
  crash recovery, and rollback on interrupted upgrades across Unix and Windows.
- Added deterministic, type safe release archives, an immutable draft first
  publication workflow, full cross platform tag gates, and automatic live
  website installer verification after every successful release.
- Added generation fenced package bootstrap locking so simultaneous first runs
  share one verified result without stale lock takeovers or retry storms.

### Changed

- Made auto mode honor explicit, scoped user authorization after a soft policy
  denial, ask fewer questions, stay in execution mode for routine work, and
  keep all leader, classifier, and subagent paths on Codex/OpenAI models.
- Hardened Claude Code and Codex skill compatibility with complete file secret
  screening, policy bound last known good generations, structural self heal,
  collision safe aliases, bounded garbage collection, and fresh diagnostics.
- Added `Fable` model remapping and consistent `Terra (high)` / `Luna (medium)`
  activity labels on both Bash and PowerShell launchers.
- Restricted remote proxy use to explicit HTTPS opt in while preserving
  automatic recovery for Claudex's managed local proxy.

### Fixed

- Fixed intermittent `ConnectionRefused` and repeated API warning loops by
  recovering stale local authentication once, cleaning failed proxy children,
  and avoiding unsafe retries against user managed or remote proxies.
- Fixed Codex usage refresh hangs, orphaned app server processes, unbounded
  output drains, refresh lock races, stale cache buildup, and noisy `/dev/tty`
  errors; plan labels and cached usage now degrade cleanly under failure.
- Fixed split terminal writes that could leave `API Usage Billing`, `/opus 1m`,
  duplicated status lines, or broken bottom of screen UI visible.
- Fixed launch from a deleted working directory, ignored `CLAUDEX_NODE_BIN`,
  shell metacharacter handling on Windows, and self update shell edge cases.
- Fixed package setup failure propagation, accidental npm publication risk,
  generated release documentation scanning, and inaccurate WinGet availability
  claims.

## [1.5.0] - 2026-07-16

### Added

- Added automatic, non destructive compatibility for existing Claude Code and
  Codex skills: personal and project roots, legacy Claude commands and Codex
  homes, admin skills, enabled plugins, support assets, disabled skill policy,
  deterministic collision aliases, and `/skill` plus `$skill` references.
- Added `claudex skills` diagnostics and a shared content addressed bridge used
  identically by the Bash and PowerShell launchers.
- Added isolated plugin adapters that preserve plugin namespaces without
  activating source hooks, MCP servers, agents, or other plugin runtime code;
  skills directory plugins and direct legacy plugin commands are adapted into
  inert namespaced skills.

### Changed

- Remap explicit Claude skill model family pins to Sol, Terra, or Luna so
  imported skills, including `[1m]` selectors, remain on Codex/OpenAI models.
- Preserve Claude's four `skillOverrides` visibility states and plugin
  `defaultEnabled` policy in the isolated compatibility view.
- Install a native PowerShell version of `/usage-limit` on Windows while
  retaining the Bash version on macOS, Linux, and WSL.
- Require Node.js 18 or newer for the shared skill runtime, with automatic,
  rollback safe dependency migration for existing archive installations.

### Security

- Snapshot imported skills into bounded immutable generations, reject escaping
  links, special files, credentials, and private key material, and fall back to
  the last known good generation if a concurrent source refresh cannot finish.

## [1.4.5] - 2026-07-15

### Fixed

- Kept the one shot welcome plan filter active across Claude Code's separate
  alternate screen prelude and banner writes. The real embedded Bun renderer
  now shows the detected ChatGPT plan before native stdout is restored.

## [1.4.4] - 2026-07-15

### Changed

- Added each managed subagent's configured reasoning effort to its native
  activity name: `Terra (high)` and `Luna (medium)`.

### Fixed

- Replaced Claude Code's misleading `API Usage Billing` welcome field with the
  detected account bound ChatGPT plan, including Free, Go, Plus, Pro, Business,
  Enterprise, Edu, and other current workspace tiers.
- Limited the welcome field compatibility shim to one positioned startup write,
  restored native stdout immediately afterward, and retained byte for byte
  machine output and fullscreen rendering for all subsequent writes.

## [1.4.3] - 2026-07-15

### Removed

- Discontinued the unpublished `claudex-codex` npm distribution: the npm
  publish workflow, the npm self update path, and every npm install
  instruction. Homebrew, Scoop, and the verified source installers are the
  supported channels; WinGet remains unavailable until its community manifest
  passes validation and review.

## [1.4.2] - 2026-07-15

### Fixed

- Fixed a Windows PowerShell parser error in the self updater's bounded native
  process argument construction.

## [1.4.1] - 2026-07-15

### Fixed

- Fixed a fresh Windows install failure caused by npm's PowerShell shim
  re evaluating a strict mode scoped prefix instead of receiving its value.
- Added clean runner verification for the public macOS, Linux, and Windows
  website installers.

## [1.4.0] - 2026-07-15

### Added

- Added verified one command source bootstraps for macOS, Linux, WSL, and
  Windows. They resolve the latest stable GitHub release, validate SHA-256 and
  archive paths, and then run the release's native installer.
- Added a production self updater with automatic background updates by default,
  explicit check/apply/status commands, stable version and downgrade guards,
  package manager delegation, safe staging, rollback, backoff, and install
  provenance on both Unix and Windows.
- Added prerequisite setup for missing Claude Code, Codex CLI, Node.js, and npm.
  Interactive installs and foreground launches open Codex's official browser
  sign in when required, while noninteractive, CI, and watcher paths remain
  prompt free.

### Changed

- Made auto mode honor explicit consent for a narrowly scoped transfer of
  task required source to a named private build or deployment host, while
  keeping secrets, public destinations, broader trees, and agent selected
  targets hard blocked.
- Increased transient retry tolerance and slowed semantic bridge monitoring to
  reduce noisy connection failures without hiding persistent faults.
- Kept the fewer question execution policy active even when callers provide
  their own subagent definitions.
- Disabled Claude Code's Anthropic only Opus 1M selector in proxied sessions;
  all normal Claudex routes continue to use managed Codex/OpenAI models.

### Fixed

- Prevented narrow terminals from wrapping or corrupting the bottom status row
  by progressively eliding optional status details to fit the available width.
- Reconciled every auto mode rule category with upstream defaults instead of
  shipping partial arrays that could replace Claude Code's current rules.
- Fixed custom authentication directory installation, managed proxy port
  migration, concurrent installer runs, and package manager launcher ownership.
- Fixed first run Claude Code discovery on Windows and restored inherited
  model selector environment state after every Claudex session.
- Avoided misclassifying npm packages installed below `/opt/homebrew` as a
  Homebrew formula, which could send future updates through the wrong manager.
- Strengthened byte level terminal regressions for split UTF-8, typed array
  views, JSON output, callbacks, and fullscreen ANSI frames.

## [1.3.1] - 2026-07-15

### Changed

- Shortened visible custom agent names to `Terra` and `Luna` and standardized
  their task labels as `Model - concise task`, while retaining the managed
  Codex/OpenAI model IDs behind those labels.

### Fixed

- Corrected curl header file syntax in authenticated proxy health checks. The
  authorization token remains outside the process argument list, and healthy
  bridge sessions no longer produce a false token rejection error.
- Isolated proxy recovery tests from locally installed Homebrew services and
  added a regression that rejects literal header file paths without curl's
  required `@` prefix.

## [1.3.0] - 2026-07-15

### Changed

- Made `CLAUDEX_MODEL` the actual default launch route, while keeping explicit
  Sol, Terra, Luna, and Solplan selectors authoritative and rejecting non Codex
  model IDs before proxy recovery.
- Reconciled auto mode rules against a private snapshot of Claude Code's prior
  defaults, so upstream permission changes no longer leave obsolete rules
  behind while user authored rules remain intact.
- Upgraded the verified CLIProxyAPI dependency to 7.2.80 and preserved explicit
  or persisted custom proxy, configuration, and account directory locations
  during installer repairs.
- Kept terminal and structured output byte for byte native. The preload now
  handles only the `/model solplan` input alias and supports split UTF-8,
  bracketed paste, cursor editing, Unicode deletion, and multiple listeners.

### Fixed

- Replaced TCP only bridge checks with authenticated semantic model catalog
  checks, hard wall clock deadlines, safe stale lock recovery, managed process
  restart, and bounded diagnostic logs. Hung or unrelated listeners can no
  longer masquerade as a healthy Codex bridge or stretch recovery into minutes.
- Prevented stale quota data from crossing logout or account switch boundaries,
  stopped obsolete in flight refreshes from publishing, made refresh locks
  owner aware, enforced maximum cache age and complete schemas, and included
  code review and model specific limits in warnings.
- Removed terminal output rewriting that could corrupt split UTF-8, JSON,
  stream JSON, ANSI resets, callback ordering, and the bottom rows of the
  fullscreen interface.
- Made resume guidance append only and ambiguity safe, preventing cursor up row
  erasure and avoiding attribution to another same directory session.
- Preserved empty, quoted, whitespace containing, and trailing backslash native
  arguments on Windows PowerShell 5 launch paths.
- Serialized package manager first run repair, recovered abandoned setup locks,
  repaired missing managed files, and avoided overwriting a package manager's
  own command shim.
- Versioned the managed Windows proxy executable so an upgrade does not replace
  a binary that is still running.

## [1.2.0] - 2026-07-15

### Changed

- Upgraded auto mode classification from Luna to Terra while enforcing that
  auto and background classifiers remain on managed Codex GPT models.
- Added scoped consent rules so a user's explicit approval of a named action
  and target is not discarded after an auto mode denial, including concise
  approval by reference and exact repository to build or deployment transfers.
- Increased client retry tolerance for brief local or upstream API outages.
- Reduced unnecessary questions by making context inspection, safe assumptions,
  and autonomous execution the default for reversible in scope work.

### Fixed

- Moved bounded transient 5xx and pre stream retries into the local bridge so
  recovered upstream blips no longer flash as red API errors in Claude Code.
- Prevented intermittent bottom of screen corruption by leaving fullscreen TUI
  cursor/redraw frames byte for byte native and removing an unsupported terminal
  title control sequence from status line output.
- Kept the localhost Codex bridge healthy for the lifetime of a session and
  serialized recovery across concurrent Claudex tabs, preventing intermittent
  `ConnectionRefused` failures after a proxy exit.
- Kept the no BOM encoding object available to native Windows resume footer
  cleanup even when Claudex is launched outside the test harness.

## [1.1.1] - 2026-07-15

### Fixed

- Replaced Claude Code's native `claude --resume` shutdown instruction after
  interrupted and nonzero exits, while preserving the original exit status.
- Cleared account scoped usage state before activating switched Codex
  credentials, preventing stale quota data from appearing for the new account.

## [1.1.0] - 2026-07-15

### Added

- First run package manager bootstrap with automatic managed file upgrades.
- Public npm packaging under `claudex-codex` with the `claudex` executable.
- Homebrew, Scoop, and WinGet distribution metadata and documentation.
- Versioned `.tar.gz` and Windows `.zip` release artifacts with SHA-256 sums.
- Release asset automation and package content validation in CI.

### Fixed

- Friendly model names in Claude Code's secondary footer without leaked SGR
  fragments such as `[1m`.
- Clear Codex rate limit guidance instead of internal credential pool cooldown
  messages when model access is exhausted.
- Reliable `claudex --resume` shutdown guidance even when agent or concurrent
  session logs are updated at the same time.
- Live Codex Desktop and CLI account change detection, atomic bridge refresh,
  and automatic invalidation of account scoped usage state.

## [1.0.0] - 2026-07-15

### Added

- MIT licensing and complete open source community documentation.
- Contributor, conduct, support, security, and governance policies.
- Structured bug report, feature request, and pull request templates.
- User, configuration, architecture, troubleshooting, and development guides.
- Zero configuration installers for macOS, Linux, WSL, and native Windows.
- Codex authentication synchronization and local compatibility service.
- GPT-5.6 Sol, Terra, Luna, and Solplan model integration.
- Auto mode, max effort, Ultracode, bounded agents, and task reconciliation.
- 400k context reporting and automatic compaction around 280k tokens.
- Usage limit status, low quota alerts, and safe account selection.
- Claude in Chrome first party profile support.
- Cross platform regression coverage in GitHub Actions.

[Unreleased]: https://github.com/BeamoTech/Claudex/compare/v1.8.0...HEAD
[1.8.0]: https://github.com/BeamoTech/Claudex/compare/v1.7.4...v1.8.0
[1.7.4]: https://github.com/BeamoTech/Claudex/compare/v1.7.3...v1.7.4
[1.7.3]: https://github.com/BeamoTech/Claudex/compare/v1.7.2...v1.7.3
[1.7.2]: https://github.com/BeamoTech/Claudex/compare/v1.7.1...v1.7.2
[1.7.1]: https://github.com/BeamoTech/Claudex/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/BeamoTech/Claudex/compare/v1.6.4...v1.7.0
[1.6.4]: https://github.com/BeamoTech/Claudex/compare/v1.6.3...v1.6.4
[1.6.3]: https://github.com/BeamoTech/Claudex/compare/v1.6.2...v1.6.3
[1.6.2]: https://github.com/BeamoTech/Claudex/compare/v1.6.1...v1.6.2
[1.6.1]: https://github.com/BeamoTech/Claudex/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/BeamoTech/Claudex/compare/v1.5.8...v1.6.0
[1.5.8]: https://github.com/BeamoTech/Claudex/compare/v1.5.7...v1.5.8
[1.5.7]: https://github.com/BeamoTech/Claudex/compare/v1.5.6...v1.5.7
[1.5.6]: https://github.com/BeamoTech/Claudex/compare/v1.5.5...v1.5.6
[1.5.5]: https://github.com/BeamoTech/Claudex/compare/v1.5.4...v1.5.5
[1.5.4]: https://github.com/BeamoTech/Claudex/compare/v1.5.3...v1.5.4
[1.5.3]: https://github.com/BeamoTech/Claudex/compare/v1.5.1...v1.5.3
[1.5.1]: https://github.com/BeamoTech/Claudex/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/BeamoTech/Claudex/compare/v1.4.5...v1.5.0
[1.4.5]: https://github.com/BeamoTech/Claudex/compare/v1.4.4...v1.4.5
[1.4.4]: https://github.com/BeamoTech/Claudex/compare/v1.4.3...v1.4.4
[1.4.3]: https://github.com/BeamoTech/Claudex/compare/v1.4.2...v1.4.3
[1.4.2]: https://github.com/BeamoTech/Claudex/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/BeamoTech/Claudex/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/BeamoTech/Claudex/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/BeamoTech/Claudex/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/BeamoTech/Claudex/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/BeamoTech/Claudex/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/BeamoTech/Claudex/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/BeamoTech/Claudex/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/BeamoTech/Claudex/releases/tag/v1.0.0
