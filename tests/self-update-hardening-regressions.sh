#!/usr/bin/env bash
# Automatic update hardening regressions for the Unix updater and launcher.
# Every case runs against local fixtures; nothing here touches the network.
set -euo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
readonly temporary="$(mktemp -d "${TMPDIR:-/tmp}/claudex-update-hardening.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
readonly home="$temporary/home"
readonly config="$home/.config/claudex"
readonly update="$config/update/claudex"
readonly fixtures="$temporary/fixtures"
readonly fake_bin="$temporary/bin"
readonly bin_dir="$temporary/launcher-bin"
mkdir -p "$config" "$fixtures" "$fake_bin" "$bin_dir"

# CLAUDEX_TEST_KEEP_GOING=1 lists every failing case instead of stopping at the
# first, which is useful when checking these cases against an older updater.
failures=0
fail_test() {
  printf 'self-update hardening: %s\n' "$*" >&2
  [[ "${CLAUDEX_TEST_KEEP_GOING:-0}" == 1 ]] || exit 1
  failures=$(( failures + 1 ))
}

cat > "$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output="" url="" config_from_stdin=0
[[ -z "${FAKE_CURL_ARGV_LOG:-}" ]] || printf '%s\n' "$*" >> "$FAKE_CURL_ARGV_LOG"
while (( $# > 0 )); do
  case "$1" in
    --output) output="$2"; shift ;;
    --config) [[ "$2" != - ]] || config_from_stdin=1; shift ;;
    http*) url="$1" ;;
  esac
  shift
done
if (( config_from_stdin )); then
  if [[ -n "${FAKE_CURL_CONFIG_LOG:-}" ]]; then { printf '%s ' "$url"; cat; } >> "$FAKE_CURL_CONFIG_LOG"; else cat >/dev/null; fi
fi
[[ -n "$output" && -n "$url" ]]
[[ -z "${FAKE_CURL_CALL_LOG:-}" ]] || printf '%s\n' "$url" >> "$FAKE_CURL_CALL_LOG"
if [[ "${FAKE_CURL_OFFLINE:-0}" == 1 ]]; then
  printf '%s\n' 'curl: (6) Could not resolve host' >&2
  exit 6
fi
case "$url" in
  https://api.github.com/*/releases/latest)
    if [[ -n "${FAKE_API_STATUS:-}" ]]; then
      printf 'curl: (22) The requested URL returned error: %s\n' "$FAKE_API_STATUS" >&2
      exit 22
    fi
    cp "$FAKE_FIXTURES/release.json" "$output"
    printf '%s' "$url"
    ;;
  https://github.com/BeamoTech/Claudex/releases/latest)
    [[ "${FAKE_WEB_FAIL:-0}" != 1 ]] || exit 22
    [[ "$output" == /dev/null ]] || : > "$output"
    printf 'https://github.com/BeamoTech/Claudex/releases/tag/%s' "$FAKE_WEB_TAG"
    ;;
  */SHA256SUMS) cp "$FAKE_FIXTURES/SHA256SUMS" "$output"; printf '%s' "$url" ;;
  *.tar.gz) cp "$FAKE_FIXTURES/release.tar.gz" "$output"; printf '%s' "$url" ;;
  *) exit 22 ;;
esac
EOF
cat > "$fake_bin/brew" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  list) exit 0 ;;
  tap) [[ -z "${FAKE_BREW_TAPS:-}" ]] || printf '%s\n' $FAKE_BREW_TAPS; exit 0 ;;
  --repo) printf '%s\n' "$FAKE_TAP_ROOT/${2//\//-}"; exit 0 ;;
esac
printf '%s\n' "$*" >> "$FAKE_BREW_LOG"
[[ "${FAKE_BREW_FAIL:-0}" != 1 ]] || { printf '%s\n' 'Error: simulated brew failure' >&2; exit 1; }
if [[ "${FAKE_BREW_HANG:-0}" == 1 ]]; then
  # Ignore TERM, as a stuck command might, and leave a descendant that also
  # ignores it, so only the process group KILL stops both.
  trap '' TERM
  sleep 120 &
  printf '%s %s\n' "$$" "$!" > "$FAKE_BREW_PIDS"
  wait
fi
exit 0
EOF
cat > "$fake_bin/scoop" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SCOOP_LOG"
exit 0
EOF
cat > "$fake_bin/git" <<'EOF'
#!/usr/bin/env bash
# Only `git -C DIR config --get remote.origin.url` is modeled.
[[ "${1:-}" == -C && "${3:-}" == config && "${5:-}" == remote.origin.url ]] || exit 2
[[ -r "$2/origin-url" ]] || exit 1
cat "$2/origin-url"
EOF
# The package manager's public wrapper. It reports the packaged release and
# confirms setup by updating the receipt, as the real bootstrap does.
cat > "$fake_bin/claudex" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --package-version)
    [[ "${FAKE_PACKAGE_VERSION_FAIL:-0}" != 1 ]] || exit 1
    printf '%s\n' "${FAKE_PACKAGE_VERSION:-1.3.2}" ;;
  --package-setup)
    jq '.version = "1.3.2"' "$CLAUDEX_CONFIG_DIR/install.json" > "$CLAUDEX_CONFIG_DIR/install.next"
    mv -f "$CLAUDEX_CONFIG_DIR/install.next" "$CLAUDEX_CONFIG_DIR/install.json" ;;
  *) exit 2 ;;
esac
EOF
cat > "$fake_bin/winget" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_WINGET_LOG"
exit 0
EOF
chmod +x "$fake_bin/curl" "$fake_bin/brew" "$fake_bin/scoop" "$fake_bin/git" "$fake_bin/claudex" "$fake_bin/winget"

export HOME="$home" PATH="$fake_bin:$PATH" CLAUDEX_CONFIG_DIR="$config" CLAUDEX_CURL_BIN="$fake_bin/curl"
export FAKE_FIXTURES="$fixtures" FAKE_BREW_LOG="$temporary/brew.log" FAKE_WINGET_LOG="$temporary/winget.log"
export FAKE_SCOOP_LOG="$temporary/scoop.log" FAKE_TAP_ROOT="$temporary/taps" FAKE_BREW_PIDS="$temporary/brew.pids"
export FAKE_WEB_TAG=v1.3.2 SCOOP="$temporary/scoop"
unset CLAUDEX_UPDATE_BACKGROUND CLAUDEX_TEST_MODE CLAUDEX_UPDATE_INTERVAL_SECONDS GITHUB_TOKEN FAKE_BREW_TAPS || true

write_receipt() {
  jq -n --arg version "$1" --arg method "$2" --arg binDir "$bin_dir" \
    '{schema:1, version:$version, method:$method, binDir:$binDir, repository:"BeamoTech/Claudex"}' > "$config/install.json"
}
write_release() {
  jq -n --arg tag "$1" --argjson prerelease "${2:-false}" \
    '{tag_name:$tag, draft:false, prerelease:$prerelease}' > "$fixtures/release.json"
}
reset_state() { rm -rf "$update"; }
state_field() { jq -r --arg field "$1" '.[$field] // "" | tostring' "$update/state.json"; }
wait_for_file() {
  local attempt
  for attempt in {1..500}; do [[ -e "$1" ]] && return 0; sleep 0.02; done
  fail_test "timed out waiting for $1"
}

write_receipt 1.3.1 homebrew
write_release v1.3.2

# 1. A foreground command must say that another update holds the lock instead
#    of exiting silently with success.
reset_state
CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_PROCESS_IDENTITY=hardening-identity \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY="$temporary/holder-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE="$temporary/holder-continue" \
  "$root/self-update" --check >/dev/null 2>&1 &
holder=$!
wait_for_file "$temporary/holder-ready"
busy_status=0
CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_PROCESS_IDENTITY=hardening-identity CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS=3 \
  "$root/self-update" --check >"$temporary/busy.out" 2>"$temporary/busy.err" || busy_status=$?
background_busy_status=0
CLAUDEX_UPDATE_BACKGROUND=1 CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_PROCESS_IDENTITY=hardening-identity \
  CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS=3 "$root/self-update" --apply >"$temporary/busy-bg.out" 2>&1 || background_busy_status=$?
: > "$temporary/holder-continue"
wait "$holder"
(( busy_status == 1 )) || fail_test "foreground check with a busy lock exited $busy_status"
grep -F 'another Claudex update is already running' "$temporary/busy.err" >/dev/null ||
  fail_test 'foreground check with a busy lock did not explain the contention'
(( background_busy_status == 0 )) && [[ ! -s "$temporary/busy-bg.out" ]] ||
  fail_test 'background apply with a busy lock was not quiet'

# 2. A failed background check retries after its backoff deadline instead of
#    waiting for the full check interval.
reset_state; mkdir -p "$update"
now=$(date +%s)
jq -n --argjson last "$(( now - 600 ))" --argjson next "$(( now - 1 ))" \
  '{schema:1,currentVersion:"1.3.1",availableVersion:"",appliedVersion:"",installMethod:"homebrew",
    lastCheckedAt:$last,failureCount:1,nextAttemptAt:$next,lastError:"stable release check failed; will retry later"}' \
  > "$update/state.json"
: > "$temporary/backoff.log"
FAKE_CURL_CALL_LOG="$temporary/backoff.log" CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --check
grep -F 'https://api.github.com/repos/BeamoTech/Claudex/releases/latest' "$temporary/backoff.log" >/dev/null ||
  fail_test 'background check ignored an elapsed failure backoff'
[[ "$(state_field failureCount)" == 0 && "$(state_field availableVersion)" == 1.3.2 ]] ||
  fail_test 'retried background check did not record success'
jq --argjson next "$(( now + 600 ))" '.failureCount = 2 | .nextAttemptAt = $next | .lastCheckedAt = 0' \
  "$update/state.json" > "$update/state.next" && mv "$update/state.next" "$update/state.json"
: > "$temporary/backoff.log"
FAKE_CURL_CALL_LOG="$temporary/backoff.log" CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --check
[[ ! -s "$temporary/backoff.log" ]] || fail_test 'background check ran before its backoff deadline'

# 3. Package manager failures are recorded with their version, and repeated
#    apply failures keep growing the backoff instead of resetting it.
reset_state
apply_status=0
FAKE_BREW_FAIL=1 "$root/self-update" --apply >/dev/null 2>"$temporary/brew.err" || apply_status=$?
(( apply_status == 1 )) || fail_test "failed brew upgrade exited $apply_status"
grep -F 'Homebrew upgrade failed' "$temporary/brew.err" >/dev/null || fail_test 'brew failure was not explained'
[[ "$(state_field lastError)" == *'Homebrew upgrade failed'* ]] || fail_test 'brew failure was not recorded'
[[ "$(state_field failedVersion)" == 1.3.2 && "$(state_field failureCount)" == 1 ]] ||
  fail_test 'brew failure did not record the failed version'
[[ "$(state_field failedError)" == *'Homebrew upgrade failed'* ]] || fail_test 'brew failure did not record why the release failed'
FAKE_BREW_FAIL=1 "$root/self-update" --apply >/dev/null 2>&1 || true
[[ "$(state_field failureCount)" == 2 ]] || fail_test 'a repeated apply failure reset the backoff counter'
first_delay=$(( $(state_field nextAttemptAt) - $(state_field lastCheckedAt) ))
(( first_delay >= 600 )) || fail_test "second apply failure backoff is only ${first_delay}s"
# A later check keeps the failed release until it is installed, so the
# launcher can still report it, as on Windows.
"$root/self-update" --check >/dev/null 2>&1 || fail_test 'check after a failed apply failed'
[[ "$(state_field failedVersion)" == 1.3.2 && -n "$(state_field failedError)" && "$(state_field availableVersion)" == 1.3.2 ]] ||
  fail_test 'a check dropped the failed release before it was installed'
jq '.failedVersion = "1.3.0" | .failedError = "an older release failed"' "$update/state.json" > "$update/state.next" &&
  mv "$update/state.next" "$update/state.json"
"$root/self-update" --check >/dev/null 2>&1 || fail_test 'check with an older failed release failed'
[[ -z "$(state_field failedVersion)" && -z "$(state_field failedError)" ]] ||
  fail_test 'a check kept a failed release that is not newer than the installed one'

# 4. A WinGet receipt fails clearly without invoking WinGet.
reset_state; write_receipt 1.3.1 winget; : > "$FAKE_WINGET_LOG"
"$root/self-update" --apply >/dev/null 2>"$temporary/winget.err" && fail_test 'WinGet apply succeeded'
grep -F 'WinGet is not a supported Claudex update channel' "$temporary/winget.err" >/dev/null ||
  fail_test 'WinGet failure was not explained'
[[ ! -s "$FAKE_WINGET_LOG" ]] || fail_test 'WinGet was invoked for an unsupported channel'
write_receipt 1.3.1 homebrew

# 5. A rate limited or unavailable API falls back to the public release
#    redirect, which is not subject to the API quota.
for api_status in 403 429; do
  reset_state; : > "$temporary/fallback.log"
  output=$(FAKE_API_STATUS="$api_status" FAKE_CURL_CALL_LOG="$temporary/fallback.log" "$root/self-update" --check) || true
  [[ "$output" == *'Claudex 1.3.2 is available'* ]] || fail_test "HTTP $api_status did not fall back: $output"
  grep -Fx 'https://github.com/BeamoTech/Claudex/releases/latest' "$temporary/fallback.log" >/dev/null ||
    fail_test "HTTP $api_status did not use the release redirect"
done
reset_state
FAKE_WEB_TAG=v1.4.0-rc.1 FAKE_API_STATUS=403 "$root/self-update" --check >/dev/null 2>"$temporary/fallback-pre.err" &&
  fail_test 'a prerelease redirect tag was accepted'
reset_state
FAKE_WEB_FAIL=1 FAKE_API_STATUS=429 "$root/self-update" --check >/dev/null 2>"$temporary/limited.err" &&
  fail_test 'a fully rate limited check succeeded'
grep -F 'GitHub' "$temporary/limited.err" >/dev/null || fail_test 'rate limited failure did not name GitHub'

# 6. Offline: foreground explains and exits 1; background stays quiet and
#    records the failure for --status.
reset_state
FAKE_CURL_OFFLINE=1 "$root/self-update" --check >/dev/null 2>"$temporary/offline.err" && fail_test 'offline check succeeded'
grep -F 'will retry later' "$temporary/offline.err" >/dev/null || fail_test 'offline failure was not explained'
reset_state
offline_bg=$(FAKE_CURL_OFFLINE=1 CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --apply 2>&1) ||
  fail_test 'offline background apply did not exit 0'
[[ -z "$offline_bg" ]] || fail_test "offline background apply printed: $offline_bg"
[[ "$(state_field failureCount)" == 1 && -z "$(state_field failedVersion)" ]] ||
  fail_test 'offline check was recorded as a failed apply'

# 7. Drafts, prereleases and older releases never install. An older stable
#    release is reported as such rather than as an update.
reset_state; write_release v1.3.2 true
"$root/self-update" --check >/dev/null 2>&1 && fail_test 'a prerelease was accepted'
reset_state; write_release v1.3.0; : > "$FAKE_BREW_LOG"
older=$("$root/self-update" --apply) || true
[[ "$older" == *'Claudex 1.3.1 is newer than the latest stable release 1.3.0'* ]] ||
  fail_test "older release message: $older"
[[ ! -s "$FAKE_BREW_LOG" ]] || fail_test 'an older release was installed'
[[ "$(state_field failureCount)" == 0 ]] || fail_test 'an older release was recorded as a failure'
write_release v1.3.2

# 8. --status shows readable times and the last applied release.
reset_state; mkdir -p "$update"
jq -n '{schema:1,currentVersion:"1.3.1",availableVersion:"1.3.2",appliedVersion:"1.3.1",failedVersion:"1.3.2",
  installMethod:"homebrew",lastCheckedAt:1767225600,failureCount:1,nextAttemptAt:1767229200,lastError:"Homebrew upgrade failed"}' \
  > "$update/state.json"
status=$("$root/self-update" --status) || true
[[ "$status" == *'Last checked: 2026-01-01T00:00:00Z'* ]] || fail_test "status time: $status"
[[ "$status" == *'Next check: 2026-01-01T01:00:00Z'* ]] || fail_test "status next check: $status"
[[ "$status" == *'Last applied: 1.3.1'* ]] || fail_test "status applied: $status"
[[ "$status" == *'Last update error (1.3.2): Homebrew upgrade failed'* ]] || fail_test "status error: $status"

# 9. A failed archive install is rolled back by renaming files into place, so
#    a running launcher never sees its file rewritten in place.
reset_state; write_receipt 1.3.1 archive
printf '%s\n' '#!/usr/bin/env bash' 'echo old-launcher' > "$bin_dir/claudex"
chmod +x "$bin_dir/claudex"
release_root="$temporary/archive/claudex-1.3.2"
mkdir -p "$release_root"
cat > "$release_root/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' '#!/usr/bin/env bash' 'echo partial-launcher' > "$CLAUDEX_BIN_DIR/claudex.partial"
mv -f "$CLAUDEX_BIN_DIR/claudex.partial" "$CLAUDEX_BIN_DIR/claudex"
ls -i "$CLAUDEX_BIN_DIR/claudex" | awk '{print $1}' > "$CLAUDEX_CONFIG_DIR/partial-inode"
exit 23
EOF
for script in bootstrap.sh claudex codex-session self-update statusline usage-limit; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$release_root/$script"
done
printf '%s\n' '#!/bin/sh' 'exit 0' > "$release_root/install.zsh"
printf '%s\n' "'use strict';" > "$release_root/skill-bridge.cjs"
printf '{"version":"1.3.2"}\n' > "$release_root/package.json"
chmod +x "$release_root"/*.sh "$release_root/claudex" "$release_root/self-update"
tar -czf "$fixtures/release.tar.gz" -C "$temporary/archive" claudex-1.3.2
if command -v sha256sum >/dev/null 2>&1; then digest=$(sha256sum "$fixtures/release.tar.gz" | awk '{print $1}')
else digest=$(shasum -a 256 "$fixtures/release.tar.gz" | awk '{print $1}'); fi
printf '%s  %s\n' "$digest" claudex-1.3.2.tar.gz > "$fixtures/SHA256SUMS"
"$root/self-update" --apply >/dev/null 2>"$temporary/rollback.err" && fail_test 'failed archive installer succeeded'
grep -F 'restored the previous managed files' "$temporary/rollback.err" >/dev/null || fail_test 'rollback was not reported'
[[ "$(cat "$bin_dir/claudex")" == *old-launcher* ]] || fail_test 'rollback did not restore the launcher'
[[ "$(ls -i "$bin_dir/claudex" | awk '{print $1}')" != "$(cat "$config/partial-inode")" ]] ||
  fail_test 'rollback rewrote the launcher in place'
[[ "$(state_field failedVersion)" == 1.3.2 ]] || fail_test 'rollback did not record the failed version'
compgen -G "$update/stage.*" >/dev/null && fail_test 'rollback left a staging directory'
compgen -G "$update/rollback.*" >/dev/null && fail_test 'rollback left a backup directory'

# 10. A truncated download fails the checksum and changes nothing.
reset_state
cp "$fixtures/release.tar.gz" "$temporary/full.tar.gz"
head -c 64 "$temporary/full.tar.gz" > "$fixtures/release.tar.gz"
"$root/self-update" --apply >/dev/null 2>"$temporary/truncated.err" && fail_test 'a truncated archive was accepted'
grep -F 'checksum mismatch' "$temporary/truncated.err" >/dev/null || fail_test 'truncated archive was not reported'
[[ "$(cat "$bin_dir/claudex")" == *old-launcher* ]] || fail_test 'truncated archive changed the launcher'
cp "$temporary/full.tar.gz" "$fixtures/release.tar.gz"

# 11. The launcher tells an interactive user about an available release in
#     notify mode, an applied release, and a failed apply, once each.
launcher_home="$temporary/launcher-home"
launcher_config="$launcher_home/.config/claudex"
launcher_update="$launcher_config/update/claudex"
mkdir -p "$launcher_update" "$temporary/launcher-fake"
cat > "$temporary/launcher-fake/claude" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in --help) printf '%s\n' '  --version' ;; *) printf '%s\n' '2.9.0 (Claude Code)' ;; esac
EOF
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$temporary/launcher-helper"
chmod +x "$temporary/launcher-fake/claude" "$temporary/launcher-helper"
jq -n '{schema:1,version:"1.3.1",method:"archive",binDir:"/tmp/unused",repository:"BeamoTech/Claudex"}' > "$launcher_config/install.json"
run_launcher() {
  env -u CLAUDEX_CONFIG_DIR HOME="$launcher_home" PATH="$temporary/launcher-fake:$PATH" CLAUDEX_TEST_MODE=1 \
    CLAUDEX_TEST_UPDATE_NOTICE="${notice_tty:-1}" CLAUDEX_SELF_UPDATE_HELPER="$temporary/launcher-helper" \
    CLAUDEX_CLAUDE_AUTO_UPDATE=off CLAUDEX_AUTO_UPDATE="$1" "$root/claudex" --version 2>&1 >/dev/null
}
jq -n '{schema:1,currentVersion:"1.3.1",availableVersion:"1.3.2",appliedVersion:"",failedVersion:"",
  installMethod:"archive",lastCheckedAt:1767225600,failureCount:0,nextAttemptAt:1767312000,lastError:""}' \
  > "$launcher_update/state.json"
notice=$(run_launcher notify)
[[ "$notice" == *'Claudex 1.3.2 is available (installed: 1.3.1). Run: claudex self-update --apply'* ]] ||
  fail_test "notify mode did not announce the release: $notice"
[[ -z "$(run_launcher notify)" ]] || fail_test 'notify mode repeated the same notice'
[[ -z "$(notice_tty=0 run_launcher notify)" ]] || fail_test 'notice was printed without a terminal'
jq '.failedVersion = "1.3.2" | .failureCount = 1 | .lastError = "release archive checksum mismatch; current installation was not changed"' \
  "$launcher_update/state.json" > "$launcher_update/state.next" && mv "$launcher_update/state.next" "$launcher_update/state.json"
notice=$(run_launcher on)
[[ "$notice" == *'Automatic update to Claudex 1.3.2 failed: release archive checksum mismatch'* &&
   "$notice" == *'claudex self-update --status'* ]] || fail_test "failed apply was not announced: $notice"
[[ -z "$(run_launcher on)" ]] || fail_test 'failed apply notice repeated'
# An announced failure must not hide a later available notice in notify mode,
# and stays recorded as shown after many newer notices.
for index in $(seq 1 25); do printf 'available:1.3.2:%s\n' "$index" >> "$launcher_update/notices-shown"; done
jq '.lastCheckedAt = 1767312000' "$launcher_update/state.json" > "$launcher_update/state.next" &&
  mv "$launcher_update/state.next" "$launcher_update/state.json"
notice=$(run_launcher notify)
[[ "$notice" == *'Claudex 1.3.2 is available (installed: 1.3.1)'* ]] ||
  fail_test "an announced failure hid the available release notice: $notice"
grep -Fx 'failed:1.3.2' "$launcher_update/notices-shown" >/dev/null ||
  fail_test 'an announced failure was dropped from the shown notices'
(( $(grep -vc '^failed:' "$launcher_update/notices-shown") <= 20 )) || fail_test 'shown notices grew without a bound'
for index in $(seq 1 25); do printf 'failed:0.0.%s\n' "$index" >> "$launcher_update/notices-shown"; done
# The failed release was installed or superseded since, as the Windows twin
# models, so only the available notice is left to show.
jq '.lastCheckedAt = 1767355200 | .failedVersion = "" | .failedError = ""' "$launcher_update/state.json" > "$launcher_update/state.next" &&
  mv "$launcher_update/state.next" "$launcher_update/state.json"
notice=$(run_launcher notify)
[[ "$notice" == *'is available'* && "$notice" != *'failed'* ]] ||
  fail_test "notify mode did not announce only the release after failures were recorded: $notice"
(( $(grep -c '^failed:' "$launcher_update/notices-shown") <= 20 )) || fail_test 'shown failures grew without a bound'
# Only a release newer than the installed one is announced, as on Windows.
jq '.availableVersion = "1.3.0" | .lastCheckedAt = 1767398400' "$launcher_update/state.json" > "$launcher_update/state.next" &&
  mv "$launcher_update/state.next" "$launcher_update/state.json"
[[ "$(run_launcher notify)" != *'is available'* ]] || fail_test 'an older available release was announced'
jq '.availableVersion = "1.3.2" | .lastCheckedAt = 1767484800' "$launcher_update/state.json" > "$launcher_update/state.next" &&
  mv "$launcher_update/state.next" "$launcher_update/state.json"
[[ "$(run_launcher notify)" == *'Claudex 1.3.2 is available'* ]] || fail_test 'a newer available release was not announced'
# A later check failure must not replace the reason a release failed, and a
# failed release that is not newer than the installed one is never announced.
jq '.failedVersion = "1.3.3" | .failedError = "release archive checksum mismatch for 1.3.3"
  | .lastError = "could not reach GitHub to check for a stable release"' \
  "$launcher_update/state.json" > "$launcher_update/state.next" && mv "$launcher_update/state.next" "$launcher_update/state.json"
notice=$(run_launcher on)
[[ "$notice" == *'Automatic update to Claudex 1.3.3 failed: release archive checksum mismatch for 1.3.3'* &&
   "$notice" != *'could not reach GitHub'* ]] || fail_test "failed apply notice used an unrelated error: $notice"
jq '.failedVersion = "1.3.0" | .failedError = "an older release failed"' \
  "$launcher_update/state.json" > "$launcher_update/state.next" && mv "$launcher_update/state.next" "$launcher_update/state.json"
[[ -z "$(run_launcher on)" ]] || fail_test 'a failed release older than the installed one was announced'
# Only plain dotted releases are compared, as [version] does on Windows.
jq '.failedVersion = "1.8.0-rc.1" | .failedError = "a prerelease failed"' \
  "$launcher_update/state.json" > "$launcher_update/state.next" && mv "$launcher_update/state.next" "$launcher_update/state.json"
[[ -z "$(run_launcher on)" ]] || fail_test 'a failed prerelease was compared differently from Windows'
jq '.version = "1.3.2"' "$launcher_config/install.json" > "$launcher_config/install.next" &&
  mv "$launcher_config/install.next" "$launcher_config/install.json"
jq '.currentVersion = "1.3.2" | .availableVersion = "" | .failedVersion = "" | .failureCount = 0 | .lastError = "" | .appliedVersion = "1.3.2"' \
  "$launcher_update/state.json" > "$launcher_update/state.next" && mv "$launcher_update/state.next" "$launcher_update/state.json"
notice=$(run_launcher on)
[[ "$notice" == *'Claudex was updated to 1.3.2'* ]] || fail_test "applied update was not announced: $notice"
[[ -z "$(run_launcher on)" ]] || fail_test 'applied update notice repeated'
[[ -z "$(run_launcher off)" ]] || fail_test 'off mode printed an update notice'

# 12. GITHUB_TOKEN reaches only api.github.com, through a curl config on stdin
#     (never argv), with redirects disabled for the authorized request.
write_receipt 1.3.1 archive; write_release v1.3.2
reset_state; : > "$temporary/argv.log"; : > "$temporary/config.log"
readonly test_token='ghp_hardeningTOKEN0123456789'
GITHUB_TOKEN="$test_token" FAKE_CURL_ARGV_LOG="$temporary/argv.log" FAKE_CURL_CONFIG_LOG="$temporary/config.log" \
  "$root/self-update" --apply >/dev/null 2>&1 || true
grep -F "$test_token" "$temporary/argv.log" >/dev/null && fail_test 'GITHUB_TOKEN appeared in a curl argument list'
grep -Fx "https://api.github.com/repos/BeamoTech/Claudex/releases/latest header = \"Authorization: Bearer $test_token\"" \
  "$temporary/config.log" >/dev/null || fail_test "GITHUB_TOKEN was not sent to the API through stdin: $(cat "$temporary/config.log")"
(( $(grep -c . "$temporary/config.log") == 1 )) || fail_test 'GITHUB_TOKEN was sent to a host other than api.github.com'
grep -E -- '--config - --max-redirs 0 .*https://api\.github\.com/' "$temporary/argv.log" >/dev/null ||
  fail_test "the authorized API request may follow redirects: $(cat "$temporary/argv.log")"
grep -F 'releases/download/v1.3.2/claudex-1.3.2.tar.gz' "$temporary/argv.log" >/dev/null ||
  fail_test 'the release archive was not requested after an authorized check'
for unsafe_token in 'abc"def' 'abc\def' $'abc\ndef' $'abc\rdef'; do
  reset_state; : > "$temporary/config.log"
  GITHUB_TOKEN="$unsafe_token" FAKE_CURL_CONFIG_LOG="$temporary/config.log" "$root/self-update" --check \
    >/dev/null 2>"$temporary/unsafe-token.err" || fail_test 'a check with an unusable GITHUB_TOKEN failed'
  [[ ! -s "$temporary/config.log" ]] || fail_test 'an unusable GITHUB_TOKEN was sent'
  grep -F 'GITHUB_TOKEN contains a quote, backslash or line break' "$temporary/unsafe-token.err" >/dev/null ||
    fail_test 'an unusable GITHUB_TOKEN was ignored silently'
done
write_receipt 1.3.1 homebrew

# 13. Failure backoff matches Windows: one hour plus up to five minutes of
#     jitter first, doubling to one day, with the counter capped at 16.
reset_state
FAKE_CURL_OFFLINE=1 "$root/self-update" --check >/dev/null 2>&1 || true
first_delay=$(( $(state_field nextAttemptAt) - $(state_field lastCheckedAt) ))
(( first_delay >= 3600 && first_delay <= 3900 )) || fail_test "first failure backoff is ${first_delay}s, expected 3600 to 3900"
jq '.failureCount = 40' "$update/state.json" > "$update/state.next" && mv "$update/state.next" "$update/state.json"
FAKE_CURL_OFFLINE=1 "$root/self-update" --check >/dev/null 2>&1 || true
capped_delay=$(( $(state_field nextAttemptAt) - $(state_field lastCheckedAt) ))
[[ "$(state_field failureCount)" == 16 ]] || fail_test "failure counter is $(state_field failureCount), expected the cap of 16"
(( capped_delay >= 86400 && capped_delay <= 86700 )) || fail_test "capped backoff is ${capped_delay}s, expected 86400 to 86700"

# 14. The schedule: switching from notify to on applies a release a notify
#     check already found at the next launch, a shortened interval is honored,
#     and an apply that was interrupted is retried at the next launch.
reset_state; mkdir -p "$update"; : > "$FAKE_BREW_LOG"; : > "$temporary/schedule.log"
now=$(date +%s)
jq -n --argjson now "$now" '{schema:1,currentVersion:"1.3.1",availableVersion:"1.3.2",appliedVersion:"",failedVersion:"",
  installMethod:"homebrew",lastCheckedAt:$now,failureCount:0,nextAttemptAt:($now + 86400),lastError:""}' > "$update/state.json"
FAKE_CURL_CALL_LOG="$temporary/schedule.log" CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --check
[[ ! -s "$temporary/schedule.log" ]] || fail_test 'a background check ran before its interval'
CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --apply || fail_test 'background apply after notify mode failed'
grep -Fx 'upgrade beamotech/tap/claudex' "$FAKE_BREW_LOG" >/dev/null ||
  fail_test 'switching from notify to on waited for the next interval'
[[ "$(jq -r .version "$config/install.json")" == 1.3.2 ]] || fail_test 'the notify mode release was not installed'
write_receipt 1.3.1 homebrew
reset_state; mkdir -p "$update"; : > "$temporary/schedule.log"
jq -n --argjson now "$now" '{schema:1,currentVersion:"1.3.1",availableVersion:"",appliedVersion:"",failedVersion:"",
  installMethod:"homebrew",lastCheckedAt:($now - 4000),failureCount:0,nextAttemptAt:($now + 82400),lastError:""}' > "$update/state.json"
FAKE_CURL_CALL_LOG="$temporary/schedule.log" CLAUDEX_UPDATE_INTERVAL_SECONDS=3600 CLAUDEX_UPDATE_BACKGROUND=1 \
  "$root/self-update" --check
[[ -s "$temporary/schedule.log" ]] || fail_test 'a shortened CLAUDEX_UPDATE_INTERVAL_SECONDS was not honored'
reset_state; : > "$FAKE_BREW_LOG"; rm -f "$FAKE_BREW_PIDS"
CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_UPDATE_COMMAND_TIMEOUT=60 FAKE_BREW_HANG=1 CLAUDEX_UPDATE_BACKGROUND=1 \
  "$root/self-update" --apply >/dev/null 2>&1 &
interrupted=$!
wait_for_file "$FAKE_BREW_PIDS"
kill -KILL "$interrupted" 2>/dev/null || true
read -r brew_pid brew_child < "$FAKE_BREW_PIDS"
kill -KILL "$brew_pid" "$brew_child" 2>/dev/null || true
wait "$interrupted" 2>/dev/null || true
sleep 2  # the dead owner's lock may be reclaimed once it is two seconds old
CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --apply || fail_test 'retry after an interrupted apply failed'
(( $(grep -c '^upgrade ' "$FAKE_BREW_LOG") == 2 )) || fail_test 'an interrupted apply was not retried at the next launch'
write_receipt 1.3.1 homebrew

# 15. A hung manager command is stopped (TERM to its process group, then KILL)
#     and fails clearly, with or without a timeout command on the host.
for no_timeout_command in 0 1; do
  reset_state; rm -f "$FAKE_BREW_PIDS"
  started=$(date +%s); hung_status=0
  CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_UPDATE_COMMAND_TIMEOUT=1 CLAUDEX_TEST_UPDATE_KILL_GRACE=1 \
    CLAUDEX_TEST_UPDATE_NO_TIMEOUT_COMMAND="$no_timeout_command" FAKE_BREW_HANG=1 \
    "$root/self-update" --apply >/dev/null 2>"$temporary/hung.err" || hung_status=$?
  elapsed=$(( $(date +%s) - started ))
  (( hung_status == 1 && elapsed < 30 )) || fail_test "hung brew (fallback $no_timeout_command) exited $hung_status after ${elapsed}s"
  grep -F 'Homebrew upgrade timed out after 1 seconds' "$temporary/hung.err" >/dev/null ||
    fail_test "hung brew timeout was not explained: $(cat "$temporary/hung.err")"
  [[ "$(state_field failedVersion)" == 1.3.2 ]] || fail_test 'hung brew was not recorded as a failed update'
  [[ ! -e "$update/lock" ]] || fail_test 'hung brew left the update lock behind'
  if [[ -r "$FAKE_BREW_PIDS" ]]; then
    read -r brew_pid brew_child < "$FAKE_BREW_PIDS"
    for attempt in {1..100}; do kill -0 "$brew_pid" 2>/dev/null || kill -0 "$brew_child" 2>/dev/null || break; sleep 0.05; done
    if kill -0 "$brew_pid" 2>/dev/null || kill -0 "$brew_child" 2>/dev/null; then
      fail_test "hung brew (fallback $no_timeout_command) left processes running"
      kill -KILL "$brew_pid" "$brew_child" 2>/dev/null || true
    fi
  else fail_test 'hung brew did not start'; fi
done

# 16. A tap or bucket that still fetches from the former BeamoINT owner is
#     refused with the documented repair; a repaired tap keeps working.
mkdir -p "$FAKE_TAP_ROOT/beamoint-tap" "$SCOOP/buckets/beamoint" "$SCOOP/buckets/main"
printf '%s\n' 'https://github.com/BeamoINT/homebrew-tap' > "$FAKE_TAP_ROOT/beamoint-tap/origin-url"
reset_state; : > "$FAKE_BREW_LOG"
legacy_status=0
FAKE_BREW_TAPS='homebrew/core beamoint/tap' "$root/self-update" --apply >/dev/null 2>"$temporary/legacy-tap.err" || legacy_status=$?
(( legacy_status == 1 )) || fail_test "a BeamoINT tap update exited $legacy_status"
grep -F 'brew tap --custom-remote beamoint/tap https://github.com/BeamoTech/homebrew-tap' "$temporary/legacy-tap.err" >/dev/null ||
  fail_test "a BeamoINT tap did not name the repair: $(cat "$temporary/legacy-tap.err")"
[[ ! -s "$FAKE_BREW_LOG" ]] || fail_test 'brew upgrade ran through a BeamoINT tap'
[[ "$(state_field failedError)" == *'former BeamoINT owner'* ]] || fail_test 'a BeamoINT tap failure was not recorded'
rm -f "$FAKE_TAP_ROOT/beamoint-tap/origin-url"
reset_state
FAKE_BREW_TAPS='beamoint/tap' "$root/self-update" --apply >/dev/null 2>"$temporary/legacy-tap.err" &&
  fail_test 'a beamoint tap with an unreadable remote was trusted'
printf '%s\n' 'https://github.com/BeamoTech/homebrew-tap' > "$FAKE_TAP_ROOT/beamoint-tap/origin-url"
reset_state
FAKE_BREW_TAPS='beamoint/tap' "$root/self-update" --apply >/dev/null 2>&1 || fail_test 'a repaired beamoint tap was refused'
grep -F 'upgrade ' "$FAKE_BREW_LOG" >/dev/null || fail_test 'a repaired beamoint tap was not upgraded'
write_receipt 1.3.1 scoop
printf '%s\n' 'https://github.com/ScoopInstaller/Main' > "$SCOOP/buckets/main/origin-url"
printf '%s\n' 'https://github.com/beamoint/scoop-bucket.git' > "$SCOOP/buckets/beamoint/origin-url"
reset_state; : > "$FAKE_SCOOP_LOG"
"$root/self-update" --apply >/dev/null 2>"$temporary/legacy-bucket.err" && fail_test 'a BeamoINT bucket update succeeded'
grep -F "remote set-url origin https://github.com/BeamoTech/scoop-bucket" "$temporary/legacy-bucket.err" >/dev/null ||
  fail_test "a BeamoINT bucket did not name the repair: $(cat "$temporary/legacy-bucket.err")"
[[ ! -s "$FAKE_SCOOP_LOG" ]] || fail_test 'scoop update ran with a BeamoINT bucket'
printf '%s\n' 'https://github.com/BeamoTech/scoop-bucket' > "$SCOOP/buckets/beamoint/origin-url"
reset_state
"$root/self-update" --apply >/dev/null 2>&1 || fail_test 'a repaired Scoop bucket was refused'
grep -Fx 'update claudex' "$FAKE_SCOOP_LOG" >/dev/null || fail_test 'a repaired Scoop bucket was not updated'
write_receipt 1.3.1 homebrew

# 17. A package manager that has not published the release yet leaves it
#     pending: no failure, no failure notice, and a retry at the interval.
reset_state; : > "$FAKE_BREW_LOG"
lag_output=$(FAKE_PACKAGE_VERSION=1.3.1 "$root/self-update" --apply 2>"$temporary/lag.err") ||
  fail_test "package manager lag failed the update: $(cat "$temporary/lag.err")"
[[ "$lag_output" == *'Homebrew does not offer Claudex 1.3.2 yet'* ]] || fail_test "package manager lag message: $lag_output"
[[ -z "$(state_field failedVersion)" && "$(state_field failureCount)" == 0 && "$(state_field pendingVersion)" == 1.3.2 ]] ||
  fail_test "package manager lag was recorded as a failure: $(cat "$update/state.json")"
[[ "$("$root/self-update" --status)" == *'Waiting for the package manager to offer: 1.3.2'* ]] ||
  fail_test 'status does not show the pending release'
: > "$FAKE_BREW_LOG"
CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --apply || fail_test 'background apply while pending failed'
[[ ! -s "$FAKE_BREW_LOG" ]] || fail_test 'a pending release was retried before the interval'
jq '.lastCheckedAt = 0' "$update/state.json" > "$update/state.next" && mv "$update/state.next" "$update/state.json"
CLAUDEX_UPDATE_BACKGROUND=1 "$root/self-update" --apply || fail_test 'background apply after the interval failed'
grep -F 'upgrade ' "$FAKE_BREW_LOG" >/dev/null || fail_test 'a pending release was not retried after the interval'
[[ "$(jq -r .version "$config/install.json")" == 1.3.2 && -z "$(state_field pendingVersion)" ]] ||
  fail_test 'a pending release was not installed once the manager offered it'
write_receipt 1.3.1 homebrew; reset_state
FAKE_PACKAGE_VERSION_FAIL=1 "$root/self-update" --apply >/dev/null 2>&1 && fail_test 'a failing package wrapper was treated as lag'
[[ "$(state_field failedVersion)" == 1.3.2 ]] || fail_test 'a failing package wrapper was not recorded as a failure'

(( failures == 0 )) || { printf '%s failing case(s)\n' "$failures" >&2; exit 1; }
printf '%s\n' 'self-update hardening regressions passed'
