import { test } from "node:test";
import assert from "node:assert/strict";
import { SSH_HOST_PATTERN } from "../src/registry.js";

test("sshHost accepts user@host and ssh_config aliases", () => {
  for (const ok of ["web@example.com", "kinsta-prod", "u123@10.0.0.5", "web@host.example.com"]) {
    assert.equal(SSH_HOST_PATTERN.test(ok), true, ok);
  }
});

test("sshHost refuses inline options, spaces and a leading dash", () => {
  for (const bad of ["web@example.com -p 2222", "-oProxyCommand=x", "web@host -i key", " web@host"]) {
    assert.equal(SSH_HOST_PATTERN.test(bad), false, bad);
  }
});
