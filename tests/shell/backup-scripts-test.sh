#!/bin/bash
# backup-scripts-test.sh — offline test of the smaller backup scripts:
# db-backup.sh, wp-db-backup.sh and site-backup.sh, plus the remote quoting in
# remote-ttfb-ua.sh. db-pull and db-push have their own test files.
#
# Stub `ssh`, `wp` and `mktemp` binaries go first on PATH: no network, no
# server, no database. Run with /bin/bash (macOS 3.2 is the target shell):
#   /bin/bash tests/shell/backup-scripts-test.sh
#
# Regression coverage: dumps of a live site without --single-transaction keep
# its tables locked (Dec 18, 2026), and a failed export must never pass as a
# good backup.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export WORK

SITE="$WORK/srv/www/example.com"
mkdir -p "$WORK/bin" "$WORK/remote-tmp" "$SITE/current/web/wp" "$SITE/shared/uploads" "$WORK/run"
: > "$SITE/current/web/wp/wp-load.php"
: > "$SITE/shared/uploads/a.jpg"

# Stub ssh: run the remote command (last argument) in a fresh shell, as sshd does.
cat > "$WORK/bin/ssh" <<'STUB'
#!/bin/bash
for last in "$@"; do :; done
echo "$last" > "$WORK/ssh-last"
[ "${STUB_SSH_CAPTURE:-0}" = 1 ] && exit 0
exec /bin/bash -c "${last//\/srv\//$WORK/srv/}"
STUB

cat > "$WORK/bin/mktemp" <<'STUB'
#!/bin/bash
: > "$WORK/remote-tmp/dump"
echo "$WORK/remote-tmp/dump"
STUB

cat > "$WORK/bin/wp" <<'STUB'
#!/bin/bash
echo "wp $*" >> "$WORK/calls.log"
case "$1 $2" in
  "option get") echo "https://example.com" ;;
  "db export")
    out=/dev/stdout
    [ "$3" = - ] || out="$3"
    echo "-- data" > "$out"
    [ "${STUB_EXPORT_FAIL:-0}" = 1 ] && exit 1
    [ "${STUB_EXPORT_CUT:-0}" = 1 ] && exit 0
    if [ "$3" = - ]; then echo "-- Dump completed"; else echo "-- Dump completed" >> "$out"; fi ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/"*

FAILS=0
check() {
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; FAILS=$((FAILS + 1)); fi
}
exported_safely() { grep 'wp db export' "$WORK/calls.log" | grep -qF -- '--single-transaction'; }
no_remote_temp() { [ -z "$(ls -A "$WORK/remote-tmp")" ]; }
has_complete_backup() { gzip -dc "$WORK/run/$1"/*.sql.gz 2>/dev/null | grep -q -- '-- Dump completed'; }

run() {
  : > "$WORK/calls.log"
  (cd "$WORK/run" && PATH="$WORK/bin:$PATH" /bin/bash "$@") > "$WORK/out.log" 2>&1 < /dev/null
  RC=$?
}

# --- db-backup --------------------------------------------------------------
DB_BACKUP="$REPO/scripts/backup/db-backup.sh"
run "$DB_BACKUP" example.com production --dest good
check "db-backup: exits 0" test "$RC" -eq 0
check "db-backup: dumps without table locks" exported_safely
check "db-backup: keeps a complete backup" has_complete_backup good
check "db-backup: removed the remote temp file" no_remote_temp

for mode in FAIL CUT; do
  export "STUB_EXPORT_$mode=1"
  run "$DB_BACKUP" example.com production --dest "bad-$mode"
  unset "STUB_EXPORT_$mode"
  check "db-backup $mode: exits non-zero" test "$RC" -ne 0
  check "db-backup $mode: removed the remote temp file" no_remote_temp
done

mkdir -p "$WORK/run/prune"
for f in example_com_production_2020_01_01_00_00_00 example_com_staging_2020_01_01_00_00_00; do
  : > "$WORK/run/prune/$f.sql.gz"
  touch -t 202001010000 "$WORK/run/prune/$f.sql.gz"
done
run "$DB_BACKUP" example.com production --dest prune --keep-days 30 --keep-min 1
check "db-backup prune: deletes the old production backup" test ! -e "$WORK/run/prune/example_com_production_2020_01_01_00_00_00.sql.gz"
check "db-backup prune: leaves staging alone" test -e "$WORK/run/prune/example_com_staging_2020_01_01_00_00_00.sql.gz"

# --- wp-db-backup -----------------------------------------------------------
WP_BACKUP="$REPO/scripts/backup/wp-db-backup.sh"
run "$WP_BACKUP" --host web@example.com --site-path /srv/www/example.com/current --dest wpgood
check "wp-db-backup: exits 0" test "$RC" -eq 0
check "wp-db-backup: dumps without table locks" exported_safely
check "wp-db-backup: keeps a complete backup" has_complete_backup wpgood
export STUB_EXPORT_FAIL=1
run "$WP_BACKUP" --host web@example.com --site-path /srv/www/example.com/current --dest wpbad
unset STUB_EXPORT_FAIL
check "wp-db-backup failure: exits non-zero" test "$RC" -ne 0
check "wp-db-backup failure: got as far as the export" exported_safely
check "wp-db-backup failure: leaves no backup behind" test -z "$(ls -A "$WORK/run/wpbad" 2>/dev/null)"

# --- site-backup ------------------------------------------------------------
# Runs on the server with fixed /srv paths, so test a copy that points at $WORK.
sed "s#/srv/#$WORK/srv/#g" "$REPO/scripts/backup/site-backup.sh" > "$WORK/site-backup.sh"
run "$WORK/site-backup.sh" example.com
check "site-backup: exits 0" test "$RC" -eq 0
check "site-backup: dumps without table locks" exported_safely
check "site-backup: writes the database archive" test -n "$(ls "$WORK/srv/backups/example.com/database/" 2>/dev/null)"
export STUB_EXPORT_FAIL=1
run "$WORK/site-backup.sh" example.com
unset STUB_EXPORT_FAIL
check "site-backup failure: exits non-zero" test "$RC" -ne 0

# --- remote-ttfb-ua: URLs survive the remote shell ---------------------------
export STUB_SSH_CAPTURE=1
run "$REPO/scripts/monitoring/remote-ttfb-ua.sh" web@example.com 'https://example.com/?a=1&b=2' 'https://example.com/x y'
unset STUB_SSH_CAPTURE
REMOTE_ARGS=$(sed 's/^bash -s --/printf "[%s]" /' "$WORK/ssh-last")
check "remote-ttfb-ua: quotes URLs for the remote shell" \
  test "$(/bin/bash -c "$REMOTE_ARGS" 2>/dev/null)" = '[https://example.com/?a=1&b=2][https://example.com/x y]'

# --- every export of a live database, anywhere in the repo ------------------
# Exports of the development database are fine without the flag; they are the
# lines listed here. Anything new has to use --single-transaction.
UNSAFE=$(cd "$REPO" && git grep -nE 'wp db export .*(\||>|TEMP_SQL)' -- 'scripts/*.sh' 'trellis/*.yml' 'trellis/*.sh' \
  | grep -vE -- '--single-transaction|^[^:]+:[0-9]+: *#|dev_cmd:|\$\{DEV_DUMP\}|echo ')
check "no live export without --single-transaction" test -z "$UNSAFE"
[ -z "$UNSAFE" ] || echo "$UNSAFE"

echo
if [ "$FAILS" -ne 0 ]; then
  echo "$FAILS check(s) failed; output of the last run:"
  cat "$WORK/out.log"
  exit 1
fi
echo "all checks passed"
