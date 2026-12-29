#!/usr/bin/env node
// Runs `agents-check` against a real T3 Code server: pairing, the live session list, a restart of the server, renewal,
// sessions that another client archives or deletes, a server restored from a backup, and a device that is no longer
// allowed in.
//
//   node Check/check.mjs --t3 <path to a T3 Code executable>
//
// The server is a throwaway one (`AgentsProtocol/Recorder/server.mjs`). Any T3 Code already running here is left alone.

import { execFileSync, spawn } from "node:child_process";
import { cpSync, rmSync } from "node:fs";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

import { freePort, STEP_TIMEOUT_MS, throwawayServer } from "../../AgentsProtocol/Recorder/server.mjs";

const { values: options } = parseArgs({ options: { t3: { type: "string" } } });
if (options.t3 === undefined) {
  console.error("Pass --t3 <path to a T3 Code executable>.");
  process.exit(1);
}

const swift = (...args) =>
  execFileSync("swift", ["build", "--product", "agents-check", "-j", "2", ...args], {
    cwd: join(dirname(fileURLToPath(import.meta.url)), ".."),
    encoding: "utf8",
    stdio: ["ignore", "pipe", "inherit"],
  }).trim();
swift();
const executable = join(swift("--show-bin-path"), "agents-check");

/** One run of `agents-check`. Each `expect` goes on where the last one stopped. */
class Client {
  constructor(name, link) {
    this.lines = [];
    this.position = 0;
    this.look = () => {};
    this.process = spawn(executable, ["--store", join(sandbox.root, `store-of-${name}`)], { stdio: ["pipe", "pipe", "inherit"] });
    createInterface({ input: this.process.stdout }).on("line", (line) => {
      console.log(`${name} | ${line}`);
      this.lines.push(line);
      this.look();
    });
    this.send(link);
  }

  send(line) {
    this.process.stdin.write(`${line}\n`);
  }

  /**
   * Waits for the lines, in this order. Others may be in between, but none that contains `never`. The state and the list
   * are printed independently, so do not expect one after the other.
   */
  async expect(lines, { never } = {}) {
    for (const expected of lines) {
      await new Promise((done, reject) => {
        const timer = setTimeout(() => reject(new Error(`no "${expected}"`)), STEP_TIMEOUT_MS);
        this.look = () => {
          while (this.position < this.lines.length) {
            const line = this.lines[this.position++];
            if (never !== undefined && line.includes(never)) reject(new Error(`unexpected "${line}"`));
            if (!line.includes(expected)) continue;
            clearTimeout(timer);
            this.look = () => {};
            done();
            return;
          }
        };
        this.look();
      });
    }
  }
}

const sandbox = throwawayServer(options.t3);
const clients = [];
let server;

async function check() {
  sandbox.prepare();
  const port = await freePort();
  server = await sandbox.startServer(port);
  sandbox.runT3("project", "add", "--base-dir", sandbox.base, "--title", "Sample project", sandbox.project);
  const codes = [];
  const newLink = () => {
    const link = sandbox.runT3("pair", "--base-dir", sandbox.base, "--ttl", "5m").match(/https?:\/\/\S+#token=(\w+)/);
    if (link === null) throw new Error("`t3 pair` printed no pairing URL");
    codes.push(link[1]);
    return link;
  };
  const link = newLink();

  console.log("\n# Pairs, and shows the list as it changes");
  const phone = new Client("phone", link[0]);
  clients.push(phone);
  await phone.expect(["paired with", "snapshot", "up to date: 0 sessions"]);
  phone.send("new Explain the greeting");
  await phone.expect(["session: Explain the greeting [completed]"]);

  console.log("\n# The code works once");
  const second = new Client("second", link[0]);
  clients.push(second);
  await second.expect(["not paired: credentialRejected"]);

  console.log("\n# The server restarts: reconnects by itself and asks only for what is new");
  await server.stop();
  await phone.expect(["state: offline"]);
  server = await sandbox.startServer(port);
  await phone.expect(["asking for what is new", "up to date: 1 sessions"], { never: "snapshot" });

  console.log("\n# Background and return, with an expired token: renews it, and hears what it missed");
  phone.send("new Explain it again");
  await phone.expect(["started: Explain it again"]);
  phone.send("expire");
  phone.send("suspend");
  await phone.expect(["state: offline(nil)"]);
  phone.send("resume");
  await phone.expect(["credentials saved", "asking for what is new"], { never: "snapshot" });
  await phone.expect(["session: Explain it again [completed]"], { never: "snapshot" });

  console.log("\n# Another app archives a session and deletes one: only the deleted one goes");
  const [greeting, again, later] = ["Explain the greeting", "Explain it again", "Explain it later"];
  const other = new Client("other", newLink()[0]);
  clients.push(other);
  await other.expect(["up to date: 2 sessions"]);
  for (const title of [greeting, again]) {
    phone.send(`open ${title}`);
    await phone.expect([`content of ${title}: stored`]);
  }
  other.send(`archive ${greeting}`);
  await phone.expect([`session: ${greeting} left the list`, "asked for 1 sessions that left the list: 1 exist"]);
  other.send(`delete ${again}`);
  await phone.expect([`session: ${again} left the list`, "asked for 1 sessions that left the list: 0 exist"]);
  phone.send(`look ${greeting}`);
  await phone.expect([`content of ${greeting}: stored`]);
  phone.send(`look ${again}`);
  await phone.expect([`content of ${again}: none`]);

  console.log("\n# Deleted while the phone was away and the server restarted: goes too, and an unsent draft stays");
  other.send(`new ${later}`);
  await phone.expect([`session: ${later} [completed]`]);
  phone.send(`open ${later}`);
  phone.send(`draft ${later}`);
  phone.send("suspend");
  await phone.expect([`content of ${later}: stored`, `draft of ${later}: Unsent`, "state: offline(nil)"]);
  other.send(`delete ${later}`);
  await other.expect([`deleted: ${later}`]);
  await server.stop();
  server = await sandbox.startServer(port);
  phone.send("resume");
  await phone.expect(["asked for 1 sessions that left the list: 0 exist", `session: ${later} is gone from the server, draft: Unsent`], {
    never: "snapshot",
  });
  phone.send(`look ${later}`);
  phone.send(`discard ${later}`);
  await phone.expect([`content of ${later}: none`, `draft of ${later}: none`, `session: ${later} left the list`]);

  console.log("\n# The server is restored from a backup and does not know the newest session: it stays");
  const [data, backup] = [join(sandbox.base, "userdata"), join(sandbox.root, "backup")];
  await server.stop();
  cpSync(data, backup, { recursive: true });
  server = await sandbox.startServer(port);
  await phone.expect(["asking for what is new", "up to date"]);
  const newest = "Explain it after the backup";
  phone.send(`new ${newest}`);
  await phone.expect([`session: ${newest} [completed]`]);
  phone.send(`open ${newest}`);
  await phone.expect([`content of ${newest}: stored`]);
  await server.stop();
  rmSync(data, { recursive: true });
  cpSync(backup, data, { recursive: true });
  server = await sandbox.startServer(port);
  await phone.expect(["snapshot", `session: ${newest} left the list`, "asked for 2 sessions that left the list: 1 exist"]);
  phone.send(`look ${newest}`);
  await phone.expect([`content of ${newest}: stored`]);

  console.log("\n# The server forgets the device");
  for (const { sessionId } of JSON.parse(sandbox.runT3("auth", "session", "list", "--json", "--base-dir", sandbox.base))) {
    sandbox.runT3("auth", "session", "revoke", "--base-dir", sandbox.base, sessionId);
  }
  await phone.expect(["state: needsPairing"]);

  if (clients.some((client) => client.lines.some((line) => codes.some((code) => line.includes(code))))) throw new Error("the code was printed");
}

for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => cleanUp().then(() => process.exit(1)));

async function cleanUp() {
  for (const client of clients) client.process.kill();
  await server?.stop();
  sandbox.remove();
}

try {
  await check();
  console.log("\nAll as expected.");
} catch (error) {
  console.error(error);
  process.exitCode = 1;
} finally {
  await cleanUp();
}
process.exit();
