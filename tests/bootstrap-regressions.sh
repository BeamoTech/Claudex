#!/usr/bin/env bash
# Unix bootstrap verification failure paths with local fixture releases (no
# network). Each rejected release must fail with a clear message, never run
# its installer, and leave no extraction directory behind.
set -uo pipefail

readonly root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/claudex-bootstrap-test.XXXXXX")"
temporary=$(CDPATH= cd -- "$temporary" && pwd -P)
readonly temporary
trap 'rm -rf "$temporary"' EXIT

readonly version=9.8.7
readonly archive_name="claudex-$version.tar.gz"
readonly bin="$temporary/bin"
readonly bootstrap_tmp="$temporary/tmp"
readonly install_log="$temporary/install.log"
failures=0
mkdir -p "$bin" "$bootstrap_tmp"

# The fake curl serves the fixture release. Every request must cap redirects
# and keep them on HTTPS. FAKE_BOOTSTRAP_LATEST and FAKE_BOOTSTRAP_ARCHIVE_FINAL
# replace the final URL a redirect would end on.
cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
output="" url="" write_out="" proto_redir="" max_redirs=""
while (( $# > 0 )); do
  case "$1" in
    --output) output="$2"; shift 2 ;;
    --write-out) write_out="$2"; shift 2 ;;
    --proto-redir) proto_redir="$2"; shift 2 ;;
    --max-redirs) max_redirs="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "$proto_redir" != '=https' || ! "$max_redirs" =~ ^[0-9]+$ ]]; then
  printf 'fake curl: request without HTTPS redirect limits: %s\n' "$url" >&2; exit 2
fi
final="$url"
if [[ "$output" == /dev/null ]]; then
  final="${FAKE_BOOTSTRAP_LATEST:-https://github.com/BeamoTech/Claudex/releases/tag/v9.8.7}"
else
  case "$url" in
    https://github.com/BeamoTech/Claudex/releases/download/v9.8.7/SHA256SUMS) cp "$FAKE_BOOTSTRAP_FIXTURE/SHA256SUMS" "$output" ;;
    https://github.com/BeamoTech/Claudex/releases/download/v9.8.7/claudex-9.8.7.tar.gz)
      cp "$FAKE_BOOTSTRAP_FIXTURE/archive.tar.gz" "$output"
      final="${FAKE_BOOTSTRAP_ARCHIVE_FINAL:-https://release-assets.githubusercontent.com/github-production-release-asset/claudex-9.8.7.tar.gz}" ;;
    *) exit 22 ;;
  esac
fi
[[ "$write_out" != '%{url_effective}' ]] || printf '%s' "$final"
EOF
chmod +x "$bin/curl"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# new_fixture NAME [MANIFEST_VERSION] builds a release tree and prints its path.
new_fixture() {
  local fixture="$temporary/$1" manifest_version="${2:-$version}" required
  mkdir -p "$fixture/source/claudex-$version"
  printf '{"version":"%s"}\n' "$manifest_version" > "$fixture/source/claudex-$version/package.json"
  for required in claudex codex-session settings.json; do : > "$fixture/source/claudex-$version/$required"; done
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "${CLAUDEX_INSTALL_METHOD:-}:$*" > "$FAKE_BOOTSTRAP_INSTALL_LOG"' \
    > "$fixture/source/claudex-$version/install.sh"
  chmod +x "$fixture/source/claudex-$version/install.sh"
  printf '%s\n' "$fixture"
}

pack_fixture() {
  local fixture="$1"; shift
  tar -czf "$fixture/archive.tar.gz" -C "$fixture/source" "$@"
}

valid_sums() {
  printf '%s  %s\n' "$(sha256 "$1/archive.tar.gz")" "$archive_name" > "$1/SHA256SUMS"
}

# run_bootstrap FIXTURE [NAME=VALUE...] runs the bootstrap with extra fake
# curl settings.
run_bootstrap() {
  local fixture="$1"; shift
  rm -f "$install_log"
  env PATH="$bin:/usr/bin:/bin" TMPDIR="$bootstrap_tmp" FAKE_BOOTSTRAP_FIXTURE="$fixture" FAKE_BOOTSTRAP_INSTALL_LOG="$install_log" "$@" \
    "$root/bootstrap.sh" --login >"$temporary/bootstrap.out" 2>"$temporary/bootstrap.err"
}

expect_rejected() {
  local name="$1" fixture="$2" expected="$3"; shift 3
  if run_bootstrap "$fixture" "$@"; then
    printf 'FAIL %s: bootstrap accepted the release\n' "$name" >&2; failures=$(( failures + 1 ))
  elif ! grep -F -- "Claudex bootstrap: $expected" "$temporary/bootstrap.err" >/dev/null; then
    printf "FAIL %s: missing '%s' in: %s\n" "$name" "$expected" "$(<"$temporary/bootstrap.err")" >&2; failures=$(( failures + 1 ))
  elif [[ -e "$install_log" ]]; then
    printf 'FAIL %s: the installer ran\n' "$name" >&2; failures=$(( failures + 1 ))
  elif [[ -n "$(find "$bootstrap_tmp" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    printf 'FAIL %s: extraction directory left behind\n' "$name" >&2; failures=$(( failures + 1 ))
  else printf 'ok   %s\n' "$name"; fi
}

fixture=$(new_fixture valid)
pack_fixture "$fixture" "claudex-$version"
valid_sums "$fixture"
if run_bootstrap "$fixture" && [[ "$(<"$install_log")" == 'archive:--login' ]]; then
  printf 'ok   %s\n' 'a release with a valid checksum runs its installer'
else
  printf 'FAIL %s: %s\n' 'a release with a valid checksum runs its installer' "$(<"$temporary/bootstrap.err")" >&2
  failures=$(( failures + 1 ))
fi

expect_rejected 'a download redirected to a host outside the allowlist is rejected' "$fixture" \
  'refusing redirect to non-allowlisted URL: https://downloads.example.invalid/claudex-9.8.7.tar.gz' \
  FAKE_BOOTSTRAP_ARCHIVE_FINAL=https://downloads.example.invalid/claudex-9.8.7.tar.gz
expect_rejected 'a latest release redirect away from the repository is rejected' "$fixture" \
  'the latest-release redirect did not stay on the expected GitHub repository' \
  FAKE_BOOTSTRAP_LATEST=https://github.example.invalid/BeamoTech/Claudex/releases/tag/v9.8.7

fixture=$(new_fixture mismatch)
pack_fixture "$fixture" "claudex-$version"
printf '%s  %s\n' "$(printf '%064d' 0)" "$archive_name" > "$fixture/SHA256SUMS"
expect_rejected 'a checksum mismatch is rejected' "$fixture" "checksum mismatch for $archive_name"

fixture=$(new_fixture missing)
pack_fixture "$fixture" "claudex-$version"
printf '%s  %s\n' "$(sha256 "$fixture/archive.tar.gz")" "claudex-$version-windows.zip" > "$fixture/SHA256SUMS"
expect_rejected 'a missing checksum entry is rejected' "$fixture" "SHA256SUMS has no unique valid digest for $archive_name"

fixture=$(new_fixture duplicate)
pack_fixture "$fixture" "claudex-$version"
valid_sums "$fixture"
printf '%s  %s\n' "$(printf '%064d' 0)" "$archive_name" >> "$fixture/SHA256SUMS"
expect_rejected 'duplicate checksum entries are rejected' "$fixture" "SHA256SUMS has no unique valid digest for $archive_name"

fixture=$(new_fixture duplicate-identical)
pack_fixture "$fixture" "claudex-$version"
valid_sums "$fixture"
cat "$fixture/SHA256SUMS" "$fixture/SHA256SUMS" > "$fixture/SHA256SUMS.twice"
mv "$fixture/SHA256SUMS.twice" "$fixture/SHA256SUMS"
expect_rejected 'repeated identical checksum entries are rejected' "$fixture" "SHA256SUMS has no unique valid digest for $archive_name"

fixture=$(new_fixture malformed)
pack_fixture "$fixture" "claudex-$version"
printf '%s  %s\n' "$(sha256 "$fixture/archive.tar.gz" | cut -c2-)" "$archive_name" > "$fixture/SHA256SUMS"
expect_rejected 'a malformed digest is rejected' "$fixture" "SHA256SUMS has no unique valid digest for $archive_name"

fixture=$(new_fixture outside-root)
: > "$fixture/source/outside.txt"
pack_fixture "$fixture" "claudex-$version" outside.txt
valid_sums "$fixture"
expect_rejected 'an archive entry outside the release root is rejected' "$fixture" 'archive entry is outside'

fixture=$(new_fixture symlink)
ln -s ../outside "$fixture/source/claudex-$version/link"
pack_fixture "$fixture" "claudex-$version"
valid_sums "$fixture"
expect_rejected 'an archive with a symbolic link is rejected' "$fixture" 'release archive contains a link or unsupported filesystem entry'

fixture=$(new_fixture version 1.0.0)
pack_fixture "$fixture" "claudex-$version"
valid_sums "$fixture"
expect_rejected 'a release whose manifest version differs is rejected' "$fixture" "archive version 1.0.0 does not match release $version"

if (( failures > 0 )); then
  printf '%s bootstrap regression(s) failed\n' "$failures" >&2
  exit 1
fi
printf '%s\n' 'bootstrap regressions passed'
