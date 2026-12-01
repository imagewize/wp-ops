# Any-host adapters for wp-ops (plan)

**Status:** Proposed, 2026-11-30; reshaped 2026-12-01. Nothing built beyond the FTP-only `hosting` category (5.50.0).
**Related:** [adr-narrow-wp-ops-to-trellis.md](adr-narrow-wp-ops-to-trellis.md) (step 6), [command-audit-2026-10.md](command-audit-2026-10.md), [mcp-server-recommendations.md](mcp-server-recommendations.md), [any-host guide](../cli/any-host.md)

> This began as "Cauthon", a separate brand and binary for non-Trellis users. That is dropped: everything ships in `wp-ops`, in one binary under one name. The adapter design below is what remains.

## Why

Trellis/Bedrock is a small market. Most WordPress agencies and freelancers run sites on shared hosting, WP Engine, Kinsta or Cloudways, and develop on DDEV, Lando or LocalWP. wp-ops already carries `wordpress` and `any` platform commands for them (see the any-host guide); what is missing is an explicit host layer, so the dev side of `db_pull` and `files_pull` is not tied to a Trellis VM.

It also backs the AI workflow offer for WordPress agencies (seo-strategy `plans/ai-workflow-agencies-landing-page-2026-11.md`): "safe updates with screenshot compare and a human yes" has to work on the agency's own host, not only on Trellis.

## One product

No fork, no second binary, no second cask, no renames. Non-Trellis users run `wp-ops list --platform wordpress` and the any-host guide is their entry point. Trellis-only commands (`trellis-updater`, Nginx includes, provisioning) stay `trellis` platform.

## What sells (and what doesn't)

The ADR's evidence holds: generic remote WP-CLI over SSH is commodity (wp-cli-mcp, mcp-wp-cli-terminus, WP Migrate, Wordmove). The any-host pitch must not lead with "run WP-CLI on your server". It leads with the parts nobody else combines:

1. **Backup-first pull and push:** the target is always backed up before it is overwritten, URLs are rewritten, and the dump is kept.
2. **Update safety:** `update-snapshot` / `update-compare` (screenshot plus pixel diff) and `checkout-check`. These are URL-based and already host-agnostic.
3. **Content verification:** `publish-post` / `verify-post` check that blocks, JSON-LD and links survive the write and the live render.
4. **Scanners built for compromised shared hosting:** `malware-scan`, `admin-user-create`, `wp-db-backup`. They already run with only SSH and PHP.
5. **URL-only audits:** schema, redirect, url and store audits. No access needed.
6. **MCP for Claude Code, Mistral Vibe and Codex**, with the same write-approval rule as wp-ops: ask before anything that writes.

## Host adapters

Today the MCP registry (`mcp-server/src/registry.ts`) lets each site/env entry use one of four access modes: `trellisDir`+`vmWorkdir`, `sshHost`+`remotePath` (with `wpBin`/`phpBin` for Plesk and shared hosts), `localPath` or `url`. That is an adapter layer already, but it is implicit and each tool handles the modes itself. The plan makes it explicit.

**Adapter interface** (one per access mode, shared by the Go CLI and the MCP server):

| Method | Does |
|---|---|
| `wp(args)` | Run WP-CLI on the site (piped stdin allowed) |
| `exportDb()` / `importDb(stream)` | Database out and in, streamed |
| `uploadsPath()` | Where uploads live (Bedrock `web/app/uploads` vs classic `wp-content/uploads`) |
| `sync(from, to)` | rsync or the host's equivalent |
| `logs()` | Access/error log paths, or "not available" |
| `capabilities()` | Which of the above work, so commands can refuse early with a clear message |

**Adapters, in build order:**

| # | Adapter | Access | Notes |
|---|---|---|---|
| 1 | `trellis` | `trellis vm shell` + SSH | The current behavior, moved behind the interface. No user-visible change |
| 2 | `ssh` | SSH + WP-CLI, optional `wpBin`/`phpBin` | Generic and shared hosting (Antagonist, SiteGround, Plesk, cPanel). Mostly exists today |
| 3 | `local` | Plain `wp` with `--path` | Valet, MAMP, Herd; `localPath` exists today |
| 4 | `ddev` / `lando` | `ddev wp`, `ddev import-db` / `lando wp` | The biggest gain for typical agencies: it lets `db_pull` work without Trellis |
| 5 | `cloudways` | SSH, full server | Close to the Trellis feature set, incl. logs. **Verify:** path layout, log locations |
| 6 | `kinsta` | SSH preset (non-standard port) | **Verify:** path layout, logs via MyKinsta only? |

WP Engine and Flywheel are out of scope for now: add them only if a client on that host asks. Until then they use the generic `ssh` adapter where SSH and WP-CLI exist, and the URL-only tools otherwise.

Every "Verify" item is tested on a real account before the README claims it. Nothing goes in the docs from host marketing pages alone.

**Layout detection:** classic vs Bedrock decides the uploads path and `--path`. `filesPull.ts` assumes Bedrock (`dirname(dirname(localPath))`); the adapter reads the layout instead of guessing.

## What changes per command

| Command / tool | Today | With adapters |
|---|---|---|
| `db_pull` / `db-pull` | Dev side needs a Trellis VM | Any adapter with `importDb` (local, DDEV, Lando) |
| `files_pull` | Dev side needs `localPath`, assumes Bedrock | Any adapter, layout-aware |
| `db_backup` | Already handles all four modes | Moves behind the interface, no change for users |
| `publish_post` / `verify_post` | SSH or Trellis VM | Unchanged, plus the DDEV/Lando dev side |
| `monitor`, `security_scan`, traffic reports | Need Nginx logs over SSH | Run where `logs()` is available; a clear "your host doesn't expose logs" message otherwise |
| `update-snapshot` / `update-compare`, URL audits | URL only | No change |

## Phases and gates

| Phase | What | Gate |
|---|---|---|
| 0 | Write this plan | Done 2026-11-30 |
| 1 | ADR step 6 re-count (~2026-12-15): transcripts, release downloads, brew installs | Go to phase 2 only if a non-Trellis audience shows up there **or** the agency offer brings ≥ 3 conversations by ~2027-01-09 |
| 2 | Adapter interface + `trellis`, `ssh`, `local` behind it (refactor, no new features). One branch, one version | All existing tests pass; a `db-pull` round trip on demo.imagewize.com is unchanged |
| 3 | `ddev` adapter; `db_pull` / `files_pull` into DDEV | Tested on a real DDEV site |
| 4 | Managed-host presets (Cloudways, then Kinsta), each after a test on a real account | One verified host per release |
| 5 | Any-host docs and a wpvilla.in post | Phases 2–3 shipped |

## Open questions

1. Do the shell scripts get the adapters too, or only the Go CLI and the MCP server? The scripts are what `trellis ops` runs today.
2. Lando: worth it next to DDEV, or DDEV only? Decide from what the first agency buyers use.
3. Test accounts for Cloudways and Kinsta: a sandbox or a client's staging site with permission?
4. Does the agency offer ship with the existing `ssh` adapter? Default: yes.
