# AgentsConnection

Pairing with T3 Code servers, their tokens, and one connection to each that reconnects by itself. No UI. Foundation,
CryptoKit and Security only; it must never depend on `TelegramCore`, `Postbox` or `MtProtoKit`. The wire types are in
[`AgentsProtocol`](../AgentsProtocol/CLAUDE.md), the overall design in
[`docs/agents-client/architecture.md`](../../../docs/agents-client/architecture.md).

- Test: `swift test` in this folder (macOS or Linux), or the Bazel target `AgentsConnectionTests`.
- Check against a real server, after a change to pairing, sign-in or the socket and for a new server version:
  `node Check/check.mjs --t3 <path of the t3 binary, version 0.1.18>`. It starts a throwaway server and never touches
  `~/.t3`. It keeps what it receives in the real `AgentsStore`, which the library itself must not know, and also covers
  sessions that another client archives or deletes, and a server restored from a backup. To watch a server of your own, run
  `swift run agents-check` and paste the link of `t3 pair` (`--allow-unencrypted` for plain http to another machine).
- The Linux build takes its crypto from `swift-crypto`, which `Package.resolved` pins. The app does not contain it: Bazel
  builds against CryptoKit.
- On Linux, `URLSession` has no WebSocket, so the check brings its own there. Only a run on a Mac or a device covers the
  WebSocket half of `URLSessionTransport`, and `KeychainCredentialStore`.

## Using it

1. `PairingLink(text)` reads what the user scanned or pasted; `pair(as:credentials:)` spends its code and gives the
   `PairedServer` to remember. The credentials go to the `CredentialStore` and nowhere else. If
   `link.address.isExposedToNetwork`, warn first, and pass `allowingUnencryptedConnection: true` only once the user agreed.
2. Make one `ServerConnection` per server and keep it. Call `resume()` when the app comes to the front, when the network
   changed and after pairing again; call `suspend()` when it goes to the background and before removing a server. A server
   that was paired again at another address needs a new `ServerConnection`.
3. Show `states`. Nothing outside may retry or reconnect.
4. `subscribe { … }` lasts across reconnects. Build the request inside the closure, from the saved cursor. Save each item
   together with its cursor before asking for the next.

## Rules

- **A call is never sent again by itself.** `CallError.notConnected` means that it was not sent, `connectionLost` that
  nobody knows. Only the user, or code that checked what happened, may repeat a command.
- **No token, ticket, pairing code or content in a log or an error.** They are `Secret`s, requests print as their method
  and path, and the errors of `URLSession` (which name the URL, and so the ticket) do not leave `URLSessionTransport`.
- **Plain http to another machine only with the user's permission.** T3 Code supports it, for a private network or a VPN.
  It exposes more than the pairing code, which others could use first: the content of the sessions and the commands can
  be read and changed on the way for as long as the server is used. `ProofKey` protects only the token, not what is sent
  with it. `pair` sends nothing without the permission; this device itself (`localhost`, `127.0.0.0/8`, `::1`) needs none.
- **No redirect is ever followed.** It could take a code, token or ticket from https to http or to another host. The 3xx
  counts as a refusal.
- **Only the server's own word ends a pairing.** `needsPairing` follows a refusal of the credentials, or that there are
  none that could ever be read. A locked Keychain, a wrong clock, another server at the address or no answer are all `offline`, and are retried.
- `FakeServer` in the tests checks proofs, codes, tokens and tickets by itself, not with the code under test. Time stands
  still in the tests until they move `TestClock`.

## What the server does that its types do not say (0.1.18)

- An access token lasts an hour, the session behind it 30 days from the last renewal. A renewal takes the old token, even
  long expired, and a proof of the same key, without a scope. The old token can still be renewed afterwards, so nothing
  is lost if the new one is not saved.
- An open socket outlives its token. Renewing when connecting is enough.
- A proof must name the scheme, host and port that the server sees in the request. Behind a proxy that ends TLS (Tailscale
  Serve, tunnels) it takes `https` from `X-Forwarded-Proto`. A proxy that changes `Host` breaks sign-in.
- After a restart of the server, a resumed `subscribeShell` says in `synchronized` which `eventLogId` its sequences now
  count in. Put it into the saved cursor, or the resume after the next change gets a whole snapshot.
- A proof is good once, and for 5 minutes around the server's clock.
- `/api/auth/websocket-ticket/rpc` gives a ticket bound to the key; the plain path does so for bearer sessions.
- The protocol version is checked before the ticket, so an incompatible server answers 426 whoever asks.
- A server that stops ends its streams with an `Interrupt` first and closes the socket after. An interrupt that we did not
  ask for therefore ends the connection, which then comes back with all streams.
- It sends up to 8 chunks of a session, the session list or the configuration ahead. Each `Ack` makes room for one, so
  every chunk needs its own, also in a burst.
- The server counts a `subscribeThread` stream as somebody looking at the session. `Subscription` interrupts the ones
  nobody reads any more.
- With `frameParts` in the URL it splits frames of more than 48 KB into parts, which start with U+001E, but for the last.
  Each part counts as a sign of life. Without them a snapshot on a slow network looks like a dead socket, for ever.
- An idle server sends a `Pong` every 20 seconds, unasked.
