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
output="" url=""
while (( $# > 0 )); do
  case "$1" in --output) output="$2"; shift ;; http*) url="$1" ;; esac
  shift
done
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
if [[ "${1:-}" == list ]]; then exit 0; fi
printf '%s\n' "$*" >> "$FAKE_BREW_LOG"
[[ "${FAKE_BREW_FAIL:-0}" != 1 ]] || { printf '%s\n' 'Error: simulated brew failure' >&2; exit 1; }
EOF
cat > "$fake_bin/winget" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_WINGET_LOG"
exit 0
EOF
chmod +x "$fake_bin/curl" "$fake_bin/brew" "$fake_bin/winget"

export HOME="$home" PATH="$fake_bin:$PATH" CLAUDEX_CONFIG_DIR="$config" CLAUDEX_CURL_BIN="$fake_bin/curl"
export FAKE_FIXTURES="$fixtures" FAKE_BREW_LOG="$temporary/brew.log" FAKE_WINGET_LOG="$temporary/winget.log"
export FAKE_WEB_TAG=v1.3.2
unset CLAUDEX_UPDATE_BACKGROUND CLAUDEX_TEST_MODE GITHUB_TOKEN || true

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

(( failures == 0 )) || { printf '%s failing case(s)\n' "$failures" >&2; exit 1; }
printf '%s\n' 'self-update hardening regressions passed'
