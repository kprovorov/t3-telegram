# Architecture proposal: Telegram iOS fork with native T3 Code sessions

Status: **accepted 2026-12-29**, for personal use first. Read from Telegram-iOS `4334a025` (app 13.5) and T3 Code `093a9553` (server 0.1.18),
2026-12-29. Nothing here has been built or run yet; statements about either project come from reading its source and docs.

## Summary

- The app keeps Telegram's code as is and adds one isolated group of Bazel modules, `submodules/AgentsClient/*`, that
  talks to T3 Code servers straight from the phone.
- Agent sessions are **not** stored in Telegram's database and are never modelled as fake Telegram peers. They live in
  their own store and are merged into the chat list as their own row type when it is drawn.
- No T3 Code server changes. Pairing, live updates, sending, approvals, diffs, branches and models all exist in its
  current API.
- Push is the one feature the stock setup cannot give us. It needs a small companion service of ours.

## What we found

### Licensing and branding

| Source | Terms | What it means for us |
|---|---|---|
| Telegram iOS | "Licensed under GNU GPL v. 2 or later" ([telegram.org/apps](https://telegram.org/apps)). The repo itself has no top-level LICENSE file | Everything we ship in the app is GPL and its source must be public for every build we distribute |
| T3 Code | MIT, source only | Code can be copied into the GPL app if the MIT notice is kept |
| T3 Code trademarks | Forks and derivatives need their own branding; "T3 Code" can't be the project name; must be clearly unofficial | No T3 logo, and a clear unofficial notice. "T3" in our own name needs their OK before anything public. A factual "works with T3 Code" is fine |
| [Telegram API terms](https://core.telegram.org/api/terms) | Own `api_id` (2.1); say the app uses the Telegram API (2.2); no "Telegram" in the title except after "Unofficial" (2.3); no official logo (2.4); keep sponsored messages in channels (3.3); no training AI on Telegram data (1.5); 10 days to fix a breach (4.2) | Needs a new name and icon, and Telegram content stays away from agents by default |

**Decision: the app is called "T3Gram"**, repo `kprovorov/t3gram`. Leaving out the word "Telegram" fits Telegram's naming
rule. "T3" is still T3 Tools' mark, so the app and the README must say clearly that it is unofficial and not affiliated
with Telegram or T3 Tools, and it uses its own icon. This is a personal, non-commercial project that isn't distributed.
Check the name with T3 Tools before any public release.

GPL apps on the App Store are a known legal grey area, so that also needs a decision before a public release. This is an
engineering reading, not legal advice.

### Telegram iOS

- Bazel monorepo driven by `build-system/Make/Make.py`. It pins Xcode 27.1 and Bazel 9.2.0 and needs macOS.
- The `tgcalls` submodule has a relative URL (`../tgcalls.git`), which in our fork points to a repo that does not exist.
  **A recursive clone of the fork fails until that URL is made absolute.** First fix to land.
- `.github/workflows/build.yml` runs on `macos-13` but asks for Xcode 27.1, so don't count on upstream's CI as it is.
- The chat list was rewritten (`ChatListV2Screen`) and is the default since 2026-11-25. All chat lists are created in
  one place, `SharedAccountContextImpl.makeChatListController`.
- V2 builds its rows in one place, `ChatListV2PageData`: Telegram's data → `[ChatListNodeEntry]` → list items. That is
  the seam for agent rows.
- The app already allows plain `http`/`ws` connections (`NSAllowsArbitraryLoads`), so LAN pairing works.
- Upstream lands as large commits, so every line we change in its files costs us at each sync.

### T3 Code protocol

- One WebSocket per server: `GET /ws?orchestrationProtocol=2`. Any other version is refused with HTTP 426.
- Messages are Effect RPC as JSON: `Request`, `Chunk`, `Ack`, `Exit`, `Interrupt`, `Ping`/`Pong`. Streams wait for
  acknowledgements, so a client that never sends `Ack` stalls.
- There is no published schema or non-TypeScript SDK. `packages/contracts` is the source of truth.
- The API is internal and moves fast. Fields are often added as optional, so our decoder must tolerate unknown fields
  and unknown item types.

| Feature | T3 Code API |
|---|---|
| Session list, live | `orchestration.subscribeShell` (title, status, branch, model, pending request; 0.1.18 always sends the last message as null) |
| Archived or deleted | `orchestration.getThreadTitles` (leaves out the deleted ones; the list removes both alike) |
| Open session, streaming | `orchestration.subscribeThread`, plus HTTP history pages |
| New session | `orchestration.launchThread` (project, model, workspace/branch) |
| Send, queue, steer, stop | `orchestration.dispatchCommand`: `message.dispatch`, `run.interrupt` |
| Approve, reject, answer | `dispatchCommand`: `runtime-request.respond` (`accept`, `acceptForSession`, `acceptAlways`, `decline`, `cancel`) |
| Diffs | `orchestration.getTurnDiff`, `getFullThreadDiff`, `review.getDiffPreview` |
| Models, providers | `subscribeServerConfig` |
| Branches | `vcs.listRefs` |

### T3 Code authentication

1. The user runs `t3 pair` on the server and scans the QR code, or pastes the link.
2. The app exchanges the one-time code at `POST /oauth/token` for an access token. The code can be narrowed to the
   scopes we ask for, never widened.
3. For each connection it gets a short-lived ticket from `POST /api/auth/websocket-ticket`, so the token never appears in
   a URL.

Tokens can be bound to a key on the phone (DPoP). Those sessions renew themselves, and a stolen token is useless without
the key. T3 Connect (the hosted tunnel) uses T3's own Clerk account system and relay, so it is a separate, later
integration that we'd have to agree with T3 Tools.

## Proposed design

```
┌───────────────────────────── iOS app ─────────────────────────────┐
│  Chat list (v2) ── merges two sources only when drawing rows      │
│     ▲                                   ▲                         │
│  TelegramCore + Postbox           AgentsClient modules            │
│  (unchanged)                      own store, own Keychain items   │
└─────│───────────────────────────────────│─────────────────────────┘
      │ MTProto                           │ HTTPS + WebSocket, one per server
      ▼                                   ▼
 Telegram servers                  T3 Code server(s) ◄── push companion ──► APNs
```

### Modules

| Module | Job | Depends on Telegram code |
|---|---|---|
| `AgentsProtocol` | Wire types, RPC framing, tolerant decoding | No |
| `AgentsConnection` | Pairing, DPoP, tickets, one reconnecting connection per server | No |
| `AgentsStore` | Local cache of sessions and messages, drafts, resume cursors | No |
| `AgentsUI` | Session screen, composer, approvals, diffs, pickers, server settings | Display, theme, list components |
| `AgentsChatList` | Agent rows and the merge rule | Chat list entries |

The first three are plain Swift packages with a second manifest, so they build and test in seconds without Telegram.
Most agent work can happen there.

### Main decisions

1. **Swift client written by hand, checked against recordings.** Only the ~15 methods above get typed. A script in this
   repo records real traffic from a pinned T3 Code version and tests replay it, so a server update that breaks us fails
   a test. Rejected: running T3's TypeScript client in JavaScriptCore. It would reuse the most code, but adds a second
   runtime and a bridge on the streaming path.
2. **Agent rows are a new `ChatListNodeEntry` case**, sorted by last activity among the loaded Telegram rows. Pins,
   folders, search and unread counts are separate small steps. Rejected: fake Telegram peers. They would write prompts
   into Telegram's database and risk leaking into sync, which breaks the main privacy rule.
3. **A separate session screen**, not Telegram's `ChatController`, which assumes Telegram peers and messages throughout.
   We reuse its look: theme, bubbles, text input, streaming text reveal.
4. **Reuse T3's native Swift diff view.** `T3ReviewDiffView.swift` (about 3,000 lines, MIT) is already UIKit; we'd strip
   its React Native wrapper and keep the notice.
5. **Servers belong to the app, not to a Telegram account.** Logging out of Telegram doesn't drop them.
6. **Privacy is enforced by the build.** The first three modules can't depend on `TelegramCore`, `Postbox` or
   `MtProtoKit`; `build-system/Make/AgentsImportCheck.py` fails otherwise. No "send this chat to an agent" feature in v1.

### Push notifications

The app stops running soon after it goes to the background, so something else has to send the push. T3's hosted relay
signs pushes with T3's Apple key, and Apple only accepts a key from the same developer team as the app. It can't reach
our app.

| Option | Server changes | Verdict |
|---|---|---|
| **A. Companion service** next to each T3 server, paired as a read-only client, watching the session list | None | **Recommended** |
| B. Self-host T3's relay (Cloudflare, Clerk, Postgres) and point servers at it | Config only | Heavy, and that server leaves the official T3 Connect |
| C. Add direct push to T3 Code | Yes | Best long term, only if upstream wants it |

**Decision: A, with the Apple key held by the companion**, since there is one user. The push says only "Task finished" or "Approval needed", plus opaque ids. The app fetches the details from the
server itself, so no code or prompt text passes through Apple. Public distribution would need a small shared sender, so
the key isn't handed to users.

Telegram's own pushes need our Apple push credentials registered with our `api_id`.

### Staying in sync with upstream

- Our PRs go to `kprovorov/t3gram`, base `master`, never to TelegramMessenger. `gh` picks the parent repo by default
  in a fork: run `gh repo set-default kprovorov/t3gram` once per clone.
- Name the Telegram remote `telegram`, not `upstream`: T3 Code and `gh` treat `upstream` as the repo to open PRs on.
- `master` mirrors upstream plus our commits. Merge upstream on each release, never rebase published history.
- Edits to upstream files are limited to a short list of marked hook points. Everything else is new files.

## Delivery plan

| # | Slice | Needs | Who |
|---|---|---|---|
| 1 | Fix the `tgcalls` URL, document the build, build the unmodified app for the simulator | – | agent on the Mac |
| 2 | Get `api_id`, Apple team, bundle id, push key | – | human |
| 3 | App identity: name, own icon, "unofficial" notice, licence notices, source link | 1 | agent |
| 4 | CI: package tests on every PR, app build on macOS | 1 | agent |
| 5 | `AgentsProtocol` + traffic recorder | – | agent |
| 6 | `AgentsConnection`: pairing, reconnect, several servers | 5 | agent |
| 7 | `AgentsStore` | 5 | agent |
| 8 | Server settings screen and QR pairing | 1, 6 | agent |
| 9 | Agent rows in the chat list | 1, 7 | agent |
| 10 | Session screen: history, streaming, progress, send, stop | 1, 6, 7 | agent |
| 11 | Approvals and questions | 10 | agent |
| 12 | New session: project, model, branch | 8, 10 | agent |
| 13 | Diff review | 10 | agent |
| 14 | Push companion and in-app handling | 2, 6, 9 | agent, then a test on a real phone |

Slices 1, 5 and 2 can start right away. The first usable version is 1–10.

## Risks

- **Protocol churn.** T3 Code's API isn't a public contract. Covered by the recordings, tolerant decoding and the version
  check.
- **Building.** Only a Mac can build the app. The linked MacBook had about 35 GB free when checked; whether that is
  enough for a full Bazel cache is unknown until slice 1.
- **Remote simulators.** Expo's hosted simulators are the preferred way to test, but this is a Bazel app, not an Expo
  one. Slice 1 must prove that a simulator build can be installed there.
- **Upstream merges** in the chat list, which is under active change.
