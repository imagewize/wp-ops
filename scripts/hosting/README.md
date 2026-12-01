# Hosting scripts — FTP-only WordPress hosts

For sites on shared hosts whose standard packages offer **no SSH and no
WP-CLI** (only reseller/VPS packages do — e.g. webreus.nl-style hosting).
Everything here talks plain FTP(S) through `curl` (forced `AUTH TLS`) and, for
the database backup, one HTTPS trigger. Credentials never appear on the
command line, on disk, or in logs: they are resolved at runtime from an env
var (`FTP_PASSWORD`) or decoded from FileZilla's Site Manager
(`~/.config/filezilla/sitemanager.xml`) into a shell variable that is handed
to `curl` through a throwaway netrc file descriptor.

Set once per site, e.g. in the shell rc or a per-site `.envrc`:

```bash
export FTP_HOST=s243.example.nl
export FTP_USER=jasper@example.com
export FTP_ROOT=public_html
# either:
export FTP_PASSWORD='…'
# or a FileZilla Site Manager entry named after the host:
export FTP_SITE=example-oneworld
```

## Commands

| Command | What it does |
|---|---|
| `ftp` (`ftp.sh`) | The wrapper: list / download (`-o`) / upload (`-T`) / delete (`--quote "DELE …"`) via curl. Relative paths expand against `ftp://$FTP_HOST/$FTP_ROOT/`. |
| `ftp-scan` (`ftp-scan.py`) | Recursively lists suspect files (`.php`/`.phtml`/`.phar`/`.htaccess`/dotfiles) under a remote path — the uploads-dir malware check without SSH. Default path `wp-content/uploads`, depth 3. |
| `plugin-version-probe` (`plugin-version-probe.sh`) | Compares a local WP install (`wp plugin list`) against production by reading each plugin's entry-file `Version:` header over FTP; also core and themes. Prints `slug|local|update|prod|status` — the update check for FTP-only hosts. |
| `ftp-db-backup` (`ftp-db-backup.sh`) | Database backup: uploads the token-gated payload `ftp-db-dump.php` under a random name, triggers it once at `--url`, downloads the `.sql.gz`, deletes both remote files. |
| `ftp-files-pull` (`ftp-files-pull.sh`) | Pulls a remote directory tree (default `wp-content/uploads`) into a local directory — the files backup without SSH. |

## Examples

```bash
wp-ops ftp --host "$FTP_HOST" --user "$FTP_USER" "wp-content/plugins/"
wp-ops ftp-scan --host "$FTP_HOST" --user "$FTP_USER" wp-content/uploads/ 3
wp-ops plugin-version-probe --host "$FTP_HOST" --user "$FTP_USER" --root public_html
wp-ops ftp-db-backup --url https://example.com --host "$FTP_HOST" --user "$FTP_USER"
wp-ops ftp-files-pull --host "$FTP_HOST" --user "$FTP_USER" --dest ~/backups/example-uploads
```

## Safety notes

- `ftp-db-dump.php` is **not** a wp-ops command — it is a payload the backup
  wrapper stages remotely. It answers only with the injected one-time token,
  and the wrapper deletes it and the dump right after download. If a run is
  interrupted, delete `/.wp-ops-dump-*.php*` over FTP manually (`--keep-remote`
  skips cleanup deliberately, e.g. to inspect the dump on the server).
- The dump is world-readable on the server during the short window between
  trigger and cleanup. Use `--dest` on an encrypted disk for client data.
  The payload deletes itself after its first authorised request; if the FTP
  delete of the `.sql.gz` fails, the wrapper warns and exits non-zero — delete
  the file by hand straight away.
- The payload targets classic WordPress: `wp-config.php` must use literal
  `define()` values (Bedrock `env()` configs return 500), and the PDO fallback
  cannot use a socket-form `DB_HOST` (`localhost:/path`).
- FTP hosts throttle; big `ftp-files-pull` runs belong in the background
  (`--max-depth` / `--max-files` cap the walk).

## Verification

- `/bin/bash -n` on every `.sh` (CI re-checks under macOS bash 3.2),
  `python3 -m py_compile ftp-scan.py`, `php -l ftp-db-dump.php`.
- `php tests/php/ftp-db-dump-test.php` — dependency-free test of the dump
  payload (config parser, SQL builder, quote/NULL/unicode handling, replay of
  the dump into a fresh database). Runs in CI (`php-tests` job); `tests/` is
  outside the `go:embed` list, so no test code ships in the binary
  (pinned by `assets_test.go`).
- Live run against a real FTP-only account: list, download one file, upload +
  delete a probe file, one `ftp-db-backup` round trip, and confirm the remote
  payload/dump are gone afterwards.
