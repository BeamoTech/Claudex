#!/usr/bin/env bash
# End to end archive update on Unix: install Claudex with the real installer,
# build a newer release with the real release builder, and apply it with the
# installed updater while a launcher session is still running. Nothing here
# touches the network.
#
# CLAUDEX_TEST_OLD_RELEASE_ROOT may name an extracted older release (for
# example `git archive v1.6.4`); its updater and launcher then perform the
# update, which checks that already published releases can update.
set -euo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
# Canonicalize: macOS sets TMPDIR with a trailing slash, and the installer
# normalizes the resulting double slash, so exact path comparisons below would
# otherwise never match.
readonly temporary="$(CDPATH= cd -- "$(mktemp -d "${TMPDIR:-/tmp}/claudex-release-upgrade.XXXXXX")" && pwd -P)"
probe_pid=""
cleanup() {
  [[ -z "$probe_pid" ]] || kill "$probe_pid" 2>/dev/null || true
  rm -rf "$temporary"
}
trap cleanup EXIT
fail_test() { printf 'release upgrade: %s\n' "$*" >&2; exit 1; }

for tool in jq node tar unzip; do command -v "$tool" >/dev/null 2>&1 || fail_test "$tool is required"; done
readonly old_root="${CLAUDEX_TEST_OLD_RELEASE_ROOT:-$root}"
readonly home="$temporary/home"
readonly config="$home/.config/claudex"
readonly bin_dir="$home/.local/bin"
readonly fake_bin="$temporary/bin"
mkdir -p "$home/.codex" "$fake_bin"

cat > "$fake_bin/claude" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --help) printf '%s\n' 'Usage: claude [options]' '  --version' ;;
  --version) printf '%s\n' '2.9.0 (Claude Code)' ;;
  mcp)
    # A maintenance session the launcher waits on, like an interactive one.
    if [[ -n "${PROBE_READY:-}" ]]; then
      printf '%s\n' mcp >> "$PROBE_READY.calls"
      : > "$PROBE_READY"
      for _ in $(seq 1 1500); do [[ -e "$PROBE_RELEASE" ]] && break; sleep 0.02; done
    fi
    printf '%s\n' 'No MCP servers configured.' ;;
  *) exit 0 ;;
esac
EOF
cat > "$fake_bin/codex" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  'login status') printf '%s\n' 'Not logged in' >&2; exit 1 ;;
  *) exit 1 ;;
esac
EOF
cat > "$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output="" url=""
while (( $# > 0 )); do
  case "$1" in --output|-o) output="$2"; shift ;; http*) url="$1" ;; esac
  shift
done
printf '%s\n' "$url" >> "$FAKE_CURL_LOG"
case "$url" in
  https://api.github.com/repos/*/releases/latest)
    jq -n --arg tag "v$FAKE_RELEASE_VERSION" '{tag_name:$tag, draft:false, prerelease:false}' > "$output" ;;
  */releases/download/v*/claudex-*.tar.gz|*/releases/download/v*/SHA256SUMS)
    cp "$FAKE_RELEASE_DIR/${url##*/}" "$output" ;;
  *) exit 22 ;;
esac
printf '%s' "$url"
EOF
chmod +x "$fake_bin/claude" "$fake_bin/codex" "$fake_bin/curl"

base_env=(HOME="$home" PATH="$fake_bin:$PATH" CLAUDEX_CURL_BIN="$fake_bin/curl" FAKE_CURL_LOG="$temporary/curl.log")
install_env=(CLAUDEX_INSTALL_METHOD=archive CLAUDEX_BIN_DIR="$bin_dir" CLAUDEX_SKIP_DEPENDENCY_INSTALL=1
  CLAUDEX_SKIP_SERVICE_START=1 CLAUDEX_SKIP_CLAUDE_UPDATE=1 CLAUDEX_PROXY_TOKEN=release-upgrade-token)

# 1. Install the current tree with the real installer.
env "${base_env[@]}" "${install_env[@]}" bash "$root/install.sh" >"$temporary/install.out" 2>&1 ||
  { cat "$temporary/install.out" >&2; fail_test 'initial install failed'; }
[[ -x "$bin_dir/claudex" && -x "$config/self-update" ]] || fail_test 'initial install is incomplete'

# 2. A late installer failure restores the previous files by renaming them into
#    place, never by rewriting a file a running session may be reading.
mkdir -p "$temporary/install-shim"
cat > "$temporary/install-shim/install" <<EOF
#!/usr/bin/env bash
"$(command -v install)" "\$@" || exit
destination="\${!#}"
[[ "\$destination" != "$bin_dir/claudex" && "\$destination" != "$bin_dir/.claudex.tmp."* ]] || ls -i "\$destination" | awk '{print \$1}' > "$temporary/installed-launcher-inode"
EOF
chmod +x "$temporary/install-shim/install"
launcher_before=$(cat "$bin_dir/claudex")
if env "${base_env[@]}" "${install_env[@]}" PATH="$temporary/install-shim:$fake_bin:$PATH" CLAUDEX_INSTALL_METHOD=invalid \
    bash "$root/install.sh" >/dev/null 2>"$temporary/install-rollback.err"; then
  fail_test 'injected installer failure succeeded'
fi
grep -F 'restored the previous managed installation' "$temporary/install-rollback.err" >/dev/null ||
  { cat "$temporary/install-rollback.err" >&2; fail_test 'installer rollback was not reported'; }
[[ -s "$temporary/installed-launcher-inode" ]] || fail_test 'installer shim did not observe the launcher'
[[ "$(cat "$bin_dir/claudex")" == "$launcher_before" ]] || fail_test 'installer rollback did not restore the launcher'
[[ "$(ls -i "$bin_dir/claudex" | awk '{print $1}')" != "$(cat "$temporary/installed-launcher-inode")" ]] ||
  fail_test 'installer rollback rewrote the launcher in place'

# 3. Give the install a receipt from before the move to BeamoTech, and
#    optionally replace the updater and launcher with an older release's.
#    Updaters from that time reject a receipt naming any other repository
#    after they run the new installer.
old_version=$(jq -r .version "$old_root/package.json")
old_repository=BeamoINT/Claudex
if [[ "$old_root" != "$root" ]]; then
  old_repository=$(sed -n 's/^readonly repository="\(.*\)"$/\1/p' "$old_root/self-update")
  install -m 755 "$old_root/self-update" "$config/self-update"
  install -m 755 "$old_root/claudex" "$bin_dir/claudex"
fi
jq --arg version "$old_version" --arg repository "$old_repository" '.version = $version | .repository = $repository' \
  "$config/install.json" > "$config/install.json.next"
mv -f "$config/install.json.next" "$config/install.json"

# 4. Build a newer release from this tree with a launcher whose layout
#    differs from the running one, as any real release does.
current_version=$(jq -r .version "$root/package.json")
IFS=. read -r major minor patch <<< "$current_version"
new_version="$major.$minor.$(( patch + 1 ))"
source_copy="$temporary/source"
mkdir -p "$source_copy"
tar -C "$root" --exclude=./.git --exclude=./dist --exclude=./node_modules -cf - . | tar -C "$source_copy" -xf -
jq --arg version "$new_version" '.version = $version' "$source_copy/package.json" > "$source_copy/package.json.next"
mv -f "$source_copy/package.json.next" "$source_copy/package.json"
{
  head -n 1 "$root/claudex"
  for line in $(seq 1 80); do printf '# Release upgrade fixture line %s shifts every later byte of the launcher.\n' "$line"; done
  tail -n +2 "$root/claudex"
} > "$source_copy/claudex"
chmod 755 "$source_copy/claudex"
bash "$source_copy/scripts/build-release.sh" "$new_version" >"$temporary/build.out" 2>&1 ||
  { cat "$temporary/build.out" >&2; fail_test 'release build failed'; }
release_dir="$source_copy/dist"
staged_release="$release_dir/claudex-$new_version"

# 5. Start a session through the installed launcher and keep it running while
#    the update replaces the launcher underneath it.
env "${base_env[@]}" CLAUDEX_SKIP_AUTO_UPDATE=1 PROBE_READY="$temporary/probe-ready" PROBE_RELEASE="$temporary/probe-release" \
  bash "$bin_dir/claudex" mcp list >"$temporary/probe.out" 2>"$temporary/probe.err" &
probe_pid=$!
for _ in $(seq 1 1500); do [[ -e "$temporary/probe-ready" ]] && break; sleep 0.02; done
[[ -e "$temporary/probe-ready" ]] || fail_test 'running launcher probe did not start'

# 6. Apply the update with the installed updater. Files a running bash may be
#    reading must be replaced by a new inode (unlink or rename), never
#    rewritten in place.
launcher_inode=$(ls -i "$bin_dir/claudex" | awk '{print $1}')
updater_inode=$(ls -i "$config/self-update" | awk '{print $1}')
apply_status=0
env "${base_env[@]}" FAKE_RELEASE_VERSION="$new_version" FAKE_RELEASE_DIR="$release_dir" \
  "$config/self-update" --apply >"$temporary/apply.out" 2>"$temporary/apply.err" || apply_status=$?
(( apply_status == 0 )) || { cat "$temporary/apply.out" "$temporary/apply.err" >&2; fail_test "update exited $apply_status"; }
grep -F "Updated Claudex to $new_version" "$temporary/apply.out" >/dev/null || fail_test 'update success was not reported'
jq -e --arg version "$new_version" --arg repository "$old_repository" \
  '.version == $version and .method == "archive" and .repository == $repository' \
  "$config/install.json" >/dev/null || fail_test 'receipt does not name the new release with its original repository spelling'
cmp -s "$bin_dir/claudex" "$staged_release/claudex" || fail_test 'launcher was not replaced by the new release'
cmp -s "$config/self-update" "$staged_release/self-update" || fail_test 'updater was not replaced by the new release'
[[ "$(ls -i "$bin_dir/claudex" | awk '{print $1}')" != "$launcher_inode" ]] || fail_test 'update rewrote the running launcher in place'
[[ "$(ls -i "$config/self-update" | awk '{print $1}')" != "$updater_inode" ]] || fail_test 'update rewrote the running updater in place'
grep -Fx "https://github.com/BeamoTech/Claudex/releases/download/v$new_version/SHA256SUMS" "$temporary/curl.log" >/dev/null ||
  grep -F "/releases/download/v$new_version/SHA256SUMS" "$temporary/curl.log" >/dev/null || fail_test 'checksums were not fetched'

touch "$temporary/probe-release"
probe_status=0
wait "$probe_pid" || probe_status=$?
probe_pid=""
(( probe_status == 0 )) || { cat "$temporary/probe.err" >&2; fail_test "running launcher exited $probe_status after the update"; }
grep -F 'No MCP servers configured.' "$temporary/probe.out" >/dev/null || fail_test 'running launcher lost its output'
# Reading the replaced file at the old offset would replay or skip launcher
# code; Claude must have been started exactly once.
[[ "$(wc -l < "$temporary/probe-ready.calls" | tr -d ' ')" == 1 ]] ||
  fail_test 'running launcher replayed code from the new release'
! grep -Ei 'syntax error|command not found|unexpected' "$temporary/probe.err" >/dev/null ||
  { cat "$temporary/probe.err" >&2; fail_test 'running launcher executed bytes from the new release'; }

# 7. The updated install reports and announces the new release, leaves no
#    staging files, and a repeat check finds nothing newer.
status=$(env "${base_env[@]}" "$config/self-update" --status)
[[ "$status" == *"Claudex: $new_version"* && "$status" == *"Last applied: $new_version"* ]] ||
  fail_test "status after update: $status"
leftover=$(find "$config/update/claudex" -mindepth 1 -maxdepth 1 \( -name 'stage.*' -o -name 'rollback.*' -o -name '*.tar.gz.*' -o -name 'SHA256SUMS.*' -o -name lock \) -print -quit)
[[ -z "$leftover" ]] || fail_test "update left $leftover"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$temporary/noop-helper"
chmod +x "$temporary/noop-helper"
notice=$(env "${base_env[@]}" CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_UPDATE_NOTICE=1 CLAUDEX_SELF_UPDATE_HELPER="$temporary/noop-helper" \
  CLAUDEX_CLAUDE_AUTO_UPDATE=off "$bin_dir/claudex" --version 2>&1 >/dev/null)
[[ "$notice" == *"Claudex was updated to $new_version."* ]] || fail_test "updated launcher notice: $notice"
again=$(env "${base_env[@]}" FAKE_RELEASE_VERSION="$new_version" FAKE_RELEASE_DIR="$release_dir" "$config/self-update" --apply)
[[ "$again" == *"Claudex $new_version is up to date."* ]] || fail_test "repeat apply: $again"

printf 'release upgrade from %s to %s passed\n' "$old_version" "$new_version"
