import assert from "node:assert/strict";
import { test } from "node:test";
import { gzipSync } from "node:zlib";
import { buildDumpCommand, dumpRemoteDatabase, type SshRunner } from "../src/tools/remoteDump.js";

const GOOD_SQL = "CREATE TABLE t (id int);\n-- Dump completed on 2026-12-24\n";

function runner(overrides: { dump?: { code: number; stderr?: string }; body?: Buffer } = {}) {
  const calls: string[] = [];
  const run: SshRunner = async (_host, cmd) => {
    calls.push(cmd);
    if (cmd.startsWith("mktemp")) return { stdout: Buffer.from("/tmp/wp-ops-dump.AbC123\n"), stderr: "", code: 0 };
    if (cmd.includes("db' 'export'")) return { stdout: Buffer.alloc(0), stderr: overrides.dump?.stderr ?? "", code: overrides.dump?.code ?? 0 };
    if (cmd.startsWith("cat ")) return { stdout: overrides.body ?? gzipSync(GOOD_SQL), stderr: "", code: 0 };
    return { stdout: Buffer.alloc(0), stderr: "", code: 0 };
  };
  return { calls, run };
}

test("dump command is server-side, single-transaction, niced, into the temp file", () => {
  const cmd = buildDumpCommand(["wp"], "/srv/www/x/current/web/wp", "/tmp/wp-ops-dump.AbC123");
  assert.match(cmd, /^set -o pipefail; nice -n 10 /);
  assert.ok(cmd.includes("'--single-transaction'"));
  assert.ok(cmd.endsWith("| gzip > '/tmp/wp-ops-dump.AbC123'"));
});

test("happy path downloads the finished file and removes the temp file", async () => {
  const { calls, run } = runner();
  const out = await dumpRemoteDatabase("host", ["wp"], "/p", "site/prod", run);
  assert.equal(out.sql.toString(), GOOD_SQL);
  assert.ok(calls[0].startsWith("mktemp"));
  assert.ok(calls[calls.length - 1].startsWith("rm -f"));
});

test("a failed export throws and still cleans up", async () => {
  const { calls, run } = runner({ dump: { code: 1, stderr: "boom" } });
  await assert.rejects(dumpRemoteDatabase("host", ["wp"], "/p", "site/prod", run), /failed \(exit 1\): boom/);
  assert.ok(calls[calls.length - 1].startsWith("rm -f"));
});

test("a dump without the completion footer is rejected", async () => {
  const { run } = runner({ body: gzipSync("CREATE TABLE t (id int);\n") });
  await assert.rejects(dumpRemoteDatabase("host", ["wp"], "/p", "site/prod", run), /incomplete/);
});

test("a non-gzip download is rejected", async () => {
  const { run } = runner({ body: Buffer.from("not gzip") });
  await assert.rejects(dumpRemoteDatabase("host", ["wp"], "/p", "site/prod", run), /not valid gzip/);
});

test("an unexpected mktemp path is refused before anything is interpolated", async () => {
  const run: SshRunner = async () => ({ stdout: Buffer.from("/tmp/x; rm -rf /\n"), stderr: "", code: 0 });
  await assert.rejects(dumpRemoteDatabase("host", ["wp"], "/p", "site/prod", run), /Could not create a temp file/);
});
