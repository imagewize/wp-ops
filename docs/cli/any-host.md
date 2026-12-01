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
| **FTP-only** | Shared hosts without SSH (no WP-CLI possible) | FTP(S) credentials | URL-only `@platform any` commands; file-level work via an FTP wrapper (see below) |

Managed-host specifics (gateway hostname, port, path layout) differ per account
and per host — WP Engine's SSH gateway, Kinsta's non-standard port and Cloudways'
full-server layout each need one verified preset. Until a preset is verified on a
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

## Backups and files in limited environments

- **SSH tier:** `wp-db-backup --host … --site-path …` exports the remote database
  straight to your machine. Files: `rsync` over the same SSH login, or pull
  `wp-content/uploads` the same way.
- **FTP-only tier (no SSH, no WP-CLI):** planned, not yet shipped. The pattern is
  proven on a client hosted at webreus.nl — a shared host whose standard packages
  offer neither SSH nor WP-CLI (only its reseller packages do): a curl-based FTP wrapper
  (`AUTH TLS`, credentials decoded from FileZilla's Site Manager into a throwaway
  netrc fd — never on the command line or disk) for listing/downloading/uploading
  files, a recursive scan for stray PHP in `wp-content/uploads`, a plugin-version
  probe that reads each plugin's entry-file header over FTP, and a small PHP
  script uploaded into the docroot that dumps the database (mysqldump via shell
  when available, PDO otherwise) so it can be downloaded over FTP. These are
  being ported into wp-ops as generic `@platform any` scripts — see
  [the Cauthon plan](../dev/cauthon-host-adapters.md) for the gated roadmap.

## Listing plugin updates on any host

Over SSH it's one command: `wp plugin list --fields=name,version,update_version`
(run `wp-ops` with `--host`/`--site-path`, or plain ssh). On FTP-only hosts there
is no `wp`, so the probe reads each plugin's entry-file `Version:` header over
FTP and diffs it against your local copy — that script (written for the webreus.nl
client) is the template for the generic version.

## MCP server

The MCP registry (`mcp-server/src/registry.ts`) already models all of this: each
site entry picks one access mode — `trellisDir`+`vmWorkdir`, `sshHost`+`remotePath`
(with `wpBin`/`phpBin` for Plesk and shared hosts), `localPath`, or `url` — and the
tools refuse early with a clear message when the mode can't do what you asked.

## Related

- [Using the wp-ops CLI](usage.md) — categories, platforms, `list --platform`
- [Cauthon host adapters plan](../dev/cauthon-host-adapters.md) — the gated plan
  for explicit host adapters (SSH, local, DDEV, managed-host presets) and a
  possible second binary name
- [ADR: narrow wp-ops to Trellis](../dev/adr-narrow-wp-ops-to-trellis.md) — the
  decision this page implements; step 6 re-count decides any second package
