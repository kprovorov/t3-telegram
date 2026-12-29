// Run with `node --test Recorder/`.

import assert from "node:assert/strict";
import { test } from "node:test";

import { sanitizer } from "./sanitize.mjs";

const machine = (user, host, home) =>
  sanitizer({
    user,
    host,
    secrets: new Map([["s3cr3t-token", "access-token"]]),
    replacements: [
      ["/tmp/t3-record-abc/home", "/home/user"],
      ["/tmp/t3-record-abc", "/sandbox"],
      [home, "/home/user"],
      ["http://127.0.0.1:40123", "http://127.0.0.1:3773"],
    ],
  });
const frame = (user, host, home) => ({
  label: host,
  hostname: host,
  remoteOpenTargets: [{ kind: "mdns", host: `${host}.local`, username: user }],
  launcher: `${home}/.local/bin/t3`,
  cwd: "/tmp/t3-record-abc/sample-project",
  files: { [`${home}/notes.txt`]: 1 },
  url: "http://127.0.0.1:40123/pair#token=s3cr3t-token",
  workspaceStrategy: { type: "root" },
  lineage: { rootThreadId: "thread:1" },
  path: "/rooted/tree",
});
const cleaned = {
  label: "test-machine",
  hostname: "test-machine",
  remoteOpenTargets: [{ kind: "mdns", host: "test-machine.local", username: "user" }],
  launcher: "/home/user/.local/bin/t3",
  cwd: "/sandbox/sample-project",
  files: { "/home/user/notes.txt": 1 },
  url: "http://127.0.0.1:3773/pair#token=access-token",
  workspaceStrategy: { type: "root" },
  lineage: { rootThreadId: "thread:1" },
  path: "/rooted/tree",
};

test("personal values are replaced", () => {
  const { clean, leaks } = machine("annabel", "annabels-box", "/home/annabel");
  const result = clean(frame("annabel", "annabels-box", "/home/annabel"));
  assert.deepEqual(result, cleaned);
  assert.deepEqual(leaks(JSON.stringify(result)), []);
});

test("recording as root leaves the protocol's own words alone", () => {
  const { clean, leaks } = machine("root", "vps", "/root");
  const result = clean(frame("root", "vps", "/root"));
  assert.deepEqual(result, cleaned);
  assert.deepEqual(leaks(JSON.stringify(result)), []);
});

test("names that are also protocol words are never rewritten outside personal fields", () => {
  const { clean } = machine("auto", "main", "/home/auto");
  const value = { deliveryIntent: "auto", autoSettle: true, branch: "main", mainRef: "main" };
  assert.deepEqual(clean(value), value);
});

test("a name anywhere else fails the recording", () => {
  const { clean, leaks } = machine("annabel", "vps", "/home/annabel");
  for (const value of [
    { text: "Hi Annabel" }, { annabelId: 1 }, { note: "on vps" }, { vps: 1 },
    { file: "/home/somebody/x" }, { file: "/Users/somebody/x" }, { file: "/root/x" },
    { text: "a@corp.com" }, { text: "10.1.2.3" }, { text: "eyJhbGciOiJIUzI1NiJ9" },
  ]) {
    assert.notDeepEqual(leaks(JSON.stringify(clean(value))), [], JSON.stringify(value));
  }
  // The check must not depend on what was checked before.
  const { clean: again, leaks: check } = machine("user", "vps", "/home/user");
  for (let round = 0; round < 3; round++) assert.deepEqual(check(JSON.stringify(again({ file: "/home/user/x" }))), []);
  assert.notDeepEqual(leaks("x s3cr3t-token"), []);
  assert.notDeepEqual(leaks("x /tmp/t3-record-abc/y"), []);
});
