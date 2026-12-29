#!/usr/bin/env node
// Runs `agents-check` against a real T3 Code server: pairing, the live session list, a restart of the server, renewal, and
// a device that is no longer allowed in.
//
//   node Check/check.mjs --t3 <path to a T3 Code executable>
//
// The server is a throwaway one (`AgentsProtocol/Recorder/server.mjs`). Any T3 Code already running here is left alone.

import { execFileSync, spawn } from "node:child_process";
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
    this.process = spawn(executable, { stdio: ["pipe", "pipe", "inherit"] });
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
  const link = sandbox.runT3("pair", "--base-dir", sandbox.base, "--ttl", "5m").match(/https?:\/\/\S+#token=(\w+)/);
  if (link === null) throw new Error("`t3 pair` printed no pairing URL");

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

  console.log("\n# The server forgets the device");
  const [{ sessionId }] = JSON.parse(sandbox.runT3("auth", "session", "list", "--json", "--base-dir", sandbox.base));
  sandbox.runT3("auth", "session", "revoke", "--base-dir", sandbox.base, sessionId);
  await phone.expect(["state: needsPairing"]);

  if (clients.some((client) => client.lines.some((line) => line.includes(link[1])))) throw new Error("the code was printed");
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
