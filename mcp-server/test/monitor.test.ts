import { test } from "node:test";
import assert from "node:assert/strict";
import { explainMonitorFailure } from "../src/tools/monitor.js";

test("monitor explains a missing Trellis access log", () => {
  const msg = explainMonitorFailure(1, "Error: Log file not found: /srv/www/example.com/logs/access.log\n");
  assert.match(msg, /Trellis per-site access log/);
  assert.match(msg, /not supported yet/);
});

test("monitor keeps the plain message for other failures", () => {
  assert.equal(explainMonitorFailure(2, "boom"), "monitor exited 2: boom");
});
