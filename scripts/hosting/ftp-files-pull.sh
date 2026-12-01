#!/bin/bash
# ftp-files-pull.sh — download part of a remote WordPress site over FTP (for
# hosts without SSH, where rsync/files-pull can't run).
#
# Walks the remote listing recursively (via the sibling ftp.sh wrapper) and
# downloads every file under --remote-path into --dest, preserving the
# directory structure. Default target is wp-content/uploads — the part that
# matters for a files backup on a limited host.
#
# FTP is slow and hosts throttle it, so keep --max-depth and --max-files sane
# and run big pulls in the background.
#
# Usage:
#   ftp-files-pull.sh --host s243.example.nl --user jasper@example.com [--root public_html] [--remote-path wp-content/uploads] [--dest uploads-backup]
#
# @desc     Pull a remote directory tree (default wp-content/uploads) from a WordPress host over FTP into a local directory, preserving structure — the files backup for hosts without SSH
# @category hosting
# @platform any
# @runs     local
# @mutates  false
# @requires curl python3
# @flag     --host        optional  {s243.webhostingserver.nl}  FTP host (default: $FTP_HOST)
# @flag     --user        optional  {jasper@example.com}  FTP user (default: $FTP_USER)
# @flag     --root        optional  {public_html}  Remote docroot (default: $FTP_ROOT or public_html)
# @flag     --site        optional  {example-oneworld}  FileZilla Site Manager entry for the FTP password
# @flag     --remote-path optional  {wp-content/uploads}  Directory under the docroot to pull
# @flag     --dest        optional  {uploads-backup}  Local destination directory
# @flag     --max-depth   optional  {10}  Recursion depth
# @flag     --max-files   optional  {10000}  Safety cap on files downloaded in one run
# @example  wp-ops ftp-files-pull --host s243.example.nl --user jasper@example.com --dest ~/backups/example-uploads
# @example  wp-ops ftp-files-pull --host s243.example.nl --user jasper@example.com --remote-path wp-content --max-depth 4

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FTP="$HERE/ftp.sh"

HOST="${FTP_HOST:-}"
USER_NAME="${FTP_USER:-}"
ROOT="${FTP_ROOT:-public_html}"
SITE="${FTP_SITE:-}"
REMOTE_PATH="wp-content/uploads"
DEST=""
MAX_DEPTH=10
MAX_FILES=10000
CAP_WARNED=0
COUNT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --host)        HOST="$2"; shift 2 ;;
    --user)        USER_NAME="$2"; shift 2 ;;
    --root)        ROOT="$2"; shift 2 ;;
    --site)        SITE="$2"; shift 2 ;;
    --remote-path) REMOTE_PATH="$2"; shift 2 ;;
    --dest)        DEST="$2"; shift 2 ;;
    --max-depth)   MAX_DEPTH="$2"; shift 2 ;;
    --max-files)   MAX_FILES="$2"; shift 2 ;;
    --host=*|--user=*|--root=*|--site=*|--remote-path=*|--dest=*|--max-depth=*|--max-files=*)
      case "$1" in
        --host=*)        HOST="${1#--host=}" ;;
        --user=*)        USER_NAME="${1#--user=}" ;;
        --root=*)        ROOT="${1#--root=}" ;;
        --site=*)        SITE="${1#--site=}" ;;
        --remote-path=*) REMOTE_PATH="${1#--remote-path=}" ;;
        --dest=*)        DEST="${1#--dest=}" ;;
        --max-depth=*)   MAX_DEPTH="${1#--max-depth=}" ;;
        --max-files=*)   MAX_FILES="${1#--max-files=}" ;;
      esac
      shift ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "ftp-files-pull: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

[ -n "$HOST" ]      || { echo "ftp-files-pull: --host (or FTP_HOST) is required" >&2; exit 1; }
[ -n "$USER_NAME" ] || { echo "ftp-files-pull: --user (or FTP_USER) is required" >&2; exit 1; }
[ -n "$DEST" ] || DEST="$(basename "$REMOTE_PATH")"
REMOTE_PATH="${REMOTE_PATH#/}"
REMOTE_PATH="${REMOTE_PATH%/}"

FTP_ARGS=(--host "$HOST" --user "$USER_NAME" --root "$ROOT")
[ -n "$SITE" ] && FTP_ARGS+=(--site "$SITE")

mkdir -p "$DEST"

# walk <remote-path> <depth> — prints one "remote<TAB>local" pair per file
walk() {
  local path="$1" depth="$2" line perm name
  while IFS= read -r line; do
    # unix-style listing: perms links owner group size month day time name
    perm=$(echo "$line" | awk '{print $1}')
    name=$(echo "$line" | awk '{for (i=9; i<=NF; i++) printf "%s%s", $i, (i<NF ? OFS : ORS)}')
    [ "$name" = "." ] || [ "$name" = ".." ] && continue
    case "$perm" in
      d*)
        if [ "$depth" -lt "$MAX_DEPTH" ]; then
          walk "$path$name/" "$((depth + 1))"
        fi
        ;;
      -*)
        if [ "$COUNT" -ge "$MAX_FILES" ]; then
          if [ "$CAP_WARNED" -eq 0 ]; then
            echo "ftp-files-pull: --max-files $MAX_FILES reached, stopping" >&2
            CAP_WARNED=1
          fi
          return 0
        fi
        COUNT=$((COUNT + 1))
        printf '%s\t%s\n' "$path$name" "$DEST/${path#"$REMOTE_PATH"/}$name"
        ;;
    esac
  done < <("$FTP" "${FTP_ARGS[@]}" -s "$path")
}

TSV=/tmp/ftp-files-pull.$$.tsv
trap 'rm -f "$TSV"' EXIT
walk "$REMOTE_PATH/" 0 > "$TSV"

while IFS=$'\t' read -r remote localfile; do
  [ -n "$remote" ] || continue
  mkdir -p "$(dirname "$localfile")"
  "$FTP" "${FTP_ARGS[@]}" -o "$localfile" "$remote"
done < "$TSV"

echo "pulled $COUNT file(s) from $REMOTE_PATH/ into $DEST/"
