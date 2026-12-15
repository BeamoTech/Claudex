#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

bash "$root/tests/background-watcher-regressions.sh"
bash "$root/tests/codex-session-lock-regressions.sh"
bash "$root/tests/helper-audit-regressions.sh"
bash "$root/tests/self-update-hardening-regressions.sh"
bash "$root/tests/self-update-release-upgrade.sh"
node "$root/tests/codex-session-lock-powershell.test.cjs"
node "$root/tests/usage-lock-parity.test.cjs"
node "$root/tests/powershell-encoding.test.cjs"
node "$root/tests/background-watcher-powershell.test.cjs"
node "$root/tests/windows-installer-private-state.test.cjs"
node "$root/tests/windows-private-environment.test.cjs"
node "$root/tests/argv-classification-parity.test.cjs"
node "$root/tests/plan-label-parity.test.cjs"
bash "$root/tests/test-driver-regressions.sh"

exec "$root/test.zsh" "$@"
