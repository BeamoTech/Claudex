# Unfinished work

Each item records its status, remaining acceptance criteria, next action and
location. Update items in place; append new items rather than overwriting.

## UW-1: Windows forced publication failure contender hangs (open)

- Date and author: 2026-12-14, Claude implementation agent.
- Location: branch `t3/fix-launcher-audit-bugs`, worktree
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

## UW-2: launcher audit branch not pushed (pending approval)

- Date and author: 2026-12-14, Claude implementation agent.
- State: commits exist only locally on `t3/fix-launcher-audit-bugs`. No push
  and no PR were requested.
- Next action: the parent task owner reviews, merges with the parallel model
  work, and decides on push and PR.

## UW-3: audit follow ups outside the launcher fix scope (deferred)

- Date and author: 2026-12-14, Claude implementation agent.
- `self-update.ps1` builds `cmd.exe` arguments with `%` doubled, which cmd
  does not collapse; the launcher now uses `%%cd:~,%`. Self update was out of
  scope for the audit task.
- Bash and PowerShell parity differences reported but not changed: case
  insensitive flag matching in PowerShell, multi value option parsing, the
  private env file readers, and leader guard prompt wording.
- Next action: open a separate task per item with regression tests on both
  platforms.
