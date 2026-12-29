// A T3 Code server to throw away: on a free port, with a temporary home and data folder, a sample project, and a scripted
// agent instead of a real one (`fake-agent.mjs`). Any T3 Code already running on this machine is left alone: the server gets
// none of this shell's environment but what `childEnvironment` lists, and only the processes started here are stopped.

import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const PINNED_VERSION = "0.1.18";
export const PROVIDER = "scriptedAgent";
export const STEP_TIMEOUT_MS = 30_000;

const here = dirname(fileURLToPath(import.meta.url));

const which = (name) => realpathSync(execFileSync("which", [name], { encoding: "utf8" }).trim());

export const freePort = () =>
  new Promise((done, reject) => {
    const probe = createServer();
    probe.once("error", reject);
    probe.listen(0, "127.0.0.1", () => {
      const { port } = probe.address();
      probe.close(() => done(port));
    });
  });

/** `path` is a T3 Code executable. Call `prepare` first and `remove` at the end. */
export function throwawayServer(path) {
  const t3 = realpathSync(path);
  const root = realpathSync(mkdtempSync(join(tmpdir(), "t3-throwaway-")));
  const home = join(root, "home");
  const bin = join(root, "bin");
  const base = join(root, "t3");
  const project = join(root, "sample-project");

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
    if (version !== PINNED_VERSION) throw new Error(`this needs T3 Code ${PINNED_VERSION}, but ${path} is ${version}.`);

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

  const remove = () => rmSync(root, { recursive: true, force: true });
  return { root, home, base, project, runT3, prepare, startServer, remove };
}
