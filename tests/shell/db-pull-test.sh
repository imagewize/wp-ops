#!/bin/bash
# db-pull-test.sh — offline end-to-end test of scripts/backup/db-pull.sh.
#
# Puts stub `trellis`, `ssh`, `wp` and `mktemp` binaries first on PATH, so the
# generated pull script really is parsed and run by each shell it passes
# through (host, VM, remote), without a VM, a server or a database. Run with
# /bin/bash (macOS 3.2 is the target shell):
#   /bin/bash tests/shell/db-pull-test.sh
#
# Regression coverage: unescaped double quotes around the remote cleanup trap
# once ended the PULL_COMMAND string early, so every Trellis VM pull died with
# "-f: command not found" (#318). `bash -n` does not catch that.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/vm" "$WORK/remote" "$WORK/trellis"
: > "$WORK/trellis/ansible.cfg"
export WORK

# Stub trellis: `trellis vm shell --workdir DIR -- CMD...` runs CMD in $WORK/vm.
cat > "$WORK/bin/trellis" <<'STUB'
#!/bin/bash
while [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done
shift
[ "$1" = bash ] && { shift; set -- /bin/bash "$@"; }
cd "$WORK/vm" && SIDE=vm exec "$@"
STUB

# Stub ssh: run the remote command (last argument) in a fresh shell, as sshd does.
cat > "$WORK/bin/ssh" <<'STUB'
#!/bin/bash
for last in "$@"; do :; done
SIDE=remote exec /bin/bash -c "${last//\/srv\/www\/example.com\/current/$WORK/remote}"
STUB

# Stub mktemp: a known path, so the test can check it was cleaned up.
cat > "$WORK/bin/mktemp" <<'STUB'
#!/bin/bash
echo "mktemp" >> "$WORK/calls.log"
: > "$WORK/remote-tmp"
echo "$WORK/remote-tmp"
STUB

cat > "$WORK/bin/wp" <<'STUB'
#!/bin/bash
echo "$SIDE wp $*" >> "$WORK/calls.log"
if [ "$SIDE" = remote ]; then base=https://example.com; else base=http://example.test; fi
case "$1 $2 ${3:-}" in
  "option get siteurl") echo "$base/wp" ;;
  "option get home") echo "$base" ;;
  "db export "*)
    echo "-- dump from $SIDE"
    [ "$SIDE" = remote ] && [ "${STUB_EXPORT_FAIL:-0}" = 1 ] && exit 1
    echo "-- Dump completed" ;;
  "db import "*) cat > "$WORK/imported.sql" ;;
  "db query SHOW TABLES"*) printf 'wp_posts\nwp_options\nwp_users\n' ;;
  "db tables "*)
    # Loads WordPress: on multisite that fails between the import and the
    # domain fixup, while wp_site still holds the remote domain.
    if [ "${STUB_MULTISITE:-0}" = 1 ] && ! grep -q "UPDATE wp_site" "$WORK/calls.log"; then
      echo "Error: Site 'example.test/' not found." >&2; exit 1
    fi
    printf 'wp_posts\nwp_options\nwp_users\n' ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/"*

FAILS=0
check() {
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; FAILS=$((FAILS + 1)); fi
}
called() { grep -qF -- "$1" "$WORK/calls.log"; }
not_called() { ! called "$1"; }
output_has() { grep -qF -- "$1" "$WORK/out.log"; }
output_lacks() { ! grep -qF -- "$1" "$WORK/out.log"; }

run_pull() {
  : > "$WORK/calls.log"
  rm -f "$WORK/imported.sql" "$WORK/remote-tmp"
  PATH="$WORK/bin:$PATH" TRELLIS_DIR="$WORK/trellis" \
    /bin/bash "$REPO/scripts/backup/db-pull.sh" example.com production --yes "$@" \
    > "$WORK/out.log" 2>&1
  RC=$?
}

# --- plain pull -------------------------------------------------------------
run_pull
check "pull: exits 0" test "$RC" -eq 0
check "pull: no command-not-found" output_lacks "command not found"
check "pull: dumps without table locks" called "remote wp db export - --single-transaction"
check "pull: imports the remote dump" grep -qs "dump from remote" "$WORK/imported.sql"
check "pull: reports the table count" output_has "Imported 3 tables"
check "pull: created a remote temp file" called "mktemp"
check "pull: removed the remote temp file" test ! -e "$WORK/remote-tmp"
check "pull: replaces the home URL" called "vm wp search-replace https://example.com http://example.test"
check "pull: leaves multisite tables alone" not_called "UPDATE wp_blogs"

# --- multisite pull ---------------------------------------------------------
export STUB_MULTISITE=1
run_pull --multisite
unset STUB_MULTISITE
check "multisite: exits 0" test "$RC" -eq 0
check "multisite: reports the table count" output_has "Imported 3 tables"
check "multisite: no site-not-found error" output_lacks "not found"
check "multisite: fixes wp_blogs" called "UPDATE wp_blogs SET domain = REPLACE(domain, 'example.com', 'example.test');"
check "multisite: fixes wp_site" called "UPDATE wp_site SET domain = REPLACE(domain, 'example.com', 'example.test');"

# --- failed remote export ---------------------------------------------------
export STUB_EXPORT_FAIL=1
run_pull
check "export failure: exits non-zero" test "$RC" -ne 0
check "export failure: does not claim success" output_lacks "Database pull complete"
check "export failure: got as far as the remote export" called "remote wp db export"
check "export failure: local database untouched" test ! -e "$WORK/imported.sql"
check "export failure: removed the remote temp file" test ! -e "$WORK/remote-tmp"

echo
if [ "$FAILS" -ne 0 ]; then
  echo "$FAILS check(s) failed; output of the last run:"
  cat "$WORK/out.log"
  exit 1
fi
echo "all checks passed"
