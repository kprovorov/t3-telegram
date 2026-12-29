#!/usr/bin/env node
// A scripted coding agent for `record.mjs`. It speaks the Agent Client Protocol (JSON-RPC, one message per line) on
// stdio and answers from a fixed script, so a recording needs no account, costs nothing and holds nobody's prompts.

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as sleep } from "node:timers/promises";

import { PROMPTS } from "./prompts.mjs";

const sessions = new Map();
const pending = new Map();
let nextId = 1;

const send = (message) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
const update = (sessionId, body) => send({ method: "session/update", params: { sessionId, update: body } });
const request = (method, params) =>
  new Promise((resolve) => {
    const id = `agent-${nextId++}`;
    pending.set(id, resolve);
    send({ id, method, params });
  });

async function say(sessionId, messageId, chunks) {
  for (const text of chunks) {
    update(sessionId, { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } });
    await sleep(120);
  }
}

async function streamReply(sessionId) {
  update(sessionId, { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "Reading the greeting." } });
  await sleep(60);
  update(sessionId, {
    sessionUpdate: "plan",
    entries: [
      { content: "Read the greeting", priority: "high", status: "completed" },
      { content: "Explain it", priority: "medium", status: "in_progress" },
    ],
  });
  const toolCallId = "tool-read-1";
  update(sessionId, {
    sessionUpdate: "tool_call",
    toolCallId,
    title: "cat greeting.txt",
    kind: "execute",
    status: "in_progress",
    rawInput: { command: "cat greeting.txt" },
  });
  await sleep(60);
  update(sessionId, {
    sessionUpdate: "tool_call_update",
    toolCallId,
    status: "completed",
    content: [{ type: "content", content: { type: "text", text: "Hello\n" } }],
    rawOutput: { exitCode: 0, stdout: "Hello\n" },
  });
  // The server passes a reply on one finished paragraph at a time, so this one has several.
  await say(sessionId, "reply-1", [
    "The greeting ",
    "says **Hello**.\n\n",
    "Non-ASCII text: naïve ",
    "café 👋🏽 — fine.\n\n",
    "```sh\ncat greeting.txt\n```\n\n",
    "That is ",
    "all.",
  ]);
  return "end_turn";
}

async function editWithApproval(sessionId) {
  const { cwd } = sessions.get(sessionId);
  const path = join(cwd, "greeting.txt");
  const oldText = existsSync(path) ? readFileSync(path, "utf8") : "";
  const newText = "Hello, world\nHow are you?\n";
  const toolCall = {
    toolCallId: "tool-edit-1",
    title: "Edit greeting.txt",
    kind: "edit",
    locations: [{ path }],
    content: [{ type: "diff", path, oldText, newText }],
  };
  await say(sessionId, "edit-1", ["I will change the greeting."]);
  update(sessionId, { sessionUpdate: "tool_call", status: "pending", ...toolCall });
  const answer = await request("session/request_permission", {
    sessionId,
    toolCall: { status: "pending", ...toolCall },
    options: [
      { optionId: "once", name: "Allow once", kind: "allow_once" },
      { optionId: "always", name: "Always allow", kind: "allow_always" },
      { optionId: "no", name: "Reject", kind: "reject_once" },
    ],
  });
  const chosen = answer?.outcome?.outcome === "selected" ? answer.outcome.optionId : undefined;
  if (chosen !== "once" && chosen !== "always") {
    update(sessionId, { sessionUpdate: "tool_call_update", toolCallId: toolCall.toolCallId, status: "failed" });
    await say(sessionId, "edit-2", ["Left the file alone."]);
    return "end_turn";
  }
  writeFileSync(path, newText);
  update(sessionId, {
    sessionUpdate: "tool_call_update",
    toolCallId: toolCall.toolCallId,
    status: "completed",
    content: toolCall.content,
  });
  await say(sessionId, "edit-2", ["Changed ", "the greeting."]);
  return "end_turn";
}

async function waitForStop(sessionId) {
  await say(sessionId, "wait-1", ["Working until you stop me."]);
  await new Promise((resolve) => (sessions.get(sessionId).stop = resolve));
  return "cancelled";
}

async function prompt({ sessionId, prompt: parts }) {
  const text = parts.map((part) => part.text ?? "").join("\n");
  if (text.includes(PROMPTS.approval)) return editWithApproval(sessionId);
  if (text.includes(PROMPTS.wait)) return waitForStop(sessionId);
  return streamReply(sessionId);
}

const handlers = {
  initialize: () => ({
    protocolVersion: 1,
    agentCapabilities: { loadSession: false },
    agentInfo: { name: "scripted-agent", version: "1.0.0" },
    authMethods: [],
  }),
  "session/new": ({ cwd }) => {
    const sessionId = `scripted-session-${sessions.size + 1}`;
    sessions.set(sessionId, { cwd });
    return {
      sessionId,
      models: {
        currentModelId: "scripted-1",
        availableModels: [
          { modelId: "scripted-1", name: "Scripted 1" },
          { modelId: "scripted-2", name: "Scripted 2" },
        ],
      },
    };
  },
  "session/set_model": () => ({}),
  "session/prompt": async (params) => ({ stopReason: await prompt(params) }),
};

const lines = createInterface({ input: process.stdin });
lines.on("line", async (line) => {
  if (line.trim() === "") return;
  const message = JSON.parse(line);
  if (message.method === undefined) {
    pending.get(message.id)?.(message.result);
    pending.delete(message.id);
    return;
  }
  if (message.method === "session/cancel") sessions.get(message.params.sessionId)?.stop?.();
  if (message.id === undefined) return;
  const handler = handlers[message.method];
  if (handler === undefined) {
    send({ id: message.id, error: { code: -32601, message: `Method not found: ${message.method}` } });
    return;
  }
  try {
    send({ id: message.id, result: await handler(message.params ?? {}) });
  } catch (error) {
    send({ id: message.id, error: { code: -32603, message: String(error) } });
  }
});
// The server going away must not leave the agent behind.
lines.on("close", () => process.exit(0));
