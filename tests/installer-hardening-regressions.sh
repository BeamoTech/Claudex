#!/usr/bin/env bash
# Unix installer hardening regressions: bounded backup retention, exact stale
# install lock reclaim, rollback onto a running binary, the pinned managed Node
# download, and clear Claude Code installer failures. Every case runs even when
# an earlier one fails, so one run reports all regressions.
set -uo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/claudex-installer-hardening.XXXXXX")"
temporary=$(CDPATH= cd -- "$temporary" && pwd -P)
readonly temporary
background_pids=()
cleanup() {
  local pid
  for pid in "${background_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${background_pids[@]}"; do wait "$pid" 2>/dev/null || true; done
  rm -rf "$temporary"
}
trap cleanup EXIT

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail_case() { printf 'FAIL %s: %s\n' "$1" "$2" >&2; failures=$(( failures + 1 )); }
wait_for_path() {
  local path="$1" attempts="${2:-1000}"
  while (( attempts-- > 0 )); do [[ -e "$path" ]] && return 0; sleep 0.02; done
  [[ -e "$path" ]]
}

readonly fake_bin="$temporary/bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/codex" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$fake_bin/claude" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$fake_bin/codex" "$fake_bin/claude"
pinned_proxy_version=$(sed -n 's/^readonly proxy_version="\(.*\)"$/\1/p' "$root/install.sh")

# new_home NAME creates an isolated home with a current managed proxy fixture
# and prints the config directory.
new_home() {
  local home="$temporary/$1"
  mkdir -p "$home/.config/claudex/bin" "$home/.local/bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    "[[ \"\${1:-}\" == -version ]] && { printf '%s\\n' 'Version: $pinned_proxy_version'; exit 0; }" 'exit 0' \
    > "$home/.config/claudex/bin/cliproxyapi"
  chmod +x "$home/.config/claudex/bin/cliproxyapi"
  printf '%s\n' "$home/.config/claudex"
}

run_installer() {
  local home="$1"; shift
  env HOME="$home" PATH="$fake_bin:$PATH" CLAUDEX_SKIP_DEPENDENCY_INSTALL=1 CLAUDEX_SKIP_SERVICE_START=1 \
    CLAUDEX_PROXY_TOKEN=hardening-token "$@" "$root/install.sh"
}

# start_installer runs like run_installer but replaces the calling (background)
# subshell, so "$!" is the installer's own PID. Without exec, bash versions
# differ in whether a backgrounded function forks again before running env.
start_installer() {
  local home="$1"; shift
  exec env HOME="$home" PATH="$fake_bin:$PATH" CLAUDEX_SKIP_DEPENDENCY_INSTALL=1 CLAUDEX_SKIP_SERVICE_START=1 \
    CLAUDEX_PROXY_TOKEN=hardening-token "$@" "$root/install.sh"
}

# 1. Successful reinstalls keep a bounded number of backup generations. The
# backup of the current transaction is never removed, and entries that do not
# carry the installer's own generation name are left alone.
backup_case() {
  local name='install backups are pruned to the newest five generations'
  local config home="$temporary/backups" backups output current kept day
  config=$(new_home backups)
  run_installer "$home" >/dev/null 2>&1 || { fail_case "$name" 'initial install failed'; return; }
  backups="$config/backups"
  mkdir -p "$backups" "$temporary/backup-symlink-target"
  for day in 01 02 03 04 05 06 07; do mkdir -p "$backups/install-202001$day-000000-1/backup"; done
  mkdir -p "$backups/notes"
  : > "$backups/install-manual"
  ln -s "$temporary/backup-symlink-target" "$backups/install-20200100-000000-9"
  # The initial install backed up the seeded proxy, so it wrote one generation.
  # With the seven seeded ones and this reinstall's own, the newest five are
  # this reinstall's, the initial install's, and the seeded 05 to 07.
  output=$(run_installer "$home" 2>&1) || { fail_case "$name" "reinstall failed: $output"; return; }
  current=$(printf '%s\n' "$output" | sed -n 's/^Backed up the previous managed files to //p')
  kept=$(find "$backups" -mindepth 1 -maxdepth 1 -type d -name 'install-*' | wc -l | tr -d ' ')
  if [[ -z "$current" || ! -d "$current" ]]; then fail_case "$name" "current backup missing: $current"
  elif [[ "$kept" != 5 ]]; then fail_case "$name" "expected 5 generations, found $kept"
  elif [[ -e "$backups/install-20200101-000000-1" || -e "$backups/install-20200104-000000-1" ]]; then
    fail_case "$name" 'oldest generations were kept'
  elif [[ ! -d "$backups/install-20200105-000000-1" || ! -d "$backups/install-20200107-000000-1" ]]; then
    fail_case "$name" 'a recent generation was removed'
  elif [[ ! -d "$backups/notes" || ! -f "$backups/install-manual" || ! -L "$backups/install-20200100-000000-9" || ! -d "$temporary/backup-symlink-target" ]]; then
    fail_case "$name" 'an entry the installer does not own was removed'
  else pass "$name"; fi
}

# 2. Two installers can both judge the same dead lock stale. The slower one
# must not remove the lock the faster one acquired in between.
lock_race_case() {
  local mode="$1" name="stale install lock reclaim cannot remove a newer live lock ($1 form)"
  local config home="$temporary/lock-race-$1" lock signals="$temporary/lock-race-$1-signals" a_pid b_pid owner_pid="" a_status b_status leftovers
  local directory_form=0 failures_before=$failures
  [[ "$mode" != directory ]] || directory_form=1
  config=$(new_home "lock-race-$mode")
  run_installer "$home" >/dev/null 2>&1 || { fail_case "$name" 'initial install failed'; return; }
  mkdir -p "$signals"
  lock="$config/run/install.lock"
  mkdir -p "$lock"
  printf '%s\n' '99999999 abandoned-installer' > "$lock/owner"
  touch -t 200001010000 "$lock"
  start_installer "$home" CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_INSTALL_LOCK_DIRECTORY="$directory_form" \
    CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_READY="$signals/b-reclaim" \
    CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_CONTINUE="$signals/b-reclaim-continue" \
    CLAUDEX_TEST_INSTALL_LOCK_HELD_READY="$signals/b-held" >"$temporary/lock-race-$mode-b.log" 2>&1 &
  b_pid=$!; background_pids+=("$b_pid")
  wait_for_path "$signals/b-reclaim" || { fail_case "$name" 'second installer never judged the lock stale'; return; }
  start_installer "$home" CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_INSTALL_LOCK_DIRECTORY="$directory_form" \
    CLAUDEX_TEST_INSTALL_LOCK_HELD_READY="$signals/a-held" \
    CLAUDEX_TEST_INSTALL_LOCK_HELD_CONTINUE="$signals/a-continue" >"$temporary/lock-race-$mode-a.log" 2>&1 &
  a_pid=$!; background_pids+=("$a_pid")
  wait_for_path "$signals/a-held" || { fail_case "$name" 'first installer never acquired the lock'; return; }
  : > "$signals/b-reclaim-continue"
  wait_for_path "$signals/b-held" 150 && fail_case "$name" 'both installers held the install lock at once'
  [[ ! -r "$lock/owner" ]] || read -r owner_pid _ < "$lock/owner" || true
  [[ "$owner_pid" == "$a_pid" ]] || fail_case "$name" "live lock owner changed to '${owner_pid}'"
  : > "$signals/a-continue"
  wait "$a_pid"; a_status=$?
  wait_for_path "$signals/b-held" 1500 || fail_case "$name" 'waiting installer never acquired the released lock'
  wait "$b_pid"; b_status=$?
  background_pids=()
  leftovers=$(find "$config/run" -mindepth 1 -maxdepth 1 -name 'install.lock*' -print)
  if (( a_status != 0 || b_status != 0 )); then
    fail_case "$name" "installer exit codes $a_status and $b_status: $(cat "$temporary/lock-race-$mode-a.log" "$temporary/lock-race-$mode-b.log")"
  elif [[ -n "$leftovers" ]]; then fail_case "$name" "lock state left behind: $leftovers"
  elif (( failures == failures_before )); then pass "$name"; fi
}

# An abandoned generation lock and the barriers a crashed reclaimer leaves
# behind are recovered without waiting for the lock timeout.
abandoned_lock_case() {
  local name='abandoned install locks and reclaim barriers are recovered'
  local config home="$temporary/abandoned-lock" run leftovers started elapsed status=0
  config=$(new_home abandoned-lock)
  run_installer "$home" >/dev/null 2>&1 || { fail_case "$name" 'initial install failed'; return; }
  run="$config/run"
  mkdir -p "$run/install.lock.gen.deadowner" "$run/install.lock.gen.deadbarrier"
  printf '%s\n' '99999999 deadowner' > "$run/install.lock.gen.deadowner/owner"
  printf '%s\n' '99999999 deadbarrier' > "$run/install.lock.gen.deadbarrier/owner"
  ln -s install.lock.gen.deadowner "$run/install.lock"
  ln -s install.lock.gen.deadbarrier "$run/install.lock.quarantine.stale.1.1"
  ln -s install.lock.gen.missing "$run/install.lock.quarantine.stale.2.2"
  mkdir -p "$run/install.lock.quarantine.stale.3.3"
  printf '%s\n' '99999999 legacy' > "$run/install.lock.quarantine.stale.3.3/owner"
  touch -t 200001010000 "$run/install.lock.quarantine.stale.3.3"
  started=$(date +%s)
  run_installer "$home" >"$temporary/abandoned-lock.log" 2>&1 || status=$?
  elapsed=$(( $(date +%s) - started ))
  leftovers=$(find "$run" -mindepth 1 -maxdepth 1 -name 'install.lock*' -print)
  if (( status != 0 )); then fail_case "$name" "install failed: $(<"$temporary/abandoned-lock.log")"
  elif (( elapsed > 60 )); then fail_case "$name" "recovery took $elapsed seconds"
  elif [[ -n "$leftovers" ]]; then fail_case "$name" "lock state left behind: $leftovers"
  else pass "$name"; fi
}

# 3. Rolling back must not write into a binary that is running. Linux refuses
# to open an executing file for writing (ETXTBSY), so restore through a rename.
running_binary_rollback_case() {
  local name='rollback restores a running managed binary through a rename'
  local config home="$temporary/running-rollback" proxy curl_bin="$temporary/running-rollback-curl" running_pid status=0
  config=$(new_home running-rollback)
  run_installer "$home" >/dev/null 2>&1 || { fail_case "$name" 'initial install failed'; return; }
  proxy="$config/bin/cliproxyapi"
  # A standalone ELF that keeps executing under another name. Some coreutils
  # builds are multi-call binaries that refuse to run as cliproxyapi.
  cp "$(command -v bash)" "$proxy"
  chmod 755 "$proxy"
  cp -p "$proxy" "$temporary/running-rollback.expected"
  "$proxy" -c "sleep 60; :" &
  running_pid=$!; background_pids+=("$running_pid")
  sleep 0.2
  kill -0 "$running_pid" 2>/dev/null || { fail_case "$name" "managed binary fixture is not running"; return; }
  mkdir -p "$curl_bin"
  cat > "$curl_bin/curl" <<'EOF'
#!/usr/bin/env bash
output=""
while (( $# )); do case "$1" in --output) output="$2"; shift 2 ;; *) shift ;; esac; done
[[ -z "$output" ]] || printf '%s' 'not the pinned archive' > "$output"
EOF
  chmod +x "$curl_bin/curl"
  env HOME="$home" PATH="$curl_bin:$fake_bin:$PATH" CLAUDEX_SKIP_DEPENDENCY_INSTALL=1 CLAUDEX_SKIP_SERVICE_START=1 \
    CLAUDEX_PROXY_TOKEN=must-not-survive "$root/install.sh" >"$temporary/running-rollback.out" 2>"$temporary/running-rollback.err" || status=$?
  kill "$running_pid" 2>/dev/null || true; wait "$running_pid" 2>/dev/null || true
  background_pids=()
  if (( status == 0 )); then fail_case "$name" 'expected the mismatched compatibility service download to fail'
  elif ! grep -F 'restored the previous managed installation' "$temporary/running-rollback.err" >/dev/null; then
    fail_case "$name" "rollback was incomplete: $(<"$temporary/running-rollback.err")"
  elif ! cmp -s "$temporary/running-rollback.expected" "$proxy"; then fail_case "$name" 'running binary was not restored'
  elif ! grep -F 'CLAUDEX_PROXY_TOKEN=hardening-token' "$config/env" >/dev/null; then fail_case "$name" 'env was not restored'
  elif [[ -n "$(find "$config/bin" -mindepth 1 -maxdepth 1 -name '.*' -print -quit)" ]]; then fail_case "$name" 'restore scratch file left behind'
  else pass "$name"; fi
}

# 4. The managed Node fallback verifies its archive against a digest pinned in
# the installer. A checksum file served from the same location as the archive
# cannot vouch for it.
managed_node_pin_case() {
  local name='managed Node download is verified against the pinned digest'
  local config home="$temporary/node-pin" node_bin="$temporary/node-pin-bin" fixture="$temporary/node-pin-fixture"
  local platform architecture pinned_version archive_digest status=0 expected_url
  config=$(new_home node-pin)
  run_installer "$home" CLAUDEX_INSTALL_METHOD=archive >/dev/null 2>&1 || { fail_case "$name" 'initial install failed'; return; }
  case "$(uname -s)" in Darwin) platform=darwin ;; *) platform=linux ;; esac
  case "$(uname -m)" in x86_64|amd64) architecture=x64 ;; *) architecture=arm64 ;; esac
  pinned_version=$(sed -n 's/^readonly managed_node_version="\(.*\)"$/\1/p' "$root/install.sh")
  mkdir -p "$node_bin" "$fixture/node-v22.99.0-$platform-$architecture/bin"
  printf '%s\n' '#!/usr/bin/env bash' "exec $(printf '%q' "$(command -v node)") \"\$@\"" \
    > "$fixture/node-v22.99.0-$platform-$architecture/bin/node"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$fixture/node-v22.99.0-$platform-$architecture/bin/npm"
  chmod +x "$fixture/node-v22.99.0-$platform-$architecture/bin/node" "$fixture/node-v22.99.0-$platform-$architecture/bin/npm"
  tar -czf "$fixture/archive.tar.gz" -C "$fixture" "node-v22.99.0-$platform-$architecture"
  if command -v sha256sum >/dev/null 2>&1; then archive_digest=$(sha256sum "$fixture/archive.tar.gz" | awk '{print $1}')
  else archive_digest=$(shasum -a 256 "$fixture/archive.tar.gz" | awk '{print $1}'); fi
  printf '%s  %s\n' "$archive_digest" "node-v22.99.0-$platform-$architecture.tar.gz" > "$fixture/SHASUMS256.txt"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$node_bin/node"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$node_bin/brew"
  cat > "$node_bin/curl" <<'EOF'
#!/usr/bin/env bash
output="" url=""
while (( $# )); do case "$1" in --output) output="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
printf '%s\n' "$url" >> "$FAKE_NODE_CURL_LOG"
case "$url" in
  */SHASUMS256.txt) cp "$FAKE_NODE_FIXTURE/SHASUMS256.txt" "$output" ;;
  *.tar.gz) cp "$FAKE_NODE_FIXTURE/archive.tar.gz" "$output" ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$node_bin/node" "$node_bin/brew" "$node_bin/curl"
  env HOME="$home" PATH="$node_bin:$fake_bin:$PATH" CLAUDEX_SKIP_DEPENDENCY_INSTALL=1 CLAUDEX_SKIP_SERVICE_START=1 \
    CLAUDEX_INSTALL_METHOD=archive CLAUDEX_PROXY_TOKEN=hardening-token FAKE_NODE_FIXTURE="$fixture" \
    FAKE_NODE_CURL_LOG="$temporary/node-pin-curl.log" "$root/install.sh" \
    >"$temporary/node-pin.out" 2>"$temporary/node-pin.err" || status=$?
  expected_url="https://nodejs.org/dist/v$pinned_version/node-v$pinned_version-$platform-$architecture.tar.gz"
  if (( status == 0 )); then fail_case "$name" 'an archive that does not match the pinned digest was installed'
  elif [[ -e "$config/node" ]]; then fail_case "$name" 'unverified Node.js runtime was activated'
  elif ! grep -F 'Node.js archive checksum mismatch' "$temporary/node-pin.err" >/dev/null; then
    fail_case "$name" "unexpected failure: $(<"$temporary/node-pin.err")"
  elif [[ ! "$pinned_version" =~ ^22\.[0-9]+\.[0-9]+$ || "$(<"$temporary/node-pin-curl.log")" != "$expected_url" ]]; then
    fail_case "$name" "expected one request for $expected_url, got: $(<"$temporary/node-pin-curl.log")"
  else pass "$name"; fi
}

# The Windows installer pins the same Node.js release.
node_pin_parity_case() {
  local name='both installers pin the same Node.js release with digests for every supported platform'
  local unix_version windows_version key digest missing=0
  unix_version=$(sed -n 's/^readonly managed_node_version="\(.*\)"$/\1/p' "$root/install.sh")
  windows_version=$(sed -n "s/^\$managedNodeVersion = '\(.*\)'.*$/\1/p" "$root/install.ps1" | tr -d '\r')
  for key in darwin-arm64 darwin-x64 linux-arm64 linux-x64; do
    digest=$(sed -n "s/^ *$key) node_sha256=\([0-9a-f]*\) ;;.*$/\1/p" "$root/install.sh")
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || missing=1
  done
  for key in x64 arm64; do
    digest=$(sed -n "s/^ *'$key' { \$nodeArch = '$key'; \$nodeSha256 = '\([0-9a-f]*\)' }.*$/\1/p" "$root/install.ps1" | tr -d '\r')
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || missing=1
  done
  if [[ -z "$unix_version" || "$unix_version" != "$windows_version" ]]; then fail_case "$name" "versions differ: '$unix_version' and '$windows_version'"
  elif (( missing )); then fail_case "$name" 'a supported platform has no pinned digest'
  else pass "$name"; fi
}

# 5. Claude Code's native installer comes only from the official HTTPS host,
# and download or installer failures name the step that failed.
claude_installer_case() {
  local name="$1" mode="$2" expected="$3"
  local config home="$temporary/claude-$mode" bin="$temporary/claude-$mode-bin" status=0 tool
  config=$(new_home "claude-$mode")
  mkdir -p "$bin"
  for tool in jq node npm; do ln -s "$(command -v "$tool")" "$bin/$tool"; done
  ln -s "$fake_bin/codex" "$bin/codex"
  cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CLAUDE_CURL_LOG"
output=""
while (( $# )); do case "$1" in --output) output="$2"; shift 2 ;; *) shift ;; esac; done
[[ "$FAKE_CLAUDE_MODE" != download ]] || exit 22
printf '%s\n' '#!/usr/bin/env bash' 'exit 7' > "$output"
EOF
  chmod +x "$bin/curl"
  env HOME="$home" PATH="$bin:/usr/bin:/bin" CLAUDEX_SKIP_SERVICE_START=1 CLAUDEX_PROXY_TOKEN=hardening-token \
    FAKE_CLAUDE_MODE="$mode" FAKE_CLAUDE_CURL_LOG="$temporary/claude-$mode-curl.log" "$root/install.sh" \
    >"$temporary/claude-$mode.out" 2>"$temporary/claude-$mode.err" || status=$?
  if (( status == 0 )); then fail_case "$name" 'installer succeeded without Claude Code'
  elif ! grep -F -- "$expected" "$temporary/claude-$mode.err" >/dev/null; then
    fail_case "$name" "missing '$expected' in: $(<"$temporary/claude-$mode.err")"
  elif ! grep -F -- "--proto =https --proto-redir =https" "$temporary/claude-$mode-curl.log" | grep -F 'https://claude.ai/install.sh' >/dev/null; then
    fail_case "$name" "Claude installer was not fetched over HTTPS only: $(<"$temporary/claude-$mode-curl.log")"
  else pass "$name"; fi
}

backup_case
lock_race_case link
lock_race_case directory
abandoned_lock_case
running_binary_rollback_case
managed_node_pin_case
node_pin_parity_case
claude_installer_case 'a failed Claude Code installer download is reported clearly' download \
  "could not download Claude Code's native installer from https://claude.ai/install.sh"
claude_installer_case 'a failing Claude Code native installer is reported clearly' installer \
  "Claude Code's native installer failed with exit code 7"

if (( failures > 0 )); then
  printf '%s installer hardening regression(s) failed\n' "$failures" >&2
  exit 1
fi
printf '%s\n' 'installer hardening regressions passed'
