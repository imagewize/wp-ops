#!/bin/bash
# ftp.sh — curl wrapper for FTP(S) access to WordPress hosts that offer no SSH
# and no WP-CLI (typical shared-hosting packages; only reseller/VPS packages
# add SSH).
#
# Forces explicit FTP over TLS (AUTH TLS via curl --ssl-reqd), matching what
# FileZilla does in the GUI. The password is never on the command line, on
# disk, or in logs: it is resolved at runtime into a shell variable and handed
# to curl through a throwaway netrc file descriptor (process substitution).
#
# Credential resolution order:
#   1. the env var named by --pass-env (default: FTP_PASSWORD), if set
#   2. the FileZilla Site Manager entry named by --site (default: the --host
#      value) in ~/.config/filezilla/sitemanager.xml — if FileZilla has a master
#      password set, decoding fails; re-enter the password in FileZilla without
#      a master password instead of working around it
#
# Usage — pass any curl options plus a URL. A relative path is expanded against
# ftp://HOST/ROOT/:
#   ftp.sh --host s243.example.nl --user jasper@example.com "public_html/wp-config.php" -o /tmp/wp-config.php
#   ftp.sh --host s243.example.nl --user jasper@example.com -T local.php "public_html/wp-content/mu-plugins/"
#   ftp.sh --host s243.example.nl --user jasper@example.com "ftp://s243.example.nl/public_html/"
#   ftp.sh --host ... --user ... --quote "DELE public_html/tmp.php" "ftp://s243.example.nl/public_html/"
#
# Env alternative to the flags: FTP_HOST, FTP_USER, FTP_ROOT, FTP_SITE,
# FTP_PASSWORD.
#
# @desc     FTP(S) access (list/download/upload/delete) to hosts without SSH, via curl with AUTH TLS; credentials from env or FileZilla Site Manager, never on the command line
# @category hosting
# @platform any
# @runs     local
# @mutates  true
# @requires curl python3
# @flag     --host      optional  {s243.webhostingserver.nl}  FTP host (default: $FTP_HOST)
# @flag     --user      optional  {jasper@example.com}  FTP user (default: $FTP_USER)
# @flag     --root      optional  {public_html}  Remote docroot used to expand relative paths (default: $FTP_ROOT)
# @flag     --site      optional  {example-oneworld}  FileZilla Site Manager entry to read the password from (default: the --host value or $FTP_SITE)
# @flag     --pass-env  optional  {FTP_PASSWORD}  Name of the env var holding the FTP password (default: FTP_PASSWORD)
# @arg      curl-args-and-url  required  {"public_html/" -o /tmp/listing}  Any curl options plus the ftp:// URL or a relative path
# @example  wp-ops ftp --host s243.example.nl --user jasper@example.com "public_html/wp-content/plugins/" 
# @example  wp-ops ftp --host s243.example.nl --user jasper@example.com -o /tmp/wp-config.php "public_html/wp-config.php"

set -euo pipefail

HOST="${FTP_HOST:-}"
USER_NAME="${FTP_USER:-}"
ROOT="${FTP_ROOT:-}"
SITE="${FTP_SITE:-}"
PASS_ENV="FTP_PASSWORD"

while [ $# -gt 0 ]; do
  case "$1" in
    --host)     HOST="$2"; shift 2 ;;
    --user)     USER_NAME="$2"; shift 2 ;;
    --root)     ROOT="$2"; shift 2 ;;
    --site)     SITE="$2"; shift 2 ;;
    --pass-env) PASS_ENV="$2"; shift 2 ;;
    --host=*|--user=*|--root=*|--site=*|--pass-env=*)
      case "$1" in
        --host=*)     HOST="${1#--host=}" ;;
        --user=*)     USER_NAME="${1#--user=}" ;;
        --root=*)     ROOT="${1#--root=}" ;;
        --site=*)     SITE="${1#--site=}" ;;
        --pass-env=*) PASS_ENV="${1#--pass-env=}" ;;
      esac
      shift ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    --) shift; break ;;
    *)  break ;;
  esac
done

[ -n "$HOST" ]      || { echo "ftp: --host (or FTP_HOST) is required" >&2; exit 1; }
[ -n "$USER_NAME" ] || { echo "ftp: --user (or FTP_USER) is required" >&2; exit 1; }
[ $# -ge 1 ]        || { echo "ftp: pass an ftp:// URL or a relative path (plus any curl options)" >&2; exit 1; }
[ -n "$SITE" ] || SITE="$HOST"

# Expand the last argument if it is a relative path, not an ftp:// URL.
last_idx=$#
eval "last_arg=\${$last_idx}"
case "$last_arg" in
  ftp://*|ftps://*) ;;
  *)
    set -- "$@" "ftp://$HOST/$ROOT${ROOT:+/}$last_arg"
    ;;
esac

# Resolve the password: env var first, then FileZilla Site Manager.
PASS=""
if [ -n "${!PASS_ENV:-}" ]; then
  PASS="${!PASS_ENV}"
else
  SITEMANAGER="$HOME/.config/filezilla/sitemanager.xml"
  if [ -f "$SITEMANAGER" ]; then
    PASS=$(python3 - "$SITEMANAGER" "$SITE" <<'PY' || true
import base64, binascii, sys, xml.etree.ElementTree as ET

path, site = sys.argv[1], sys.argv[2]
for server in ET.parse(path).getroot().iter("Server"):
    if server.findtext("Name") == site:
        encoded = server.findtext("Pass") or ""
        try:
            print(base64.b64decode(encoded).decode())
        except (binascii.Error, ValueError):
            # stored in plain text (no master password configured)
            print(encoded)
        break
else:
    print(f"ftp: site '{site}' not found in {path}", file=sys.stderr)
    sys.exit(1)
PY
    ) || { echo "ftp: could not read a password for site '$SITE' (FileZilla master password set?) — set \$$PASS_ENV instead" >&2; exit 1; }
  fi
fi

[ -n "$PASS" ] || { echo "ftp: no password — set \$$PASS_ENV or a FileZilla Site Manager entry '$SITE'" >&2; exit 1; }

exec curl --ssl-reqd \
  --netrc-file <(printf 'machine %s\nlogin %s\npassword %s\n' "$HOST" "$USER_NAME" "$PASS") \
  "$@"
