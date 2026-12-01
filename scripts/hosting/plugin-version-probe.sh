#!/bin/bash
# plugin-version-probe.sh — read-only version comparison: a local WordPress
# (Valet/Herd sandbox) vs a production site reachable only over FTP (no SSH,
# no WP-CLI on the host — typical shared-hosting packages).
#
# For every plugin present in BOTH installs it downloads the plugin's entry
# file header from production (a handful of KB each) and prints:
#   slug|local_version|update_version|prod_version|status
#
# Status: OK (same version), PROD-AHEAD, PROD-ABSENT (FTP error),
# NO-ENTRY-FILE (plugin header not found locally — check manually).
#
# It also prints the WordPress core version and every local theme's version on
# both sides.
#
# Read-only: it never writes to production. Usage, from the local site root
# (or pass --path):
#   plugin-version-probe.sh --host s243.example.nl --user jasper@example.com --root public_html
#   plugin-version-probe.sh --path ~/code/example --host ... --user ... --skip-regex '^(mailhog-smtp|my-local-plugin)'
#
# @desc     Compare local vs production (FTP-only) plugin/theme/core versions by reading plugin entry-file headers over FTP — the update check for hosts without SSH
# @category hosting
# @platform wordpress
# @runs     local
# @mutates  false
# @requires wp curl python3
# @flag     --path        optional  {.}  Local WordPress directory to read with wp
# @flag     --host        optional  {s243.webhostingserver.nl}  FTP host of production (default: $FTP_HOST)
# @flag     --user        optional  {jasper@example.com}  FTP user (default: $FTP_USER)
# @flag     --root        optional  {public_html}  Production docroot (default: $FTP_ROOT)
# @flag     --site        optional  {example-oneworld}  FileZilla Site Manager entry for the FTP password
# @flag     --skip-regex  optional  {^(mailhog-smtp)}  Local-only plugins to skip (extended regex)
# @flag     --out         optional  {/tmp/probe.tsv}  Also write the TSV to this file
# @example  wp-ops plugin-version-probe --host s243.example.nl --user jasper@example.com --root public_html
# @example  wp-ops plugin-version-probe --path ~/code/example.test --host s243.example.nl --user jasper@example.com

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FTP="$HERE/ftp.sh"

LOCAL_PATH="."
HOST="${FTP_HOST:-}"
USER_NAME="${FTP_USER:-}"
ROOT="${FTP_ROOT:-public_html}"
SITE="${FTP_SITE:-}"
SKIP_RE=""
OUT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --path)        LOCAL_PATH="$2"; shift 2 ;;
    --host)        HOST="$2"; shift 2 ;;
    --user)        USER_NAME="$2"; shift 2 ;;
    --root)        ROOT="$2"; shift 2 ;;
    --site)        SITE="$2"; shift 2 ;;
    --skip-regex)  SKIP_RE="$2"; shift 2 ;;
    --out)         OUT="$2"; shift 2 ;;
    --path=*|--host=*|--user=*|--root=*|--site=*|--skip-regex=*|--out=*)
      case "$1" in
        --path=*)       LOCAL_PATH="${1#--path=}" ;;
        --host=*)       HOST="${1#--host=}" ;;
        --user=*)       USER_NAME="${1#--user=}" ;;
        --root=*)       ROOT="${1#--root=}" ;;
        --site=*)       SITE="${1#--site=}" ;;
        --skip-regex=*) SKIP_RE="${1#--skip-regex=}" ;;
        --out=*)        OUT="${1#--out=}" ;;
      esac
      shift ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "plugin-version-probe: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

[ -n "$HOST" ]      || { echo "plugin-version-probe: --host (or FTP_HOST) is required" >&2; exit 1; }
[ -n "$USER_NAME" ] || { echo "plugin-version-probe: --user (or FTP_USER) is required" >&2; exit 1; }

FTP_ARGS=(--host "$HOST" --user "$USER_NAME" --root "$ROOT")
[ -n "$SITE" ] && FTP_ARGS+=(--site "$SITE")

ftp_head() {
  # $1 = path under the docroot; echoes the file content (small files only)
  "$FTP" "${FTP_ARGS[@]}" "$1" 2>/dev/null || true
}

prod_version_of() {
  # $1 = slug, $2 = entry file; echoes the header Version or ABSENT
  local v
  v=$(ftp_head "wp-content/plugins/$1/$2" \
      | grep -m1 -oE 'Version:[[:space:]]*[0-9][0-9.]*' | tr -d ' \t' | cut -d: -f2)
  echo "${v:-ABSENT}"
}

prod_theme_version_of() {
  # $1 = theme slug; echoes style.css Version or ABSENT
  local v
  v=$(ftp_head "wp-content/themes/$1/style.css" \
      | grep -m1 -oE 'Version:[[:space:]]*[0-9][0-9.]*' | tr -d ' \t' | cut -d: -f2)
  echo "${v:-ABSENT}"
}

{
  echo "slug|local_version|update_version|prod_version|status"

  (cd "$LOCAL_PATH" && wp plugin list --fields=name,version,update_version --format=csv 2>/dev/null) \
    | awk -F, 'NR>1 && NF>=2 {gsub(/\r/,""); print $1"|"$2"|"$3}' \
    | { if [ -n "$SKIP_RE" ]; then grep -vE "$SKIP_RE" || true; else cat; fi; } \
    | while IFS='|' read -r slug localver updver; do
        main=$(basename "$(grep -l -m1 'Plugin Name:' "$LOCAL_PATH/wp-content/plugins/$slug"/*.php 2>/dev/null | head -1)" 2>/dev/null || true)
        if [ -z "$main" ]; then
          echo "$slug|$localver|$updver||NO-ENTRY-FILE"
          continue
        fi
        prodv=$(prod_version_of "$slug" "$main")
        case "$prodv" in
          ABSENT)      st=PROD-ABSENT ;;
          "$localver") st=OK ;;
          *)           st=PROD-AHEAD ;;
        esac
        echo "$slug|$localver|$updver|$prodv|$st"
      done

  # --- core + themes ---
  prodcore=$(ftp_head "wp-includes/version.php" | grep -m1 -oE "wp_version = '[0-9.]+'" | cut -d"'" -f2)
  localcore=$(cd "$LOCAL_PATH" && wp core version 2>/dev/null | tail -1)
  echo "wordpress-core|$localcore||${prodcore:-ABSENT}|$( [ "$localcore" = "$prodcore" ] && echo OK || echo PROD-AHEAD )"

  (cd "$LOCAL_PATH" && wp theme list --fields=slug,version --format=csv 2>/dev/null) \
    | awk -F, 'NR>1 {gsub(/\r/,""); print $1"|"$2}' \
    | while IFS='|' read -r slug localver; do
        prodv=$(prod_theme_version_of "$slug")
        case "$prodv" in
          ABSENT)      st=PROD-ABSENT ;;
          "$localver") st=OK ;;
          *)           st=PROD-AHEAD ;;
        esac
        echo "theme:$slug|$localver||$prodv|$st"
      done
} | tee "${OUT:-/dev/stdout}"

echo
echo "Hint: filter with  awk -F'|' '\$5!=\"OK\"'  to see only mismatches."
