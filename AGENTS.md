# Repository Guidelines

## Project Structure & Module Organization
- **trellis/** - Trellis-specific: `backup/`, `monitoring/`, `updater/`
- **wp-cli/** - WordPress CLI tools: `content-creation/`, `diagnostics/`, `migration/`
- **scripts/** - Utilities: `backup/`, `monitoring/`, `git/create-pr.sh`, `sync/rsync-theme.sh`
- **docs/** - Design docs at the top level; guides in subdirectories: `nginx/` (Trellis include templates), `bedrock/` (the standard `wp-cli.yml`)
- **Root docs**: `README.md`, `CLAUDE.md`, `CREATE-PR.md`, `AGENTS.md`, `CHANGELOG.md`, `LICENSE.md`
- Keep new tools self-contained: add to appropriate category with a concise `README.md` and example configs.

## Build, Test, and Development Commands
- Run updater: `bash trellis/updater/trellis-updater.sh` (clone latest Trellis, diff, rsync updates); use a throwaway project dir before touching production.
- Run PR helper: `bash scripts/git/create-pr.sh` (generates PR text via configured AI backends).
- Most guides describe ad-hoc commands (e.g., `ansible-playbook`, `wp`, `rsync`); mirror the documented invocations inside each tool's `README.md` when adding or updating steps.

## Coding Style & Naming Conventions
- Scripts: Bash with `#!/bin/bash`; prefer `set -euo pipefail`, double-quoting, and long-form flags. Indent with two spaces for readability.
- **Bash 3.2 compatible.** On macOS, `/bin/bash` is Apple's bash 3.2.57, the last GPLv2 release, and Homebrew only adds bash 5 if someone runs `brew install bash`. wp-ops runs each script with the bash its shebang names, so every script must work on 3.2. Avoid associative arrays (`declare -A`), `${var,,}`/`${var^^}`, `mapfile`/`readarray`, `&>>`, negative array indexes, and heredocs inside `$( … )` (3.2 can't parse a `case … ;;` there; that broke `db-pull` in 5.45.1). Use `IFS= read -r -d '' VAR <<'EOF' || true` to load a heredoc into a variable.
- Variables: UPPER_SNAKE for constants/paths, lower_snake for locals; keep function names verb-based (`run_backup`, `sync_theme`).
- Documentation: Markdown headings, lists, and fenced examples with accurate paths. Keep sections short and actionable.

## Testing Guidelines

Run the tests for what you changed before pushing. All of them work offline: no server, VM or database.

| Changed | Run | CI job (`go-build.yml`) |
|---|---|---|
| Any `.sh` | `/bin/bash -n script.sh`, then `/bin/bash tests/shell/<name>-test.sh` | `bash32` (bash 3.2 on Linux), and `macos-after-merge` once merged |
| Any `.sh` | `git ls-files -z '*.sh' \| xargs -0 shellcheck -S error` and the same with `-i SC1078,SC1079` | `shellcheck` |
| `trellis/backup/database-*.yml` | `/bin/bash tests/ansible/database-playbooks-test.sh` (needs `ansible-playbook`, skipped without it) | `playbook-tests` |
| `mcp-server/` | `cd mcp-server && npm ci && npx tsc --noEmit && npm test` | `mcp-tests` |
| `go/`, script manifests | `go generate ./... && go test ./...` | `build` |
| `.php` | `php tests/php/<name>-test.php` | `php-tests` |

- Every tracked `tests/shell/*.sh` and `tests/**/*.php` runs in CI automatically; a new file needs no workflow change. New files must be committed to be picked up.
- **A bug fix comes with a test that fails without it.** Run the new test against the old code once to see it fail.
- Shell tests put stub `ssh`, `wp`, `trellis` and `mktemp` binaries first on `PATH` and run the real script, so every quoting layer is really parsed. Copy `tests/shell/db-pull-test.sh` as a starting point. A syntax check is not enough: the unescaped quotes behind #318 passed `/bin/bash -n` and broke every `db-pull`.
- Test the failure path too: a failed or cut-short export must exit non-zero, leave the target database untouched and clean up its temp files.
- **Exports of a live database use `--single-transaction`, run into a temp file on the server, and check for errors with `pipefail`.** Without the first, mysqldump keeps tables locked. When you fix one backup path, check the others: `db-backup`, `db-pull`, `db-push`, `wp-db-backup`, `site-backup`, the three database playbooks and `mcp-server/src/tools/remoteDump.ts`.
- Pull requests test on bash 3.2 built on Linux, because GitHub's macOS runners are often queued for minutes. Apple's bash and BSD tools (`sed`, `date`, `find`, `stat`) are checked in CI only after the merge, so run the shell tests on a Mac before pushing.
- Do not rely on `set -e` for a `( … )` block: standard bash 3.2 ignores its failure, Apple's does not. Write `( … ) || exit 1`.
- Use `/bin/bash`, not plain `bash`. On a Mac with Homebrew bash, `bash` is 5.x and accepts syntax that 3.2 rejects. A bash-4 feature that parses on 3.2 but fails at runtime is only caught by running the script.
- Stubs do not replace a real run. For commands no test covers, use safe flags first (`--check`, `--diff`, `--dry-run`), and say in the PR what was not run against a real server.
- Describe manual verification steps in the relevant `README.md` (inputs, expected outputs, cleanup).

## Git Workflow
- Create feature branches from `main` with descriptive names:
  - `git checkout -b add/feature-name` or `git checkout -b fix/issue-name`
  - Use lowercase, hyphens, and prefix with `add/`, `fix/`, `feature/`, etc.
- Make atomic commits per logical change:
  - Concise, imperative summaries (e.g., `Add monitoring tail script`, `Update backup docs`)
  - One logical change per commit, not one big commit
  - Group related changes by tool or feature
- Update `CHANGELOG.md` for material changes:
  - Use Keep a Changelog format
  - Keep `## [Unreleased]` at the very top — it stays in place (possibly empty) right after a release; add the new versioned section directly below it with the date (e.g., `## [2.6.0] - 2026-05-05`), and put ongoing changes under `[Unreleased]`. The binary reads its version from the first `## [X.Y.Z]` heading (go/cmd/version.go), so `[Unreleased]` must never match that pattern
  - Bump SemVer: `X.Y.0` for features (new functionality), `X.Y.Z` for fixes (bug fixes)
- Push branch to origin: `git push origin add/feature-name`
- Create Pull Request using the helper script:
  - `bash scripts/git/create-pr.sh --ai=vibe` (interactive — prompts for branch, title, and AI choice)
  - `bash scripts/git/create-pr.sh --no-interactive main "PR title" --ai=claude` (fully non-interactive)
  - Passing positional args without `--no-interactive` still triggers prompts
  - Script auto-generates AI-powered description and creates PR via GitHub CLI
- PRs: include a short description of scope, commands run/outputs (or screenshots for doc-only visual changes), and linked issues if applicable. Note any risk areas (data migration, remote writes).
- After modifying scripts in the catalog (e.g., `scripts/git/*.sh`), regenerate `go/internal/catalog/catalog.json` by running `go generate ./...` from the repo root, then commit the updated file before pushing.

### Important Rules
- **No AI attribution in commits or PR descriptions — no exceptions.** No `Co-Authored-By` lines for Claude or Mistral Vibe, no `Claude-Session` trailer, no other tool reference. A commit message carries the change and its reasoning, nothing else, and a PR description stays on the changes — no mention of Claude, Mistral, or Codex as a footer or in prose, even when the change itself concerns AI tooling. Generating a description with `create-pr.sh --ai=claude` is fine; naming the generator in it is not.
- **Never start a word with `@` in a commit message.** GitHub autolinks `@word` in commit subjects and bodies to whoever owns that account name, in the commits list where backticks do not suppress it. Write "a mutates directive", not the sigil form; keep `` `@mutates` `` for Markdown.
- `CLAUDE.md` is the authority on both rules above — check there first if this file and it ever disagree.
- Always update CHANGELOG.md alongside code changes
- Validate scripts with `/bin/bash -n script.sh` before committing (not plain `bash`: see Testing Guidelines)

## Context for Tasks
Before starting, identify:
1. Which category the task belongs to (trellis, wp-cli, scripts, mcp-server, or docs for guide-only changes)
2. Relevant existing files and conventions in that category
3. Whether changes need companion updates to documentation

## Security & Configuration Tips
- Never commit secrets (vault files, SMTP creds, `.env`, private keys). Use redacted examples and `.example` templates.
- Be cautious with destructive commands (`rm`, `rsync --delete`, database exports); default to dry runs and document required backups/restores.
