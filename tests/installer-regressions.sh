#!/usr/bin/env bash
set -euo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/claudex-installer-test.XXXXXX")"
temporary=$(CDPATH= cd -- "$temporary" && pwd -P)
readonly temporary
trap 'rm -rf "$temporary"' EXIT
readonly home="$temporary/home"
readonly config="$home/.config/claudex"
readonly fake_bin="$temporary/bin"
readonly real_stat="$(command -v stat)"
mkdir -p "$config/bin" "$home/.codex" "$fake_bin"
mkdir -p "$home/.local/bin"
chmod 0777 "$home/.local/bin"
if [[ "$(uname -s)" == Darwin ]]; then
  chmod +a 'everyone allow delete_child' "$home/.local/bin"
fi

cat > "$home/.codex/auth.json" <<'EOF'
{"auth_mode":"chatgpt","tokens":{"access_token":"test-access","refresh_token":"test-refresh","account_id":"test-account"}}
EOF
cat > "$fake_bin/codex" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -c && "${2:-}" == 'cli_auth_credentials_store="file"' && "${3:-}" == login && "${4:-}" == status ]]; then exit 0; fi
if [[ "${1:-}" == -c && "${2:-}" == 'cli_auth_credentials_store="file"' && "${3:-}" == login ]]; then
  [[ -z "${FAKE_CODEX_LOGIN_LOG:-}" ]] || printf '%s\n' login >> "$FAKE_CODEX_LOGIN_LOG"
  exit 0
fi
exit 2
EOF
cat > "$fake_bin/claude" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" != update ]] || exit 0
exit 0
EOF
cat > "$fake_bin/stat" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -f && "${2:-}" == '%Lp' ]]; then
  # GNU stat accepts this BSD-shaped invocation as a filesystem report and
  # exits zero. The installer must reject the multiline output rather than
  # treating command success as proof that it received a permission mode.
  printf '%s\n' '  File: "/fixture"' '    ID: fixture Namelen: 255 Type: overlayfs' '700'
  exit 0
fi
if [[ "${1:-}" == -c && "${2:-}" == '%a' ]]; then
  mode=$("$CLAUDEX_TEST_REAL_STAT" -c '%a' "$3" 2>/dev/null || \
    "$CLAUDEX_TEST_REAL_STAT" -f '%Lp' "$3" 2>/dev/null || true)
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || exit 1
  printf '%s\n' "$mode"
  exit 0
fi
exec "$CLAUDEX_TEST_REAL_STAT" "$@"
EOF
cat > "$config/bin/cliproxyapi" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -version ]] && { printf '%s\n' 'Version: 8.1.31'; exit 0; }
exit 0
EOF
chmod +x "$fake_bin/codex" "$fake_bin/claude" "$fake_bin/stat" "$config/bin/cliproxyapi"

directory_mode() {
  local directory="$1" mode
  mode=$(stat -c '%a' "$directory" 2>/dev/null || true)
  if [[ ! "$mode" =~ ^[0-7]{3,4}$ ]]; then mode=$(stat -f '%Lp' "$directory" 2>/dev/null || true); fi
  [[ "$mode" =~ ^[0-7]{3,4}$ ]]
  printf '%s\n' "$mode"
}

installer_env=(
  HOME="$home"
  PATH="$fake_bin:$PATH"
  CLAUDEX_SKIP_DEPENDENCY_INSTALL=1
  CLAUDEX_SKIP_SERVICE_START=1
  CLAUDEX_TEST_REAL_STAT="$real_stat"
)
misleading_bsd_probe=$(env PATH="$fake_bin:$PATH" CLAUDEX_TEST_REAL_STAT="$real_stat" \
  stat -f '%Lp' "$home/.local/bin")
[[ "$misleading_bsd_probe" == *'Type: overlayfs'* && "$misleading_bsd_probe" == *$'\n700' ]]
env "${installer_env[@]}" CLAUDEX_PROXY_TOKEN=stable-installer-token "$root/install.sh" >/dev/null
direct_bin_mode=$(directory_mode "$home/.local/bin")
[[ "$direct_bin_mode" == 700 ]]
if [[ "$(uname -s)" == Darwin ]]; then
  ! ls -lde "$home/.local/bin" | grep -F 'everyone:allow:delete_child' >/dev/null
fi

# Reinstalling must replace every shell-valid spelling of a managed assignment,
# not leave an exported/indented duplicate that wins when the env file is
# sourced later. The explicit repair token must remain identical in both the
# shell env and the generated proxy YAML.
cat >> "$config/env" <<EOF
  export CLAUDEX_PROXY_TOKEN=stale-export-token
	export CLAUDEX_PROXY_URL=http://127.0.0.1:8318
 export CLAUDEX_PROXY_CONFIG=$config/cliproxyapi.yaml
    CLAUDEX_PROXY_BIN=$config/bin/cliproxyapi
	CLAUDEX_CODEX_AUTH_DIR=$config/codex-accounts
 export CLAUDEX_NODE_BIN=$temporary/stale-node
PRESERVE_UNMANAGED_SETTING=yes
EOF
env "${installer_env[@]}" CLAUDEX_PROXY_TOKEN=stable-installer-token "$root/install.sh" >/dev/null
for managed_name in CLAUDEX_PROXY_TOKEN CLAUDEX_PROXY_URL CLAUDEX_PROXY_CONFIG CLAUDEX_PROXY_BIN CLAUDEX_CODEX_AUTH_DIR; do
  assignment_count=$(awk -v name="$managed_name" '
    $0 ~ "^[[:space:]]*(export[[:space:]]+)?" name "[[:space:]]*=" { count++ }
    END { print count + 0 }
  ' "$config/env")
  [[ "$assignment_count" == 1 ]]
done
! grep -Eq '^[[:space:]]*(export[[:space:]]+)?CLAUDEX_NODE_BIN[[:space:]]*=' "$config/env"
grep -Fx 'PRESERVE_UNMANAGED_SETTING=yes' "$config/env" >/dev/null
env_token=$(HOME="$home" bash -c 'source "$1"; printf %s "$CLAUDEX_PROXY_TOKEN"' bash "$config/env")
yaml_token=$(awk '/^api-keys:$/ { getline; sub(/^[[:space:]]*-[[:space:]]*/, ""); gsub(/^"|"$/, ""); print; exit }' "$config/cliproxyapi.yaml")
[[ "$env_token" == stable-installer-token && "$yaml_token" == "$env_token" ]]
! grep -F 'stale-export-token' "$config/env" "$config/cliproxyapi.yaml" >/dev/null

# A second reinstall without caller overrides must remain idempotent and retain
# the same single effective assignment and proxy credential.
env "${installer_env[@]}" "$root/install.sh" >/dev/null
[[ "$(awk '/^[[:space:]]*(export[[:space:]]+)?CLAUDEX_PROXY_TOKEN[[:space:]]*=/ { count++ } END { print count + 0 }' "$config/env")" == 1 ]]
env_token=$(HOME="$home" bash -c 'source "$1"; printf %s "$CLAUDEX_PROXY_TOKEN"' bash "$config/env")
yaml_token=$(awk '/^api-keys:$/ { getline; sub(/^[[:space:]]*-[[:space:]]*/, ""); gsub(/^"|"$/, ""); print; exit }' "$config/cliproxyapi.yaml")
[[ "$env_token" == stable-installer-token && "$yaml_token" == "$env_token" ]]

login_log="$temporary/login.log"
env "${installer_env[@]}" FAKE_CODEX_LOGIN_LOG="$login_log" "$root/install.sh" --login >/dev/null
[[ "$(wc -l < "$login_log" | tr -d ' ')" == 1 ]]

env_before=$(<"$config/env")
proxy_before=$(<"$config/cliproxyapi.yaml")
printf '%s\n' prior-statusline > "$config/statusline"
if env "${installer_env[@]}" CLAUDEX_PROXY_TOKEN=must-not-survive CLAUDEX_INSTALL_METHOD=invalid \
    "$root/install.sh" >"$temporary/rollback.out" 2>"$temporary/rollback.err"; then
  printf '%s\n' 'expected late direct-installer failure' >&2
  exit 1
fi
grep -F 'restored the previous managed installation' "$temporary/rollback.err" >/dev/null
[[ "$(<"$config/env")" == "$env_before" ]]
[[ "$(<"$config/cliproxyapi.yaml")" == "$proxy_before" ]]
[[ "$(<"$config/statusline")" == prior-statusline ]]

# POSIX launcher paths may contain tabs and newlines. A late failure must
# restore them byte for byte through the versioned transaction journal.
newline_bin="$temporary/newline"$'\t'"launcher-bin"$'\n'
env "${installer_env[@]}" CLAUDEX_BIN_DIR="$newline_bin" CLAUDEX_PROXY_TOKEN=stable-installer-token \
  "$root/install.sh" >/dev/null
printf '%s\n' newline-launcher-sentinel > "$newline_bin/claudex"
cp -p "$newline_bin/claudex" "$temporary/newline-launcher.expected"
if env "${installer_env[@]}" CLAUDEX_BIN_DIR="$newline_bin" CLAUDEX_PROXY_TOKEN=must-not-survive \
    CLAUDEX_INSTALL_METHOD=invalid "$root/install.sh" \
    >"$temporary/newline-rollback.out" 2>"$temporary/newline-rollback.err"; then
  printf '%s\n' 'expected late installer failure for newline launcher directory' >&2
  exit 1
fi
grep -F 'restored the previous managed installation' "$temporary/newline-rollback.err" >/dev/null
cmp -s "$temporary/newline-launcher.expected" "$newline_bin/claudex"
[[ -z "$(find "$config" -maxdepth 1 -name '.install-transaction.*' -print -quit)" ]]

# Return the shared fixture to its default launcher target before exercising
# durable recovery from a legacy tab-delimited journal below.
env "${installer_env[@]}" CLAUDEX_PROXY_TOKEN=stable-installer-token "$root/install.sh" >/dev/null

transaction="$config/.install-transaction.crash-test"
mkdir -p "$transaction/backup"
targets=(
  "$home/.local/bin/claudex" "$config/env" "$config/cliproxyapi.yaml" "$config/bin/cliproxyapi"
  "$config/settings.json" "$config/statusline" "$config/usage-limit" "$config/codex-session"
  "$config/preload.cjs" "$config/skill-bridge.cjs" "$config/self-update"
  "$config/skills/usage-limit/SKILL.md" "$config/install.json"
)
: > "$transaction/manifest"
for index in "${!targets[@]}"; do
  target=${targets[$index]}
  if [[ -f "$target" ]]; then
    cp -p "$target" "$transaction/backup/$index"
    printf '1\t%s\n' "$target" >> "$transaction/manifest"
  else
    printf '0\t%s\n' "$target" >> "$transaction/manifest"
  fi
done
printf '%s\n' committing > "$transaction/state"
printf '%s\n' 'CLAUDEX_PROXY_TOKEN=crash-corruption' > "$config/env"
recovery_output=$(env "${installer_env[@]}" "$root/install.sh")
[[ "$recovery_output" == *'Recovered the previous interrupted Claudex installation'* ]]
grep -F 'CLAUDEX_PROXY_TOKEN=stable-installer-token' "$config/env" >/dev/null
[[ ! -e "$transaction" ]]

managed_home="$temporary/managed-home"
managed_config="$managed_home/.config/claudex"
managed_bin="$temporary/managed-bin"
node_fixture="$temporary/node-fixture"
mkdir -p "$managed_config/bin" "$managed_home/.codex" "$managed_bin" "$node_fixture/bin"
cp "$home/.codex/auth.json" "$managed_home/.codex/auth.json"
ln -s "$fake_bin/codex" "$managed_bin/codex"
ln -s "$fake_bin/claude" "$managed_bin/claude"
ln -s "$(command -v jq)" "$managed_bin/jq"
cat > "$managed_bin/node" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --version ]] && { printf '%s\n' v16.20.2; exit 0; }
exit 1
EOF
cat > "$node_fixture/bin/node" <<EOF
#!/usr/bin/env bash
exec "$(command -v node)" "\$@"
EOF
cat > "$node_fixture/bin/npm" <<EOF
#!/usr/bin/env bash
exec "$(command -v npm)" "\$@"
EOF
cat > "$managed_config/bin/cliproxyapi" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -version ]] && { printf '%s\n' 'Version: 8.1.31'; exit 0; }
exit 0
EOF
cat > "$managed_config/install.json" <<EOF
{"schema":1,"version":"1.4.4","method":"archive","binDir":"$managed_home/.local/bin","repository":"BeamoINT/Claudex"}
EOF
chmod +x "$managed_bin/node" "$node_fixture/bin/node" "$node_fixture/bin/npm" "$managed_config/bin/cliproxyapi"
HOME="$managed_home" PATH="$managed_bin:/usr/bin:/bin" CLAUDEX_CONFIG_DIR="$managed_config" \
  CLAUDEX_INSTALL_METHOD=archive CLAUDEX_PROXY_TOKEN=managed-node-token \
  CLAUDEX_SKIP_DEPENDENCY_INSTALL=1 CLAUDEX_SKIP_SERVICE_START=1 \
  CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_MANAGED_NODE_DIR="$node_fixture" "$root/install.sh" >/dev/null
[[ -x "$managed_config/node/bin/node" ]]
grep -F "CLAUDEX_NODE_BIN=$managed_config/node/bin" "$managed_config/env" >/dev/null

grep -F -- '--retry-connrefused' "$root/install.sh" >/dev/null
grep -F 'download_with_retry "$claude_installer"' "$root/install.sh" >/dev/null
grep -F 'download_with_retry "$archive" "$url"' "$root/install.sh" >/dev/null

# A custom direct/archive launcher directory that the installer creates is
# made private before publication.
custom_direct_bin="$temporary/custom-direct-parent/custom-direct-bin"
env "${installer_env[@]}" CLAUDEX_BIN_DIR="$custom_direct_bin" CLAUDEX_INSTALL_METHOD=archive \
  "$root/install.sh" >/dev/null
custom_direct_mode=$(directory_mode "$custom_direct_bin")
[[ "$custom_direct_mode" == 700 ]]

# An existing custom launcher directory may be shared with other users, so its
# permissions are left alone. One that other accounts can write is refused,
# because they could replace the launcher.
shared_direct_bin="$temporary/shared-direct-bin"
mkdir -p "$shared_direct_bin"
chmod 0755 "$shared_direct_bin"
env "${installer_env[@]}" CLAUDEX_BIN_DIR="$shared_direct_bin" CLAUDEX_INSTALL_METHOD=archive \
  "$root/install.sh" >/dev/null
[[ "$(directory_mode "$shared_direct_bin")" == 755 && -x "$shared_direct_bin/claudex" ]]
# The sticky bit stops deletion but not new files on PATH, so it is refused too.
for writable_mode in 777 775 1777; do
  writable_direct_bin="$temporary/writable-direct-bin-$writable_mode"
  mkdir -p "$writable_direct_bin"
  chmod "$writable_mode" "$writable_direct_bin"
  if env "${installer_env[@]}" CLAUDEX_BIN_DIR="$writable_direct_bin" CLAUDEX_INSTALL_METHOD=archive \
      "$root/install.sh" >/dev/null 2>"$temporary/writable-bin.err"; then
    printf 'an existing launcher directory with mode %s was accepted\n' "$writable_mode" >&2
    exit 1
  fi
  grep -F 'is writable by other accounts' "$temporary/writable-bin.err" >/dev/null
  # macOS stat reports permission bits without the sticky bit.
  writable_after=$(directory_mode "$writable_direct_bin")
  [[ "${writable_after: -3}" == "${writable_mode: -3}" && ! -e "$writable_direct_bin/claudex" ]]
done

# Package-manager bin directories are owned by the package manager and must
# retain their existing policy instead of being made private by Claudex.
package_bin="$temporary/package-bin"
mkdir -p "$package_bin"
chmod 0755 "$package_bin"
env "${installer_env[@]}" CLAUDEX_BIN_DIR="$package_bin" CLAUDEX_INSTALL_METHOD=homebrew \
  CLAUDEX_PACKAGE_ROOT="$root" "$root/install.sh" >/dev/null
package_bin_mode=$(directory_mode "$package_bin")
[[ "$package_bin_mode" == 755 ]]

# Relative installer roots are anchored to the invocation directory before
# locks, receipts, or managed files are created. The resulting installation
# remains usable after the caller changes directories.
relative_cwd="$temporary/relative-install-cwd"
mkdir -p "$relative_cwd/relative-config/bin" "$relative_cwd/elsewhere" "$relative_cwd/irrelevant"
relative_cwd=$(CDPATH= cd -- "$relative_cwd" && pwd -P)
relative_config="$relative_cwd/relative-config"
relative_bin="$relative_cwd/relative-bin"
cp "$config/bin/cliproxyapi" "$relative_config/bin/cliproxyapi"
(
  cd "$relative_cwd"
  env "${installer_env[@]}" CLAUDEX_CONFIG_DIR='irrelevant/../relative-config///' \
    CLAUDEX_BIN_DIR='irrelevant/../relative-bin///' \
    CLAUDEX_PROXY_TOKEN=relative-installer-token "$root/install.sh" >/dev/null
)
jq -e --arg bin "$relative_bin" '.binDir == $bin' "$relative_config/install.json" >/dev/null
grep -F "CLAUDEX_PROXY_CONFIG=$relative_config/cliproxyapi.yaml" "$relative_config/env" >/dev/null
rmdir "$relative_cwd/irrelevant"
printf '%s\n' relative-dot-segment-sentinel > "$relative_bin/claudex"
cp -p "$relative_bin/claudex" "$temporary/relative-dot-segment.expected"
if (
  cd "$relative_cwd"
  env "${installer_env[@]}" CLAUDEX_CONFIG_DIR='./relative-config/.' \
    CLAUDEX_BIN_DIR='relative-bin/../relative-bin//' CLAUDEX_INSTALL_METHOD=invalid \
    CLAUDEX_PROXY_TOKEN=must-not-survive "$root/install.sh" \
    >"$temporary/relative-dot-segment.out" 2>"$temporary/relative-dot-segment.err"
); then
  printf '%s\n' 'expected late installer failure through equivalent normalized roots' >&2
  exit 1
fi
grep -F 'restored the previous managed installation' "$temporary/relative-dot-segment.err" >/dev/null
cmp -s "$temporary/relative-dot-segment.expected" "$relative_bin/claudex"
[[ -z "$(find "$relative_config" -maxdepth 1 -name '.install-transaction.*' -print -quit)" ]]
(
  cd "$relative_cwd"
  env "${installer_env[@]}" CLAUDEX_CONFIG_DIR='./relative-config/.' \
    CLAUDEX_BIN_DIR='relative-bin/../relative-bin//' CLAUDEX_PROXY_TOKEN=relative-installer-token \
    "$root/install.sh" >/dev/null
)
relative_status=$(
  cd "$relative_cwd/elsewhere"
  env "${installer_env[@]}" CLAUDEX_CONFIG_DIR="$relative_config" \
    "$relative_bin/claudex" self-update --status
)
[[ "$relative_status" == *'Install method: git'* ]]

# A deleted invocation directory cannot safely anchor relative install roots.
# Fail before deriving a root-relative launcher or config path.
deleted_cwd="$temporary/deleted-install-cwd"
mkdir -p "$deleted_cwd"
if (
  cd "$deleted_cwd"
  rmdir "$deleted_cwd"
  env "${installer_env[@]}" CLAUDEX_CONFIG_DIR='deleted-relative-config' \
    CLAUDEX_BIN_DIR='deleted-relative-bin' CLAUDEX_PROXY_TOKEN=must-not-survive \
    "$root/install.sh" >"$temporary/deleted-cwd.out" 2>"$temporary/deleted-cwd.err"
); then
  printf '%s\n' 'expected installer to reject relative roots from a deleted working directory' >&2
  exit 1
fi
grep -F 'install.sh: could not determine the absolute installer invocation directory' \
  "$temporary/deleted-cwd.err" >/dev/null

# Archive self updates skip third party dependency installs, yet a new release
# can pin a newer managed compatibility service. A stale managed copy must be
# refreshed through the same verified download, and a failed or mismatched
# download must roll back without replacing the previous binary.
refresh_home="$temporary/proxy-refresh-home"
refresh_config="$refresh_home/.config/claudex"
refresh_bin="$temporary/proxy-refresh-bin"
refresh_curl_log="$temporary/proxy-refresh-curl.log"
mkdir -p "$refresh_config/bin" "$refresh_home/.codex" "$refresh_bin"
cp "$home/.codex/auth.json" "$refresh_home/.codex/auth.json"
cat > "$refresh_bin/curl" <<'EOF'
#!/usr/bin/env bash
output="" url=""
while (( $# )); do
  case "$1" in --output) output="$2"; shift 2 ;; *) url="$1"; shift ;; esac
done
printf '%s\n' "$url" >> "$CLAUDEX_TEST_CURL_LOG"
[[ -z "$output" ]] || printf '%s' 'not the pinned archive' > "$output"
EOF
chmod +x "$refresh_bin/curl"
refresh_env=(
  HOME="$refresh_home"
  PATH="$refresh_bin:$fake_bin:$PATH"
  CLAUDEX_SKIP_DEPENDENCY_INSTALL=1
  CLAUDEX_SKIP_SERVICE_START=1
  CLAUDEX_INSTALL_METHOD=archive
  CLAUDEX_BIN_DIR="$refresh_home/.local/bin"
  CLAUDEX_TEST_REAL_STAT="$real_stat"
  CLAUDEX_TEST_CURL_LOG="$refresh_curl_log"
)
pinned_proxy_version=$(sed -n 's/^readonly proxy_version="\(.*\)"$/\1/p' "$root/install.sh")
[[ "$pinned_proxy_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
write_refresh_proxy() {
  printf '%s\n' '#!/usr/bin/env bash' \
    "[[ \"\${1:-}\" == -version ]] && printf '%s\\n' 'Version: $1'" 'exit 0' \
    > "$refresh_config/bin/cliproxyapi"
  chmod +x "$refresh_config/bin/cliproxyapi"
}
# No managed copy: the dependency skip still applies and nothing is fetched.
env "${refresh_env[@]}" "$root/install.sh" >/dev/null
[[ ! -e "$refresh_curl_log" && ! -e "$refresh_config/bin/cliproxyapi" ]]
# A current managed copy is reused without a download.
write_refresh_proxy "$pinned_proxy_version"
env "${refresh_env[@]}" "$root/install.sh" >/dev/null
[[ ! -e "$refresh_curl_log" ]]
# A superseded managed copy triggers the pinned, checksum verified download.
write_refresh_proxy 7.2.80
if env "${refresh_env[@]}" "$root/install.sh" >"$temporary/proxy-refresh.out" 2>"$temporary/proxy-refresh.err"; then
  printf '%s\n' 'expected a mismatched compatibility service download to fail the update' >&2
  exit 1
fi
case "$(uname -s)" in Darwin) refresh_os=darwin ;; *) refresh_os=linux ;; esac
case "$(uname -m)" in x86_64|amd64) refresh_arch=amd64 ;; *) refresh_arch=aarch64 ;; esac
grep -Fx "https://github.com/router-for-me/CLIProxyAPI/releases/download/v$pinned_proxy_version/CLIProxyAPI_${pinned_proxy_version}_${refresh_os}_${refresh_arch}.tar.gz" \
  "$refresh_curl_log" >/dev/null
grep -F 'compatibility service checksum mismatch' "$temporary/proxy-refresh.err" >/dev/null
[[ "$("$refresh_config/bin/cliproxyapi" -version)" == 'Version: 7.2.80' ]]

# Reinstalling without CLAUDEX_PROXY_PORT set must preserve an existing custom
# loopback port from CLAUDEX_PROXY_URL inside cliproxyapi.yaml.
custom_port_home="$temporary/custom-port-home"
custom_port_config="$custom_port_home/.config/claudex"
mkdir -p "$custom_port_config" "$custom_port_home/.codex"
cp "$home/.codex/auth.json" "$custom_port_home/.codex/auth.json"
printf 'CLAUDEX_PROXY_TOKEN=custom-port-token\nCLAUDEX_PROXY_URL=http://127.0.0.1:9444\n' > "$custom_port_config/env"
env -u CLAUDEX_PROXY_PORT -u CLAUDEX_PROXY_URL \
  HOME="$custom_port_home" PATH="$fake_bin:$PATH" \
  CLAUDEX_CONFIG_DIR="$custom_port_config" CLAUDEX_BIN_DIR="$custom_port_home/.local/bin" \
  CLAUDEX_SKIP_DEPENDENCY_INSTALL=1 CLAUDEX_SKIP_SERVICE_START=1 CLAUDEX_SKIP_CLAUDE_UPDATE=1 \
  CLAUDEX_INSTALL_METHOD=archive CLAUDEX_TEST_REAL_STAT="$real_stat" \
  "$root/install.sh" >/dev/null
grep -Fx 'port: 9444' "$custom_port_config/cliproxyapi.yaml" >/dev/null
grep -F 'CLAUDEX_PROXY_URL=http://127.0.0.1:9444' "$custom_port_config/env" >/dev/null

# Cross-platform source checks enforce the Windows installer ACL policy even on
# Unix CI: direct/archive bin directories are private, while package-manager
# shim directories retain their package-owned ACLs.
node "$root/tests/windows-installer-private-state.test.cjs"

printf '%s\n' 'installer regressions passed'
