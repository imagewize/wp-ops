#!/bin/bash
# database-playbooks-test.sh — run the database-backup, database-pull and
# database-push playbooks for real against a stub `wp`, on a local connection.
# No server, VM or database.
#   /bin/bash tests/ansible/database-playbooks-test.sh
#
# Needs ansible-playbook. Without it the test is skipped, except when
# REQUIRE_ANSIBLE=1 (set in CI), where that is a failure.
#
# Regression coverage: the live export ran without --single-transaction, and
# without pipefail a failed export passed as a good backup.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
if ! command -v ansible-playbook >/dev/null; then
  [ "${REQUIRE_ANSIBLE:-0}" = 1 ] && { echo "FAIL ansible-playbook not found"; exit 1; }
  echo "SKIPPED: ansible-playbook not found"
  exit 0
fi

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
PYTHON="$(command -v python3)"

FAILS=0
check() {
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; FAILS=$((FAILS + 1)); fi
}

# setup NAME: a throwaway Trellis project, its site, and a "server".
setup() {
  W="$ROOT/$1"
  SERVER="$W/www/example.com/current"
  mkdir -p "$W/bin" "$W/site" "$SERVER" "$W/trellis/group_vars/development" "$W/trellis/group_vars/production"
  cp "$REPO"/trellis/backup/database-*.yml "$REPO/trellis/backup/variable-check.yml" "$W/trellis/"
  : > "$W/calls.log"
  cat > "$W/bin/wp" <<'STUB'
#!/bin/bash
case "$PWD" in */www/*) side=remote ;; *) side=dev ;; esac
echo "$side wp $*" >> "$W/calls.log"
case "$1 $2" in
  "db export")
    echo "-- dump from $side"
    [ "$side" = remote ] && [ "${STUB_EXPORT_FAIL:-0}" = 1 ] && exit 1
    echo "-- Dump completed" ;;
  "db import") cat > "$W/imported-$side.sql" ;;
esac
exit 0
STUB
  printf '#!/bin/bash\nexit 1\n' > "$W/bin/trellis"
  chmod +x "$W/bin/"*
  printf '[web]\nserver ansible_connection=local ansible_python_interpreter=%s\n[production]\nserver\n' "$PYTHON" > "$W/trellis/hosts"
  for e in development:example.test production:example.com; do
    printf 'wordpress_sites:\n  example.com:\n    local_path: ../site\n    site_hosts:\n      - canonical: %s\n' "${e#*:}" \
      > "$W/trellis/group_vars/${e%%:*}/wordpress_sites.yml"
  done
}
play() {
  (cd "$W/trellis" && export W && PATH="$W/bin:$PATH" ansible-playbook -i hosts "$1" \
    -e "www_root=$W/www" -e "web_user=$(id -un)" -e dev_target=host \
    -e site=example.com -e env=production) > "$W/out.log" 2>&1
  RC=$?
  [ -z "${EXPECT_FAIL:-}" ] && [ "$RC" -ne 0 ] && tail -20 "$W/out.log"
}
live_export_safe() { grep '^remote wp db export' "$W/calls.log" | grep -qF -- '--single-transaction'; }
server_clean() { [ -z "$(ls -A "$SERVER")" ]; }
complete_backup() { gzip -dc "$W"/site/database_backup/*"$1"*.sql.gz 2>/dev/null | grep -q -- '-- Dump completed'; }

for name in backup pull push; do
  setup "$name"
  play "database-$name.yml"
  check "$name: exits 0" test "$RC" -eq 0
  check "$name: live export takes no table locks" live_export_safe
  check "$name: leaves no dump on the server" server_clean
  check "$name: keeps a complete local backup" complete_backup example_com

  setup "$name-fail"
  EXPECT_FAIL=1 STUB_EXPORT_FAIL=1
  export STUB_EXPORT_FAIL
  play "database-$name.yml"
  unset EXPECT_FAIL STUB_EXPORT_FAIL
  check "$name, export fails: exits non-zero" test "$RC" -ne 0
  check "$name, export fails: got as far as the export" grep -q '^remote wp db export' "$W/calls.log"
  check "$name, export fails: nothing imported" test -z "$(ls "$W"/imported-* 2>/dev/null)"
done
check "pull: imports the live dump into development" grep -qs "dump from remote" "$ROOT/pull/imported-dev.sql"
check "push: imports the development dump on the server" grep -qs "dump from dev" "$ROOT/push/imported-remote.sql"

echo
if [ "$FAILS" -ne 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
