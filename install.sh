#!/usr/bin/env bash
set -euo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
if ! install_invocation_dir="$(pwd -P && printf '\037')"; then
  printf '%s\n' 'install.sh: could not determine the absolute installer invocation directory' >&2
  exit 1
fi
install_invocation_dir="${install_invocation_dir%$'\037'}"
install_invocation_dir="${install_invocation_dir%$'\n'}"
readonly install_invocation_dir
absolute_install_directory() {
  local input="$1" output_name="$2" rest component result="" index
  local -a components=()
  case "$input" in /*) ;; *) input="$install_invocation_dir/$input" ;; esac
  rest=${input#/}
  while :; do
    if [[ "$rest" == */* ]]; then
      component=${rest%%/*}
      rest=${rest#*/}
    else
      component=$rest
      rest=""
    fi
    case "$component" in
      ''|.) ;;
      ..)
        if (( ${#components[@]} > 0 )); then unset "components[${#components[@]}-1]"; fi
        ;;
      *) components+=("$component") ;;
    esac
    [[ -n "$rest" ]] || break
  done
  if (( ${#components[@]} > 0 )); then
    for index in "${!components[@]}"; do result="$result/${components[$index]}"; done
  fi
  [[ -n "$result" ]] || result=/
  printf -v "$output_name" '%s' "$result"
}
bin_dir=""; absolute_install_directory "${CLAUDEX_BIN_DIR:-$HOME/.local/bin}" bin_dir; readonly bin_dir
default_bin_dir=""; absolute_install_directory "$HOME/.local/bin" default_bin_dir; readonly default_bin_dir
# Only the default launcher directory, or one this installer creates, is made
# private. An existing custom CLAUDEX_BIN_DIR may be shared with other users.
bin_dir_preexisted=0
[[ ! -d "$bin_dir" ]] || bin_dir_preexisted=1
readonly bin_dir_preexisted
config_dir=""; absolute_install_directory "${CLAUDEX_CONFIG_DIR:-$HOME/.config/claudex}" config_dir; readonly config_dir
readonly managed_bin_dir="$config_dir/bin"
readonly managed_node_dir="$config_dir/node"
readonly managed_proxy="$managed_bin_dir/cliproxyapi"
readonly auth_dir="$config_dir/codex-accounts"
readonly env_file="$config_dir/env"
readonly settings_target="$config_dir/settings.json"
readonly statusline_target="$config_dir/statusline"
readonly usage_limit_target="$config_dir/usage-limit"
readonly codex_session_target="$config_dir/codex-session"
readonly usage_skill_target="$config_dir/skills/usage-limit/SKILL.md"
readonly preload_target="$config_dir/preload.cjs"
readonly skill_bridge_target="$config_dir/skill-bridge.cjs"
readonly self_update_target="$config_dir/self-update"
readonly install_receipt_target="$config_dir/install.json"
readonly proxy_config_target="$config_dir/cliproxyapi.yaml"
readonly launcher_target="$bin_dir/claudex"
readonly proxy_version="8.1.31"
# Managed Node.js fallback: an exact release with SHA-256 digests pinned below
# for every archive this installer can download (see install_managed_node).
readonly managed_node_version="22.24.0"
readonly proxy_port="${CLAUDEX_PROXY_PORT:-8318}"
readonly skip_deps="${CLAUDEX_SKIP_DEPENDENCY_INSTALL:-0}"
readonly skip_service="${CLAUDEX_SKIP_SERVICE_START:-0}"
package_managed_install=0
if [[ -n "${CLAUDEX_PACKAGE_ROOT:-}" || "${CLAUDEX_INSTALL_METHOD:-}" =~ ^(homebrew|scoop|winget)$ ]]; then
  package_managed_install=1
fi

if [[ -x "$managed_node_dir/bin/node" ]]; then export PATH="$managed_node_dir/bin:$PATH"; fi

# Preserve values supplied for this installer invocation. Sourcing the existing
# managed env below must not silently override an explicit repair/migration
# target selected by the caller.
caller_proxy_token_set=${CLAUDEX_PROXY_TOKEN+x}; caller_proxy_token=${CLAUDEX_PROXY_TOKEN-}
caller_proxy_url_set=${CLAUDEX_PROXY_URL+x}; caller_proxy_url=${CLAUDEX_PROXY_URL-}
caller_proxy_config_set=${CLAUDEX_PROXY_CONFIG+x}; caller_proxy_config=${CLAUDEX_PROXY_CONFIG-}
caller_proxy_bin_set=${CLAUDEX_PROXY_BIN+x}; caller_proxy_bin=${CLAUDEX_PROXY_BIN-}
caller_auth_dir_set=${CLAUDEX_CODEX_AUTH_DIR+x}; caller_auth_dir=${CLAUDEX_CODEX_AUTH_DIR-}
caller_proxy_port_set=${CLAUDEX_PROXY_PORT+x}
login=0
install_lock_owned=0
install_lock_nonce=""
install_lock_generation=""
install_lock_mode=link
readonly install_lock="$config_dir/run/install.lock"
claude_installer=""
settings_tmp=""
proxy_config_tmp=""
env_tmp=""
receipt_tmp=""
node_tmp=""
proxy_temp_dir=""
transaction_dir=""
transaction_active=0
transaction_had_files=0

transaction_targets=(
  "$launcher_target"
  "$env_file"
  "$proxy_config_target"
  "$managed_proxy"
  "$settings_target"
  "$statusline_target"
  "$usage_limit_target"
  "$codex_session_target"
  "$preload_target"
  "$skill_bridge_target"
  "$self_update_target"
  "$usage_skill_target"
  "$install_receipt_target"
)

usage() {
  printf '%s\n' 'Usage: ./install.sh [--login]'
  printf '%s\n' '  --login  Open the official Codex login before finishing installation.'
}

fail() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

protect_private_launcher_directory() {
  local directory="$1" mode=""
  mkdir -p "$directory"
  if [[ "$(uname -s)" == Darwin ]]; then
    chmod -N "$directory" || fail "direct/archive installs require a private launcher directory; could not remove inherited ACLs from $directory"
  fi
  chmod u=rwx,go=,ug-s,o-t "$directory" || fail "direct/archive installs require a private launcher directory; could not protect $directory"
  mode=$(stat -L -c '%a' "$directory" 2>/dev/null || true)
  if [[ ! "$mode" =~ ^[0-7]{3,4}$ ]]; then mode=$(stat -L -f '%Lp' "$directory" 2>/dev/null || true); fi
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || \
    fail "direct/archive installs require a private launcher directory; could not verify permissions on $directory"
  [[ "$mode" == 700 ]] || fail "direct/archive installs require a private launcher directory; $directory remained mode ${mode:-unknown}"
}

install_file_atomic() {
  local mode="$1" src="$2" dst="$3" dst_dir base staged
  dst_dir=$(dirname "$dst")
  base=$(basename "$dst")
  mkdir -p "$dst_dir"
  staged=$(mktemp "$dst_dir/.$base.tmp.XXXXXX") || fail "could not stage $dst"
  if ! install -m "$mode" "$src" "$staged" || ! mv -f "$staged" "$dst"; then
    rm -f "$staged"
    fail "could not atomically install $dst"
  fi
}

# An existing custom launcher directory keeps its permissions, but a launcher
# that another account can replace, or a PATH directory where it can add other
# programs, would run as this user. Refuse a directory that is not owned by
# this user or root, or that group or others can write. The sticky bit does
# not help: it stops deletion, not new files.
assert_custom_launcher_directory_safe() {
  local directory="$1" owner="" mode=""
  # -L reads the directory a symlink points to, which is what PATH uses.
  owner=$(stat -L -c '%u' "$directory" 2>/dev/null || stat -L -f '%u' "$directory" 2>/dev/null || true)
  mode=$(stat -L -c '%a' "$directory" 2>/dev/null || true)
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || mode=$(stat -L -f '%Lp' "$directory" 2>/dev/null || true)
  [[ "$owner" =~ ^[0-9]+$ && "$mode" =~ ^[0-7]{3,4}$ ]] ||
    fail "could not read the owner and permissions of CLAUDEX_BIN_DIR $directory"
  if [[ "$owner" != "$(id -u)" && "$owner" != 0 ]]; then
    fail "CLAUDEX_BIN_DIR $directory belongs to another account, which could replace the launcher; choose a directory you own"
  fi
  if (( (8#$mode & 8#022) != 0 )); then
    fail "CLAUDEX_BIN_DIR $directory is writable by other accounts, which could replace the launcher; remove group and other write access or choose another directory"
  fi
}

while (( $# > 0 )); do
  case "$1" in
    --login) login=1 ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'install.sh: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[[ "$proxy_port" =~ ^[0-9]+$ ]] && (( proxy_port >= 1 && proxy_port <= 65535 )) || \
  fail 'CLAUDEX_PROXY_PORT must be an integer from 1 to 65535'

for source_file in claudex codex-session statusline usage-limit preload.cjs skill-bridge.cjs self-update package.json settings.json skills/usage-limit/SKILL.md; do
  [[ -r "$root/$source_file" ]] || fail "missing repository file: $source_file"
done

run_as_root() {
  if [[ "$(id -u)" == 0 ]]; then "$@"
  elif command -v sudo >/dev/null 2>&1; then sudo "$@"
  else fail 'installing a system dependency requires root privileges, but sudo is unavailable'
  fi
}

can_run_as_root() {
  [[ "$(id -u)" == 0 ]] || command -v sudo >/dev/null 2>&1
}

download_with_retry() {
  local destination="$1" url="$2" timeout="${3:-180}"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 10 --max-time "$timeout" --retry 3 --retry-delay 1 --retry-connrefused \
    --output "$destination" "$url"
}

install_jq() {
  if command -v brew >/dev/null 2>&1; then brew install jq
  elif command -v apt-get >/dev/null 2>&1; then run_as_root apt-get update; run_as_root apt-get install -y jq
  elif command -v dnf >/dev/null 2>&1; then run_as_root dnf install -y jq
  elif command -v yum >/dev/null 2>&1; then run_as_root yum install -y jq
  elif command -v zypper >/dev/null 2>&1; then run_as_root zypper --non-interactive install jq
  elif command -v pacman >/dev/null 2>&1; then run_as_root pacman -S --needed --noconfirm jq
  elif command -v apk >/dev/null 2>&1; then run_as_root apk add jq
  else fail 'jq is required and no supported package manager was found'
  fi
}

install_node() {
  local require_npm=0
  [[ "${1:-}" == --require-npm ]] && require_npm=1
  printf '%s\n' 'Installing Node.js and npm for Claudex skill compatibility and the official Codex CLI package...'
  if [[ "${CLAUDEX_TEST_MODE:-}" == 1 && -n "${CLAUDEX_TEST_MANAGED_NODE_DIR:-}" ]]; then
    install_managed_node
    return
  fi
  if command -v brew >/dev/null 2>&1; then
    brew install node >/dev/null 2>&1 || true
  elif command -v apt-get >/dev/null 2>&1 && can_run_as_root; then
    { run_as_root apt-get update && run_as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs npm; } >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1 && can_run_as_root; then run_as_root dnf install -y nodejs npm >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1 && can_run_as_root; then run_as_root yum install -y nodejs npm >/dev/null 2>&1 || true
  elif command -v zypper >/dev/null 2>&1 && can_run_as_root; then run_as_root zypper --non-interactive install nodejs npm >/dev/null 2>&1 || true
  elif command -v pacman >/dev/null 2>&1 && can_run_as_root; then run_as_root pacman -S --needed --noconfirm nodejs npm >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1 && can_run_as_root; then run_as_root apk add nodejs npm >/dev/null 2>&1 || true
  fi
  if ! node_is_compatible || { (( require_npm )) && ! command -v npm >/dev/null 2>&1; }; then install_managed_node; fi
}

node_is_compatible() {
  command -v node >/dev/null 2>&1 || return 1
  node -e 'const major = Number(process.versions.node.split(".")[0]); process.exit(Number.isInteger(major) && major >= 18 ? 0 : 1)' \
    >/dev/null 2>&1
}

install_managed_node() {
  local platform architecture archive node_sha256 actual extracted backup="" fixture
  case "$(uname -s)" in
    Darwin) platform=darwin ;;
    Linux) platform=linux ;;
    *) fail 'the system package manager did not provide Node.js 18 or newer on this platform' ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) architecture=x64 ;;
    aarch64|arm64) architecture=arm64 ;;
    *) fail "Node.js 18 or newer is unavailable for architecture $(uname -m)" ;;
  esac
  node_tmp=$(mktemp -d "$config_dir/.node-install.XXXXXX")
  fixture=${CLAUDEX_TEST_MANAGED_NODE_DIR:-}
  if [[ "${CLAUDEX_TEST_MODE:-}" == 1 && -n "$fixture" ]]; then
    [[ -d "$fixture" && -x "$fixture/bin/node" && -x "$fixture/bin/npm" ]] || fail 'managed Node test fixture is incomplete'
    extracted="$node_tmp/node-v22-test-$platform-$architecture"
    mkdir -p "$extracted"
    cp -R "$fixture/." "$extracted/"
  else
    # Digests of the official nodejs.org archives, hashed independently from
    # the downloaded files and matched against the signed SHASUMS256.txt.
    case "$platform-$architecture" in
      darwin-arm64) node_sha256=3c50870c74752340f1413be9b5005f1b1d71dbbe8e1a890a9425568614a75b5b ;;
      darwin-x64) node_sha256=c31d8e8e0312aa534472f9bbc08745cc00df11ec32038a29a52c34a486478741 ;;
      linux-arm64) node_sha256=c43161714546e5d65752727747aa2cec49248b03429bc26d406a8c1b097cee85 ;;
      linux-x64) node_sha256=041b90ba23e6cdf953295aa9eb437e4eba1e161eb492d52b63c1860ae428a463 ;;
      *) fail "no pinned Node.js archive for $platform/$architecture" ;;
    esac
    archive="node-v$managed_node_version-$platform-$architecture.tar.gz"
    printf 'Downloading verified Node.js %s for %s/%s...\n' "$managed_node_version" "$platform" "$architecture"
    download_with_retry "$node_tmp/$archive" "https://nodejs.org/dist/v$managed_node_version/$archive" 300 || \
      fail "could not download Node.js $managed_node_version from https://nodejs.org/dist/v$managed_node_version/"
    command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || \
      fail 'sha256sum or shasum is required to verify Node.js'
    actual=$(sha256_file "$node_tmp/$archive")
    [[ "$actual" == "$node_sha256" ]] || fail "official Node.js archive checksum mismatch for $archive"
    tar -xzf "$node_tmp/$archive" -C "$node_tmp" --no-same-owner
    extracted="$node_tmp/${archive%.tar.gz}"
  fi
  [[ -x "$extracted/bin/node" && -x "$extracted/bin/npm" ]] || fail 'official Node.js archive is incomplete'
  "$extracted/bin/node" -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 18 ? 0 : 1)' || \
    fail 'official Node.js archive is below the supported version'
  if [[ -e "$managed_node_dir" ]]; then
    backup=$(mktemp -d "$config_dir/.node-backup.XXXXXX")
    rmdir "$backup"
    mv "$managed_node_dir" "$backup"
  fi
  if ! mv "$extracted" "$managed_node_dir"; then
    [[ -z "$backup" ]] || mv "$backup" "$managed_node_dir"
    fail 'could not activate the verified Node.js runtime'
  fi
  [[ -z "$backup" ]] || rm -rf "$backup"
  export PATH="$managed_node_dir/bin:$PATH"
  rm -rf "$node_tmp"
  node_tmp=""
}

install_codex() {
  if ! node_is_compatible || ! command -v npm >/dev/null 2>&1; then install_node --require-npm; fi
  node_is_compatible && command -v npm >/dev/null 2>&1 || \
    fail 'Node.js 18 or newer or npm was installed but is not available in PATH; open a new terminal and rerun the installer'
  local npm_prefix="$HOME/.local"
  printf '%s\n' 'Installing Codex CLI from the official @openai/codex npm package...'
  npm install --global --prefix "$npm_prefix" @openai/codex
  export PATH="$HOME/.local/bin:$PATH"
  command -v codex >/dev/null 2>&1 || fail "Codex CLI was installed but 'codex' was not found in $HOME/.local/bin"
}

# The install lock is run/install.lock. This installer publishes it as a
# symbolic link to a private generation directory whose owner record ("pid
# nonce") is complete before the link exists, so a lock is never ownerless.
# Releases before this one used a plain directory with the same owner record;
# those are still recognized, and that form remains the fallback where the
# filesystem has no symbolic links. A stale lock is reclaimed by renaming it to a
# unique install.lock.quarantine.* barrier and checking that the barrier holds
# exactly the generation judged stale. A live lock taken by mistake is linked
# back; while any barrier exists no installer acquires the lock.
install_lock_mtime() {
  local mtime=""
  # GNU stat first: its -f mode reads a BSD format operand as another path.
  mtime=$(stat -c '%Y' -- "$1" 2>/dev/null) || mtime=$(stat -f '%m' "$1" 2>/dev/null) || mtime=0
  [[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
  printf '%s\n' "$mtime"
}

install_lock_age() {
  local now mtime
  now=$(date +%s); mtime=$(install_lock_mtime "$1")
  if (( mtime == 0 )); then printf '%s\n' 0; else printf '%s\n' "$(( now - mtime ))"; fi
}

install_lock_directory_identity() {
  local identity=""
  # GNU stat first: its -f mode reads a BSD format operand as another path.
  identity=$(stat -c '%d:%i' -- "$1" 2>/dev/null) || identity=$(stat -f '%d:%i' "$1" 2>/dev/null) || identity=""
  [[ "$identity" =~ ^[0-9]+:[0-9]+$ ]] && printf '%s\n' "$identity"
  return 0
}

install_lock_generation_is_valid() {
  [[ "$1" =~ ^install\.lock\.gen\.[A-Za-z0-9]+$ ]]
}

install_lock_owner_file_record() {
  local record=""
  [[ -r "$1" ]] || return 0
  IFS= read -r record < "$1" || true
  if [[ "$record" =~ ^[0-9]+\ [^[:space:]]+$ ]]; then printf '%s\n' "$record"; fi
}

install_lock_generation_record() {
  install_lock_generation_is_valid "$1" || return 0
  install_lock_owner_file_record "$config_dir/run/$1/owner"
}

# Prints the owner record of a lock entry: a generation link or a legacy lock
# directory. Prints nothing when the entry has no valid record.
install_lock_record() {
  local entry="$1" target
  if [[ -L "$entry" ]]; then
    target=$(readlink "$entry" 2>/dev/null) || return 0
    install_lock_generation_record "$target"
  elif [[ -d "$entry" ]]; then
    install_lock_owner_file_record "$entry/owner"
  fi
}

install_lock_record_is_alive() {
  local pid="${1%% *}"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

install_lock_barrier_exists() {
  local barrier
  for barrier in "$install_lock".quarantine.*; do
    [[ -e "$barrier" || -L "$barrier" ]] && return 0
  done
  return 1
}

new_install_lock_quarantine() {
  local purpose="$1" candidate
  while :; do
    candidate="$install_lock.quarantine.$purpose.$$.$RANDOM$RANDOM"
    [[ -e "$candidate" || -L "$candidate" ]] || break
  done
  printf '%s\n' "$candidate"
}

# Moves a barrier back to the canonical lock path. A link is restored with
# symlink(2), which never replaces or descends into an existing lock. A legacy
# directory can only be renamed back while the canonical path is free.
restore_install_lock_barrier() {
  local barrier="$1" attempts="${2:-250}" target
  while (( attempts-- > 0 )); do
    if [[ -L "$barrier" ]]; then
      target=$(readlink "$barrier" 2>/dev/null) || return 1
      if ! install_lock_generation_is_valid "$target" || [[ ! -d "$config_dir/run/$target" ]]; then
        # The owner already released this generation.
        rm -f "$barrier"
        return 0
      fi
      if ln -sn "$target" "$install_lock" 2>/dev/null; then
        if [[ -L "$install_lock" && "$(readlink "$install_lock" 2>/dev/null)" == "$target" ]]; then
          rm -f "$barrier"
          return 0
        fi
        # ln descends into a legacy lock directory; withdraw that link.
        rm -f "$install_lock/$target" 2>/dev/null || true
      elif [[ -L "$install_lock" && "$(readlink "$install_lock" 2>/dev/null)" == "$target" ]]; then
        rm -f "$barrier"
        return 0
      fi
    elif [[ -d "$barrier" ]]; then
      if [[ ! -e "$install_lock" && ! -L "$install_lock" ]] && mv "$barrier" "$install_lock" 2>/dev/null; then return 0; fi
    else
      return 0
    fi
    (( attempts > 0 )) && sleep 0.02
  done
  return 1
}

recover_install_lock_barriers() {
  local barrier record target
  for barrier in "$install_lock".quarantine.*; do
    [[ -e "$barrier" || -L "$barrier" ]] || continue
    record=$(install_lock_record "$barrier")
    if [[ -n "$record" ]] && install_lock_record_is_alive "$record"; then
      restore_install_lock_barrier "$barrier" 1 || true
    elif [[ -L "$barrier" ]]; then
      target=$(readlink "$barrier" 2>/dev/null || true)
      rm -f "$barrier"
      if install_lock_generation_is_valid "$target" && [[ -n "$record" ]]; then rm -rf "$config_dir/run/$target"; fi
    elif (( $(install_lock_age "$barrier") >= 2 )); then
      rm -rf "$barrier"
    fi
  done
}

# Renames the canonical lock to a barrier and removes it only when it is the
# exact entry judged stale: the same generation link, or the same legacy
# directory with the same owner record.
reclaim_install_lock() {
  local kind="$1" expected="$2" expected_identity="${3:-}" quarantine moved=""
  quarantine=$(new_install_lock_quarantine stale)
  mv "$install_lock" "$quarantine" 2>/dev/null || return 1
  if [[ "$kind" == link && -L "$quarantine" ]]; then
    moved=$(readlink "$quarantine" 2>/dev/null || true)
    if [[ "$moved" == "$expected" ]]; then
      rm -f "$quarantine"
      if install_lock_generation_is_valid "$expected"; then rm -rf "$config_dir/run/$expected"; fi
      return 0
    fi
  elif [[ "$kind" == directory && -d "$quarantine" && ! -L "$quarantine" ]]; then
    if [[ "$(install_lock_record "$quarantine")" == "$expected" && \
        "$(install_lock_directory_identity "$quarantine")" == "$expected_identity" ]] && \
        (( $(install_lock_age "$quarantine") >= 2 )); then
      rm -rf "$quarantine"
      return 0
    fi
  fi
  restore_install_lock_barrier "$quarantine" || true
  return 1
}

install_lock_is_own() {
  if [[ -L "$1" ]]; then [[ "$(readlink "$1" 2>/dev/null)" == "$install_lock_generation" ]]
  else [[ -d "$1" && "$(install_lock_record "$1")" == "$$ $install_lock_nonce" ]]; fi
}

withdraw_install_lock() {
  local quarantine
  install_lock_is_own "$install_lock" || return 0
  quarantine=$(new_install_lock_quarantine release)
  mv "$install_lock" "$quarantine" 2>/dev/null || return 0
  if install_lock_is_own "$quarantine"; then
    rm -rf "$quarantine"
  else
    restore_install_lock_barrier "$quarantine" || true
  fi
}

release_install_lock() {
  if (( install_lock_owned == 1 )); then
    withdraw_install_lock
    install_lock_owned=0
  fi
  if [[ -n "$install_lock_generation" ]]; then
    rm -rf "$config_dir/run/$install_lock_generation"
    install_lock_generation=""
  fi
}

begin_install_transaction() {
  local index target
  transaction_dir=$(mktemp -d "$config_dir/.install-transaction.XXXXXX")
  chmod 700 "$transaction_dir"
  mkdir -p "$transaction_dir/backup"
  printf '%s\n' nul-v1 > "$transaction_dir/manifest-format"
  : > "$transaction_dir/manifest"
  for index in "${!transaction_targets[@]}"; do
    target=${transaction_targets[$index]}
    if [[ -e "$target" || -L "$target" ]]; then
      [[ -f "$target" && ! -L "$target" ]] || fail "managed install target is not a regular file: $target"
      cp -p "$target" "$transaction_dir/backup/$index"
      printf '1\0%s\0' "$target" >> "$transaction_dir/manifest"
      transaction_had_files=1
    else
      printf '0\0%s\0' "$target" >> "$transaction_dir/manifest"
    fi
  done
  local state_tmp="$transaction_dir/.state.tmp"
  printf '%s\n' committing > "$state_tmp"
  mv -f "$state_tmp" "$transaction_dir/state"
  transaction_active=1
}

transaction_target_is_allowed() {
  local candidate="$1" target
  for target in "${transaction_targets[@]}"; do [[ "$candidate" != "$target" ]] || return 0; done
  return 1
}

# Linux refuses to open an executing file for writing (ETXTBSY), and the
# managed compatibility service can be running during a reinstall. Stage the
# previous bytes beside the target and rename them over it instead.
restore_install_file() {
  local backup="$1" target="$2" staged
  [[ ! -d "$target" || -L "$target" ]] || return 1
  staged=$(mktemp "$(dirname "$target")/.claudex-restore.XXXXXX" 2>/dev/null) || return 1
  if cp -p "$backup" "$staged" 2>/dev/null; then
    [[ ! -L "$target" ]] || rm -f "$target" 2>/dev/null || true
    if mv -f "$staged" "$target" 2>/dev/null; then return 0; fi
  fi
  rm -f "$staged" 2>/dev/null || true
  return 1
}

restore_install_transaction_dir() {
  local source="$1" index=0 existed target normalized_target extra="" restore_failed=0 line_count=0
  local -a recorded_existence=() recorded_targets=()
  [[ -r "$source/manifest" ]] || return 1
  if [[ -r "$source/manifest-format" ]]; then
    [[ "$(<"$source/manifest-format")" == nul-v1 ]] || return 1
    exec 3< "$source/manifest"
    for index in "${!transaction_targets[@]}"; do
      existed=""; target=""
      IFS= read -r -d '' existed <&3 || { exec 3<&-; return 1; }
      IFS= read -r -d '' target <&3 || { exec 3<&-; return 1; }
      [[ "$existed" == 0 || "$existed" == 1 ]] || { exec 3<&-; return 1; }
      transaction_target_is_allowed "$target" || { exec 3<&-; return 1; }
      [[ "$target" == "${transaction_targets[$index]}" ]] || { exec 3<&-; return 1; }
      recorded_existence+=("$existed")
      recorded_targets+=("$target")
    done
    # A complete manifest ends immediately after the final NUL. Reject both a
    # further record and an unterminated trailing fragment before restoring.
    if IFS= read -r -d '' extra <&3 || [[ -n "$extra" ]]; then exec 3<&-; return 1; fi
    exec 3<&-
  else
    # Releases before the NUL journal used one tab-delimited record per line.
    # Retain recovery for their ordinary paths while all newly written
    # transactions use the path-safe format above.
    while IFS=$'\t' read -r existed target; do
      [[ "$existed" == 0 || "$existed" == 1 ]] || return 1
      normalized_target=""
      absolute_install_directory "$target" normalized_target
      transaction_target_is_allowed "$normalized_target" || return 1
      [[ "$normalized_target" == "${transaction_targets[$index]:-}" ]] || return 1
      recorded_existence+=("$existed")
      recorded_targets+=("$normalized_target")
      index=$(( index + 1 ))
    done < "$source/manifest"
    (( index == ${#transaction_targets[@]} )) || return 1
  fi
  for index in "${!transaction_targets[@]}"; do
    [[ "${recorded_existence[$index]}" != 1 || -f "$source/backup/$index" ]] || return 1
  done
  for index in "${!transaction_targets[@]}"; do
    existed=${recorded_existence[$index]}
    target=${recorded_targets[$index]}
    if [[ "$existed" == 1 ]]; then
      mkdir -p "$(dirname "$target")" 2>/dev/null || restore_failed=1
      restore_install_file "$source/backup/$index" "$target" || restore_failed=1
    else
      rm -f "$target" 2>/dev/null || restore_failed=1
    fi
    line_count=$(( line_count + 1 ))
  done
  (( line_count == ${#transaction_targets[@]} )) || return 1
  (( restore_failed == 0 )) || return 1
  rm -rf "$source"
}

restore_install_transaction() {
  (( transaction_active == 1 )) || return 0
  local source="$transaction_dir"
  transaction_active=0
  transaction_dir=""
  if ! restore_install_transaction_dir "$source"; then
    printf '%s\n' 'install.sh: installation failed and automatic rollback was incomplete; restore the latest private backup before retrying.' >&2
    return 1
  fi
  printf '%s\n' 'install.sh: installation failed; restored the previous managed installation.' >&2
}

recover_incomplete_install_transactions() {
  local source state recovered=0
  for source in "$config_dir"/.install-transaction.*; do
    [[ -d "$source" ]] || continue
    state=""
    [[ ! -r "$source/state" ]] || read -r state < "$source/state" || true
    if [[ -z "$state" ]]; then
      # The journal is written before the first managed mutation. A directory
      # without state is therefore an abandoned pre-commit snapshot.
      rm -rf "$source"
      continue
    fi
    [[ "$state" == committing ]] || fail "unrecognized interrupted installer transaction: $source"
    restore_install_transaction_dir "$source" || fail "could not recover interrupted installer transaction: $source"
    recovered=1
  done
  (( recovered == 0 )) || printf '%s\n' 'Recovered the previous interrupted Claudex installation before continuing.'
}

# Keep the newest install_backup_generations backup generations. Only
# directories carrying the installer's own generation name are considered, and
# the generation written by the current installation is always kept.
readonly install_backup_generations=5
prune_install_backups() {
  local current="${1##*/}" name kept=1
  local -a names=()
  for name in "$config_dir/backups"/install-*; do
    name=${name##*/}
    [[ "$name" =~ ^install-[0-9]{8}-[0-9]{6}-[0-9]+$ && "$name" != "$current" ]] || continue
    [[ -d "$config_dir/backups/$name" && ! -L "$config_dir/backups/$name" ]] || continue
    names+=("$name")
  done
  (( ${#names[@]} > 0 )) || return 0
  while IFS= read -r name; do
    if (( kept < install_backup_generations )); then kept=$(( kept + 1 )); continue; fi
    rm -rf "$config_dir/backups/$name" 2>/dev/null || \
      printf 'install.sh: could not remove the old backup %s\n' "$config_dir/backups/$name" >&2
  done < <(printf '%s\n' "${names[@]}" | LC_ALL=C sort -r)
}

commit_install_transaction() {
  (( transaction_active == 1 )) || return 0
  local backup_dir
  transaction_active=0
  if (( transaction_had_files == 1 )); then
    backup_dir="$config_dir/backups/install-$(date +%Y%m%d-%H%M%S)-$$"
    mkdir -p "$(dirname "$backup_dir")"
    mv "$transaction_dir" "$backup_dir"
    chmod 700 "$backup_dir"
    printf 'Backed up the previous managed files to %s\n' "$backup_dir"
    prune_install_backups "$backup_dir"
  else
    rm -rf "$transaction_dir"
  fi
  transaction_dir=""
}

cleanup() {
  local status=$?
  if (( transaction_active == 1 )); then restore_install_transaction || true; fi
  [[ -z "$claude_installer" ]] || rm -f "$claude_installer"
  [[ -z "$settings_tmp" ]] || rm -f "$settings_tmp"
  [[ -z "$proxy_config_tmp" ]] || rm -f "$proxy_config_tmp"
  [[ -z "$env_tmp" ]] || rm -f "$env_tmp"
  [[ -z "$receipt_tmp" ]] || rm -f "$receipt_tmp"
  [[ -z "$node_tmp" ]] || rm -rf "$node_tmp"
  [[ -z "$proxy_temp_dir" ]] || rm -rf "$proxy_temp_dir"
  [[ -z "$transaction_dir" ]] || rm -rf "$transaction_dir" 2>/dev/null || true
  release_install_lock
  return "$status"
}

install_lock_test_pause() {
  local stage="$1" ready_variable continue_variable ready_file continue_file
  [[ "${CLAUDEX_TEST_MODE:-0}" == 1 ]] || return 0
  ready_variable="CLAUDEX_TEST_INSTALL_LOCK_${stage}_READY"
  continue_variable="CLAUDEX_TEST_INSTALL_LOCK_${stage}_CONTINUE"
  ready_file="${!ready_variable:-}"
  continue_file="${!continue_variable:-}"
  [[ -n "$ready_file" && ! -e "$ready_file" ]] || return 0
  : > "$ready_file"
  [[ -n "$continue_file" ]] || return 0
  while [[ ! -e "$continue_file" ]]; do sleep 0.02; done
}

acquire_install_lock() {
  local run_dir="$config_dir/run" deadline=$(( $(date +%s) + 300 )) generation target record identity age
  mkdir -p "$run_dir"
  generation=$(mktemp -d "$run_dir/install.lock.gen.XXXXXXXX")
  install_lock_generation=${generation##*/}
  install_lock_nonce=${install_lock_generation#install.lock.gen.}
  chmod 700 "$generation"
  (umask 077; printf '%s %s\n' "$$" "$install_lock_nonce" > "$generation/owner")
  # Filesystems without symbolic links fall back to the earlier directory
  # form, which keeps the same barriers and exact reclaim.
  install_lock_mode=link
  if [[ "${CLAUDEX_TEST_MODE:-0}" == 1 && "${CLAUDEX_TEST_INSTALL_LOCK_DIRECTORY:-0}" == 1 ]] || \
      ! ln -s "$install_lock_generation" "$generation/link-probe" 2>/dev/null; then
    install_lock_mode=directory
  fi
  rm -f "$generation/link-probe"
  while (( $(date +%s) < deadline )); do
    recover_install_lock_barriers
    if install_lock_barrier_exists; then sleep 0.1; continue; fi
    # A reclaimer that moved this installer's lock aside puts it back.
    if install_lock_is_own "$install_lock"; then
      install_lock_owned=1
      install_lock_test_pause HELD
      return 0
    fi
    if [[ "$install_lock_mode" == directory ]] && mkdir "$install_lock" 2>/dev/null; then
      (umask 077; printf '%s %s\n' "$$" "$install_lock_nonce" > "$install_lock/owner") 2>/dev/null || true
      if install_lock_is_own "$install_lock" && ! install_lock_barrier_exists; then
        install_lock_owned=1
        install_lock_test_pause HELD
        return 0
      fi
      withdraw_install_lock
      sleep 0.1
      continue
    fi
    # ln descends into an existing directory, so never aim it at a legacy lock.
    if [[ "$install_lock_mode" == link && ( ! -d "$install_lock" || -L "$install_lock" ) ]] && \
        ln -sn "$install_lock_generation" "$install_lock" 2>/dev/null; then
      if [[ -L "$install_lock" && "$(readlink "$install_lock" 2>/dev/null)" == "$install_lock_generation" ]]; then
        # A reclaimer may have moved a live lock aside just before this link
        # was published. Its barrier must be resolved before anyone proceeds.
        if ! install_lock_barrier_exists; then
          install_lock_owned=1
          install_lock_test_pause HELD
          return 0
        fi
        withdraw_install_lock
      else
        rm -f "$install_lock/$install_lock_generation" 2>/dev/null || true
      fi
      sleep 0.1
      continue
    fi
    if [[ -L "$install_lock" ]]; then
      if target=$(readlink "$install_lock" 2>/dev/null); then
        record=""
        if install_lock_generation_is_valid "$target"; then record=$(install_lock_generation_record "$target"); fi
        # A generation's owner record exists before its link, so a missing
        # record means the owner released it. Foreign links get a grace period.
        if { [[ -n "$record" ]] && ! install_lock_record_is_alive "$record"; } || \
            { [[ -z "$record" ]] && install_lock_generation_is_valid "$target"; } || \
            { [[ -z "$record" ]] && (( $(install_lock_age "$install_lock") >= 60 )); }; then
          install_lock_test_pause RECLAIM
          reclaim_install_lock link "$target" || true
        fi
      fi
    elif [[ -d "$install_lock" ]]; then
      # A lock directory from an earlier release or from the fallback form.
      record=$(install_lock_record "$install_lock")
      identity=$(install_lock_directory_identity "$install_lock")
      age=$(install_lock_age "$install_lock")
      if (( age >= 2 )) && [[ -n "$identity" ]] && { [[ -z "$record" ]] || ! install_lock_record_is_alive "$record"; }; then
        install_lock_test_pause RECLAIM
        reclaim_install_lock directory "$record" "$identity" || true
      fi
    elif [[ -e "$install_lock" ]]; then
      fail "unexpected entry at the install lock path: $install_lock"
    fi
    sleep 0.1
  done
  fail 'timed out waiting for another Claudex installation; retry after it finishes'
}

installer_is_interactive() {
  [[ "${CLAUDEX_TEST_INTERACTIVE_INSTALL:-0}" == 1 ]] || [[ -t 0 && -t 1 ]]
}

proxy_asset_details() {
  local os arch checksum
  case "$(uname -s)" in Darwin) os=darwin ;; Linux) os=linux ;;
    *) fail "unsupported Unix platform: $(uname -s); use install.ps1 on Windows" ;;
  esac
  case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; arm64|aarch64) arch=aarch64 ;;
    *) fail "unsupported CPU architecture: $(uname -m)" ;;
  esac
  case "${os}_${arch}" in
    darwin_aarch64) checksum=e0e4f3a13b8d13306547d9b43e434f6c914695349eb3016261c89a164661c792 ;;
    darwin_amd64) checksum=a214d3cab24aeb27c53f745a4a9006f56592600eafee5289ac253803274194a4 ;;
    linux_aarch64) checksum=a7c829d109a723defd29961f2a5f372c625cacadb30eb68658f4656770993b23 ;;
    linux_amd64) checksum=bda7e6a0c1f706afeef2034e4493972c2422a53748c3d843543ec4ea4aca3bb6 ;;
  esac
  printf '%s %s %s\n' "$os" "$arch" "$checksum"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'
  fi
}

managed_proxy_is_current() {
  [[ -x "$managed_proxy" ]] || return 1
  local version_output
  version_output=$("$managed_proxy" -version 2>&1 || true)
  [[ "${version_output%%$'\n'*}" == *"Version: $proxy_version"* ]]
}

install_proxy() {
  local os arch expected asset url archive actual details
  details=$(proxy_asset_details) || return
  read -r os arch expected <<< "$details"
  asset="CLIProxyAPI_${proxy_version}_${os}_${arch}.tar.gz"
  url="https://github.com/router-for-me/CLIProxyAPI/releases/download/v${proxy_version}/${asset}"
  proxy_temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/claudex-proxy.XXXXXX")
  archive="$proxy_temp_dir/$asset"
  printf 'Downloading verified internal compatibility service v%s for %s/%s...\n' "$proxy_version" "$os" "$arch"
  download_with_retry "$archive" "$url" 300 || fail "could not download compatibility service v$proxy_version from $url"
  command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || \
    fail 'sha256sum or shasum is required to verify the compatibility service'
  actual=$(sha256_file "$archive")
  [[ "$actual" == "$expected" ]] || fail "compatibility service checksum mismatch for $asset"
  tar -xzf "$archive" -C "$proxy_temp_dir" --no-same-owner cli-proxy-api
  install_file_atomic 755 "$proxy_temp_dir/cli-proxy-api" "$managed_proxy"
  rm -rf "$proxy_temp_dir"
  proxy_temp_dir=""
}

if (( package_managed_install )); then
  # Package managers own their shim/package directories and must retain the
  # directory policy needed for atomic upgrades and link management.
  mkdir -p "$bin_dir"
elif [[ "$bin_dir" == "$default_bin_dir" ]] || (( ! bin_dir_preexisted )); then
  # A protected launcher file is still replaceable when its parent grants
  # broad write/DeleteChild access. Direct/archive installs own this directory.
  protect_private_launcher_directory "$bin_dir"
else
  assert_custom_launcher_directory_safe "$bin_dir"
fi
mkdir -p "$config_dir" "$managed_bin_dir" "$auth_dir"
chmod 700 "$config_dir" "$managed_bin_dir" "$auth_dir"
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
acquire_install_lock
recover_incomplete_install_transactions
if [[ -r "$env_file" ]]; then
  bash -n "$env_file" >/dev/null 2>&1 || fail "$env_file has invalid shell syntax; repair it and run the installer again."
fi
begin_install_transaction

if [[ "$skip_deps" != 1 ]]; then
  command -v curl >/dev/null 2>&1 || fail 'curl is required to install Claudex'
  command -v jq >/dev/null 2>&1 || install_jq
  node_is_compatible || install_node
  command -v codex >/dev/null 2>&1 || install_codex
  if ! command -v claude >/dev/null 2>&1; then
    printf '%s\n' "Installing Claude Code with Anthropic's native installer..."
    claude_installer=$(mktemp "${TMPDIR:-/tmp}/claude-install.XXXXXX")
    # Fetched only over HTTPS (every redirect included) from the official
    # host; see docs/installation.md for why this tracks the latest release.
    download_with_retry "$claude_installer" https://claude.ai/install.sh 180 || \
      fail "could not download Claude Code's native installer from https://claude.ai/install.sh"
    claude_installer_status=0
    bash "$claude_installer" || claude_installer_status=$?
    (( claude_installer_status == 0 )) || \
      fail "Claude Code's native installer failed with exit code $claude_installer_status"
    rm -f "$claude_installer"
    claude_installer=""
    export PATH="$HOME/.local/bin:$PATH"
  fi
  if ! managed_proxy_is_current; then install_proxy; fi
elif ! node_is_compatible && [[ "${CLAUDEX_INSTALL_METHOD:-}" == archive && -r "$install_receipt_target" ]]; then
  # Archive self-updates historically disabled dependency installation. Allow
  # an existing installation to acquire the newly required bridge runtime so
  # releases predating skill compatibility do not get stuck in a rollback loop.
  install_node
fi

# Archive self updates skip third party dependency installs, but this release
# pins the managed compatibility service. Refresh an existing managed copy so a
# new pin never leaves the previous binary running new launchers.
if [[ "$skip_deps" == 1 && -e "$managed_proxy" ]] && ! managed_proxy_is_current; then
  command -v curl >/dev/null 2>&1 || fail 'curl is required to refresh the compatibility service'
  install_proxy
fi

for required_command in jq codex claude; do
  command -v "$required_command" >/dev/null 2>&1 || fail "'$required_command' is required but was not found in PATH"
done
node_is_compatible || fail 'Node.js 18 or newer is required for Claude and Codex skill compatibility'
node --check "$root/skill-bridge.cjs" >/dev/null || fail 'skill-bridge.cjs failed Node.js syntax validation'

if [[ "$skip_deps" != 1 && "${CLAUDEX_SKIP_CLAUDE_UPDATE:-0}" != 1 ]]; then
  printf '%s\n' 'Checking Claude Code for the latest compatible release...'
  if claude update >"$config_dir/claude-update-install.log" 2>&1; then
    mkdir -p "$config_dir/update"
    date +%s > "$config_dir/update/last-success"
  else
    printf '%s\n' 'install.sh: Claude Code update check failed; continuing with the installed version.' >&2
  fi
fi

proxy_token="${CLAUDEX_PROXY_TOKEN:-}"
if [[ -r "$env_file" ]]; then
  # shellcheck disable=SC1090
  source "$env_file"
  proxy_token="${CLAUDEX_PROXY_TOKEN:-$proxy_token}"
fi
if [[ -n "$caller_proxy_token_set" ]]; then proxy_token="$caller_proxy_token"; fi
existing_proxy_url="${CLAUDEX_PROXY_URL:-}"
if [[ -n "$caller_proxy_url_set" ]]; then
  runtime_proxy_url="${caller_proxy_url:-http://127.0.0.1:$proxy_port}"
elif [[ -n "$caller_proxy_port_set" && ( -z "$existing_proxy_url" || "$existing_proxy_url" =~ ^http://127\.0\.0\.1:[0-9]+/?$ ) ]]; then
  runtime_proxy_url="http://127.0.0.1:$proxy_port"
else
  runtime_proxy_url="${existing_proxy_url:-http://127.0.0.1:$proxy_port}"
fi
runtime_proxy_port="$proxy_port"
if [[ -z "$caller_proxy_port_set" && "$runtime_proxy_url" =~ ^http://127\.0\.0\.1:([0-9]+)/?$ ]]; then
  candidate_port="${BASH_REMATCH[1]}"
  if (( ${#candidate_port} <= 5 && 10#$candidate_port >= 1 && 10#$candidate_port <= 65535 )); then
    runtime_proxy_port="$(( 10#$candidate_port ))"
  fi
fi
if [[ -n "$caller_proxy_config_set" ]]; then runtime_proxy_config="$caller_proxy_config"; else runtime_proxy_config="${CLAUDEX_PROXY_CONFIG:-$proxy_config_target}"; fi
if [[ -n "$caller_proxy_bin_set" ]]; then runtime_proxy_bin="$caller_proxy_bin"; else runtime_proxy_bin="${CLAUDEX_PROXY_BIN:-$managed_proxy}"; fi
if [[ -n "$caller_auth_dir_set" ]]; then runtime_auth_dir="$caller_auth_dir"; else runtime_auth_dir="${CLAUDEX_CODEX_AUTH_DIR:-$auth_dir}"; fi
existing_node_bin="${CLAUDEX_NODE_BIN:-}"
mkdir -p "$runtime_auth_dir"
chmod 700 "$runtime_auth_dir"
if [[ -z "$proxy_token" ]]; then
  if command -v openssl >/dev/null 2>&1; then proxy_token=$(openssl rand -hex 32)
  else proxy_token=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
  fi
fi
[[ "$proxy_token" != *$'\n'* && "$proxy_token" != *$'\r'* ]] || fail 'local compatibility key contains a newline'

json_token=$(printf '%s' "$proxy_token" | jq -Rs '.')
json_auth_dir=$(printf '%s' "$runtime_auth_dir" | jq -Rs '.')
umask 077
proxy_config_tmp=$(mktemp "$config_dir/.cliproxyapi.yaml.tmp.XXXXXX")
{
  printf 'host: "127.0.0.1"\n'
  printf 'port: %s\n' "$runtime_proxy_port"
  printf 'auth-dir: %s\n' "$json_auth_dir"
  printf 'api-keys:\n  - %s\n' "$json_token"
  printf 'debug: false\nlogging-to-file: false\nlogs-max-total-size-mb: 100\n'
  printf 'usage-statistics-enabled: false\nrequest-retry: 3\nmax-retry-credentials: 1\n'
  printf 'max-retry-interval: 5\ntransient-error-cooldown-seconds: 1\n'
  printf 'streaming:\n  keepalive-seconds: 15\n  bootstrap-retries: 2\n'
} > "$proxy_config_tmp"
chmod 600 "$proxy_config_tmp"
mv -f "$proxy_config_tmp" "$proxy_config_target"
proxy_config_tmp=""

env_tmp=$(mktemp "$config_dir/.env.tmp.XXXXXX")
{
  printf 'CLAUDEX_PROXY_TOKEN=%q\n' "$proxy_token"
  printf 'CLAUDEX_PROXY_URL=%q\n' "$runtime_proxy_url"
  printf 'CLAUDEX_PROXY_CONFIG=%q\n' "$runtime_proxy_config"
  printf 'CLAUDEX_PROXY_BIN=%q\n' "$runtime_proxy_bin"
  printf 'CLAUDEX_CODEX_AUTH_DIR=%q\n' "$runtime_auth_dir"
  if [[ -x "$managed_node_dir/bin/node" ]]; then
    printf 'CLAUDEX_NODE_BIN=%q\n' "$managed_node_dir/bin"
  elif [[ -n "$existing_node_bin" && "$existing_node_bin" != "$managed_node_dir/bin" ]]; then
    printf 'CLAUDEX_NODE_BIN=%q\n' "$existing_node_bin"
  fi
  if [[ -r "$env_file" ]]; then
    awk '
      /^[[:space:]]*(export[[:space:]]+)?(CLAUDEX_PROXY_TOKEN|CLAUDEX_PROXY_URL|CLAUDEX_PROXY_CONFIG|CLAUDEX_PROXY_BIN|CLAUDEX_CODEX_AUTH_DIR|CLAUDEX_NODE_BIN)[[:space:]]*=/ { next }
      { print }
    ' "$env_file"
  fi
} > "$env_tmp"
mv -f "$env_tmp" "$env_file"
env_tmp=""
chmod 600 "$env_file"

install_file_atomic 755 "$root/claudex" "$launcher_target"
install_file_atomic 755 "$root/statusline" "$statusline_target"
install_file_atomic 755 "$root/usage-limit" "$usage_limit_target"
install_file_atomic 755 "$root/codex-session" "$codex_session_target"
install_file_atomic 644 "$root/preload.cjs" "$preload_target"
install_file_atomic 644 "$root/skill-bridge.cjs" "$skill_bridge_target"
install_file_atomic 755 "$root/self-update" "$self_update_target"
install_file_atomic 644 "$root/skills/usage-limit/SKILL.md" "$usage_skill_target"

printf -v quoted_statusline '%q' "$statusline_target"
settings_tmp=$(mktemp "$config_dir/settings.json.tmp.XXXXXX")
jq --arg command "/usr/bin/env bash $quoted_statusline" '.statusLine.command = $command' "$root/settings.json" > "$settings_tmp"
chmod 600 "$settings_tmp"
mv -f "$settings_tmp" "$settings_target"
settings_tmp=""

install_method="${CLAUDEX_INSTALL_METHOD:-}"
if [[ -z "$install_method" ]]; then
  # A linked git worktree has a .git file rather than a directory.
  if [[ -e "$root/.git" ]]; then install_method=git; else install_method=archive; fi
fi
[[ "$install_method" =~ ^(homebrew|scoop|winget|archive|git)$ ]] || fail "unsupported CLAUDEX_INSTALL_METHOD: $install_method"
install_version=$(jq -r '.version' "$root/package.json")
[[ "$install_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'package.json contains an invalid Claudex version'
# Updaters released before the move to BeamoTech run this installer, and the
# Windows one rejects any receipt that does not name BeamoINT/Claudex, which
# rolls the update back on every attempt. Keep that legacy spelling when the
# existing receipt uses it, on both platforms; current updaters accept both and
# always resolve releases through BeamoTech/Claudex.
receipt_repository="BeamoTech/Claudex"
if [[ -r "$install_receipt_target" ]] &&
    [[ "$(jq -r 'if (.repository | type) == "string" then .repository else "" end' "$install_receipt_target" 2>/dev/null || true)" == BeamoINT/Claudex ]]; then
  receipt_repository="BeamoINT/Claudex"
fi
receipt_tmp=$(mktemp "$config_dir/install.json.tmp.XXXXXX")
jq -n --arg version "$install_version" --arg method "$install_method" --arg binDir "$bin_dir" --arg repository "$receipt_repository" \
  '{schema: 1, version: $version, method: $method, binDir: $binDir, repository: $repository}' > "$receipt_tmp"
chmod 600 "$receipt_tmp"
mv -f "$receipt_tmp" "$install_receipt_target"
receipt_tmp=""

printf 'Installed Claudex launcher: %s\n' "$launcher_target"
printf 'Installed isolated config: %s\n' "$config_dir"
if [[ -z "${CLAUDEX_PACKAGE_ROOT:-}" && ! "${CLAUDEX_INSTALL_METHOD:-}" =~ ^(homebrew|scoop|winget)$ && ":$PATH:" != *":$bin_dir:"* ]]; then
  printf 'Add this directory to PATH: %s\n' "$bin_dir"
fi

auth_ready=0
if (( login )); then
  "$codex_session_target" login
  auth_ready=1
elif "$codex_session_target" sync >/dev/null 2>&1; then
  auth_ready=1
elif [[ "$skip_deps" != 1 ]] && installer_is_interactive; then
  printf '%s\n' 'Codex sign-in is required. Opening the official browser login now...'
  if "$codex_session_target" login; then auth_ready=1
  else printf '%s\n' "Claudex is installed, but Codex sign-in did not finish. Run 'claudex --login' to retry." >&2
  fi
else
  printf '%s\n' "Claudex is installed. Sign in with 'claudex --login', then run 'claudex'." >&2
fi

if [[ "$skip_service" != 1 && "$auth_ready" == 1 ]]; then
  if "$launcher_target" --doctor; then printf '%s\n' 'Claudex is ready. Run: claudex'
  else fail 'the live compatibility check did not pass; run `claudex --doctor` for details'
  fi
fi

commit_install_transaction
