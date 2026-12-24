import { spawn } from "node:child_process";
import { gunzipSync } from "node:zlib";

// Server-side database dump over SSH, shared by db_backup and db_pull.
//
// Mirrors scripts/backup/db-backup.sh and db-pull.sh. Streaming `wp db export -`
// straight through SSH ties the dump's length to the speed of the connection,
// and mysqldump's default is to read-lock every table while it runs. On a slow
// link the dump stalled with the locks held and WordPress's own writes queued
// behind them (the Dec 18, 2026 incident in the 5.51.1 changelog). So the server
// dumps into a temp file at disk speed, with --single-transaction (a consistent
// InnoDB snapshot, no table locks) at a lowered CPU priority, and only the
// finished gzip crosses the network. The temp file is removed afterwards.

export interface SshResult {
  stdout: Buffer;
  stderr: string;
  code: number;
}

export type SshRunner = (host: string, remoteCommand: string) => Promise<SshResult>;

export function shellQuote(arg: string): string {
  return `'${arg.replace(/'/g, `'\\''`)}'`;
}

// Buffer-based: a SQL dump isn't guaranteed valid UTF-8.
export const defaultSshRunner: SshRunner = (host, remoteCommand) =>
  new Promise((resolve, reject) => {
    const child = spawn("ssh", [host, remoteCommand]);
    const chunks: Buffer[] = [];
    let stderr = "";
    child.stdout.on("data", (d) => chunks.push(d));
    child.stderr.on("data", (d) => (stderr += d));
    child.on("error", reject);
    child.on("close", (code) => resolve({ stdout: Buffer.concat(chunks), stderr, code: code ?? 1 }));
  });

const REMOTE_TMP_PATTERN = /^\/tmp\/wp-ops-dump\.[A-Za-z0-9]+$/;

export function buildDumpCommand(wpCommand: string[], remotePath: string, remoteTmp: string): string {
  const wp = [...wpCommand, "db", "export", "-", "--single-transaction", `--path=${remotePath}`]
    .map(shellQuote)
    .join(" ");
  return `set -o pipefail; nice -n 10 ${wp} | gzip > ${shellQuote(remoteTmp)}`;
}

export interface RemoteDump {
  compressed: Buffer;
  sql: Buffer;
}

/**
 * Dump a remote site's database on the server and download the finished,
 * verified gzip. Throws if any step fails, if the download is not valid gzip,
 * or if the dump has no "-- Dump completed" footer (a cut-short export).
 */
export async function dumpRemoteDatabase(
  sshHost: string,
  wpCommand: string[],
  remotePath: string,
  label: string,
  run: SshRunner = defaultSshRunner
): Promise<RemoteDump> {
  const mk = await run(sshHost, "mktemp /tmp/wp-ops-dump.XXXXXX");
  const remoteTmp = mk.stdout.toString("utf8").trim();
  if (mk.code !== 0 || !REMOTE_TMP_PATTERN.test(remoteTmp)) {
    throw new Error(`Could not create a temp file on ${sshHost} for "${label}" (exit ${mk.code}): ${mk.stderr || remoteTmp}`);
  }

  try {
    const dump = await run(sshHost, buildDumpCommand(wpCommand, remotePath, remoteTmp));
    if (dump.code !== 0) {
      throw new Error(`Remote db export from "${label}" failed (exit ${dump.code}): ${dump.stderr}`);
    }

    const download = await run(sshHost, `cat ${shellQuote(remoteTmp)}`);
    if (download.code !== 0) {
      throw new Error(`Downloading the dump from "${label}" failed (exit ${download.code}): ${download.stderr}`);
    }

    let sql: Buffer;
    try {
      sql = gunzipSync(download.stdout);
    } catch (err) {
      throw new Error(`Downloaded dump from "${label}" is not valid gzip: ${String(err)}`);
    }
    if (!sql.subarray(-512).toString("latin1").includes("-- Dump completed")) {
      throw new Error(`Downloaded dump from "${label}" is incomplete (no "Dump completed" footer).`);
    }
    return { compressed: download.stdout, sql };
  } finally {
    // Best effort: the temp file must not outlive the run, but a failed rm
    // must not mask the real error.
    await run(sshHost, `rm -f ${shellQuote(remoteTmp)}`).catch(() => undefined);
  }
}
