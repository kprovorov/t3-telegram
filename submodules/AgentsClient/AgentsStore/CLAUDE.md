# AgentsStore

Keeps agent sessions on the phone, so that lists and sessions open at once and stay readable offline: what each paired
T3 Code server sent, the cursors to go on from, drafts and read state. No networking and no UI. Foundation and
`AgentsProtocol` only; it must never depend on `TelegramCore`, `Postbox` or `MtProtoKit`
(`build-system/Make/AgentsImportCheck.py`). Overall design:
[`docs/agents-client/architecture.md`](../../../docs/agents-client/architecture.md).

- Test: `swift test` in this folder (macOS or Linux), or the Bazel target `AgentsStoreTests`. The tests replay
  `AgentsProtocol`'s recordings.

## How to use it

One `AgentsStore` (an actor) for the whole app. For each subscription: ask for `cursor(of:)`, subscribe with it, hand every
item to `apply` in order, several at once if several came. `needsNewSubscription` means end this one and start again from
`cursor(of:)`, which is then nil. `sessionDeleted` means end it for good. `unknownServer` means the server was removed: end
its subscriptions. Call `save()` when the app goes to the background. `removeServer` returns the server, so that the caller
can delete its Keychain item.

`needsExistenceCheck(check)` means that sessions left the list and the server has to say which of them still exist. Send
`check.request` and give the answer to `apply(_:to:)`. Without an answer (offline, an error, anything unreadable) do
nothing: nothing changes, and the store asks again when the list has caught up the next time. Asking for the list's
`cursor(of:)` voids open questions, since the server that answers after a reconnect may have been restored from a backup.

A row with `isGoneFromServer` is there only for its unsent draft. Emptying the draft or `removeSession` ends it.

Queries are `AsyncStream`s that start with the current value. A slow reader gets the newest value, not all of them.

## Rules

- **State and cursor are one file, replaced as a whole.** Never save them apart. After a crash the app is behind, and the
  server sends the rest again.
- **Never delete on a guess.** A row that is missing or `thread.removed` leaves the list, and its content, draft and read
  state stay. Only these delete: `deletedAt` in the session's own stream, an `ExistenceCheck` whose answer lacks a session
  that this event log knew (`SessionList.Place`), `removeSession`, and removing the server.
- **No deletion on the server takes a draft along.** Only the user throws one away.
- **Raise `StoreFiles.cacheVersion` when a stored type changes**, also one of `AgentsProtocol`. A resumed stream sends only
  changes, so old files would keep lacking a new field. `server.json` and `local.json` have no version, since drafts exist
  nowhere else: only add optional fields there.
- **A file that cannot be read now is not an empty one.** Before the first unlock after a restart, opening the store throws.
- What cannot be decoded or has no row to go to is skipped, and the cursor moves on: asking again would bring the same.
  Only text that does not follow on makes the store ask for a snapshot.
- Dates that are compared come from the server, never from the phone's clock.
- No SQLite: the app links its own SQLCipher under the same symbol names, and one session is always read as a whole.

## What the server does that matters here (0.1.18)

- `thread.removed` is sent for archived and for deleted sessions, and nothing in it tells which. Sessions that are open get
  `deletedAt` in their own stream, but only while the server can replay from our cursor. Later it refuses to open the session
  with an error that says only "Failed to load", as for any other failure.
- `getThreadTitles` leaves out deleted sessions, and also those it never knew. After a restore from a backup that is every
  session newer than the backup. Such a server sends a snapshot of another event log, so what is missing from one is kept
  even if there is no title either.
- Every start of the server opens a new event log. `synchronized` names it, also when no snapshot came before. The server
  accepts an old log's name only up to where that log ended, so the new name is saved at once.
- The snapshot of a session does not say which event log its sequence counts in; the `synchronized` after it does. Until then
  there is no cursor. A `synchronized` without an id means the one we sent.
- A server restored from a backup counts from a lower number in a new log. A snapshot therefore always replaces what is there.
- `project.updated` may come without the `repositoryIdentity` that was resolved before. It is kept while the folder is the same.

## Known gaps

- A session deleted while the phone missed so much that the server answers with a snapshot of a new event log (a restart, then
  more than 1000 events, or a day) stays on the phone: it could just as well be a restored server. Nothing shows it, but for
  an unsent draft.
- A draft shows only in the session's row, which is in `list.json`. If that file is damaged or outdated after the session was
  deleted, or the draft is set only then, `draft(for:)` has it but no row does. Save drafts while the user types.
- Only sessions with a row in `list.json` are asked for. After a new `cacheVersion`, files of sessions that are no longer
  listed stay until the server is removed.
- The list names one pending request per session, so `pendingRequests()` does too. All of them are in
  `SessionContent.runtimeRequests`.
- "Mark unread" in another client does not show for a run that was read on this phone.
- T3's own client also hides the result of a steered run that a later attempt replaced. That needs run attempts, which
  `AgentsProtocol` does not type, so such rows show until the next snapshot.
- A message queued when the snapshot was made is not among its rows. It appears when the server sends it again.
- iOS data protection and the exclusion from backups are set in `StoreFiles` behind `#if`, and no test covers them.
