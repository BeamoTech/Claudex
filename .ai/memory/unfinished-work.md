# Unfinished work

Canonical backlog for incomplete Claudex work. Newest items first. Verify each
claim against current source before acting on it.

## CLX-2026-12-18-02: deploy claudex.work 1.8.0 home page and changelog Worker (open)

- Status: open (merged on `main`, awaiting Cloudflare deploy token).
  Updated 2026-12-19, Antigravity session for the repository owner.
- Repo/ref: `BeamoTech/claudex-website` `main` at `3c0419e` (PR #10, squash
  merged from `release/1.8.0` `7e444b4` after independent review and 57/57
  passing tests in WSL; supersedes `f2965c6` from PR #9).
- Live state: `https://claudex.work/changelog` already renders `v1.8.0` live
  from the Worker (HTTP 200, `X-Changelog-Source: v1.8.0`, verified
  2026-12-19). The home page "What's new in Claudex 1.8" 1.8.0 card in
  `public/index.html`, nested sub bullet rendering in `src/changelog.js` and
  `public/styles.css`, and the updated `public/changelog.html` fallback are
  pushed to `main` (`3c0419e`) but not yet deployed because Wrangler is not
  authenticated on this host and a Cloudflare API token is needed.
- Remaining acceptance criteria: deploy `BeamoTech/claudex-website` `main`
  (`3c0419e`) from an LF checkout with `npm run deploy`, delete the temporary
  token file immediately after deploy, and verify production `/` shows
  Claudex 1.8.0 while `/changelog` renders nested `v1.8.0` bullets and
  redirects and HSTS remain healthy.
- Blockers: requires a Cloudflare API token with Workers Scripts Edit and
  Workers Routes Edit permissions via `request_secret`.
- Next action: request a Cloudflare API token from the owner, deploy from a
  clean LF clone in WSL, verify production, and mark this item done.

## CLX-2026-12-19-01: Claudex 1.8.0 comprehensive performance, reliability, and security hardening (done)

- Status: done 2026-12-19; Claudex 1.8.0 is released, packaged, verified on
  Homebrew and Scoop, and merged to `BeamoTech/claudex-website` (`CLX-2026-12-18-02`
  tracks the pending Cloudflare deploy of `3c0419e`). Antigravity session for
  the repository owner.
- Repo/branch: `BeamoTech/Claudex` `perf/1.8.0-comprehensive-hardening` from
  `main` `14850d3`, PR #49 squash merged as `588cbb1` (tree identical to
  reviewed head `0f37757`).
- Improvements delivered:
  - Launchers (`claudex`, `claudex.ps1`): fingerprinted capability, preload,
    and auto mode defaults cache (`CLAUDEX_DISABLE_CAPABILITY_CACHE=1`
    override), Unix `fetch_models` orphaned `sleep` pipe stall fix, Windows in
    memory `.NET` `HttpWebRequest` loopback `/v1/models` fast path, validated
    model response reuse, lock free `.claude.json` and deferred `self-update`
    checks, collapsed skill bridge `jq` pass, guarded `brew` lookup, adaptive
    proxy watcher polling, double signal `wait` cleanup, Fableplan
    `PSModulePath` restore and implementer cleanup, and `CODEX_HOME` env
    parser support.
  - Status line (`statusline`, `statusline.ps1`): consolidated Unix execution
    to 1 to 2 `jq` passes, skipped unchanged cache writes and directory
    prunes, single pass enumeration, split first PowerShell 7 `PSModulePath`
    scrubbing, isolated NUL background refresh, and clock skew guards.
  - Skill bridge (`skill-bridge.cjs`): embedded Node 18 guard, atomic live
    generation and pointer publication, persistent multi project dirty tracked
    file digest cache with racy clean protection, hardlinked standalone
    aliases, throttled generation touches, lock free warm GC precheck, legacy
    command sensitive symlink blocking, `.cursor-plugin`/`.app.json`/`.lsp.json`
    exclusions, and hardened TOML and YAML parsers.
  - Auth, usage, installers, self update, preload, and package lock: cached
    `stat`/`date` probes, pure Bash `read_lock_field`, stdin piped `jq` auth
    projection, early private ACL check, lazy `CredentialSyncCleanup`,
    buffered `CappedTextReader`, `CancellationTokenSource` disposal, atomic
    installs and rollback, custom loopback `CLAUDEX_PROXY_PORT` preservation,
    Linux setgid clearing, per hop HTTPS redirect checks on Windows, in
    process zip extraction and PowerShell AST validation of staged updates,
    SGR mouse and CPR immunity and bounded buffer in `preload.cjs`, and
    `bin/package-setup-lock.mjs` timeout self release and read only live peek.
- Verified benchmarks: Unix warm launch `4,189 ms` to `414 ms` (10.1x faster);
  Windows warm launch `7,341.3 ms` to `5,350.6 ms` (~2.0 s saved plus skipped
  background update spawn); Unix `statusline` (50 sessions) `688.9 ms` to
  `12.8 ms` (53.8x faster); Windows `statusline.ps1` (30 sessions) `863.5 ms`
  to `598.1 ms`; `skill-bridge.cjs` warm sync `231.6 ms` to `183.9 ms`;
  deferred Windows `self-update.ps1` `2,940.9 ms` to `1,403.4 ms` directly and
  under 1 ms when skipped by `claudex.ps1`.
- Independent review (Greptile unavailable): independent read only subagent
  (`b7152483-b686-433b-ac5e-9e6bbc9091d2`) reviewed `main..0f37757` across all
  rounds; all 10 findings fixed with regression tests; approved with zero
  blocking findings and recorded on PR #49.
- Verification: full WSL Ubuntu `./test.sh` and
  `./scripts/check-release-artifacts.sh` passed on `0f37757`; full Windows
  PowerShell 5.1 `test.ps1` and `tests/self-update-lock-regressions.ps1`
  passed on `0f37757`; all 11 hosted checks passed on PR #49 (`0f37757`).
- Release: annotated tag `v1.8.0` on `588cbb1`; `Release assets` workflow run
  50465662085 passed the full platform matrix and published an immutable
  release. Independently verified `claudex-1.8.0.tar.gz`
  `b546289f73fa19c77bb398ed9bb25a9531a80b29b655683c715b645d5fb361a2` and
  `claudex-1.8.0-windows.zip`
  `1f950a1383eb7c8677fc6a663863c5694dda6a8d3d62c86b302e095376848af5` against
  `SHA256SUMS`, GitHub digests, and embedded `package.json` version `1.8.0`.
- Packages: `BeamoTech/homebrew-tap` `9d1abd5` (`verify-claudex.yml` run
  50467005213 passed) and `BeamoTech/scoop-bucket` `624b7c6`
  (`verify-claudex.yml` run 50467007706 passed, including `1.7.4` to `1.8.0`
  upgrade).
- Website: PR `BeamoTech/claudex-website#10` squash merged as `3c0419e`
  (independent review on `dd74de7` found flattened nested sub bullets and 2
  copy items, all fixed in `7e444b4` and approved; 57/57 tests passed in WSL).
  Production `/changelog` already renders `v1.8.0` live; Cloudflare deploy
  tracked in `CLX-2026-12-18-02`.
- Next action: none. Greptile availability stays open in `CLX-2026-12-14-09`,
  and the Cloudflare deploy of `3c0419e` is tracked in `CLX-2026-12-18-02`.

## CLX-2026-12-18-01: Claudex 1.7.4 Windows issue fixes, proxy bump, and cleanup (done)

- Status: done 2026-12-18; Claudex 1.7.4 is released, packaged, verified on
  Homebrew and Scoop, issues #30 and #36 are closed, and the website PR is
  merged (`CLX-2026-12-18-02` tracks the pending Cloudflare home page deploy).
  Antigravity session for the repository owner.
- Repo/branch: `BeamoTech/Claudex` `fix/1.7.4-windows-issues-and-proxy` from
  `main` `1fd48c1`, PR #47 squash merged as `ac7b496` (tree identical to
  reviewed head `3932413`).
- Cleanup completed:
  - Fast forwarded local `BeamoTech/homebrew-tap` (`776199b`) and
    `BeamoTech/scoop-bucket` (`a779563`) to `origin/main` and deleted their
    stale merged `greptile-review-rules` remote branches.
  - Removed empty `.claude` directory in the Claudex checkout, stale WSL
    `~/webtest` copy, and 211 leftover `claudex-*` Windows temp entries.
  - Removed duplicate `unfinished-work.md` bullet in `.ai/memory/MEMORY.md` and
    aligned `CLX-2026-12-14-08` status text with its done heading.
- Fixes implemented (issues #30 and #36):
  - Renamed `$action` to `$codexAuthAction` in `claudex.ps1` so
    `Invoke-WithoutPrivateManagedEnvironment`'s `-Action` parameter no longer
    shadows it on `claudex --login`, `--logout`, and `--auth-status`.
  - Scoped `$ErrorActionPreference = 'Continue'` (with `$global:LASTEXITCODE =
    $null` resets) around redirected native commands under `Stop` in
    `codex-session.ps1`, `claudex.ps1`, `install.ps1`, `usage-limit.ps1`, and
    `self-update.ps1`, preferring non empty stdout over stderr on
    `CLIProxyAPI -version` probes and returning `unavailable` when
    `claude --version` produces no output.
  - Switched ASCII regex and prefix checks in `claudex.ps1`, `install.ps1`,
    `self-update.ps1`, `statusline.ps1`, and `usage-limit.ps1` to case
    sensitive or culture invariant matching so Turkish (`tr-TR`) Windows
    preserves `CLAUDEX_PROXY_CONFIG`, `CLAUDEX_PROXY_BIN`,
    `CLAUDEX_CODEX_AUTH_DIR`, session IDs, lock tokens, the CLIProxyAPI
    `gitstore_*` token store scrub, and the retired `BeamoINT` origin guard.
  - Stripped leading UTF-8 BOM from stdin in `statusline.ps1`.
  - Stripped inherited PowerShell 7 `PSModulePath` directories at startup in
    `claudex.ps1`, `install.ps1`, `codex-session.ps1`, `usage-limit.ps1`, and
    `self-update.ps1` under Windows PowerShell 5.1 (preserving `claudex.cmd`'s
    exact pinned bytes for live updates and third party module paths like SQL
    Server, restoring caller `PSModulePath` in
    `Restore-ClaudexSessionEnvironment`), and cleared `PSModulePath` in
    `bin/claudex-package.mjs`, `bootstrap.ps1`, `claudex.ps1`, and
    `install.ps1` before starting `powershell.exe`.
  - Bumped verified CLIProxyAPI pin to 8.1.31 with independently verified
    SHA-256 checksums across all six official release archives.
- Independent reviews (Greptile unavailable): round 1 on `2de75db` (4 medium
  and 4 low findings, all fixed with regressions in `8e6dade`), then round 2
  on `8e6dade`, final delta on `351149e`, and final delta on `3932413` all
  approved with zero blocking findings and recorded on PR #47.
- Checks: 11/11 cases in `tests/windows-issues-regressions.test.ps1` fail on
  `1fd48c1` and pass on Windows PowerShell 5.1 and PowerShell 7; full
  `./test.sh` and `./scripts/check-release-artifacts.sh` passed in WSL Ubuntu;
  full `test.ps1` plus `tests/self-update-lock-regressions.ps1` passed locally
  under Windows PowerShell 5.1; all 10 hosted checks passed on PR #47
  (`3932413`), including `macos-15`, `ubuntu-24.04`, `windows-2025`,
  `ubuntu-20.04-managed-node`, `node-18-shared-runtime`, `package-artifacts`,
  both CodeQL jobs, Dependency review, and Label changed areas.
- Release: annotated tag `v1.7.4` on `ac7b496`; release workflow run
  50392295103 passed the full matrix and published an immutable Latest
  release. `claudex-1.7.4.tar.gz`
  `dcb5d180f34321fa4edcb17c24ac8c238a064473c9ee6516f9bd828075986eaf` and
  `claudex-1.7.4-windows.zip`
  `f5428d7e48bb41b576bc7567805b91a05c53b334a37b9287001670b78e13f4fd`,
  recomputed locally and equal to `SHA256SUMS` and GitHub digests; both
  archives report 1.7.4.
- Packages: `BeamoTech/homebrew-tap` `c22ec05` (`verify-claudex.yml` run
  50395987881 passed) and `BeamoTech/scoop-bucket` `e4f1dc4`
  (`verify-claudex.yml` run 50396002016 passed).
- Issues: #30 and #36 closed by PR #47 with release notes comments; feature
  request #29 (Codex Fast mode) stays open because Claude Code gates `/fast`
  on Anthropic entitlements locally and Claudex never patches its signed
  binary.
- Website: PR `BeamoTech/claudex-website#9` squash merged as `f2965c6`
  (independent review on `c196d46` plus 3 copy fixes in `b8e613b`, 56/56 tests
  in WSL). Production `/changelog` already renders `v1.7.4` live; home page
  deploy tracked in `CLX-2026-12-18-02`.
- Next action: none. Greptile availability stays open in `CLX-2026-12-14-09`,
  and the Cloudflare home page deploy is tracked in `CLX-2026-12-18-02`.

## CLX-2026-12-15-08: Claudex 1.7.3 backlog release (done)

- Status: done 2026-12-16; 1.7.3 is released, packaged and on claudex.work.
  2026-12-15, Claude Code session for the repository owner, under the
  owner's grant to finish and release everything.
- Repo/branch: BeamoTech/Claudex `fix/1.7.3-backlog` from `main` `db49114`,
  head `b641be3`.
- Done with regressions that fail without the fix:
  - CLX-2026-12-15-05 logout race: a sync stalled before publishing no
    longer restores a session after a concurrent logout, and a token refresh
    meanwhile is published without clearing account state
    (`logout-during-stalled-sync`, `refresh-during-stalled-sync`).
  - CLX-2026-12-15-02 pwsh 7 flake: the fake app servers read each request
    like Codex; `usage-limit.ps1` reports a closed app server as Bash does
    (`app-server-closed-early`). Helper suites pass in WSL, under pwsh 7
    twice and under PowerShell 5.1.
  - CLX-2026-12-15-04 skill bridge: compared against `codex-rs`
    `rust-v0.178.0`; name rules, SKILL.md path rules, nested skills, linked
    SKILL.md, name fallback and limit, `[skills.bundled]`, Codex plugin
    skills paths, `.cursor-plugin`, `migrated-command-skills`. Remaining
    differences documented in `docs/skills.md`, including the WSL policy
    case. Windows trust key case folding test added.
  - CLX-2026-12-14-09 labeler: moved to a same repository `pull_request`
    trigger; verified only once the 1.7.3 PR run starts a job.
  - macOS lock identity transition documented in `docs/troubleshooting.md`.
- Independent review (AI reviewer, diff `db49114..f1c90fe`): two medium
  findings (token refresh cleared account state; Cursor commands bridged)
  and low findings on TOML forms, bundled validation and folder path rules,
  all fixed in `b641be3` with regressions. Disputed with source evidence:
  name trimming and the version folder name fallback match `codex-rs`.
- Checks: `npm test`, `check-docs`, skill suites on Windows and WSL; full
  `./test.sh` (WSL) and `test.ps1` (Windows PowerShell 5.1, clean clone)
  passed on `b641be3`. PR #45: all 11 checks passed on `480d1d9`, including
  the labeler job, which now starts and succeeds (closes the labeler part of
  CLX-2026-12-14-09). Squash merged as `4fe0b02`, tree equal to `480d1d9`.
- Release: annotated tag `v1.7.3` on `4fe0b02`; release workflow run
  49729199219 passed the full matrix and published an immutable latest
  release. `claudex-1.7.3.tar.gz`
  `395cfac90825d94b2d9035c41532f49cf7ee6c8978e6492b632098fdee764216` and
  `claudex-1.7.3-windows.zip`
  `60dcf7808b360e1e69da5d2d9c90509d3ac425e834ee6f7011f37d10f7a304ea`,
  recomputed locally and equal to `SHA256SUMS`; both archives report
  1.7.3.
- Packages: `BeamoTech/homebrew-tap` `776199b` and `BeamoTech/scoop-bucket`
  `a779563`; `verify-claudex.yml` runs 49732428732 and 49732442167 passed.
- Website: PR `BeamoTech/claudex-website#8` (squash `f0e12ea`, independent
  review with three wording fixes, 56/56 in WSL) features 1.7.3 and
  regenerates the fallback page. Deployed as version
  `91613a98-c63c-4fbf-8727-4853fcb8b36a` with routes this time. Production
  home page equals `main`; `/changelog` renders v1.7.3 live, byte identical
  to the fallback. The first stored token was rejected as invalid and the
  second had already expired; the third worked. All three token files were
  deleted.
- Next action: none. Greptile availability stays open in
  CLX-2026-12-14-09.

## CLX-2026-12-15-07: website changelog, 1.7.0 cleanup, upstream recheck (done)

- Status: done; production `/changelog` renders live since PR #7 (below). 2026-12-15, Claude Code session for the repository owner, under
  the owner's full release grant.
- Request: clean up the 1.7.0 leftover worktrees and branches, put the
  release changes on claudex.work, and make sure everything is pushed.
- Cleanup done: six clean T3 worktrees under `~/.t3/worktrees/Claudex`
  removed through Git, with the seven `t3/*` branches and
  `fix/gpt6-models-and-production-audit`; every branch was an ancestor of
  that branch, whose tree equals `d0ada93`. WSL clones `~/claudex-autoupdate`,
  `~/claudex-final`, `~/claudex-helper-audit`, `~/claudex-launcher-fix`,
  `~/claudex-old`, `~/claudex-ae92-base` and `~/claudex-ae92-fixed`, the sync
  script and the Claudex test logs from 2026-12-14 removed after checking
  that every file and commit in them already exists in the repository
  history (only line endings of the `.cmd` files differed). Logs of other
  projects in the WSL home were kept. A review then found four more copies
  (`~/cx-164`, `~/cx-old`, `~/cx-audit-fix`, `~/cx-tmp`); everything in
  them was in history apart from release build output and test fixtures,
  and they were removed with the website test clone `~/webcl`. Website branches of merged PRs #1 to #4
  deleted locally and on GitHub.
- Website: PR `BeamoTech/claudex-website#5` squash merged as `7ef5760`
  (tree identical to the reviewed head `aeacd0e`). The Worker renders
  `/changelog` from the `CHANGELOG.md` of the latest release tag (10 minute
  edge cache, failures cached 60 seconds, one 3 second deadline) and falls
  back to `public/changelog.html`; the home page gains a "What's new"
  section for 1.7.0 to 1.7.2. An independent AI review of `86d37c4` found
  four Worker issues, three copy inaccuracies and one parser gap, all fixed
  in `aeacd0e` with regressions; the record is on the PR. `npm test` 50/50
  in WSL; `wrangler dev` served the live page
  (`x-changelog-source: v1.7.2`), byte identical to the fallback.
- Deployed 2026-12-15: `7ef5760` from an LF clone with Wrangler (version
  `f08f029f-9cf1-46c0-b9ec-72cb9226e084`); the token file was deleted after
  use. Production `/` and `/changelog` are byte identical to `main`, the
  home page shows "What's new", `www`, `http` and `/changelog.html`
  redirect in one hop, HSTS and the installer `noindex` header hold.
- Found after the first deploy (since resolved): production `/changelog` served the deployed fallback page, not the
  live render (no `x-changelog-source` header). The first request after the
  deploy answered in 0.4 seconds, before the 3 second deadline; later
  requests can be answered from the 60 second failure cache, so their
  timing says nothing. The same Worker renders live under `wrangler dev`,
  and GitHub answers this machine with or without a `User-Agent` header,
  so the cause is likely how GitHub answers Cloudflare's network. PR
  `BeamoTech/claudex-website#6` (squash `21d96b3`, reviewed, 50/50 in WSL)
  adds an `x-changelog-fallback` header naming the failing step and sends a
  `User-Agent` header; it is merged but not deployed, because a second
  token request timed out. Visitors still see the complete v1.7.2
  changelog either way.
- This record: Claudex branch `docs/website-changelog-closeout`, PR #44,
  squash merged to `main` once its checks pass.
- Upstream on 2026-12-15: Claude Code 2.1.348 (help wording only), Codex CLI
  0.178.0 (login status and both app server methods still answer),
  CLIProxyAPI 8.1.27 unchanged. No Claudex release needed.
- Resolved 2026-12-15: `x-changelog-fallback` showed github.com answering
  Cloudflare's network with 429. PR `BeamoTech/claudex-website#7` (squash
  `51edf28`, reviewed, 56/56 in WSL) reads the tag from the github.com
  redirect, then the GitHub API, then the Scoop bucket on
  raw.githubusercontent.com, each with a one second deadline, and ignores a
  bucket older than the deployed page. Deployed; production `/changelog`
  answers 200 with `x-changelog-source: v1.7.2` from the API source, byte
  identical to the fallback. The deploy reported "No access" for the zone
  routes endpoint after uploading the Worker; the custom domains were
  unaffected. Grant Workers Routes edit to the token used for later deploys
  to avoid that message.
- Next action: none; the 1.7.3 website update is tracked in
  CLX-2026-12-15-08.
## CLX-2026-12-15-06: Claudex 1.7.2 package entry output fix (done)

- Status: done. 2026-12-15, Claude Code session for the repository owner,
  under the owner's full release grant.
- Cause: the Scoop verify workflow for 1.7.1 found that `$x = claudex ...`
  captured nothing in Windows PowerShell 5.1, because
  `bin/claudex-package.ps1` started Node with `Process.Start`. An
  independent AI review of the fix also found: a variable left behind under
  pwsh Legacy (.NET 9 keeps an empty variable), arguments swapped between
  parallel runspaces, Node started in the process start folder, pipeline
  input not forwarded (a regression from the 1.7.0 `.cmd` entry), exit codes
  lost under `$PSNativeCommandUseErrorActionPreference`, and `node.cmd` on
  PATH. All fixed; Ctrl+C while output is captured and captured text encoding
  are documented in `docs/package-managers.md`.
- Shipped: PR #42 (commits `c673528`, `80f1d9e`), squash merge `1aadcad`,
  tag `v1.7.2`, immutable Latest release after the full release matrix.
  Hashes checked locally against the GitHub digests and `SHA256SUMS`
  (`claudex-1.7.2.tar.gz` `5a53ff50...`, Windows zip `1d97302c...`). Tap
  `7d03975` and bucket `89e7121`; both verify workflows passed, Scoop as an
  upgrade from 1.7.0 that reads `claudex --package-version` in process.
- Evidence: regression case 17 in `tests/self-update-hardening.test.ps1`
  covers Windows PowerShell 5.1, pwsh and pwsh Legacy, each with and without
  pipeline input, and fails on the 1.7.1 entry, on `c673528` and without
  input forwarding. Real console windows keep a TTY on all three streams.
  Full `test.ps1` (5.1) passed on `80f1d9e`; full `./test.sh` passed on
  `c673528`; all required hosted checks passed on `80f1d9e`.
- Not covered: no concurrency stress test (the per call variable rules the
  swap out by construction); no human review.

## CLX-2026-12-15-W1: Windows launcher fixes (done)

- Status: done. Shipped in Claudex 1.7.1 (squash merge `d15c550`, PR #41);
  the open dependencies below were all resolved before that merge.
  Claude Code subagent for the repository owner, part of CLX-2026-12-15-01.
- Resolved at merge: the preload probe marker (`ecbf6ac`), the Unix doctor
  lines (`ecbf6ac`), Unix `.claude.json` that is not an object parity (`82d3f50`), and
  the long folder test now sized under the 260 character current folder limit
  (`ab5649e`). The worktree and branch were removed after the merge.
- Repo/branch: BeamoTech/Claudex `worktree-agent-a7dcd3d2e3ba28f37` in
  `.claude/worktrees/agent-a7dcd3d2e3ba28f37`, based on `fix/1.7.1-audit`
  at `7974d38`.
- Files: `claudex.ps1`, `statusline.ps1`, `install.ps1` (only the new
  execution policy notice), `test.ps1`,
  `tests/windows-launcher-regressions.test.ps1`,
  `tests/argv-classification-parity.test.cjs`, docs, and `CHANGELOG.md`.
- Done locally: Windows items 1 to 12 and coordinator items P1 to P7, with
  regressions in the focused test and `test.ps1`. Local evidence: the focused
  test passes on PowerShell 7.7.1 and Windows PowerShell 5.1; run against the
  `7974d38` launcher it fails the argv, agents JSON, curl, Fableplan folder and
  LF, P3, P4, P5, P6, fork footer, interrupt, settings file, and remote proxy
  checks. Full `test.ps1` under Windows PowerShell 5.1 (the CI shell):
  every part passed except three failures that also occur without these
  changes (below), and those cases were run separately or skipped.
- Failures that are not caused by this branch (seen on this loaded machine):
  - `tests/helper-audit-regressions.ps1` fails `usage-refresh-lock-release-race`
    (and once `lock-release-race`, `app-server-window-without-duration`) on an
    unmodified `7974d38` worktree too. Usage helper owner should check.
  - `tests/self-update-release-upgrade.test.ps1` failed once on "update left
    its staging directory" (it scans the shared temp folder, so concurrent
    runs collide) and passed when rerun alone.
  - The `test.ps1` case "resume footer finds a hashed long project folder"
    (added in `7974d38`) fails on Windows PowerShell 5.1: a location longer
    than 260 characters makes every native child fail with "The directory
    name is invalid" (`node --version` and the Codex helper). Shown with a
    plain `& node --version` in such a folder. The case needs a fix or a 5.1
    skip from the owner of that commit.
- Open dependencies for the parent branch:
  - P6 needs `preload.cjs` to write a marker to `CLAUDEX_PRELOAD_PROBE_FILE`
    when it runs. Without that change every launch treats the preload as
    unsupported and drops it. Owned by the preload or Unix agent.
  - P7 changed Windows doctor lines; Unix `claudex` still prints
    `Saved model:` and `test.zsh` expects it. Unix must match.
  - Unix `ensure_model_display_names` overwrites a `.claude.json` that is
    not a JSON object; Windows now leaves it unchanged with a warning. Unix
    should match (owned by the Unix launcher agent).
  - Item 10e is disputed: both platforms already drop
    `CLAUDE_CODE_SUBAGENT_MODEL` for the Fableplan implementer.
  - Item 3 proposal, not built: a native `claudex.exe` forwarder would make
    Command Prompt callers lossless; today the documented workaround is
    `powershell.exe -File claudex.ps1`.
- Not run: hosted CI, the Unix suites, the release matrix.
- Next action: tracked under CLX-2026-12-15-01.

## CLX-2026-12-15-01: second production audit pass (done)

- Status: done. 2026-12-15, Claude Code session for the repository owner,
  under the owner's full release grant. Shipped as Claudex 1.7.1 and the
  1.7.2 follow up (CLX-2026-12-15-06); the website is deployed. Open follow
  ups are CLX-2026-12-15-02 (pwsh 7 only), 04, 05, CLX-2026-12-14-08 and 09.
- Repo/branch: BeamoTech/Claudex `fix/1.7.1-audit` from `main` at
  `f702ad9`, pushed as PR #41; website `BeamoTech/claudex-website`.
- Request: another very thorough audit and fix pass; use the Jallieson name.
- Owner decision (2026-12-15): use the Jallieson name; do not register the
  old BeamoINT name. This closes that decision in CLX-2026-12-14-08.
- Upstream on 2026-12-15: Claude Code 2.1.347 (latest), CLIProxyAPI 8.1.27
  (latest, pinned), Codex CLI 0.177.4 upstream.
- Acceptance criteria: verified audit findings fixed with regressions on
  both platforms; CLX-2026-12-14-08 engineering items fixed or documented;
  website author metadata names Jallieson; both full suites pass; PR with
  recorded review; release 1.7.1 with packages and website updated.
- Progress: Unix launcher, preload and docs work (`7974d38`, `ecbf6ac`,
  `2c46261`, `845d519`) plus all four subagent branches are merged on
  `fix/1.7.1-audit`: auth (`326750c`), skills (`1ecfd10`), installer
  (`fc83f1d`) and Windows launcher (`ab5649e`). Follow up fixes: helper
  process identity locale (`30d8f29`), test.zsh repairs (`6e14808`,
  `2083fac`, `e2b756f`, `3676ccf`), doctor probe ordering (`bde5559`), Unix
  parity for state that is not a JSON object (`82d3f50`). Immutable releases were enabled on
  the repository on 2026-12-15. Website branch `fix/jallieson-author`
  (`3d80571`, `bd2799a`, `308f477`, local) passes 34/34 in WSL.
- Release prep `8bffb33`; independent AI review fixes `37438b9` (Unix and
  shared), `4d3c4b7` (Windows), `c0fa83f` (documented service stop commands,
  found by the website review). Review record posted on PR #41.
- Checks done: full `./test.sh` in WSL and full `test.ps1` under PowerShell
  5.1 both passed at `4d3c4b7`; `npm test` and `check-docs` passed at
  `c0fa83f` (docs only after `4d3c4b7`). Release archives and the release
  upgrade test passed at `8bffb33`.
- Hosted CI: on `c0fa83f` only macOS failed. Three token refresh cases built
  the test JWT with escaped JSON inside `"$(...)"`, which macOS bash 3.2
  brace expands, so the token had no `exp`. Test only fix `25b06e5`,
  reproduced and verified in the official `bash:3.2` container (old file
  fails exactly those cases; the full `./test.sh` passes there apart from
  container setup). All required checks then passed on `25b06e5`.
- Released: PR #41 squash merged as `d15c550` (tree identical to
  `25b06e5`), tag `v1.7.1`. The release workflow reran the full platform
  matrix and published an immutable Latest release; both archive hashes were
  checked locally against the GitHub digests and `SHA256SUMS`
  (`claudex-1.7.1.tar.gz` `ab300c6f...`, Windows zip `b21347fa...`).
  Tap `943ddc7` and bucket `bb27060` (Scoop `bin` now
  `bin\claudex-package.ps1`). The Homebrew verify workflow passed (install,
  test, strict online audit). The Scoop verify workflow upgraded 1.7.0 to
  1.7.1 with a good hash but found the output capture bug fixed in 1.7.2.
- Website: PR `BeamoTech/claudex-website#4` squash merged (`2a0d8f2`) after
  a recorded AI review (fixed: Free account wording, uninstall stop command,
  FAQ schema text, author test) and 35/35 WSL tests. Deployed 2026-12-15
  with Wrangler 4.125.0 from an LF checkout (version
  `7533d603-9b22-4a93-b8b8-4edf5774d50e`); production HTML is byte identical
  to `main`, author Jallieson, no BeamoINT, `www` redirects to the apex.
  Every Cloudflare token file was deleted after use.
- Residual risk accepted by the owner: installs at 1.6.4 and earlier still
  reach BeamoINT URLs through GitHub's rename redirect, and the BeamoINT
  name stays unregistered. 1.7.0 and later refuse BeamoINT origins.

## CLX-2026-12-15-02: auth bridge and usage helper fixes (child branch)

- Status: done. Shipped in Claudex 1.7.1 (`d15c550`); the pwsh 7 item below
  is fixed for 1.7.3 (CLX-2026-12-15-08). Claude Code subagent for
  CLX-2026-12-15-01.
- Repo/branch: BeamoTech/Claudex `worktree-agent-ae9276d596891f9da` from
  `fix/1.7.1-audit` at `7974d38`; worktree
  `.claude/worktrees/agent-ae9276d596891f9da`. Local commits only, not pushed.
- Scope: eight audit findings. The bridge drops the refresh token and Codex
  refreshes through `account/read`; Windows reads a time string `expired`
  correctly; Windows keeps the app server `rateLimitReachedType`; every
  upstream plan type is mapped; keyring logins point at `claudex --login`;
  Bash keeps `allowed: false`; Bash fails promptly on an app server error;
  logout clears state without the lock. Also fixed a Bash usage helper bug
  where closing fd 9 silenced every later error message.
- Passed: `tests/helper-audit-regressions.sh` in WSL (23 cases), and
  `tests/helper-audit-regressions.ps1` under PowerShell 5.1 (23 cases). The
  new cases failed on the base product scripts, except two that pass on base
  by design (no retry case, and Windows only or Unix only parity cases).
  `tests/plan-label-parity.test.cjs` passed on Windows and in WSL with Bash
  and pwsh, and failed on base. Docs, preload, syntax, parse, ASCII and
  `git diff --check` checks passed.
- Failed, predates this work: under pwsh 7 on Windows,
  `usage-refresh-lock-release-race` and (intermittently)
  `app-server-window-without-duration` fail with HEAD product scripts and
  the HEAD test file as well. The owner refresher reports "The pipe is being
  closed" from a `WriteLine` to the fake app server, which exits before the
  helper finishes writing. Next action: make the fake `codex.ps1` app server
  read its whole input before exiting, or make `usage-limit.ps1` tolerate an
  early pipe close after a complete response, then rerun under pwsh 7.
- Not run: full `test.sh` and `test.ps1` (machine load); hosted CI.
- Not verified: a real Codex `account/read` refresh against a live login, and
  the npm `codex.ps1` shim stdin behavior for that request on Windows (it
  mirrors the existing usage helper path).
- Judgment call for review: `prolite` and `promax` show as Pro Lite and Pro
  Max; upstream Codex names them Pro and Pro (Max).

## CLX-2026-12-15-03: installer and updater fixes A to O (done)

- Status: done. Shipped in Claudex 1.7.1 (`d15c550`); the remaining items
  below were fixed before that merge (`30d8f29`) and the Scoop bucket points
  at `bin\claudex-package.ps1`.
  2026-12-15, Claude Code subagent for the repository owner.
- Repo/ref: BeamoTech/Claudex branch `worktree-agent-a2cac9e8f05001dcf`
  (from `fix/1.7.1-audit` at `f702ad9`), worktree
  `.claude/worktrees/agent-a2cac9e8f05001dcf`. Commits `99559f6`, `9da5c4e`,
  `634a7b1`, `18d6751`, `abf6854` and a docs path fix on top.
- Fixed with regressions on both platforms where they apply: A Unix
  `GITHUB_TOKEN` (stdin config, api.github.com only, no redirects, unsafe
  tokens refused); B Unix command time limits (900, 600, 1200 seconds, whole
  process group stopped); C and D one schedule and backoff on both
  platforms; E wrapper setup skips the service start; F BeamoINT tap and
  bucket refusal; G LF rules for `self-update`, `env.example` and a docs
  check for every `#!` script; H `LC_ALL=C TZ=UTC0 ps` identity in
  `claudex` and `self-update` with legacy owners accepted; I package lag is
  pending; J custom `CLAUDEX_BIN_DIR` permissions kept, unsafe ones
  refused; K Windows PATH rollback removes only added entries; L Windows
  removes superseded managed proxies (Unix keeps one unversioned file, no
  accumulation); M Windows `releases/download` asset URLs; N
  `bin/claudex-package.ps1`; O bootstrap redirect limits, host allowlist and
  Windows API fallback.
- Checks passed locally: Unix (WSL Ubuntu) `self-update-hardening`,
  `self-update`, `bootstrap`, `installer`, `installer-hardening`,
  `background-watcher`, `helper-audit` regressions,
  `tests/self-update-release-upgrade.sh`, `npm test`,
  `scripts/build-release.sh`, `scripts/check-release-artifacts.sh`;
  Windows PS 5.1 `self-update-hardening.test.ps1`,
  `installer-hardening.ps1`, `bootstrap-windows.test.ps1` (also pwsh 7),
  `self-update-release-upgrade.test.ps1`, `self-update-lock-regressions.ps1`,
  `npm test`; `check-docs`, `bash -n`, PowerShell parser, `git diff --check`.
  New tests were shown to fail on the previous code.
- Not run: full `test.sh` and `test.ps1` (machine load), macOS (the `set -m`
  fallback ran on Linux only; macOS `ps` and `stat` paths are untested),
  hosted CI.
- Remaining for another owner: `codex-session` line 45 and `usage-limit`
  line 81 read `ps -o lstart=` without `LC_ALL=C TZ=UTC0` (the other
  agent's files). The Scoop bucket manifest must point `bin` at
  `bin\claudex-package.ps1` after release.
- Next action: tracked under CLX-2026-12-15-01 (full gates, PR, release).

## CLX-2026-12-15-05: low severity review notes left open on PR #41 (done)

- Status: done for 1.7.3 (CLX-2026-12-15-08): the logout recheck is fixed
  with regressions and the identity transition is documented. 2026-12-15, Claude Code session for the
  repository owner, from the independent review of PR #41.
- Logout without the lock: a sync that already holds the lock and has passed
  its fingerprint check could publish the old bridge after a logout that gave
  up waiting (about 5 seconds). Needs a sync stalled past that timeout.
  Acceptance: logout removes the bridge again after the stalled sync, or sync
  rechecks the Codex login immediately before publishing. Files:
  `codex-session` (logout), `codex-session.ps1`.
- Process identity transition on macOS and BSD only: a process still running
  1.7.0 compares its local time `lstart` with an owner written in the new
  fixed format, so during an overlapping upgrade in a time zone other than UTC
  it can treat a live new owner as stale. It resolves once every session runs
  1.7.1; Linux uses `/proc` identities. Acceptance: documented as a transition
  limit, or new owners also record the legacy form.
- Not reproduced: review finding that a `node.cmd` wrapper reaches cmd.exe
  with backslash quoting. The launcher now routes that case through its
  quoted cmd.exe path anyway, with a regression in
  `tests/windows-launcher-regressions.test.ps1`.
- Next action: decide on the logout recheck when the auth helpers are next
  changed; no blocker.

## CLX-2026-12-15-04: skill bridge follow ups from the second audit (done)

- Status: done for 1.7.3 (CLX-2026-12-15-08); every item below is either
  implemented with a regression or documented in `docs/skills.md`. 2026-12-15, Claude Code session for the
  repository owner. The audit fixes (`a5b36c6`, `1ecfd10`) are merged into
  `fix/1.7.1-audit`.
- Remaining differences from Codex, found but not fixed: a Codex plugin
  `skills` path replaces the default folder and must start with `./`; Codex
  also reads Agent Plugins and `.cursor-plugin` manifests and
  `[[skills.config]] name =` selectors; Codex finds a skill nested inside
  another skill's folder. Account synced `openai-curated-remote` plugins are
  not on disk and are intentionally not bridged.
- Untested: Windows trust key case folding has no test; Claude Code under WSL
  may read `/mnt/c/Program Files/ClaudeCode` as a managed root.
- Acceptance criteria: each difference is either implemented with a
  regression or documented as intentional in `docs/skills.md`.
- Next action: compare against the `codex-rs` source at the current Codex release and
  decide per item; no blocker.

## CLX-2026-12-14-09: automated review and labeler availability (open)

- Status: open. 2026-12-14, Claude Code session for the repository owner.
- Repo/ref: BeamoTech/Claudex `main` at `d0ada93` (a `pull_request_target`
  run uses the base branch workflow); also `BeamoTech/claudex-website` for
  Greptile. No branch exists yet.
- Problem 1: Greptile did not review any PR opened since 2026-12-14
  (Claudex #39 and #40, website #2 and #3). Its last reviews were Claudex #38
  and website #1 on 2026-10-25, and no PRs were opened in between. The org
  installation is active and not suspended; every org app installation shows
  an update on 2026-12-12. One `@greptileai review` request on #39 got no
  reply in 25 minutes. Cause unknown; no quota or billing evidence was found.
- Problem 2: the optional labeler workflow (`pull_request_target`) fails at
  startup on every run since 2026-12-14T21:23Z (PR #39, first failing run
  49396206487; PR #40 run 49474990927). Its last success was 2026-10-25 on
  PR #38, already under BeamoTech. No job is created and GitHub reports only
  "a workflow file issue". Still failing the same way on PRs #41, #42 and #43
  (2026-12-15). The 2026-12-12 app installation updates are the
  only known change in between; not confirmed as the cause.
- Checks done: the workflow file is unchanged since `32319c0`; the pinned
  `actions/labeler` SHA exists; org and repository allow all actions with no
  SHA pinning rule; both default the token to read, which the workflow's
  explicit permissions should override. Not run: reading the startup error
  on the run page (the API does not expose it), any Greptile dashboard check.
  The labeler is not a required check.
- Acceptance criteria: Greptile reviews a new BeamoTech PR again, or the
  confirmed cause is recorded; the labeler either runs on a PR or its startup
  failure has a recorded cause and fix.
- 2026-12-15 update: the labeler moved to a same repository `pull_request`
  trigger for 1.7.3 (CLX-2026-12-15-08). Greptile evidence: its check suite
  (app `greptile-apps`) is created on every new commit and stays `queued`,
  so GitHub delivers the events and Greptile never processes them. The
  cause is on Greptile's side (dashboard repository selection or plan).
- Labeler: fixed; the job ran and succeeded on PR #45 (2026-12-16).
- Next action: owner checks the Greptile dashboard (repository selection,
  review triggers, plan status) for the BeamoTech org.
- Blockers: the Greptile dashboard needs the owner's login. Until review
  returns, every PR needs a recorded independent review of the final diff
  (AGENTS.md, Greptile rules).

## CLX-2026-12-14-08: follow ups deferred from the 1.7.0 work (done)

- Status: done 2026-12-15 (all engineering items shipped in 1.7.1, all owner
  decisions settled, and local cleanup finished in CLX-2026-12-15-07).
  2026-12-14, Claude Code session for the repository owner.
- Engineering items: all done in Claudex 1.7.1 (`d15c550`) with regressions.
  Unix `GITHUB_TOKEN` parity and command time limits (CLX-2026-12-15-03 A
  and B); one update schedule, notify to on applies at the next launch, and
  one failure backoff on both platforms (C and D); the resume footer finds
  hashed project folders over 200 characters and the Windows env reader
  exports what Bash would: `CLAUDEX_*` names, `export NAME=` lines and
  names already in the environment, not other plain assignments
  (`7974d38`; source and tests only, no CHANGELOG line).
- Owner decisions:
  - Settled 2026-12-15: use the Jallieson name and do not register the
    BeamoINT GitHub name. Residual risk recorded in CLX-2026-12-15-01.
  - Settled 2026-12-15 under the owner's grant: no manual approval gate on
    the release workflow. The repository has one maintainer, so an approval
    would be self approval; releases are already gated on the full platform
    matrix, start only from a pushed version tag, and are immutable once
    published.
  - Settled earlier: WinGet is declined by policy for scripted apps
    (`microsoft/winget-pkgs` PR 403006); CODEOWNERS, MAINTAINERS and LICENSE
    name `jallieson` (`322085a`); Claude Code and Codex CLI stay unpinned by
    decision (`docs/installation.md`).
- Local cleanup from 1.7.0: done 2026-12-15 (CLX-2026-12-15-07). Original:
  six clean T3 worktrees under
  `~/.t3/worktrees/Claudex`, the seven local `t3/*` branches, the local
  `fix/gpt6-models-and-production-audit` branch (tree identical to
  `d0ada93`), and WSL clones `~/claudex-autoupdate`, `~/claudex-final`,
  `~/claudex-helper-audit`, `~/claudex-launcher-fix`, `~/claudex-old` with
  their logs. Remove each through Git (worktrees, branches) or directly (WSL
  clones) only after confirming it is clean and its work is in `main`. The
  1.7.1 and 1.7.2 scratch (WSL `~/claudex-work2`, `~/web171`, `~/tmp171`,
  `~/b32`, `~/cc-preload-bisect`, the `bash:3.2` image, agent worktrees)
  was removed on 2026-12-15.
- Acceptance criteria: the release approval decision recorded here; the
  local cleanup done or each item kept with a reason (done).
- Next action: none.
## CLX-2026-12-14-07: Claudex 1.7.0 release closeout

- Status: done. Open follow ups are CLX-2026-12-14-08 and
  CLX-2026-12-14-09. 2026-12-14 local time (the merge, tag and deploys ran
  late on 2026-12-14 and early 2026-12-15 UTC), Claude Code session for the
  repository owner, under the owner's full release grant.
- Claudex: PR #39 squash merged as `d0ada93` after all required checks
  passed on `0dad177`; main CI passed on `d0ada93`. Annotated tag `v1.7.0`
  on `d0ada93`; the release workflow passed its full gate and published
  `claudex-1.7.0.tar.gz` (sha256
  `06b7e96c49f96cb00ed8c45db3b108544eb25e2bf622ce58fab2547323bd9ee9`) and
  `claudex-1.7.0-windows.zip` (sha256
  `f077a1fe7c895caf274c178014e2bdf101d4ed99240f0d533705f6ccc056c06f`), both
  verified against `SHA256SUMS` and the GitHub digests after an independent
  download.
- Real upgrade: a published v1.6.4 install in a throwaway WSL home ran
  `claudex self-update --apply` and reached 1.7.0 (Claude Code and Codex were
  stand ins there). The 1.7.0 updater always downloads from `BeamoTech/Claudex`
  and accepts the legacy `BeamoINT` receipt spelling only as a trust value.
- Packages: the Homebrew tap (`67f0b1a`) and Scoop bucket (`c5cf4eb`) point
  at 1.7.0 with the exact hashes; their manual verify workflows passed
  (Homebrew on macOS 15; Scoop on Windows including the upgrade from 1.6.4).
- Website: PR #2 (`01e9fd4`) and PR #3 (`1f978d1`) merged with
  recorded independent reviews. The first deploy came from a Windows CRLF
  checkout and broke `curl | bash` for a few minutes; it was redeployed from
  an LF tree (version `83ba4cf2`). Production checks: no CR bytes, one hop
  `www` and `http` redirects, HSTS, `noindex` on installers, and the live
  `install.sh` installs 1.7.0. `npm run deploy` now refuses CRLF assets.

## CLX-2026-12-14-03: public release with owner approval

- Status: done. Shipped in Claudex 1.7.0 (squash merge `d0ada93`, PR #39);
  see CLX-2026-12-14-07. The "Then" and "Next" lines below are superseded.
  Original: in progress. 2026-12-14, Claude Code session. The owner granted
  full permission to decide, push, release and deploy, and named `jallieson`
  as the account (CODEOWNERS, MAINTAINERS and LICENSE updated in `322085a`).
- Running in parallel worktrees from `322085a`: `t3/auto-update-hardening`,
  `t3/installer-hardening`, `t3/improvement-sweep`. Merge each, then run both
  full suites.
- Then: push, PR to `main`, required checks and Greptile, merge, bump to
  1.7.0, tag, release workflow, update the tap and bucket (local commits
  `aba1af6` and `e786e16` repoint them to BeamoTech), run their manual
  verification workflows, verify installers, test a real update from 1.6.4
  in a throwaway WSL home, merge and deploy the website (needs a Cloudflare
  login; wrangler is not authenticated on this machine).
- PR #39 open. macOS CI failed `relaxed-auth-validation` and
  `same-workspace-member-switch`. Diagnostics showed the test helper's JWT
  claims were brace expanded under the macOS `/bin/bash` 3.2; the helper now
  builds the claims with jq. Production code was not affected.
  Later CI fixes, all test only: `698128b` canonicalizes the release upgrade
  temp directory (macOS TMPDIR trailing slash plus BSD mktemp kept `//`;
  reproduced in WSL with a BSD style mktemp wrapper) and reads detached worker
  attempt files on Windows through a shared handle; `cbaab6b` makes the install
  lock race case exec the background installers so `$!` is the installer PID
  (Ubuntu 24.04 bash named a wrapper subshell). Full Unix suite passed in WSL
  with BSD style mktemp and `TMPDIR=/tmp/slashtmp/`.
  Greptile did not review PR #39 or website PR #2 (org installation active,
  not suspended; every org app installation shows an update on 2026-12-12;
  cause unknown). One `@greptileai review` request on #39 got no response in
  25 minutes. Fallback: an independent code review (Claude Code `/code-review`
  at high effort) of `main...cbaab6b` found 7 issues. Fixed with regressions:
  unknown identity keys never cleared account state (both helpers); a failed
  lock release turned a completed Unix sync into exit 1; install.ps1 ignored
  `export` managed lines; update notices reused unrelated check errors
  and announced older failed releases (both platforms); Fableplan repeated
  retired model notices (both platforms); Windows kept an unquoted inline
  `# comment` in env values (a parity gap that predates this branch).
  Disputed: the preload continuation check stays conservative (never
  rewrites possible prompt text).
  The optional labeler workflow has a startup failure on this PR (unchanged
  file that succeeded in October); cause unknown so far.
- Independent review rounds 2 to 8 (same `/code-review` high, one per pushed
  delta through `97c2430` plus the working tree) found further issues, all
  fixed with regressions on both platforms: update failure reasons kept
  separately from check errors and kept until the release installs; already
  shown notice keys fall through to the next notice; the shown notice list is
  bounded without dropping the active failure; only newer releases are
  announced; Windows env values that start with a quote are written quoted;
  a legacy quote prefixed proxy token is migrated; any other unterminated
  quote stops the Windows install before any dependency step (as `source`
  stops the Unix installer), so self update keeps the working release; a
  Codex login without any account ID now fails clearly (both helpers).
  Disputed: Windows unquoted values keep ` #` (documented OS limitation for
  paths earlier installers wrote); trimming the active failed key needs 20
  newer failures, which cannot happen while it stays the failed release; the
  Windows watcher fingerprint check matches Unix because the only successful
  sync return sets a fingerprint on both.
- Round 9 (`97c2430...48da286`): both helpers now accept only a non empty
  string account claim, with tests for an empty and a non string claim;
  changelog wording corrected. Its migration finding was first fixed in
  `9ec9331` for every managed key; round 10 (`48da286...9ec9331`) showed that
  misread valid commented lines and hid path typos, so the final fix parses
  every other line first, as the launcher and `source` in the Unix installer
  do. A plain uppercase `CLAUDEX_PROXY_TOKEN=` line that starts with a quote
  but does not end with it keeps its literal value: installers before 1.7.0
  could write that shape (1.7.0 never does) and the v1.6.4 launcher read it
  literally (`claudex.ps1:917` strips only a matching pair), so the proxy and
  any custom proxy config already use that literal key and nothing changes
  on upgrade. Rounds 11 to 14 tried reading a clean legacy token the new way
  with warnings or custom config inspection; each variant broke some custom
  config or hid the change in background self updates, so the literal rule
  stands. URLs and absolute Windows paths cannot start with a quote, so a
  broken quote there stops the install. Accepted limitation, documented in
  `docs/configuration.md`: a token line typed by hand on 1.7.0 in that shape
  (`CLAUDEX_PROXY_TOKEN="abc" # note`) is kept literally at the next Windows
  reinstall, while the Unix installer reads `abc`.
  Local Windows runs under heavy machine load (other projects' test runs)
  timed out the publication ABA creator wait (20 s) twice; with 60 s it
  passed and logged 13 s and 8 s after release, so it was startup and retry
  time, not a hang. Startup bound waits now allow 60 s and print the child
  output on timeout; assertions unchanged.
  Disputed: a missing account keeps the exit 14 message because a fresh
  `claudex --login` is the repair; PowerShell 7 date conversion of a claim is
  moot because account IDs are UUIDs.
- State on 2026-12-14: all review fixes through round 15 are pushed; head
  `7822cfb` on `fix/gpt6-models-and-production-audit`. Hosted CI passed all
  required checks on `cbaab6b`, `7f3f71f`, `cb9ed5e`, `ca86ba6`, `17ca590`,
  `97c2430` and `9ec9331`; later heads are pending. Local evidence: the full
  Windows suite passed on every pushed round (`48da286`, `9ec9331`, `a51cb31`,
  `b052f3c`, `2de02bd`, `2facb70`, `7822cfb`); the full Unix suite in WSL
  passed on `48da286` and `9ec9331` (later rounds changed only Windows files
  and Markdown). Next: record the review on PR #39, merge after required
  checks pass on the final head, then release 1.7.0.
- WinGet: declined by policy for scripted apps (`microsoft/winget-pkgs`
  PR 403006); docs updated. The BeamoINT name cannot be registered through
  the API.

## CLX-2026-12-14-04: automatic update hardening (child branch)

- Status: done. Shipped in Claudex 1.7.0 (squash merge `d0ada93`, PR #39);
  see CLX-2026-12-14-07. The "Next action" line is superseded; the "Not
  fixed" items moved to CLX-2026-12-14-08.
  Original: source work complete and committed locally; waiting for the parent
  to review and merge. Nothing is pushed, tagged or opened as a PR.
- Date/author: 2026-12-14, Claude Code implementation subagent for the
  repository owner
- Repo/branch: BeamoTech/Claudex, `t3/auto-update-hardening` from `322085a`
  (local only), worktree under `~/.t3/worktrees/Claudex`
- Fixed, each with a regression that failed before the fix:
  - Windows installs of 1.6.4 and earlier rolled back every update, because
    their updater rejects a receipt that does not name `BeamoINT/Claudex`.
  - Notify mode never notified, and background results were never reported.
  - Unix: a busy lock exited 0 silently; the failure backoff never fired; the
    check before an apply reset the backoff; brew, scoop, package setup and
    tar failures exited without recording state.
  - Unix: rollback rewrote files in place, which corrupts running sessions.
  - Both: a WinGet receipt ran winget with an ID nobody controls; there was no
    fallback when the GitHub API rate limit was reached; status showed raw
    epoch times. Windows: an older stable release was recorded as an error.
- Regressions: `tests/self-update-hardening-regressions.sh`,
  `tests/self-update-hardening.test.ps1`, and the end to end
  `tests/self-update-release-upgrade.sh` and `.test.ps1`. The end to end
  suites also pass with `CLAUDEX_TEST_OLD_RELEASE_ROOT` set to a
  `git archive v1.6.4` extract.
- Evidence on `8aaad7e`: full `./test.sh` passed in WSL Ubuntu from a Linux
  side clone (763 s); full `./test.ps1` passed under Windows PowerShell 5.1
  from a normal clone (664 s); `npm test`, `check-docs`, `bash -n` and
  `git diff --check` passed. Hosted CI was not run.
- Not fixed, reported to the parent:
  - Unix has no `GITHUB_TOKEN` support; the redirect fallback covers the rate
    limit.
  - Unix manager and installer commands have no timeout (macOS lacks
    `timeout`).
  - Switching from notify to on waits for the next interval.
  - The failure backoff starts at 5 minutes on Unix and 1 hour on Windows.
  - Already published updaters still reach the BeamoINT URLs through GitHub's
    rename redirect; registering the name defensively is the owner decision
    now tracked under CLX-2026-12-14-08.
- Next action: the parent reviews and merges `t3/auto-update-hardening`.

## CLX-2026-12-14-05: improvement sweep (parity, test hygiene, user review)

- Status: done. Shipped in Claudex 1.7.0 (squash merge `d0ada93`, PR #39);
  see CLX-2026-12-14-07. The "Next action" line is superseded. Of the "Not
  fixed" items, the long folder name hash and the env export gap moved to
  CLX-2026-12-14-08; the inline `#` limit is documented and the installer
  quoting is settled (see below).
  Original: done locally; not pushed, no PR (the parent task forbids both).
- Date/author: 2026-12-14, Claude Code implementation subagent for the
  repository owner.
- Repo/branch: BeamoTech/Claudex, `t3/improvement-sweep` from `322085a`
  (local only), T3 worktree under `~/.t3/worktrees/Claudex`. Commits:
  `432939e` (lock barrier), `a853b8b` (launcher parity, messages, test
  hygiene), `fe780ba` (Fableplan temp isolation), then this record.
  `self-update*`, `install.*` and `bootstrap.*` were left to other agents.
- Fixed, each with a regression:
  - PowerShell classifies Claude arguments with a port of the Unix grammar:
    case sensitive names, variadic options, unknown options pass through
    and stop inspection. `tests/argv-classification-parity.test.cjs` runs
    50 shared cases through both classifiers (wired into `npm test`,
    `test.sh` and `test.ps1`), plus end to end cases in both suites.
  - Shortcuts, model names, fallbacks and config values are case sensitive
    on Windows as on Unix.
  - Windows env reader accepts `export`, comments after quoted values and a
    leading `~`, and names the line of an unterminated quote.
  - Leader guard text is identical on both platforms
    (`tests/fixtures/leader-guard.txt`).
  - Release barriers are never restored by contenders while the owner lives
    (usage and credential locks, both platforms); the stalled release
    regression failed before the fix.
  - Unadvertised model, missing proxy, missing jq and missing CLI messages
    are actionable and identical across platforms.
  - Unix resume footer finds sessions for non ASCII project paths.
  - `ModuleAnalysisCache` in the checkout: written by the
    `windows-lock-forced-publication-failure-test` launcher child (about 14
    seconds under a fake USERPROFILE without `AppData\Local`). Fixed in the
    harness; the new end of suite assertion failed on a run without the
    fix and passed with it.
- Verification on `fe780ba` (local only, no hosted CI): full `test.ps1`
  under Windows PowerShell 5.1 in a fresh clone passed with no
  `Microsoft` folder left behind; full `./test.sh` in WSL Ubuntu from a
  Linux side clone passed, including the parity test with both Bash and
  pwsh; `npm test`, `node scripts/check-docs.mjs`, `bash -n` and
  `git diff --check` passed. An earlier Windows run failed only because a
  concurrent suite from another session shared the temporary directory;
  `fe780ba` isolates that check.
- Not fixed (documented or out of scope): Claude Code hashes project folder
  names longer than 200 characters, which neither launcher's resume footer
  handles; Windows keeps an unquoted inline `#` literal (documented in
  `docs/configuration.md`); the Windows env reader exports non CLAUDEX
  names while Unix only sources them; installer quoting of values that
  contain ` #` belongs to the installer owner (settled in 1.7.0:
  `ConvertTo-ClaudexEnvLine` in `install.ps1` quotes any value that would
  not read back unchanged).
- Next action: owner review of the branch, then push and PR through the
  normal gated flow.

## CLX-2026-12-14-06: installer hardening (child branch)

- Status: done. Shipped in Claudex 1.7.0 (squash merge `d0ada93`, PR #39);
  see CLX-2026-12-14-07. The "Remaining acceptance criteria", "Next action"
  and "Not run" lines are superseded (hosted CI passed on PR #39).
  Original: complete locally; awaiting parent review and merge
- Date/author: 2026-12-14, Claude Code implementation subagent for the
  repository owner
- Repo/branch: BeamoTech/Claudex, `t3/installer-hardening` from `322085a`
  (local only, not pushed), T3 worktree under `~/.t3/worktrees/Claudex`
- Scope: the deferred installer items from CLX-2026-12-14-01 in
  `install.sh` and `install.ps1`: bounded backups, exact install lock
  reclaim, rename based Unix rollback, pinned Node.js 22.24.0 fallback,
  Claude Code installer HTTPS and failure messages, bootstrap rejection
  tests. `self-update*` untouched. Claude Code and Codex CLI stay unpinned
  by decision (see `docs/installation.md`, dependency versions); no Codex
  version floor because no managed model request depends on the Codex CLI.
- Regressions: `tests/installer-hardening-regressions.sh`,
  `tests/installer-hardening.ps1`, `tests/bootstrap-regressions.sh`, and
  new cases in `tests/bootstrap-windows.test.ps1`. Each installer case
  failed against `322085a` (with only the test pause hooks added) before the
  fix; the bootstrap cases are new coverage and passed on existing code.
- Also fixed: the stray `Microsoft/Windows/PowerShell/ModuleAnalysisCache`
  from `test.ps1` (open under CLX-2026-12-14-01). Cause: with USERPROFILE
  overridden, Windows PowerShell 5.1 resolves the local application data
  folder to an empty path; the suites now set `PSModuleAnalysisCachePath`.
- Verified locally: full `./test.ps1` (Windows PowerShell 5.1, normal clone)
  and full `./test.sh` (WSL Ubuntu clone) pass; focused suites, `npm test`,
  docs lint, `bash -n` and `git diff --check` pass.
- Remaining acceptance criteria: parent reviews and merges.
- Next action: parent reviews and merges `t3/installer-hardening`.
- Found and fixed during verification: pointing `PSModuleAnalysisCachePath`
  at an empty path (first ModuleAnalysisCache fix) added about two seconds to
  every child Windows PowerShell 5.1 shell, past the 2 second release grace of
  `usage-refresh-lock-release-race`, which then failed in 4 of 4 full runs
  while `322085a` passed. The suites now seed a private copy of the existing
  cache and otherwise keep the default.
- Not run: hosted CI matrix, including macOS (BSD `ln`, `stat`, `mv`) and
  ARM64 paths of the new lock and Node pin; it runs on the PR.

## CLX-2026-12-14-02: helper script audit fixes (child branch)

- Status: done. Shipped in Claudex 1.7.0 (squash merge `d0ada93`, PR #39).
  The "Remaining acceptance criteria" and "Next action" lines are
  superseded. The `ModuleAnalysisCache` item was fixed in CLX-2026-12-14-05
  and CLX-2026-12-14-06 and shipped in 1.7.0.
  Earlier: merged locally into `fix/gpt6-models-and-production-audit` as
  `5a0304c`; follow ups below are fixed there
- Date/author: 2026-12-14, Claude Code implementation subagent for the
  repository owner
- Repo/branch: BeamoTech/Claudex, `t3/fix-helper-script-bugs` from `c474897`
  (local only, not pushed), worktree under `~/.t3/worktrees/Claudex`
- Scope: the 12 verified audit findings in `codex-session*`, `usage-limit*`
  and `statusline*`; launchers, installers, preload, skill bridge, model IDs
  and the proxy pin are owned by another agent and were not changed.
- Regressions: `tests/helper-audit-regressions.sh` (WSL),
  `tests/helper-audit-regressions.ps1` (Windows PowerShell 5.1, also checks
  pwsh 7) and `tests/powershell-encoding.test.cjs`; each case failed against
  `c474897` before the fix.
- Evidence: on `13b8d84`, full `./test.sh` passed in WSL from a Linux side
  clone (631 s) and full `./test.ps1` passed under Windows PowerShell 5.1 from
  a normal clone. Inside a T3 worktree `./test.ps1` fails the relative root
  installer check because `.git` is a file there, so `install.ps1` records
  `archive` instead of `git`; this is an environment limit, not a regression.
- Remaining acceptance criteria: parent reviews and merges the branch.
- Next action: parent reviews and merges `t3/fix-helper-script-bugs`.
- Not fixed, reported to the parent: the usage refresh lock has the same
  release restoration race on both platforms (bounded by the short lived
  refresher); Unix drops an app server window without a duration while
  Windows rejects the whole refresh; a full `./test.ps1` run leaves an
  untracked `Microsoft/Windows/PowerShell/ModuleAnalysisCache` in the
  repository root (source step not yet identified).
- Follow ups, done by the parent on the audit branch: `4f13074` drops an app
  server window without a duration on Windows as on Unix; the next commit
  gives the usage refresh lock the same release barrier as the credential
  lock on both platforms. Each has a regression in both helper audit suites
  that failed before the fix. The `ModuleAnalysisCache` item was later fixed
  in CLX-2026-12-14-05 and CLX-2026-12-14-06.

## CLX-2026-12-14-01: production audit, GPT-6 model migration, bug sweep

- Status: done. Shipped in Claudex 1.7.0 (squash merge `d0ada93`, PR #39);
  see CLX-2026-12-14-07. Every "Next action" in this entry and its
  checkpoints is superseded. Owner decisions and deferred items that did not
  ship moved to CLX-2026-12-14-08; the installer items shipped through
  CLX-2026-12-14-06, the `ModuleAnalysisCache` fix through CLX-2026-12-14-05
  and 06, the UW-3 parity items through CLX-2026-12-14-05, and the
  CODEOWNERS, MAINTAINERS and LICENSE updates in `322085a`.
- Date/author: 2026-12-14, Claude Code session for the repository owner
- Repo/branch: BeamoTech/Claudex, `fix/gpt6-models-and-production-audit`
  from `main` at `ce4099c` (local only, not pushed)
- Request: audit Claudex against the latest upstream versions, fix every bug
  found, and update claudex.work with current model graphics (GPT-6.3 Astra).
- Findings so far:
  - Managed models are hardwired to GPT-5.6 Sol/Terra/Luna, which the Codex
    catalog now marks legacy. CLIProxyAPI v8.1.27 hides `gpt-5.6-sol` and
    `gpt-5.6-terra`; the pin is still 7.2.80. `gpt-6.3-astra` shipped
    2026-12-11. Correction (2026-12-15): only Codex's bundled catalog sets
    0.177.0 as a minimum; the server catalog lists Astra for 0.172.0, and
    managed sessions reach it through CLIProxyAPI, so no Codex floor.
  - Windows: `Protect-PrivatePath` (`Set-Acl`) fails with
    `SeSecurityPrivilege` for non elevated users whenever the target already
    has a protected DACL, which Claudex itself creates. Reproduced on Windows
    10.0.26300 under PowerShell 5.1 and 7.7; direct `SetNamedSecurityInfoW`
    succeeds.
- Remaining acceptance criteria: migrate models and proxy pin on both
  platforms with tests; fix verified audit findings with regression tests;
  full `test.sh` (WSL) and `test.ps1` (Windows PowerShell 5.1) pass; website
  updated with tests passing; PR opened only with owner approval.
- Next action: see the latest checkpoint below.

### Checkpoint 2026-12-14 (final local state)

- Status: source work complete and verified locally; waiting on owner
  approval for push, PR, release and website deploy. Nothing is pushed.
- Head `df04183` (25 commits over `main`). All three child branches are
  merged; the helper audit follow ups are fixed with regressions.
- Passing on `df04183`: full `test.ps1` (Windows PowerShell 5.1), full
  `./test.sh` (WSL Ubuntu), `npm test`, `check-docs`, `bash -n` on every
  shell entry point, `git diff --check` against `main`.
- Not run: hosted CI matrix (macOS, Ubuntu, Windows, Node 18, legacy Linux,
  package artifacts). It runs automatically on the PR; do not trigger it
  manually.
- Next actions, each needing owner approval:
  1. Push the branch and open a PR to `main`; follow the Greptile rules.
  2. After merge, release: bump `package.json`, turn Unreleased into the new
     SemVer in the CHANGELOG, tag, publish the GitHub Release, update
     Homebrew and Scoop with exact asset hashes.
  3. Then deploy the website branch `feat/gpt6-model-lineup` (`845ac73`).
- Owner decisions still open: CODEOWNERS and MAINTAINERS still name the
  retired BeamoINT owner; LICENSE holder name; WinGet ID `BeamoINT.Claudex`;
  registering the free BeamoINT name defensively (its old repository URL
  redirects, which is a repository takeover risk); a release approval gate.
- Deferred engineering items: the stray `ModuleAnalysisCache` from
  `test.ps1` (USERPROFILE points at a fake home, so the local app data
  folder resolves empty; not reproduced in isolation); UW-3 parity items;
  installer items (unbounded backups, install lock stale reclaim race, `cp -p`
  rollback while a binary runs, Node checksums fetched from the same moving
  location, unpinned Claude installer and Codex npm package, untested in
  repository bootstraps).

### Checkpoint 2026-12-14 (evening)

- Local head `6dbc00b` on `fix/gpt6-models-and-production-audit`; not pushed.
  Everything in the afternoon checkpoint is committed, plus the merged skill
  bridge and preload branch, the merged launcher audit branch, the
  `/model astraplan` alias, the PATH registry fix, linked worktree install
  detection and the updater percent quoting fix.
- Passing on `6dbc00b`: full `test.ps1` under Windows PowerShell 5.1, full
  `./test.sh` in WSL Ubuntu, `npm test` on Windows, `bash -n` on all shell
  entry points, `check-docs`.
- Pending: merge the helper audit child (`t3/fix-helper-script-bugs`) and
  rerun both full suites.
- Website: branch `feat/gpt6-model-lineup`, commit `845ac73`, local only.
  Deploy only after a Claudex release ships, with owner approval.
- Release steps (owner approval): bump `package.json` and the CHANGELOG, tag,
  publish the GitHub Release, update Homebrew and Scoop with exact hashes.

### Checkpoint 2026-12-14 (afternoon)

- Committed locally: `1e235cc` Windows private ACL repair for non elevated
  users (regression `tests/windows-private-acl.test.ps1`).
- Uncommitted in the working tree, being verified:
  - GPT-6 migration on both platforms: Astra default, Sol, Terra, Luna,
    Astraplan (`--solplan` alias); retired GPT-5.6 config migrates with a
    notice; explicit retired `--model` exits 2; context 272k/200k.
  - CLIProxyAPI pin 8.1.27. All six assets were downloaded and hashed
    independently, and the hashes match the GitHub digests. The v8 config keys
    and the `-version` format were checked.
  - Archive self update now refreshes a stale managed proxy on both
    platforms, with regressions that fail without the fix.
  - Canonical repository: BeamoINT to BeamoTech in code, receipts, docs and
    links. Legacy receipts are still accepted, and Homebrew upgrades are tap
    aware.
- Verification so far:
  - Passing: `check-docs`, installer and self update regressions (WSL).
  - Windows `test.ps1` run 1 found a real PS scope bug in the model migration,
    which is now fixed.
  - Windows run 2 failed on a 20s lock contender timeout, likely load
    (concurrent WSL suite). Rerun pending.
  - The full WSL `test.sh` result is pending.
- Child branches to merge:
  - `t3/fix-skill-bridge-preload-bugs` (head `b0b1898`, 10 fixes). Needs
    `node tests/skill-security.test.cjs` and `node tests/skill-bridge.test.cjs`
    on Linux or macOS for the file symlink and case sensitive cases. Done:
    the full WSL suite and hosted macOS and Ubuntu CI on `d0ada93` run both.
  - Launcher fixes child still running.
- Still to do:
  - Add the `/model astraplan` preload alias after the merge.
  - Helper audit fixes (`codex-session`, `usage-limit`, status line).
  - Website model graphics.
  - Cleanup of `refs/claudex-wip/*`, the scratch worktree and the WSL clones.
    The refs are gone; the remaining worktrees and clones are tracked in
    CLX-2026-12-14-08.
- Owner decisions to report (not changed):
  - CODEOWNERS and MAINTAINERS still name `@BeamoINT`, which no longer
    exists.
  - LICENSE holder name.
  - WinGet ID `BeamoINT.Claudex`.
  - Register the BeamoINT name defensively.
  - Release workflow approval gate.
- A proxy started before an update keeps serving until it stops, because
  stopping it would break live sessions. Document this or add a restart
  command later.

## UW-1: Windows forced publication failure contender timeout (resolved)

- Date and author: 2026-12-14, Claude implementation agent.
- Location: the launcher audit branch, worktree
  `.t3/worktrees/Claudex/t3-ec83fa3f-1bf9c03891b6592b`, file `test.ps1`
  (assertion "Windows forced publication failure contender exits").
- State: fails locally under Windows PowerShell 5.1 on unmodified base
  `1e235cc` too, so it predates the launcher audit fixes. All earlier
  assertions, including the new audit regressions, pass.
- Evidence: the contender child writes nothing to stdout or stderr, has only a
  `conhost.exe` child, and leaves `.lock-generation.*.tmp` and
  `.lock-owner.*.tmp` files in the run directory after 20 seconds.
- Remaining acceptance criteria: root cause found, regression kept, and the
  full `test.ps1` suite exits 0 on Windows.
- Next action: trace the lock publication failure path in `claudex.ps1`
  (`Acquire-OwnedLock` and generation publication) with the forced failure
  hook and find where the contender waits.
- Unknown: whether hosted Windows CI also fails there; not run (no push).

## UW-2: launcher audit branch (merged locally into the audit branch)

- Status: done. Shipped in Claudex 1.7.0 (`d0ada93`); the state and next
  action lines below are superseded.
- Date and author: 2026-12-14, Claude implementation agent.
- State: commits exist only locally on the launcher audit branch. No push
  and no PR were requested.
- Next action: the parent task owner reviews, merges with the parallel model
  work, and decides on push and PR.

## UW-3: audit follow ups outside the launcher fix scope (resolved)

- Status: done. Both items below are resolved and shipped in 1.7.0.

- Date and author: 2026-12-14, Claude implementation agent.
- `self-update.ps1` builds `cmd.exe` arguments with `%` doubled, which cmd
  does not collapse; the launcher now uses `%%cd:~,%`. Done in `69e1fd0`:
  `ConvertTo-CmdArgument` in `self-update.ps1` now matches the launcher, and a
  manual `.cmd` round trip kept `100% done` and `%PATH%` literal.
- Bash and PowerShell parity differences (case insensitive flag matching in
  PowerShell, multi value option parsing, the private env file readers, and
  leader guard prompt wording): resolved on `t3/improvement-sweep`, see
  CLX-2026-12-14-05.

### UW-1 resolution, 2026-12-14

- Root cause: not a hang. With every publication forced to fail, the launcher
  spends 100 attempts on each of two state locks, which measured 18.9 seconds
  on this Windows 11 host against a 20 second wait. Commit `28ce008` raises
  that wait to 60 seconds; the assertion still catches a real hang.
- Also found: a stray `Microsoft/Windows/PowerShell/ModuleAnalysisCache` file
  appears in the checkout root during `test.ps1`, which means some test child
  starts PowerShell without `LOCALAPPDATA`. It is harmless test noise.
  Resolved in CLX-2026-12-14-05: the writer is the long running
  `windows-lock-forced-publication-failure-test` launcher child.
