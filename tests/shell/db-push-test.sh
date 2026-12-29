#!/bin/bash
# db-push-test.sh — offline end-to-end test of scripts/backup/db-push.sh.
#
# Same approach as db-pull-test.sh: stub `trellis`, `ssh`, `wp` and `mktemp`
# binaries go first on PATH, so the generated push script really is run by each
# shell it passes through, without a VM, a server or a database. Run with
# /bin/bash (macOS 3.2 is the target shell):
#   /bin/bash tests/shell/db-push-test.sh
#
# Regression coverage: the pre-push backup once streamed `wp db export -`
# through SSH without --single-transaction, so a slow link kept the live
# site's tables locked for as long as the download took.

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
echo "$SIDE mktemp" >> "$WORK/calls.log"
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
  "db prefix "*) echo wp_ ;;
  "eval "*) echo no ;;
  "db tables "*) printf 'wp_posts\nwp_options\n' ;;
  "search-replace "*) printf 'CREATE TABLE a\nCREATE TABLE b\n-- pushed dump\n' ;;
  "db export "*)
    echo "-- backup from $SIDE"
    [ "${STUB_EXPORT_FAIL:-0}" = 1 ] && exit 1
    [ "${STUB_EXPORT_CUT:-0}" = 1 ] && exit 0
    echo "-- Dump completed" ;;
  "db import "*)
    cat > "$WORK/import.tmp"
    cat "$WORK/import.tmp" >> "$WORK/imported.sql"
    # Only the push itself fails; the restore that follows has to work.
    [ "${STUB_IMPORT_FAIL:-0}" = 1 ] && grep -q "pushed dump" "$WORK/import.tmp" && exit 1 ;;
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
output_has() { grep -qF -- "$1" "$WORK/out.log"; }
imported() { grep -qsF -- "$1" "$WORK/imported.sql"; }

run_push() {
  : > "$WORK/calls.log"
  rm -rf "$WORK/imported.sql" "$WORK/remote-tmp" "$WORK/vm/database_backup"
  PATH="$WORK/bin:$PATH" TRELLIS_DIR="$WORK/trellis" \
    /bin/bash "$REPO/scripts/backup/db-push.sh" example.com production --yes \
    > "$WORK/out.log" 2>&1 < /dev/null
  RC=$?
}
backup_text() { gzip -dc "$WORK"/vm/database_backup/example_com_production_*.sql.gz 2>/dev/null; }
backup_has() { backup_text | grep -qF -- "$1"; }

# --- plain push -------------------------------------------------------------
run_push
check "push: exits 0" test "$RC" -eq 0
check "push: backs up without table locks" called "remote wp db export - --single-transaction"
check "push: backup goes to a temp file on the server first" called "remote mktemp"
check "push: removed the remote temp file" test ! -e "$WORK/remote-tmp"
check "push: keeps the finished backup locally" backup_has "backup from remote"
check "push: imports the development dump" imported "pushed dump"

# --- failed or cut-short backup: nothing may be pushed ----------------------
for mode in FAIL CUT; do
  export "STUB_EXPORT_$mode=1"
  run_push
  unset "STUB_EXPORT_$mode"
  check "backup $mode: exits non-zero" test "$RC" -ne 0
  check "backup $mode: says nothing was pushed" output_has "nothing was pushed"
  check "backup $mode: remote database untouched" test ! -e "$WORK/imported.sql"
  check "backup $mode: removed the remote temp file" test ! -e "$WORK/remote-tmp"
done

# --- failed import: the backup is put back ----------------------------------
export STUB_IMPORT_FAIL=1
run_push
check "import failure: exits non-zero" test "$RC" -ne 0
check "import failure: restores the backup" imported "backup from remote"
check "import failure: reports the restore" output_has "back to its state before the push"

echo
if [ "$FAILS" -ne 0 ]; then
  echo "$FAILS check(s) failed; output of the last run:"
  cat "$WORK/out.log"
  exit 1
fi
echo "all checks passed"
