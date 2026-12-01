#!/usr/bin/env python3
"""ftp-scan.py — read-only scan of a remote site over FTP for stray PHP files.

Lists PHP-ish and dotfiles (.php/.phtml/.phar/.ico/.htaccess/hidden) under a
remote path (default wp-content/uploads) via the sibling ftp.sh wrapper, with
size and mtime. Uploads should hold no PHP: any hit is worth reading. Used
after plugin/theme advisories on hosts where there is no SSH to run
malware-scan.

Hosts throttle FTP, so deep scans can take minutes; run in the background.

Config comes from the same flags/env as ftp.sh (FTP_HOST, FTP_USER, FTP_ROOT,
FTP_SITE, FTP_PASSWORD) or explicit --host/--user/--root/--site flags.

Usage: ftp-scan.py [remote/path/] [depth]
       ftp-scan.py --host s243.example.nl --user jasper@example.com --root public_html wp-content/uploads/ 3

# @desc     Recursively list suspect files (PHP-ish extensions, dotfiles) under a remote path over FTP — the uploads-dir malware check for hosts without SSH
# @category hosting
# @platform any
# @runs     local
# @mutates  false
# @requires python3 curl
# @flag     --host      optional  {s243.webhostingserver.nl}  FTP host (default: $FTP_HOST)
# @flag     --user      optional  {jasper@example.com}  FTP user (default: $FTP_USER)
# @flag     --root      optional  {public_html}  Remote docroot (default: $FTP_ROOT)
# @flag     --site      optional  {example-oneworld}  FileZilla Site Manager entry for the password
# @arg      remote-path  optional  {wp-content/uploads/}  Path under the docroot to scan
# @arg      depth        optional  {3}  Recursion depth
# @example  wp-ops ftp-scan --host s243.example.nl --user jasper@example.com wp-content/uploads/ 3
"""

import os
import re
import subprocess
import sys
from pathlib import Path

WRAPPER = str(Path(__file__).resolve().parent / "ftp.sh")

LINE = re.compile(r"(\S+)\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(\w+\s+\d+\s+[\d:]+)\s+(.+)$")
SUSPECT = (".php", ".phtml", ".phar", ".psp", ".ico", ".htaccess", ".user.ini")


def config():
    host = user = root = site = None
    args = sys.argv[1:]
    positional = []
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--host", "--user", "--root", "--site") and i + 1 < len(args):
            if a == "--host":
                host = args[i + 1]
            elif a == "--user":
                user = args[i + 1]
            elif a == "--root":
                root = args[i + 1]
            else:
                site = args[i + 1]
            i += 2
        elif a.startswith("--host=") or a.startswith("--user=") or a.startswith("--root=") or a.startswith("--site="):
            k, v = a.split("=", 1)
            if k == "--host":
                host = v
            elif k == "--user":
                user = v
            elif k == "--root":
                root = v
            else:
                site = v
            i += 1
        else:
            positional.append(a)
            i += 1
    host = host or os.environ.get("FTP_HOST")
    user = user or os.environ.get("FTP_USER")
    root = root if root is not None else os.environ.get("FTP_ROOT", "")
    site = site or os.environ.get("FTP_SITE")
    if not host or not user:
        sys.exit("ftp-scan: --host/--user (or FTP_HOST/FTP_USER) are required")
    base = f"ftp://{host}/{root}{'/' if root else ''}"
    cmd = [WRAPPER, "--host", host, "--user", user, "--root", root]
    if site:
        cmd += ["--site", site]
    path = positional[0] if positional else "wp-content/uploads/"
    depth = int(positional[1]) if len(positional) > 1 else 3
    return cmd, base, path, depth


def ls(cmd, url):
    r = subprocess.run(cmd + ["-s", url], capture_output=True, text=True, timeout=60)
    return r.stdout.splitlines()


def walk(cmd, base, path, depth, out):
    for line in ls(cmd, base + path):
        m = LINE.match(line)
        if not m:
            continue
        perm, size, date, name = m.groups()
        if name in (".", ".."):
            continue
        if perm[0] == "d":
            if depth > 0:
                walk(cmd, base, path + name + "/", depth - 1, out)
        elif name.endswith(SUSPECT) or name.startswith("."):
            out.append((path + name, size, date))


if __name__ == "__main__":
    cmd, base, path, depth = config()
    hits = []
    walk(cmd, base, path, depth, hits)
    for h in hits:
        print(*h)
    print(f"{len(hits)} suspect-extension files under {path}", file=sys.stderr)
