#!/bin/bash
# ftp-db-backup.sh — back up the database of a WordPress site that offers only
# FTP (no SSH, no WP-CLI — typical shared-hosting packages).
#
# How it works: the sibling payload ftp-db-dump.php is uploaded into the
# remote docroot under a random name with a one-time token injected, triggered
# once over HTTPS (the payload reads wp-config.php, dumps via mysqldump or
# PDO, gzips), the resulting .sql.gz is downloaded over FTP, and both remote
# files are deleted immediately. The dump lands locally in --dest.
#
# Requirements: FTP upload rights, and the site reachable over HTTPS at --url
# (the docroot must map to the site root, as on cPanel/Plesk-style hosts).
#
# Usage:
#   ftp-db-backup.sh --url https://example.com --host s243.example.nl --user jasper@example.com [--root public_html]
#
# @desc     Back up a remote WordPress database over FTP + one HTTPS trigger (no SSH/WP-CLI needed): uploads a token-gated PHP dump payload, downloads the .sql.gz, deletes the remote files
# @category hosting
# @platform any
# @runs     local
# @mutates  true
# @requires curl python3 openssl
# @flag     --url     required  {https://example.com}  Site URL whose docroot is the FTP root
# @flag     --host    optional  {s243.webhostingserver.nl}  FTP host (default: $FTP_HOST)
# @flag     --user    optional  {jasper@example.com}  FTP user (default: $FTP_USER)
# @flag     --root    optional  {public_html}  Remote docroot (default: $FTP_ROOT or public_html)
# @flag     --site    optional  {example-oneworld}  FileZilla Site Manager entry for the FTP password
# @flag     --dest    optional  {database_backup}  Local destination directory
# @flag     --name    optional  {example_com}  Backup basename (default: derived from the URL host)
# @flag     --token   optional  {random hex}  One-time token for the payload (default: generated)
# @flag     --keep-remote  optional  {false}  Do not delete the remote payload/dump after download
# @example  wp-ops ftp-db-backup --url https://example.com --host s243.example.nl --user jasper@example.com
# @example  wp-ops ftp-db-backup --url https://example.com --host s243.example.nl --user jasper@example.com --dest ~/backups --name example_com

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FTP="$HERE/ftp.sh"
PAYLOAD_SRC="$HERE/ftp-db-dump.php"

URL=""
HOST="${FTP_HOST:-}"
USER_NAME="${FTP_USER:-}"
ROOT="${FTP_ROOT:-public_html}"
SITE="${FTP_SITE:-}"
DEST="database_backup"
NAME=""
TOKEN=""
KEEP_REMOTE=0
CLEANUP_FAILED=0

while [ $# -gt 0 ]; do
  case "$1" in
    --url)  URL="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --user) USER_NAME="$2"; shift 2 ;;
    --root) ROOT="$2"; shift 2 ;;
    --site) SITE="$2"; shift 2 ;;
    --dest) DEST="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --keep-remote) KEEP_REMOTE=1; shift ;;
    --url=*|--host=*|--user=*|--root=*|--site=*|--dest=*|--name=*|--token=*)
      case "$1" in
        --url=*)  URL="${1#--url=}" ;;
        --host=*) HOST="${1#--host=}" ;;
        --user=*) USER_NAME="${1#--user=}" ;;
        --root=*) ROOT="${1#--root=}" ;;
        --site=*) SITE="${1#--site=}" ;;
        --dest=*) DEST="${1#--dest=}" ;;
        --name=*) NAME="${1#--name=}" ;;
        --token=*) TOKEN="${1#--token=}" ;;
      esac
      shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "ftp-db-backup: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

[ -n "$URL" ]       || { echo "ftp-db-backup: --url is required" >&2; exit 1; }
[ -n "$HOST" ]      || { echo "ftp-db-backup: --host (or FTP_HOST) is required" >&2; exit 1; }
[ -n "$USER_NAME" ] || { echo "ftp-db-backup: --user (or FTP_USER) is required" >&2; exit 1; }
[ -f "$PAYLOAD_SRC" ] || { echo "ftp-db-backup: payload $PAYLOAD_SRC missing" >&2; exit 1; }

[ -n "$TOKEN" ] || TOKEN=$(openssl rand -hex 16)
case "$TOKEN" in
  *[!A-Za-z0-9]*) echo "ftp-db-backup: --token may only contain letters and digits" >&2; exit 1 ;;
esac
[ -n "$NAME" ]  || NAME=$(echo "${URL#*://}" | cut -d/ -f1 | tr '.-' '__' | tr -cd 'a-zA-Z0-9_' )

FTP_ARGS=(--host "$HOST" --user "$USER_NAME" --root "$ROOT")
[ -n "$SITE" ] && FTP_ARGS+=(--site "$SITE")

REMOTE_PHP=".wp-ops-dump-$TOKEN.php"
REMOTE_SQL="$REMOTE_PHP.sql.gz"
LOCAL_PAYLOAD=$(mktemp /tmp/wp-ops-dump-XXXXXX.php)
mkdir -p "$DEST"
LOCAL_SQL="$DEST/$NAME.sql.gz"

cleanup_remote() {
  if [ "$KEEP_REMOTE" -eq 1 ]; then return 0; fi
  # The payload deletes itself after a successful run, so its DELE is
  # best-effort (the "*" prefix tells curl to carry on past a 550). The dump
  # DELE is not: if it fails the dump is still on the server, so say so loudly.
  if ! "$FTP" "${FTP_ARGS[@]}" \
    --quote "DELE $ROOT/$REMOTE_SQL" \
    --quote "*DELE $ROOT/$REMOTE_PHP" \
    "ftp://$HOST/$ROOT/" >/dev/null 2>&1; then
    echo "ftp-db-backup: WARNING: remote cleanup failed. Delete $ROOT/$REMOTE_SQL and $ROOT/$REMOTE_PHP over FTP now." >&2
    CLEANUP_FAILED=1
  fi
}
# Runs on every exit path (curl/FTP failure under set -e, bad response, success),
# so a dump is never left in the docroot. cleanup_remote is idempotent.
on_exit() {
  local rc=$?
  rm -f "$LOCAL_PAYLOAD"
  cleanup_remote
  if [ "$CLEANUP_FAILED" -eq 1 ] && [ "$rc" -eq 0 ]; then rc=1; fi
  exit "$rc"
}
trap on_exit EXIT

# 1. stage the payload with the token injected, under a random name
sed "s/__TOKEN__/$TOKEN/" "$PAYLOAD_SRC" > "$LOCAL_PAYLOAD"
"$FTP" "${FTP_ARGS[@]}" -T "$LOCAL_PAYLOAD" "$REMOTE_PHP"

# 2. trigger it once over HTTPS
RESP=$(curl -fsS --max-time 300 "$URL/$REMOTE_PHP?token=$TOKEN")
case "$RESP" in
  OK\ *) echo "$RESP" ;;
  *) echo "ftp-db-backup: unexpected payload response: $RESP" >&2; exit 1 ;;
esac

# 3. download the dump, then remove both remote files
if ! "$FTP" "${FTP_ARGS[@]}" -o "$LOCAL_SQL" "$REMOTE_SQL"; then
  rm -f "$LOCAL_SQL" # never leave a truncated dump that looks like a backup
  echo "ftp-db-backup: download failed" >&2
  exit 1
fi

echo "saved: $LOCAL_SQL ($(du -h "$LOCAL_SQL" | cut -f1))"
