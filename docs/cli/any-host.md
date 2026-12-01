# Not on Trellis? Working on any WordPress host

wp-ops is a Trellis product, but it already carries the commands for sites that
aren't on Trellis — in the same binary, no second install. Every command in the
catalog carries a **platform**: `trellis` (needs a Trellis project), `wordpress`
(any WP install: Valet, Herd, cPanel, Plesk, Bedrock, a managed host, Trellis),
or `any` (no WordPress involved at all).

> **Not on Trellis?** Sections 4 and 5 of the [README](../../README.md#what-it-solves)
> work on any site. Database backups (`wp-db-backup`), malware scans
> (`malware-scan`) and admin recovery (`admin-user-create`) work on any WordPress
> host with SSH and WP-CLI, shared hosting included (`--host user@host --path ...`).
> Run `wp-ops list --platform wordpress` to see them all.

## The three access tiers

| Tier | Hosts | What you need | What works |
|---|---|---|---|
| **SSH + WP-CLI** | Shared hosting with SSH (cPanel, Plesk — Antagonist, SiteGround, …), managed gateways (WP Engine, Kinsta, Cloudways) | An SSH login and a `wp` binary on the server (or a `.phar` you upload) | All `@platform wordpress` commands |
| **Local** | Valet, Herd, MAMP, DDEV, Lando | WP-CLI on your machine | Same commands with `--path` |
| **FTP-only** | Shared hosts without SSH (no WP-CLI possible) — e.g. webreus.nl standard packages; only their reseller packages add SSH | FTP(S) credentials | `@platform any` commands plus the `hosting` category: `ftp`, `ftp-scan`, `ftp-db-backup`, `ftp-files-pull`, and `plugin-version-probe` (needs a local WP) |

Managed-host specifics (gateway hostname, port, path layout) differ per account
and per host — Cloudways' full-server layout and Kinsta's non-standard port are the
two planned presets, each needing one verified account. Until a preset is verified on a
real account, use the generic form below; nothing in this doc comes from host
marketing pages alone.

## SSH + WP-CLI: the commands and their flags

```bash
wp-ops wp-db-backup      --host user@example.com --site-path /home/user/public_html
wp-ops malware-scan      --host user@example.com --path /home/user/public_html [--php /opt/plesk/php/8.2/bin/php]
wp-ops admin-user-create --host user@example.com --site-path /home/user/public_html -- email@example.com
```

- `--host user@host` — SSH target; add `-p <port>` in your ssh config or alias for
  Kinsta-style non-standard ports.
- `--site-path` / `--path` — the WordPress root (classic `public_html`) or the
  WP core dir (`web/wp` on Bedrock) on the server.
- `--wp-bin` / `--php-bin` — for cPanel/Plesk hosts where `wp` isn't on the SSH
  PATH: point at an uploaded `wp-cli.phar` and the host's PHP binary.

What that unlocks, all tagged `@platform wordpress`:

| Job | Command |
|---|---|
| Database backup of a remote site | `wp-db-backup` (discovers layout over SSH, `--host`/`--site-path`) |
| Malware scan | `malware-scan` (`--mode targeted|general|both`), plus `scanner-wrapper` / `scanner-general` / `scanner-targeted` |
| Admin recovery | `admin-user-create` |
| Core checksum verification | `checksum-verify` |
| SEO audits (run over SSH or on a pulled copy) | `page-audit`, `blog-audit`, `schema-audit`, `redirect-audit`, `orphan-links-audit`, `orphan-pages-audit` |
| Content tooling | `wp-cli-pattern-validate`, `screenshot-patterns`, `updraft-to-valet` |

And `@platform any` — no WordPress access needed at all, so these work on every
tier including FTP-only hosts:

| Job | Command |
|---|---|
| Update safety (screenshot + pixel diff) | `update-snapshot`, `update-compare` — URL-only |
| Post-purchase check | `checkout-check` — URL-only |
| URL/redirect/SSL/TTFB monitoring | `redirect-check`, `404-checker`, `ssl-check`, `ttfb-test`, `remote-ttfb-ua`, `server-monitor` |
| Store audit | `store-audit` |

`wp-ops list --platform wordpress` and `wp-ops list --platform any` are the
live source of truth — this table only names the headlines.

## Custom port or key: use an ssh config alias

The MCP registry's `sshHost` is one ssh destination, not a command line, so
`web@host -p 2222` is refused. Put the port, key and any jump host in
`~/.ssh/config` and use the alias, for Kinsta-style non-standard ports and for
Cloudways:

```
Host kinsta-prod
  HostName 203.0.113.10
  Port 12345
  User mysite
  IdentityFile ~/.ssh/id_ed25519
```

```json
"production": { "sshHost": "kinsta-prod", "remotePath": "/www/mysite_123/public", "url": "https://example.com" }
```

The CLI commands take the same alias in `--host`. `wp-ops monitor` reads the
Trellis per-site log, so on a host that keeps its logs elsewhere it stops with a
message saying so.

## Backups and files in limited environments

- **SSH tier:** `wp-db-backup --host … --site-path …` exports the remote database
  straight to your machine. Files: `rsync` over the same SSH login, or pull
  `wp-content/uploads` the same way.
- **FTP-only tier (no SSH, no WP-CLI)** — shipped in the `hosting` category
  (`scripts/hosting/`, all `@platform any` unless noted), patterned on a client
  hosted at webreus.nl, whose standard packages offer neither SSH nor WP-CLI
  (only its reseller packages do):
  - `ftp` — curl-based FTP wrapper (`AUTH TLS`; credentials from `FTP_PASSWORD`
    or decoded from FileZilla's Site Manager into a throwaway netrc fd — never
    on the command line or disk) for listing/downloading/uploading/deleting.
  - `ftp-scan` — recursive scan for stray PHP/dotfiles under a remote path
    (default `wp-content/uploads`) — the uploads-dir malware check without SSH.
  - `plugin-version-probe` (`@platform wordpress`) — reads each plugin's
    entry-file `Version:` header over FTP and diffs against your local `wp`;
    also core and themes. The update check for FTP-only hosts.
  - `ftp-db-backup` — uploads the token-gated payload `ftp-db-dump.php` under a
    random name, triggers it once over HTTPS (it reads `wp-config.php`, dumps
    via mysqldump when the host allows shell, PDO otherwise), downloads the
    `.sql.gz`, and deletes both remote files.
  - `ftp-files-pull` — pulls a remote directory tree (default
    `wp-content/uploads`) into a local directory, preserving structure.

## Listing plugin updates on any host

Over SSH it's one command: `wp plugin list --fields=name,version,update_version`
(run `wp-ops` with `--host`/`--site-path`, or plain ssh). On FTP-only hosts there
is no `wp`, so `plugin-version-probe` reads each plugin's entry-file `Version:`
header over FTP and diffs it against your local copy.

## MCP server

The MCP registry (`mcp-server/src/registry.ts`) already models all of this: each
site entry picks one access mode — `trellisDir`+`vmWorkdir`, `sshHost`+`remotePath`
(with `wpBin`/`phpBin` for Plesk and shared hosts), `localPath`, or `url` — and the
tools refuse early with a clear message when the mode can't do what you asked.

## Related

- [Using the wp-ops CLI](usage.md) — categories, platforms, `list --platform`
- [Any-host adapters plan](../dev/any-host-adapters.md) — the gated plan
  for explicit host adapters (SSH, local, DDEV, managed-host presets)
- [ADR: narrow wp-ops to Trellis](../dev/adr-narrow-wp-ops-to-trellis.md) — the
  decision this page implements; step 6 re-count decides any second package
