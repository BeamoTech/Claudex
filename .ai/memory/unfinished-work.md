# Unfinished work

Canonical backlog for incomplete Claudex work. Newest items first. Verify each
claim against current source before acting on it.

## CLX-2026-12-14-02: helper script audit fixes (child branch)

- Status: in progress (fixes committed and verified locally; awaiting parent merge)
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

## CLX-2026-12-14-01: production audit, GPT-6 model migration, bug sweep

- Status: in progress
- Date/author: 2026-12-14, Claude Code session for the repository owner
- Repo/branch: BeamoTech/Claudex, `fix/gpt6-models-and-production-audit`
  from `main` at `ce4099c` (local only, not pushed)
- Request: audit Claudex against the latest upstream versions, fix every bug
  found, and update claudex.work with current model graphics (GPT-6.3 Astra).
- Findings so far:
  - Managed models are hardwired to GPT-5.6 Sol/Terra/Luna, which the Codex
    catalog now marks legacy. CLIProxyAPI v8.1.27 hides `gpt-5.6-sol` and
    `gpt-5.6-terra`; the pin is still 7.2.80. `gpt-6.3-astra` shipped
    2026-12-11 and needs Codex CLI 0.177.0 or newer.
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
    on Linux or macOS for the file symlink and case sensitive cases.
  - Launcher fixes child still running.
- Still to do:
  - Add the `/model astraplan` preload alias after the merge.
  - Helper audit fixes (`codex-session`, `usage-limit`, status line).
  - Website model graphics.
  - Cleanup of `refs/claudex-wip/*`, the scratch worktree and the WSL clones.
- Owner decisions to report (not changed):
  - CODEOWNERS and MAINTAINERS still name `@BeamoINT`, which no longer
    exists.
  - LICENSE holder name.
  - WinGet ID `BeamoINT.Claudex`.
  - Register the BeamoINT name defensively.
  - Release workflow approval gate.
- A proxy started before an update keeps serving until it stops, because stopping it
  would break live sessions. Document this or add a restart command later.
