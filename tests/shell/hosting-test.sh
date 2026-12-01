#!/bin/bash
# hosting-test.sh — offline test of the scripts/hosting shell commands.
#
# Puts stub `curl` and `wp` binaries first on PATH, runs each command, and
# asserts on the URLs and quoted FTP commands curl was handed. No network, no
# real FTP host. Run with /bin/bash (macOS 3.2 is the target shell):
#   /bin/bash tests/shell/hosting-test.sh
#
# Regression coverage: ftp-files-pull and plugin-version-probe once prefixed
# paths with the docroot that ftp.sh already adds (ftp://h/public_html/public_html/...),
# ftp-db-backup once derived a mangled default --name, and left the remote dump
# behind when curl failed.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOSTING="$REPO/scripts/hosting"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
LOG="$WORK/curl.log"

# Stub curl: log every argument; answer based on the URL.
cat > "$WORK/bin/curl" <<'STUB'
#!/bin/bash
out=""; url=""; list=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -s) list=1; shift ;;
    --netrc-file|--max-time) shift 2 ;;
    --quote) echo "QUOTE $2" >> "$STUB_LOG"; shift 2 ;;
    -T) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "URL $url" >> "$STUB_LOG"
case "$url" in
  *\?token=*)
    [ "${STUB_TRIGGER_FAIL:-0}" = 1 ] && exit 22
    echo "OK dump.sql.gz 10 bytes gzipped"; exit 0 ;;
esac
if [ "$list" = 1 ]; then
  case "$url" in
    */wp-content/uploads/) echo "-rw-r--r-- 1 u g 5 Jan 1 12:00 a.jpg" ;;
  esac
  exit 0
fi
if [ -n "$out" ]; then echo data > "$out"; exit 0; fi
case "$url" in
  */wp-includes/version.php) echo "\$wp_version = '6.0';" ;;
  *) echo "Version: 1.0" ;;
esac
STUB

# Stub wp: just enough output for plugin-version-probe.
cat > "$WORK/bin/wp" <<'STUB'
#!/bin/bash
case "$*" in
  "plugin list"*) printf 'name,version,update_version\nfoo,1.0,\n' ;;
  "theme list"*)  printf 'slug,version\n' ;;
  "core version") echo 6.0 ;;
esac
STUB
chmod +x "$WORK/bin/curl" "$WORK/bin/wp"

export PATH="$WORK/bin:$PATH"
export STUB_LOG="$LOG"
export FTP_PASSWORD="not-a-real-password"
COMMON=(--host ftp.example.test --user u --root public_html)

FAILS=0
check() { # check <description> <command...>
  local desc="$1"; shift
  if "$@"; then echo "ok   - $desc"; else echo "FAIL - $desc"; FAILS=$((FAILS + 1)); fi
}
log_has()    { grep -qF -- "$1" "$LOG"; }
log_lacks()  { ! grep -qF -- "$1" "$LOG"; }

# --- ftp-files-pull ---------------------------------------------------------
: > "$LOG"
/bin/bash "$HOSTING/ftp-files-pull.sh" "${COMMON[@]}" --dest "$WORK/uploads" >/dev/null 2>&1
check "files-pull: no doubled docroot" log_lacks "public_html/public_html"
check "files-pull: lists the uploads dir" log_has "URL ftp://ftp.example.test/public_html/wp-content/uploads/"
check "files-pull: downloads the file" log_has "URL ftp://ftp.example.test/public_html/wp-content/uploads/a.jpg"
check "files-pull: file lands directly under --dest (no nested remote path)" test -f "$WORK/uploads/a.jpg"

# --- plugin-version-probe ---------------------------------------------------
mkdir -p "$WORK/site/wp-content/plugins/foo"
echo "<?php /* Plugin Name: Foo */" > "$WORK/site/wp-content/plugins/foo/foo.php"
: > "$LOG"
PROBE_OUT=$(/bin/bash "$HOSTING/plugin-version-probe.sh" "${COMMON[@]}" --path "$WORK/site" 2>/dev/null)
check "probe: no doubled docroot" log_lacks "public_html/public_html"
check "probe: reads the plugin header under the docroot" log_has "URL ftp://ftp.example.test/public_html/wp-content/plugins/foo/foo.php"
check "probe: reports the plugin as OK" grep -q '^foo|1.0||1.0|OK$' <<<"$PROBE_OUT"

# --- ftp-db-backup ----------------------------------------------------------
: > "$LOG"
/bin/bash "$HOSTING/ftp-db-backup.sh" "${COMMON[@]}" --url https://my-site.example.com --dest "$WORK/db" >/dev/null 2>&1
check "db-backup: default name is host with . and - as _" test -f "$WORK/db/my_site_example_com.sql.gz"
check "db-backup: deletes the payload" log_has "QUOTE DELE public_html/.wp-ops-dump-"
check "db-backup: deletes the dump" log_has ".php.sql.gz"

: > "$LOG"
STUB_TRIGGER_FAIL=1 /bin/bash "$HOSTING/ftp-db-backup.sh" "${COMMON[@]}" --url https://example.com --dest "$WORK/db2" >/dev/null 2>&1
rc=$?
check "db-backup: trigger failure exits non-zero" test "$rc" -ne 0
check "db-backup: trigger failure still deletes remote files" log_has "QUOTE DELE public_html/.wp-ops-dump-"

echo
if [ "$FAILS" -ne 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
