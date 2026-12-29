#!/usr/bin/env node
// Records real T3 Code traffic into `Tests/Fixtures`, for the Swift tests to replay.
//
//   node Recorder/record.mjs --t3 <path to a T3 Code executable> [--out <folder>] [--keep]
//
// It starts its own server on a free port, with a temporary home and data folder, and a scripted agent instead of a real
// one (`fake-agent.mjs`). Any T3 Code already running on this machine is left alone: the server gets none of this
// shell's environment but what `childEnvironment` lists, and only the processes started here are stopped.
// Everything secret or personal is replaced before writing, and the run fails if any of it is left.

import { execFileSync, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { homedir, hostname, tmpdir, userInfo } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual, parseArgs } from "node:util";

import { PROMPTS } from "./prompts.mjs";

const PINNED_VERSION = "0.1.18";
const PROVIDER = "scriptedAgent";
const PROTOCOL = 2;
const STEP_TIMEOUT_MS = 30_000;

const here = dirname(fileURLToPath(import.meta.url));
const { values: options } = parseArgs({
  options: { t3: { type: "string" }, out: { type: "string" }, keep: { type: "boolean", default: false } },
});
if (options.t3 === undefined) fail("Pass --t3 <path to a T3 Code executable>.");
const t3 = realpathSync(options.t3);
const out = resolve(options.out ?? join(here, "../Tests/Fixtures"));

function fail(message) {
  console.error(`record: ${message}`);
  process.exit(1);
}

// ---------------------------------------------------------------------------------------------------------------------
// The throwaway server

const root = realpathSync(mkdtempSync(join(tmpdir(), "t3-record-")));
const home = join(root, "home");
const bin = join(root, "bin");
const base = join(root, "t3");
const project = join(root, "sample-project");

const which = (name) => realpathSync(execFileSync("which", [name], { encoding: "utf8" }).trim());

// No `PATH` from this shell: the server looks for installed agents there, and would start and list the real ones.
const childEnvironment = {
  HOME: home,
  PATH: bin,
  TMPDIR: join(root, "tmp"),
  LANG: "C.UTF-8",
  T3CODE_TELEMETRY_HOST: "http://127.0.0.1:9",
  GIT_AUTHOR_NAME: "Sample",
  GIT_AUTHOR_EMAIL: "sample@example.com",
  GIT_COMMITTER_NAME: "Sample",
  GIT_COMMITTER_EMAIL: "sample@example.com",
};
const git = (...args) => execFileSync(join(bin, "git"), args, { cwd: project, env: childEnvironment, stdio: "pipe" });
const runT3 = (...args) => execFileSync(t3, args, { cwd: root, env: childEnvironment, encoding: "utf8" });

function prepare() {
  for (const folder of [home, bin, project, childEnvironment.TMPDIR, join(base, "userdata")]) {
    mkdirSync(folder, { recursive: true });
  }
  for (const tool of ["git", "node", "sh"]) symlinkSync(which(tool), join(bin, tool));

  const version = runT3("--version").match(/\d+\.\d+\.\d+/)?.[0];
  if (version !== PINNED_VERSION) throw new Error(`this records T3 Code ${PINNED_VERSION}, but ${options.t3} is ${version}.`);

  writeFileSync(
    join(base, "userdata/settings.json"),
    JSON.stringify({
      telemetryTier: "off",
      providerInstances: {
        [PROVIDER]: {
          driver: "acpRegistry",
          displayName: "Scripted agent",
          enabled: true,
          config: {
            source: "local",
            commandPath: join(bin, "node"),
            commandArgs: [join(here, "fake-agent.mjs")],
          },
        },
      },
    }),
  );

  git("init", "--quiet", "--initial-branch=main");
  writeFileSync(join(project, "greeting.txt"), "Hello\n");
  git("add", ".");
  git("commit", "--quiet", "--message", "Add a greeting");
  git("branch", "feature/farewell");
}

const freePort = () =>
  new Promise((done, reject) => {
    const probe = createServer();
    probe.once("error", reject);
    probe.listen(0, "127.0.0.1", () => {
      const { port } = probe.address();
      probe.close(() => done(port));
    });
  });

async function startServer(port) {
  const server = spawn(t3, ["serve", "--host", "127.0.0.1", "--port", String(port), "--base-dir", base, project], {
    cwd: project,
    env: childEnvironment,
    stdio: ["ignore", "pipe", "pipe"],
    // Its own group, so that its helper processes can be stopped with it.
    detached: true,
  });
  let log = "";
  for (const stream of [server.stdout, server.stderr]) stream.on("data", (chunk) => (log += chunk));
  const exited = new Promise((done) => server.once("exit", done));
  const stop = async () => {
    if (server.exitCode === null && server.signalCode === null) {
      process.kill(-server.pid, "SIGTERM");
      const forced = setTimeout(() => process.kill(-server.pid, "SIGKILL"), 10_000);
      await exited;
      clearTimeout(forced);
    }
  };
  const deadline = Date.now() + STEP_TIMEOUT_MS;
  for (;;) {
    if (server.exitCode !== null) throw new Error(`the server stopped at start:\n${log}`);
    if (Date.now() > deadline) {
      await stop();
      throw new Error(`the server did not start:\n${log}`);
    }
    try {
      const response = await fetch(`http://127.0.0.1:${port}/.well-known/t3/environment`);
      if (response.ok) return { stop };
    } catch {
      // Not listening yet.
    }
    await new Promise((done) => setTimeout(done, 100));
  }
}

// ---------------------------------------------------------------------------------------------------------------------
// Recording

const fixtures = new Map();
const secrets = new Map();
let origin;

async function http(name, method, path, { body, form, token } = {}) {
  const headers = {};
  if (token !== undefined) headers.authorization = `Bearer ${token}`;
  if (body !== undefined) headers["content-type"] = "application/json";
  if (form !== undefined) headers["content-type"] = "application/x-www-form-urlencoded";
  const sent = form !== undefined ? new URLSearchParams(form).toString() : body && JSON.stringify(body);
  const response = await fetch(`${origin}${path}`, { method, headers, body: sent });
  const text = await response.text();
  const received = JSON.parse(text);
  const exchanges = fixtures.get("http.json") ?? {};
  exchanges[name] = {
    request: { method, path, headers, ...(form ? { form: sent } : {}), ...(body ? { json: body } : {}) },
    response: { status: response.status, json: received },
  };
  fixtures.set("http.json", exchanges);
  return received;
}

/** One WebSocket, with every frame of both directions kept in order. */
class Connection {
  static async open(file, token) {
    const { ticket } = await (
      await fetch(`${origin}/api/auth/websocket-ticket`, {
        method: "POST",
        headers: { authorization: `Bearer ${token}` },
      })
    ).json();
    secrets.set(ticket, "websocket-ticket");
    const url = new URL("/ws", origin.replace("http", "ws"));
    url.searchParams.set("orchestrationProtocol", String(PROTOCOL));
    url.searchParams.set("wsTicket", ticket);
    const socket = new WebSocket(url);
    await new Promise((done, reject) => {
      socket.onopen = done;
      socket.onerror = () => reject(new Error(`${file}: the WebSocket did not open`));
    });
    return new Connection(file, socket);
  }

  constructor(file, socket) {
    this.file = file;
    this.socket = socket;
    this.frames = [];
    this.received = [];
    this.waiters = new Set();
    this.nextId = 1;
    socket.onmessage = ({ data }) => {
      const frame = JSON.parse(data);
      this.frames.push({ from: "server", frame });
      for (const message of [frame].flat()) {
        // The server sends the next chunk of a stream only once this one is acknowledged.
        if (message._tag === "Chunk") this.send({ _tag: "Ack", requestId: message.requestId });
        this.received.push(message);
      }
      for (const waiter of this.waiters) waiter();
    };
  }

  send(frame) {
    this.frames.push({ from: "client", frame });
    this.socket.send(JSON.stringify(frame));
  }

  request(tag, payload) {
    const id = String(this.nextId++);
    this.send({ _tag: "Request", id, tag, payload, headers: [] });
    return id;
  }

  /** The first server message, now or later, for which `find` returns something. */
  wait(what, find) {
    return new Promise((done, reject) => {
      const look = () => {
        for (const message of this.received) {
          const found = find(message);
          if (found !== undefined && found !== false) {
            clearTimeout(timer);
            this.waiters.delete(look);
            done(found);
            return;
          }
        }
      };
      const timer = setTimeout(() => {
        this.waiters.delete(look);
        const last = JSON.stringify(this.received.slice(-3)).slice(0, 3_000);
        reject(new Error(`${this.file}: no ${what} within ${STEP_TIMEOUT_MS} ms. Last messages: ${last}`));
      }, STEP_TIMEOUT_MS);
      this.waiters.add(look);
      look();
    });
  }

  exit(id) {
    return this.wait(`exit of request ${id}`, (m) => m._tag === "Exit" && m.requestId === id && m.exit);
  }

  item(id, what, find) {
    return this.wait(what, (m) => (m._tag === "Chunk" && m.requestId === id ? m.values.find(find) : undefined));
  }

  async call(tag, payload) {
    const exit = await this.exit(this.request(tag, payload));
    if (exit._tag !== "Success") throw new Error(`${this.file}: ${tag} failed: ${JSON.stringify(exit)}`);
    return exit.value;
  }

  async interrupt(id) {
    this.send({ _tag: "Interrupt", requestId: id });
    await this.exit(id);
  }

  async close() {
    const closed = new Promise((done) => (this.socket.onclose = done));
    this.socket.close();
    await closed;
    fixtures.set(this.file, this.frames);
  }
}

const command = (type, fields) => ({ type, commandId: `command:${randomUUID()}`, ...fields });

const launch = (projectId, model, title, text) => ({
  commandId: `command:${randomUUID()}`,
  creationSource: "mobile",
  threadId: `thread:${randomUUID()}`,
  projectId,
  title,
  modelSelection: { instanceId: PROVIDER, model },
  runtimeMode: "approval-required",
  interactionMode: "default",
  workspaceStrategy: { type: "root" },
  initialMessage: { messageId: `message:${randomUUID()}`, text, attachments: [] },
});

const isRun = (status) => (item) => item.event?.type === "run.updated" && item.event.payload.status === status;

function watchThread(connection, threadId) {
  return connection.request("orchestration.subscribeThread", {
    threadId,
    requestCompletionMarker: true,
    acceptTextDeltas: true,
  });
}

async function record(port) {
  origin = `http://127.0.0.1:${port}`;

  runT3("project", "add", "--base-dir", base, "--title", "Sample project", project);

  // Pairing and sign-in.
  const pairing = runT3("pair", "--base-dir", base, "--ttl", "5m", "--label", "Recorder").match(/https?:\/\/\S+#token=(\w+)/);
  if (pairing === null) throw new Error("`t3 pair` printed no pairing URL");
  const code = pairing[1];
  secrets.set(code, "PAIRINGCODE2");
  await http("environment", "GET", "/.well-known/t3/environment");
  const exchange = (credential) => ({
    grant_type: "urn:ietf:params:oauth:grant-type:token-exchange",
    subject_token: credential,
    subject_token_type: "urn:t3:params:oauth:token-type:environment-bootstrap",
    requested_token_type: "urn:ietf:params:oauth:token-type:access_token",
    client_label: "Recorder",
    client_device_type: "mobile",
    client_os: "iOS",
  });
  const { access_token: token } = await http("token", "POST", "/oauth/token", { form: exchange(code) });
  secrets.set(token, "access-token");
  await http("tokenCodeUsed", "POST", "/oauth/token", { form: exchange(code) });
  const { ticket } = await http("ticket", "POST", "/api/auth/websocket-ticket", { token });
  secrets.set(ticket, "websocket-ticket");
  await http("ticketUnauthorized", "POST", "/api/auth/websocket-ticket", { token: "wrong" });
  const minted = await http("pairingToken", "POST", "/api/auth/pairing-token", {
    token,
    body: { label: "Second phone", scopes: ["orchestration:read"] },
  });
  secrets.set(minted.credential, "PAIRINGCODE3");
  await http("protocolIncompatible", "GET", "/ws?orchestrationProtocol=1", { token });

  // The models a session can use.
  const config = await Connection.open("server-config.json", token);
  const configStream = config.request("subscribeServerConfig", { omitKeybindings: true });
  const isReady = (providers) => providers?.find((p) => p.instanceId === PROVIDER && p.models.length > 0);
  const ready = await config.item(configStream, "ready provider", (item) =>
    isReady(item.config?.providers ?? item.payload?.providers),
  );
  const model = isReady(ready.config?.providers ?? ready.payload?.providers).models[0].slug;
  await config.interrupt(configStream);
  config.send({ _tag: "Ping" });
  await config.wait("pong", (message) => message._tag === "Pong");
  await config.close();

  // The session list, open while the other scenarios run.
  const list = await Connection.open("session-list.json", token);
  const listStream = list.request("orchestration.subscribeShell", {
    requestCompletionMarker: true,
    acceptShellDeltas: true,
  });
  await list.item(listStream, "end of the snapshot", (item) => item.kind === "synchronized");
  const { snapshot } = await list.item(listStream, "snapshot", (item) => item.kind === "snapshot");
  const projectId = snapshot.projects.find((p) => p.workspaceRoot === project)?.id;
  if (projectId === undefined) throw new Error("the sample project is not in the session list");

  // A new session and its streamed reply.
  const reply = await Connection.open("streamed-reply.json", token);
  const { threadId } = await reply.call(
    "orchestration.launchThread",
    launch(projectId, model, "Explain the greeting", PROMPTS.stream),
  );
  const replyStream = watchThread(reply, threadId);
  await reply.item(replyStream, "finished run", isRun("completed"));
  await reply.interrupt(replyStream);
  await reply.close();

  // A follow-up that needs an approval.
  const approval = await Connection.open("approval.json", token);
  const approvalStream = watchThread(approval, threadId);
  await approval.item(approvalStream, "end of the snapshot", (item) => item.kind === "synchronized");
  await approval.call("orchestration.dispatchCommand",
    command("message.dispatch", {
      createdBy: "user",
      creationSource: "mobile",
      threadId,
      messageId: `message:${randomUUID()}`,
      text: PROMPTS.approval,
      attachments: [],
      deliveryIntent: "auto",
      dispatchMode: { type: "start_immediately" },
    }),
  );
  const { event: asked } = await approval.item(
    approvalStream,
    "approval request",
    (item) => item.event?.type === "runtime-request.updated" && item.event.payload.status === "pending",
  );
  // A person answers after the card is there. Answered before that, the server never marks the card completed.
  await approval.item(
    approvalStream,
    "approval card",
    (item) => item.event?.type === "turn-item.updated" && item.event.payload.type === "approval_request",
  );
  await approval.call("orchestration.dispatchCommand",
    command("runtime-request.respond", { threadId, requestId: asked.payload.id, decision: "accept" }),
  );
  await approval.item(approvalStream, "finished run", isRun("completed"));
  await approval.item(
    approvalStream,
    "checkpoint of the second turn",
    (item) => item.event?.type === "checkpoint.captured" && item.event.payload.appRunOrdinal === 2,
  );
  await approval.interrupt(approvalStream);
  await approval.close();

  // What that changed, and the branches.
  writeFileSync(join(project, "farewell.txt"), "Goodbye\n");
  const diffs = await Connection.open("diffs.json", token);
  await diffs.call("orchestration.getTurnDiff", { threadId, fromTurnCount: 1, toTurnCount: 2 });
  await diffs.call("orchestration.getFullThreadDiff", { threadId, toTurnCount: 2 });
  await diffs.call("review.getDiffPreview", { cwd: project });
  await diffs.call("vcs.listRefs", { cwd: project });
  await diffs.close();

  // A session stopped by the user.
  const stopped = await Connection.open("interrupt.json", token);
  const waiting = await stopped.call(
    "orchestration.launchThread",
    launch(projectId, model, "Wait", PROMPTS.wait),
  );
  const stoppedStream = watchThread(stopped, waiting.threadId);
  await stopped.item(
    stoppedStream,
    "text from the agent",
    (item) =>
      (item.kind === "text-delta" && item.target !== "plan") ||
      (item.event?.type === "message.updated" && item.event.payload.role === "assistant"),
  );
  const runId = await stopped.wait("running run", (message) => {
    for (const item of message.values ?? []) {
      const runs = item.snapshot?.projection.runs ?? (item.event?.type.startsWith("run.") ? [item.event.payload] : []);
      const run = runs.find((candidate) => candidate.status === "running");
      if (run !== undefined) return run.id;
    }
    return undefined;
  });
  await stopped.call("orchestration.dispatchCommand", command("run.interrupt", { threadId: waiting.threadId, runId }));
  await stopped.item(stoppedStream, "interrupted run", isRun("interrupted"));
  await stopped.interrupt(stoppedStream);
  await stopped.close();

  // The ways a request can fail.
  const failures = await Connection.open("failures.json", token);
  await failures.exit(failures.request("orchestration.subscribeThread", { threadId: "thread:missing" }));
  await failures.exit(
    failures.request("orchestration.dispatchCommand",
      command("run.interrupt", { threadId: "thread:missing", runId: "run:missing" }),
    ),
  );
  failures.request("orchestration.noSuchMethod", {});
  await failures.wait("answer to an unknown method", (m) => m._tag === "Defect" || (m._tag === "Exit" && m.requestId === "3"));
  await failures.close();

  await list.interrupt(listStream);
  // The list again, now with sessions in it.
  const fullListStream = list.request("orchestration.subscribeShell", { requestCompletionMarker: true });
  await list.item(fullListStream, "end of the second snapshot", (item) => item.kind === "synchronized");
  await list.interrupt(fullListStream);
  await list.close();
}

// ---------------------------------------------------------------------------------------------------------------------
// Cleaning

function replacements() {
  const user = userInfo().username;
  return [
    ...[...secrets].map(([secret, name]) => [secret, name]),
    [here, "/recorder"],
    [home, "/home/user"],
    [root, "/sandbox"],
    [homedir(), "/home/user"],
    [origin, "http://127.0.0.1:3773"],
    [origin.replace("http", "ws"), "ws://127.0.0.1:3773"],
    [hostname(), "test-machine"],
    ...(user.length > 3 ? [[user, "user"]] : []),
  ];
}

function clean(value, pairs) {
  if (typeof value === "string") return pairs.reduce((text, [from, to]) => text.replaceAll(from, to), value);
  if (Array.isArray(value)) return value.map((entry) => clean(entry, pairs));
  if (value !== null && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, entry]) => [clean(key, pairs), clean(entry, pairs)]));
  }
  return value;
}

/** Finds what must never be in a public file, however it got there. */
function leaks(text) {
  const names = [homedir(), hostname(), userInfo().username, root, here, ...secrets.keys()];
  const patterns = [
    /\/(?:home|Users)\/(?!user\b)[^/"\\\s]+/g,
    /\b[\w.+-]+@(?!example\.com\b)[\w-]+\.[a-z]{2,}\b/gi,
    /\beyJ[\w-]{10,}/g,
    /\b(?!127\.0\.0\.1\b)(?:\d{1,3}\.){3}\d{1,3}\b/g,
  ];
  return [
    ...names.filter((name) => name.length > 3 && text.includes(name)),
    ...patterns.flatMap((pattern) => text.match(pattern) ?? []),
  ];
}

function write() {
  const pairs = replacements();
  const files = [...fixtures].map(([name, content]) => {
    const value = clean(content, pairs);
    // One frame per line: small enough to review, and a new recording shows which frames changed.
    const text = Array.isArray(value)
      ? `[\n${value.map((entry) => JSON.stringify(entry)).join(",\n")}\n]\n`
      : `${JSON.stringify(value, null, 2)}\n`;
    if (!isDeepStrictEqual(JSON.parse(text), value)) throw new Error(`${name} does not survive a round trip`);
    const found = leaks(text);
    if (found.length > 0) throw new Error(`${name} still holds private data: ${[...new Set(found)].join(", ")}`);
    return [name, text];
  });
  mkdirSync(out, { recursive: true });
  for (const [name, text] of files) {
    writeFileSync(join(out, name), text);
    console.log(`${join(out, name)}  ${(text.length / 1024).toFixed(0)} KB`);
  }
}

let server;
for (const signal of ["SIGINT", "SIGTERM"]) {
  process.once(signal, async () => {
    await server?.stop();
    rmSync(root, { recursive: true, force: true });
    process.exit(1);
  });
}
try {
  prepare();
  const port = await freePort();
  server = await startServer(port);
  await record(port);
  write();
} catch (error) {
  console.error(error);
  process.exitCode = 1;
} finally {
  await server?.stop();
  if (options.keep) console.log(`Kept ${root}`);
  else rmSync(root, { recursive: true, force: true });
}
process.exit();
