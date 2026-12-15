#!/usr/bin/env bash
set -euo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
readonly temporary="$(mktemp -d "${TMPDIR:-/tmp}/claudex-self-update-test.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
readonly home="$temporary/home"
readonly config="$home/.config/claudex"
readonly fixtures="$temporary/fixtures"
readonly fake_bin="$temporary/bin"
mkdir -p "$config" "$fixtures" "$fake_bin"

cat > "$config/install.json" <<'EOF'
{"schema":1,"version":"1.3.1","method":"homebrew","binDir":"/tmp/unused","repository":"BeamoINT/Claudex"}
EOF
cat > "$fixtures/release.json" <<'EOF'
{"tag_name":"v1.3.2","draft":false,"prerelease":false}
EOF

cat > "$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output="" url=""
while (( $# > 0 )); do
  case "$1" in --output) output="$2"; shift ;; http*) url="$1" ;; esac
  shift
done
[[ -n "$output" && -n "$url" ]]
if [[ "${FAKE_CURL_FAIL:-0}" == 1 ]]; then exit 7; fi
[[ -z "${FAKE_CURL_CALL_LOG:-}" ]] || printf '%s\n' "$url" >> "$FAKE_CURL_CALL_LOG"
case "$url" in
  */releases/latest) cp "$FAKE_FIXTURES/release.json" "$output" ;;
  */SHA256SUMS) cp "$FAKE_FIXTURES/SHA256SUMS" "$output" ;;
  *.tar.gz) cp "$FAKE_FIXTURES/release.tar.gz" "$output" ;;
  *) exit 22 ;;
esac
printf '%s' "$url"
EOF
cat > "$fake_bin/brew" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == list ]]; then
  [[ -z "${FAKE_BREW_LIST:-}" ]] || printf '%s\n' "$FAKE_BREW_LIST"
  exit 0
fi
printf '%s\n' "$*" >> "$FAKE_BREW_LOG"
EOF
cat > "$fake_bin/claudex" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --package-version) printf '%s\n' 1.3.2 ;;
  --package-setup)
    temporary="$CLAUDEX_CONFIG_DIR/.install.json.$$"
    jq '.version = "1.3.2"' "$CLAUDEX_CONFIG_DIR/install.json" > "$temporary"
    mv -f "$temporary" "$CLAUDEX_CONFIG_DIR/install.json"
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$fake_bin/curl" "$fake_bin/brew" "$fake_bin/claudex"

export HOME="$home" PATH="$fake_bin:$PATH" CLAUDEX_CONFIG_DIR="$config" CLAUDEX_CURL_BIN="$fake_bin/curl"
export FAKE_FIXTURES="$fixtures" FAKE_BREW_LOG="$temporary/brew.log"

# The updater lock must identify a specific owner generation, not only a PID.
# These source-level assertions fail on the historical PID-only lock before the
# adversarial runtime cases below exercise the complete publication protocol.
grep -F 'generation_nonce=' "$root/self-update" >/dev/null
grep -F 'identity=' "$root/self-update" >/dev/null
grep -F 'publish_lock_file' "$root/self-update" >/dev/null
grep -F 'quarantine' "$root/self-update" >/dev/null
grep -F 'function Publish-UpdateLockFile' "$root/self-update.ps1" >/dev/null
grep -F 'identity=' "$root/self-update.ps1" >/dev/null
grep -F 'generation' "$root/self-update.ps1" >/dev/null
grep -F 'quarantine' "$root/self-update.ps1" >/dev/null
grep -F 'legacy update lock owner appeared during publication' "$root/self-update.ps1" >/dev/null
grep -F 'function Test-LegacyUpdateLockOwnerValid' "$root/self-update.ps1" >/dev/null
grep -F 'function Get-UpdateLockDirectoryIdentity' "$root/self-update.ps1" >/dev/null
grep -F 'update lock directory changed during publication' "$root/self-update.ps1" >/dev/null
grep -F 'function Get-UpdateCompatibilityOwnerToken' "$root/self-update.ps1" >/dev/null
grep -F "Publish-UpdateLockFile \$compatibilityTemporary (Join-Path \$script:LockPath 'owner.json')" "$root/self-update.ps1" >/dev/null
# Without /proc (macOS) the owner identity is the process start time. ps
# prints it in the caller's locale and time zone, so a reader in another
# locale, or the same reader after a DST change, would see a live owner as
# stale. Both lock implementations pin the format; owners recorded by older
# releases in their own locale still count as live.
for identity_script in self-update claudex; do
  grep -F 'identity=$(LC_ALL=C TZ=UTC0 ps -p "$pid" -o lstart=' "$root/$identity_script" >/dev/null
  ! grep -E '^[[:space:]]*identity=\$\(ps -p' "$root/$identity_script" >/dev/null
  grep -F '"$(legacy_process_identity "$pid")" == "$identity"' "$root/$identity_script" >/dev/null
done

check_output=$("$root/self-update" --check)
[[ "$check_output" == *'Claudex 1.3.2 is available'* ]]

# The fixture receipt names the former BeamoINT owner. It must remain a trusted
# installation, but release lookups always use the canonical BeamoTech
# repository because the former owner name is no longer controlled.
FAKE_CURL_CALL_LOG="$temporary/repository-calls.log" "$root/self-update" --check >/dev/null
grep -Fx 'https://api.github.com/repos/BeamoTech/Claudex/releases/latest' "$temporary/repository-calls.log" >/dev/null
! grep -F 'BeamoINT' "$temporary/repository-calls.log" >/dev/null
legacy_receipt=$(cat "$config/install.json")
jq -c '.repository = "BeamoTech/Claudex"' <<< "$legacy_receipt" > "$config/install.json"
[[ "$("$root/self-update" --check)" == *'Claudex 1.3.2 is available'* ]]
jq -c '.repository = "Someone/Claudex"' <<< "$legacy_receipt" > "$config/install.json"
if "$root/self-update" --check >/dev/null 2>"$temporary/untrusted-repository.err"; then
  printf '%s\n' 'expected an unknown receipt repository to be rejected' >&2
  exit 1
fi
grep -F 'install receipt names an untrusted release repository' "$temporary/untrusted-repository.err" >/dev/null
printf '%s\n' "$legacy_receipt" > "$config/install.json"
jq -e '.currentVersion == "1.3.1" and .availableVersion == "1.3.2" and .failureCount == 0' \
  "$config/update/claudex/state.json" >/dev/null

status_output=$("$root/self-update" --status)
[[ "$status_output" == *'Claudex: 1.3.1'* && "$status_output" == *'Install method: homebrew'* && "$status_output" == *'Available: 1.3.2'* ]]

wait_for_file() {
  local path="$1" attempt
  for attempt in {1..500}; do [[ -e "$path" ]] && return 0; sleep 0.02; done
  printf 'timed out waiting for %s\n' "$path" >&2
  return 1
}

# A foreground updater that cannot take the lock reports the running update
# and fails; it never exits as if it had checked.
expect_busy() {
  local status="$1" stderr_file="$2"
  if (( status != 0 )) && grep -F 'another Claudex update is already running' "$stderr_file" >/dev/null; then return 0; fi
  printf 'expected a busy lock result, got status %s: %s\n' "$status" "$(cat "$stderr_file")" >&2
  return 1
}
# Where scheduling decides whether a contender wins after the owner releases,
# either outcome is valid, but a failure must still be the busy report.
allow_busy() {
  (( $1 == 0 )) || expect_busy "$@"
}

lock="$config/update/claudex/lock"
lock_base=(CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_PROCESS_IDENTITY=self-update-test-identity CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS=12)

# A creator paused after mkdir cannot publish into a replacement B generation.
rm -rf "$lock" "$lock".quarantine.*
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_MKDIR_READY="$temporary/aba-a-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_MKDIR_CONTINUE="$temporary/aba-a-continue" \
  "$root/self-update" --check >"$temporary/aba-a.stdout" 2>"$temporary/aba-a.stderr" &
aba_a=$!
wait_for_file "$temporary/aba-a-ready"
touch -t 200001010000 "$lock"
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY="$temporary/aba-b-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE="$temporary/aba-b-continue" \
  "$root/self-update" --check >"$temporary/aba-b.stdout" 2>"$temporary/aba-b.stderr" &
aba_b=$!
wait_for_file "$temporary/aba-b-ready"
aba_b_nonce=$(awk -F= '$1 == "nonce" { print $2; exit }' "$lock/owner")
: > "$temporary/aba-a-continue"
status=0; wait "$aba_a" || status=$?
expect_busy "$status" "$temporary/aba-a.stderr"
[[ "$(awk -F= '$1 == "nonce" { print $2; exit }' "$lock/owner")" == "$aba_b_nonce" ]]
: > "$temporary/aba-b-continue"
wait "$aba_b"
[[ ! -e "$lock" ]] && ! compgen -G "$lock.quarantine.*" >/dev/null

# A creator from the new protocol can resume after an old-format B replaced
# its empty directory. Its partial generation must be withdrawn without
# deleting B's plain-PID owner record.
rm -rf "$lock" "$lock".quarantine.* "$temporary/mixed-a-curl"
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/mixed-a-curl" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_MKDIR_READY="$temporary/mixed-a-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_MKDIR_CONTINUE="$temporary/mixed-a-continue" \
  "$root/self-update" --check >"$temporary/mixed-a.stdout" 2>"$temporary/mixed-a.stderr" &
mixed_a=$!
wait_for_file "$temporary/mixed-a-ready"
mv "$lock" "$config/update/claudex/abandoned-mixed-a"
mkdir "$lock"
printf '%s\n' "$$" > "$lock/owner"
rm -rf "$config/update/claudex/abandoned-mixed-a"
: > "$temporary/mixed-a-continue"
status=0; wait "$mixed_a" || status=$?
expect_busy "$status" "$temporary/mixed-a.stderr"
[[ "$(<"$lock/owner")" == "$$" ]]
[[ ! -e "$lock/generation" && ! -e "$temporary/mixed-a-curl" ]]
! compgen -G "$lock.quarantine.*" >/dev/null
rm -rf "$lock"

# Directory identity closes the earlier old-B publication window: B can
# replace A's directory and pause before writing its legacy owner record, and A
# still must not publish into or delete B's empty replacement directory.
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/empty-b-curl" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_MKDIR_READY="$temporary/empty-b-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_MKDIR_CONTINUE="$temporary/empty-b-continue" \
  "$root/self-update" --check >"$temporary/empty-b.stdout" 2>"$temporary/empty-b.stderr" &
empty_b_a=$!
wait_for_file "$temporary/empty-b-ready"
mv "$lock" "$config/update/claudex/abandoned-empty-b-a"
mkdir "$lock"
rm -rf "$config/update/claudex/abandoned-empty-b-a"
: > "$temporary/empty-b-continue"
status=0; wait "$empty_b_a" || status=$?
expect_busy "$status" "$temporary/empty-b.stderr"
[[ -d "$lock" && ! -e "$lock/generation" && ! -e "$lock/owner" && ! -e "$temporary/empty-b-curl" ]]
printf '%s\n' "$$" > "$lock/owner"
[[ "$(<"$lock/owner")" == "$$" ]]
rm -rf "$lock"

# Crash recovery must apply the same mixed-version rule. A quarantine left
# with A's generation and a live plain-PID B owner restores B, not deletes it.
mixed_barrier="$lock.quarantine.synthetic-live-legacy"
mkdir "$mixed_barrier"
printf '%s\n' injected-a > "$mixed_barrier/generation"
printf '%s\n' "$$" > "$mixed_barrier/owner"
touch -t 200001010000 "$mixed_barrier"
status=0
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/mixed-barrier-curl" \
  "$root/self-update" --check >/dev/null 2>"$temporary/mixed-barrier.stderr" || status=$?
expect_busy "$status" "$temporary/mixed-barrier.stderr"
[[ "$(<"$lock/owner")" == "$$" ]]
[[ ! -e "$lock/generation" && ! -e "$temporary/mixed-barrier-curl" ]]
! compgen -G "$lock.quarantine.*" >/dev/null
rm -rf "$lock"

# X may precheck a dead generation, but if Y acquires before X renames then the
# moved Y generation becomes an acquisition barrier. Z cannot enter, and X
# must restore exactly the nonce it actually moved.
rm -rf "$lock" "$lock".quarantine.*
mkdir "$lock"
printf '%s\n' x > "$lock/generation"
printf 'pid=99999999\nidentity=dead\nnonce=x\n' > "$lock/owner"
touch -t 200001010000 "$lock"
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_BEFORE_RENAME_READY="$temporary/aba-x-before" \
  CLAUDEX_TEST_UPDATE_LOCK_BEFORE_RENAME_CONTINUE="$temporary/aba-x-before-continue" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_RENAME_READY="$temporary/aba-x-after" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_RENAME_CONTINUE="$temporary/aba-x-after-continue" \
  "$root/self-update" --check >"$temporary/aba-x.stdout" 2>"$temporary/aba-x.stderr" &
aba_x=$!
wait_for_file "$temporary/aba-x-before"
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY="$temporary/aba-y-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE="$temporary/aba-y-continue" \
  "$root/self-update" --check >"$temporary/aba-y.stdout" 2>"$temporary/aba-y.stderr" &
aba_y=$!
wait_for_file "$temporary/aba-y-ready"
aba_y_nonce=$(awk -F= '$1 == "nonce" { print $2; exit }' "$lock/owner")
: > "$temporary/aba-x-before-continue"
wait_for_file "$temporary/aba-x-after"
status=0
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/aba-z-curl" \
  "$root/self-update" --check >"$temporary/aba-z.stdout" 2>"$temporary/aba-z.stderr" || status=$?
expect_busy "$status" "$temporary/aba-z.stderr"
[[ ! -e "$temporary/aba-z-curl" ]]
if [[ -r "$lock/owner" ]]; then grep -F "nonce=$aba_y_nonce" "$lock/owner" >/dev/null
else grep -R -F "nonce=$aba_y_nonce" "$lock".quarantine.*/* >/dev/null; fi
: > "$temporary/aba-x-after-continue"
for _ in {1..500}; do
  [[ -r "$lock/owner" ]] && [[ "$(awk -F= '$1 == "nonce" { print $2; exit }' "$lock/owner")" == "$aba_y_nonce" ]] && break
  sleep 0.02
done
[[ "$(awk -F= '$1 == "nonce" { print $2; exit }' "$lock/owner")" == "$aba_y_nonce" ]]
: > "$temporary/aba-y-continue"
wait "$aba_y"
status=0; wait "$aba_x" || status=$?
allow_busy "$status" "$temporary/aba-x.stderr"
[[ ! -e "$lock" ]] && ! compgen -G "$lock.quarantine.*" >/dev/null

# If X pauses after moving Y, Y recognizes its exact nonce in quarantine,
# restores itself, finishes, and releases only its own generation.
rm -rf "$lock" "$lock".quarantine.*
mkdir "$lock"
printf '%s\n' x-self > "$lock/generation"
printf 'pid=99999999\nidentity=dead\nnonce=x-self\n' > "$lock/owner"
touch -t 200001010000 "$lock"
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_BEFORE_RENAME_READY="$temporary/self-x-before" \
  CLAUDEX_TEST_UPDATE_LOCK_BEFORE_RENAME_CONTINUE="$temporary/self-x-before-continue" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_RENAME_READY="$temporary/self-x-after" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_RENAME_CONTINUE="$temporary/self-x-after-continue" \
  "$root/self-update" --check >"$temporary/self-x.stdout" 2>"$temporary/self-x.stderr" &
self_x=$!
wait_for_file "$temporary/self-x-before"
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY="$temporary/self-y-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE="$temporary/self-y-continue" \
  CLAUDEX_TEST_UPDATE_LOCK_SELF_RECOVERED_FILE="$temporary/self-y-recovered" \
  "$root/self-update" --check >"$temporary/self-y.stdout" 2>"$temporary/self-y.stderr" &
self_y=$!
wait_for_file "$temporary/self-y-ready"
: > "$temporary/self-x-before-continue"
wait_for_file "$temporary/self-x-after"
: > "$temporary/self-y-continue"
wait_for_file "$temporary/self-y-recovered"
wait "$self_y"
: > "$temporary/self-x-after-continue"
status=0; wait "$self_x" || status=$?
allow_busy "$status" "$temporary/self-x.stderr"
[[ ! -e "$lock" ]] && ! compgen -G "$lock.quarantine.*" >/dev/null

# A stale process exit hook cannot remove a replacement generation.
env "${lock_base[@]}" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY="$temporary/exit-ready" \
  CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE="$temporary/exit-continue" \
  "$root/self-update" --check >"$temporary/exit.stdout" 2>"$temporary/exit.stderr" &
exit_owner=$!
wait_for_file "$temporary/exit-ready"
mv "$lock" "$config/update/claudex/displaced-lock"
mkdir "$lock"
printf '%s\n' replacement > "$lock/generation"
printf 'pid=%s\nidentity=%s\nnonce=replacement\n' "$$" self-update-test-identity > "$lock/owner"
: > "$temporary/exit-continue"
status=0; wait "$exit_owner" || status=$?
allow_busy "$status" "$temporary/exit.stderr"
grep -F 'nonce=replacement' "$lock/owner" >/dev/null
rm -rf "$lock" "$config/update/claudex/displaced-lock"

# Dead owners and live reused PIDs with a mismatched start identity are both
# reclaimable. A recent legacy ownerless lock remains conservative until its
# transition threshold expires.
for stale_kind in dead reused; do
  rm -rf "$lock" "$lock".quarantine.* "$temporary/$stale_kind-curl"
  mkdir "$lock"
  printf '%s\n' "$stale_kind" > "$lock/generation"
  if [[ "$stale_kind" == dead ]]; then owner_pid=99999999; owner_identity=dead
  else owner_pid=$$; owner_identity=old-process-start; fi
  printf 'pid=%s\nidentity=%s\nnonce=%s\n' "$owner_pid" "$owner_identity" "$stale_kind" > "$lock/owner"
  touch -t 200001010000 "$lock"
  env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/$stale_kind-curl" "$root/self-update" --check >/dev/null
  [[ -s "$temporary/$stale_kind-curl" && ! -e "$lock" ]]
done

# Current owners remain recognizable to the previous Bash release even after
# its stale threshold. The legacy model reads the numeric first line, while the
# current contender validates the keyed generation and start identity.
rm -rf "$lock" "$temporary/live-new-curl"
mkdir "$lock"
printf '%s\n' live-new > "$lock/generation"
printf '%s\npid=%s\nidentity=%s\nnonce=live-new\n' "$$" "$$" self-update-test-identity > "$lock/owner"
touch -t 200001010000 "$lock"
legacy_visible_pid=$(head -n 1 "$lock/owner")
[[ "$legacy_visible_pid" == "$$" ]] && kill -0 "$legacy_visible_pid" 2>/dev/null
status=0
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/live-new-curl" "$root/self-update" --check \
  >/dev/null 2>"$temporary/live-new.stderr" || status=$?
expect_busy "$status" "$temporary/live-new.stderr"
[[ ! -e "$temporary/live-new-curl" && -r "$lock/owner" && -r "$lock/generation" ]]
rm -rf "$lock"

rm -rf "$lock" "$temporary/legacy-curl"
mkdir "$lock"
status=0
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/legacy-curl" "$root/self-update" --check \
  >/dev/null 2>"$temporary/legacy.stderr" || status=$?
expect_busy "$status" "$temporary/legacy.stderr"
[[ ! -e "$temporary/legacy-curl" && -d "$lock" ]]
touch -t 200001010000 "$lock"
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/legacy-curl" "$root/self-update" --check >/dev/null
[[ -s "$temporary/legacy-curl" && ! -e "$lock" ]]
rm -f "$temporary/legacy-live-curl"
mkdir "$lock"
printf '%s\n' "$$" > "$lock/owner"
touch -t 200001010000 "$lock"
status=0
env "${lock_base[@]}" FAKE_CURL_CALL_LOG="$temporary/legacy-live-curl" "$root/self-update" --check \
  >/dev/null 2>"$temporary/legacy-live.stderr" || status=$?
expect_busy "$status" "$temporary/legacy-live.stderr"
[[ ! -e "$temporary/legacy-live-curl" && -r "$lock/owner" ]]
rm -rf "$lock"

# Hardlink denial uses exclusive creation, while an interrupted publication
# removes only its incomplete directory and never enters the update section.
env "${lock_base[@]}" CLAUDEX_TEST_FORCE_HARDLINK_FAILURE=1 \
  FAKE_CURL_CALL_LOG="$temporary/fallback-curl" "$root/self-update" --check >/dev/null
[[ -s "$temporary/fallback-curl" && ! -e "$lock" ]] && ! compgen -G "$lock.quarantine.*" >/dev/null
status=0
env "${lock_base[@]}" CLAUDEX_TEST_FORCE_PUBLICATION_FAILURE=1 \
  FAKE_CURL_CALL_LOG="$temporary/incomplete-curl" "$root/self-update" --check >/dev/null 2>"$temporary/incomplete.stderr" || status=$?
expect_busy "$status" "$temporary/incomplete.stderr"
[[ ! -e "$temporary/incomplete-curl" && ! -e "$lock" ]] && ! compgen -G "$lock.quarantine.*" >/dev/null

# A contending updater must not fall through and apply cached state without
# owning the update lock.
mkdir -p "$config/update/claudex/lock"
printf '%s\n' "$$" > "$config/update/claudex/lock/owner"
before_manager_calls=0
[[ ! -r "$temporary/brew.log" ]] || before_manager_calls=$(wc -l < "$temporary/brew.log" | tr -d ' ')
status=0
"$root/self-update" --apply >/dev/null 2>"$temporary/contending-apply.stderr" || status=$?
expect_busy "$status" "$temporary/contending-apply.stderr"
after_manager_calls=0
[[ ! -r "$temporary/brew.log" ]] || after_manager_calls=$(wc -l < "$temporary/brew.log" | tr -d ' ')
[[ "$after_manager_calls" == "$before_manager_calls" ]]
rm -rf "$config/update/claudex/lock"

# A tap added before the move keeps its local beamoint name and is upgraded in
# place; otherwise the canonical BeamoTech tap is used.
FAKE_BREW_LIST=$'other/tap/claudex\nbeamoint/tap/claudex' "$root/self-update" --apply >/dev/null
grep -Fx 'upgrade beamoint/tap/claudex' "$temporary/brew.log" >/dev/null
jq -c '.version = "1.3.1"' "$config/install.json" > "$config/install.json.tmp"
mv -f "$config/install.json.tmp" "$config/install.json"
: > "$temporary/brew.log"
"$root/self-update" --apply >/dev/null
grep -Fx 'upgrade beamotech/tap/claudex' "$temporary/brew.log" >/dev/null

# A prerelease is never accepted on the stable channel.
cat > "$fixtures/release.json" <<'EOF'
{"tag_name":"v2.0.0-beta.1","draft":false,"prerelease":true}
EOF
if "$root/self-update" --check >"$temporary/prerelease.stdout" 2>"$temporary/prerelease.stderr"; then
  printf '%s\n' 'expected prerelease metadata to be rejected' >&2
  exit 1
fi

# Offline background checks are silent and write a bounded retry time instead
# of retrying on every launch.
export FAKE_CURL_FAIL=1 CLAUDEX_UPDATE_BACKGROUND=1
"$root/self-update" --check --background >"$temporary/offline.stdout" 2>"$temporary/offline.stderr" || true
[[ ! -s "$temporary/offline.stdout" && ! -s "$temporary/offline.stderr" ]]
jq -e '.failureCount >= 1 and .nextAttemptAt > .lastCheckedAt' "$config/update/claudex/state.json" >/dev/null

# Unsafe archive paths are rejected before the installer can run.
unset FAKE_CURL_FAIL CLAUDEX_UPDATE_BACKGROUND
cat > "$config/install.json" <<EOF
{"schema":1,"version":"1.3.1","method":"archive","binDir":"$temporary/install-bin","repository":"BeamoINT/Claudex"}
EOF
cat > "$fixtures/release.json" <<'EOF'
{"tag_name":"v1.3.2","draft":false,"prerelease":false}
EOF
mkdir -p "$temporary/archive-source/claudex-1.3.2"
ln -s ../../outside "$temporary/archive-source/claudex-1.3.2/unsafe-link"
tar -czf "$fixtures/release.tar.gz" -C "$temporary/archive-source" claudex-1.3.2
if command -v sha256sum >/dev/null 2>&1; then digest=$(sha256sum "$fixtures/release.tar.gz" | awk '{print $1}')
else digest=$(shasum -a 256 "$fixtures/release.tar.gz" | awk '{print $1}'); fi
printf '%s  %s\n' "$digest" 'claudex-1.3.2.tar.gz' > "$fixtures/SHA256SUMS"
if "$root/self-update" --apply >"$temporary/unsafe.stdout" 2>"$temporary/unsafe.stderr"; then
  printf '%s\n' 'expected unsafe release archive to be rejected' >&2
  exit 1
fi
grep -F 'unsafe paths or file types' "$temporary/unsafe.stderr" >/dev/null
[[ ! -e "$temporary/payload" ]]

# A checksum-valid archive without the now-required bridge is rejected before
# any installer or managed file can run.
rm -rf "$temporary/archive-source"
mkdir -p "$temporary/archive-source/claudex-1.3.2"
printf '%s\n' '{"version":"1.3.2"}' > "$temporary/archive-source/claudex-1.3.2/package.json"
for script in install.sh claudex self-update; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$temporary/archive-source/claudex-1.3.2/$script"
  chmod +x "$temporary/archive-source/claudex-1.3.2/$script"
done
tar -czf "$fixtures/release.tar.gz" -C "$temporary/archive-source" claudex-1.3.2
if command -v sha256sum >/dev/null 2>&1; then digest=$(sha256sum "$fixtures/release.tar.gz" | awk '{print $1}')
else digest=$(shasum -a 256 "$fixtures/release.tar.gz" | awk '{print $1}'); fi
printf '%s  %s\n' "$digest" 'claudex-1.3.2.tar.gz' > "$fixtures/SHA256SUMS"
if "$root/self-update" --apply >"$temporary/missing-bridge.stdout" 2>"$temporary/missing-bridge.stderr"; then
  printf '%s\n' 'expected release without a skill bridge to be rejected' >&2
  exit 1
fi
grep -F 'release archive is missing its skill bridge' "$temporary/missing-bridge.stderr" >/dev/null
[[ "$(grep -cF 'release archive is missing its skill bridge' "$temporary/missing-bridge.stderr")" == 1 ]]
# A failed apply is recorded like a failed check so status explains it.
jq -e '.failureCount >= 1 and .lastError == "release archive is missing its skill bridge"' \
  "$config/update/claudex/state.json" >/dev/null
"$root/self-update" --status | grep -F 'release archive is missing its skill bridge' >/dev/null

# Every shipped shell entrypoint is syntax-checked as its own script. Passing
# additional paths to one `bash -n` invocation only treats them as arguments
# and previously allowed a broken launcher to be installed.
rm -rf "$temporary/archive-source"
mkdir -p "$temporary/archive-source/claudex-1.3.2"
printf '%s\n' '{"version":"1.3.2"}' > "$temporary/archive-source/claudex-1.3.2/package.json"
for script in bootstrap.sh install.sh codex-session self-update statusline usage-limit; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$temporary/archive-source/claudex-1.3.2/$script"
done
printf '%s\n' '#!/bin/sh' 'exit 0' > "$temporary/archive-source/claudex-1.3.2/install.zsh"
printf '%s\n' '#!/usr/bin/env bash' 'if then' > "$temporary/archive-source/claudex-1.3.2/claudex"
printf '%s\n' "'use strict';" > "$temporary/archive-source/claudex-1.3.2/skill-bridge.cjs"
chmod +x "$temporary/archive-source/claudex-1.3.2/"{bootstrap.sh,install.sh,install.zsh,claudex,codex-session,self-update,statusline,usage-limit}
tar -czf "$fixtures/release.tar.gz" -C "$temporary/archive-source" claudex-1.3.2
if command -v sha256sum >/dev/null 2>&1; then digest=$(sha256sum "$fixtures/release.tar.gz" | awk '{print $1}')
else digest=$(shasum -a 256 "$fixtures/release.tar.gz" | awk '{print $1}'); fi
printf '%s  %s\n' "$digest" 'claudex-1.3.2.tar.gz' > "$fixtures/SHA256SUMS"
if "$root/self-update" --apply >"$temporary/syntax.stdout" 2>"$temporary/syntax.stderr"; then
  printf '%s\n' 'expected a syntax-broken launcher to be rejected' >&2
  exit 1
fi
grep -F 'release shell entrypoint failed validation: claudex' "$temporary/syntax.stderr" >/dev/null

# A failed archive installer restores every prior managed file and removes any
# managed file that did not exist before the attempt.
rm -rf "$temporary/archive-source"
mkdir -p "$temporary/archive-source/claudex-1.3.2" "$temporary/install-bin"
printf '%s\n' old-statusline > "$config/statusline"
rm -f "$config/self-update" "$config/skill-bridge.cjs"
cat > "$temporary/archive-source/claudex-1.3.2/package.json" <<'EOF'
{"version":"1.3.2"}
EOF
cat > "$temporary/archive-source/claudex-1.3.2/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' partial-statusline > "$CLAUDEX_CONFIG_DIR/statusline"
printf '%s\n' partial-updater > "$CLAUDEX_CONFIG_DIR/self-update"
printf '%s\n' partial-skill-bridge > "$CLAUDEX_CONFIG_DIR/skill-bridge.cjs"
exit 23
EOF
cat > "$temporary/archive-source/claudex-1.3.2/claudex" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$temporary/archive-source/claudex-1.3.2/self-update" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
for script in bootstrap.sh codex-session statusline usage-limit; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$temporary/archive-source/claudex-1.3.2/$script"
done
printf '%s\n' '#!/bin/sh' 'exit 0' > "$temporary/archive-source/claudex-1.3.2/install.zsh"
cat > "$temporary/archive-source/claudex-1.3.2/skill-bridge.cjs" <<'EOF'
'use strict';
EOF
chmod +x "$temporary/archive-source/claudex-1.3.2/install.sh" \
  "$temporary/archive-source/claudex-1.3.2/claudex" \
  "$temporary/archive-source/claudex-1.3.2/self-update" \
  "$temporary/archive-source/claudex-1.3.2/bootstrap.sh" \
  "$temporary/archive-source/claudex-1.3.2/codex-session" \
  "$temporary/archive-source/claudex-1.3.2/statusline" \
  "$temporary/archive-source/claudex-1.3.2/usage-limit" \
  "$temporary/archive-source/claudex-1.3.2/install.zsh"
tar -czf "$fixtures/release.tar.gz" -C "$temporary/archive-source" claudex-1.3.2
if command -v sha256sum >/dev/null 2>&1; then digest=$(sha256sum "$fixtures/release.tar.gz" | awk '{print $1}')
else digest=$(shasum -a 256 "$fixtures/release.tar.gz" | awk '{print $1}'); fi
printf '%s  %s\n' "$digest" 'claudex-1.3.2.tar.gz' > "$fixtures/SHA256SUMS"
if "$root/self-update" --apply >"$temporary/rollback.stdout" 2>"$temporary/rollback.stderr"; then
  printf '%s\n' 'expected failed archive installer to roll back' >&2
  exit 1
fi
grep -F 'restored the previous managed files' "$temporary/rollback.stderr" >/dev/null
[[ "$(<"$config/statusline")" == old-statusline ]]
[[ ! -e "$config/self-update" ]]
[[ ! -e "$config/skill-bridge.cjs" ]]

printf '%s\n' 'self-update regressions passed'
