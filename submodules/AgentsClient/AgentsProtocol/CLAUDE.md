# AgentsProtocol

T3 Code's wire protocol in Swift: the RPC envelope and the types v1 of the agent sessions uses. No networking and no UI.
Foundation only; it must never depend on `TelegramCore`, `Postbox` or `MtProtoKit`. Overall design:
[`docs/agents-client/architecture.md`](../../../docs/agents-client/architecture.md).

- Test: `swift test` in this folder (macOS or Linux), or the Bazel target `AgentsProtocolTests`.
- The source of truth is `packages/contracts/src` of github.com/pingdotgg/t3code at the pinned version (MIT, notice in
  `LICENSE-T3Code`).

## Recordings

`Tests/Fixtures/` is real traffic of T3 Code 0.1.18, one frame per line. Record it again with

    node Recorder/record.mjs --t3 <path of the t3 binary, version 0.1.18>

It takes about half a minute. The script starts its own server with a temporary home and port and a scripted agent
(`fake-agent.mjs`, no model and no account), and never touches `~/.t3`. This repo is public: the script replaces tokens,
paths and names, and fails if any are left. Ids stay; they belong to the throwaway server. Read the diff before you
commit it anyway. What is replaced where is in `Recorder/sanitize.mjs`; its tests run with `node --test Recorder/`.

To move to a new server version, change `PINNED_VERSION` in `Recorder/server.mjs`, record, and see which tests fail. Tests
must not depend on how frames happen to be grouped or timed: record twice. `AgentsConnection/Check/check.mjs` uses the same
throwaway server.

## Decoding rules

One odd row must never cost the user a whole list or session.

- Unknown fields are ignored. An `Open<…>` holds a value of an enum that the server may extend.
- An unknown item or event becomes `unknown`, and so does a known one that does not fit its type. Stream items keep their
  `sequence`, so that a client can always resume after them.
- A `@Readable` list leaves out the elements it cannot decode. Tests compare its count with the recording's, or a mistake
  in a type would pass unseen.
- Never throw while building an enum case on the right side of `??`, as in `try a ?? .unknown(kind: k, sequence: f())`:
  Swift 6.4.4 loses the error and goes on with garbage or crashes, at `-O` too. Compute the argument first.
- Tokens and codes are `Secret`s, which print as `<secret>`.
- Decoding a snapshot of 4 MB takes a noticeable fraction of a second. Do it off the main thread.

## What the server does that its types do not say (0.1.18)

- A frame is one message or an array of them. A stream stops until an `Ack` once enough chunks are open: 8 for the session
  list, a session and the configuration, 1 for others. Every `Chunk` needs its own `Ack` (or fewer with `ackWindow=` in the
  URL, which we do not ask for).
- A stream we interrupt ends with an `Exit` failure whose cause is `Interrupt`. An unknown method is an `Exit` with a
  `Die`, not a `Defect`.
- `latestVisibleMessage` in the session list is always null, so a row has no last-message text.
- `subscribeShell` sends a second `snapshot` with no threads: it only adds repository identities to the projects. Taken
  for a new list, it would empty the screen (`ShellStreamItem.repositoryIdentities`).
- `thread.removed` is sent for archived and for deleted sessions alike, and again for each later change of an archived one.
  `getThreadTitles` tells them apart: it has the archived ones and leaves out the deleted, but also those it never knew.
- `synchronized` of the session list has `throughSequence` after a replay: how far that went, also over changes that are not
  for the list. It is missing after a snapshot, if there was nothing to replay, and always in a session's stream.
- The snapshot of a session does not name its event log. The `synchronized` after it does.
- In `thread.patched`, a missing key means "unchanged" and null means "cleared".
- Replies stream by paragraph. A text delta's `offset` counts UTF-16 units.
- A command's output is left out of the stream (`outputOmitted`); reading it takes `getTurnItem`, not typed yet.
- A message sent with `start_immediately` to a busy agent is queued.
- An approval answered before its card was stored leaves the card `waiting` for ever. The runtime request's status is
  the truth.
- Long sessions can be opened in bounded pages (`acceptBoundedSnapshot`, `historyCursor`). Not typed yet.
