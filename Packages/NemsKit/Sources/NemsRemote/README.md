# NemsRemote: the phone ⇄ Mac contract

Everything the iPhone and iPad app (spec, Phase 7) needs to talk to a Mac running Nems.
The same code runs on both ends, so the two can't drift apart.

## Adding it to the iOS project

1. In Xcode: **File › Add Package Dependencies… › Add Local…** and pick `Packages/NemsKit`
   of this repository. Later, when the repositories are separate, point to the open-source
   repository by URL instead.
2. Link the products **NemsRemote** and **NemsProtocol**, plus **NemsAgents** for agent
   names and identification. Don't link NemsServer or NemsPowerHelper: they're Mac-only.
3. In the iOS target's Info.plist, add:
   - `NSLocalNetworkUsageDescription`: why the app looks for the Mac on the network.
   - `NSBonjourServices`: `["_nems._tcp"]`.
   - The URL scheme `nems`, so scanning the QR code with the Camera app opens Nems.

## Connecting

The Mac listens on the local network once **Settings › iPhone & iPad › Allow iPhone and
iPad on this network** is on. It advertises itself over Bonjour as `_nems._tcp`, with a TXT
record of `id` (the Mac's id), `address` and `port`. Anyone can advertise those: they only
help find the Mac, and never replace its pinned key. It listens on port 47820, unless it
had paired devices on another port already (it keeps that one) or 47820 is busy.

This is free, needs no account, and never touches the relay. Away from that network, with
Nems Pro and **Allow from anywhere** on, phones go through the relay (nems-relay). Each
side has one gate, and not knowing the plan counts as no:

- The Mac (`RelayHostLink.update`) registers, connects, pushes and unpairs only once the
  app sent the account and the website said the plan covers this Mac. A build without a
  website has no plans and uses its relay as configured.
- The phone (`RelayDevice.isAllowed`) does so only while signed in with an active plan.
  Signing out clears its push tokens first.
- A phone paired locally gets access from anywhere without pairing again: once both sides
  have Pro, it asks the Mac for a relay code (`relayAccess`) over the local connection.

Through the relay the byte stream is the same:

- The Mac registers once (`RelayAPI.registerHost`) and keeps a WebSocket open
  (`RelaySocket`, `NemsServer/RelayHostLink.swift`). Its QR code then also carries the
  relay URL, its relay host id and a one-time relay code (`PairingInvitation.relay*`).
- The phone claims that code (`RelayAPI.claim`), which registers it on the relay and lets
  the two route to each other. It grants routing only: the handshake and the QR code's
  secret still decide whether the phone may pair.
- To connect, the phone opens a tunnel to the Mac (`TUNNEL_OPEN`, then `TUNNEL_DATA` both
  ways, `TUNNEL_CLOSE`); on the Mac each tunnel is a `RelayRemoteTransport` handed to
  `RemoteHost.accept`, like a TCP connection.
- The relay's envelope (`Relay/RelayWire.swift`) is Protocol Buffers, written by hand to
  match `nems-relay/proto/envelope.proto`; `RelayWireTests` checks it against bytes from the
  Go relay.

```swift
import Network
import NemsRemote

// Once, on first launch: the device's identity. Keep `rawRepresentation` in the Keychain.
let identity = RemoteIdentity()
let me = RemoteClientInfo(deviceID: deviceID, name: UIDevice.current.name, kind: "iPhone", appVersion: "1.0")

// Pairing: from the scanned QR code.
guard let invitation = PairingInvitation(url: scannedURL), !invitation.isExpired else { return }
// Show invitation.confirmationCode: the Mac shows the same six digits.
var core = RemoteClientCore(identity: identity, client: me, mac: .pairing(invitation))
// After pairing, save invitation.macID and invitation.macPublicKey, and connect with:
// RemoteClientCore(identity: identity, client: me, mac: .paired(id: macID, publicKey: macKey))

// Any byte stream: browse with NWBrowser(for: .bonjour(type: "_nems._tcp", domain: nil)),
// or try invitation.endpoints.
let connection = NWConnection(to: endpoint, using: .tcp)
connection.start(queue: .main)
connection.send(content: core.start(), completion: .idempotent)
// For every chunk received:
let result = try core.receive(chunk)
connection.send(content: result.outgoing, completion: .idempotent)
for packet in result.packets {
    switch packet {
    case .terminal(let paneID, let bytes): terminals[paneID]?.feed(bytes)
    case .message: handle(try packet.decodeEvent())
    }
}
```

Always send `result.outgoing`, even after the handshake: the core also writes the
`received` acknowledgements there. With a Mac that offers `terminalFlow`, the phone says
every 32 KB how much terminal output reached it, and the Mac keeps at most 192 KB ahead.
A phone that falls behind gets the pane's screen again, starting with a reset, instead of
the backlog. Large output arrives compressed (LZFSE) for phones whose `RemoteClientInfo`
lists `compressedTerminal`, which it does by default; `RemotePacket(decoding:)` unpacks it,
so it still reads as `.terminal`.

`RemoteClientCore` handles the handshake, then sends `pair` or `hello` by itself. Wait for
`RemoteEvent.welcome` before you send anything else. If the Mac answers with
`RemoteEvent.unpaired`, the device was removed on the Mac: forget the Mac and show the
pairing screen again.

## What to ask

Send requests with `try core.send(.subscribeOverview)`. Each request gets exactly one
`RemoteEvent.response(requestID:, …)` back.

| Screen in the design | Request | Answer |
| --- | --- | --- |
| Workspaces, Agents tab, "Needs you" card | `subscribeOverview` | `.overview`, then `RemoteEvent.overview` whenever something changes. Use `overview.agents` for the Agents tab. |
| Pane list (with the small layout map) | in the overview | `RemoteTab.panes`, in Mac reading order; `RemotePane.frame` is the map; `terminal.lastLine` is the line under the title |
| Pane › Terminal | `openTerminal(paneID:, fit: nil)` | `.terminalOpened(size:)`, then the output as `.terminal` packets: recent output first, then live |
| Typing, extra key row | `try core.seal(.terminal(paneID:, bytes:))` | the output shows what was typed |
| Quick replies, dictation | `typeText(paneID:, text:, submit: true)` | `.ok` |
| "Fit to this screen" | `fitTerminal(paneID:, size:)` (nil turns it off) | `.ok`, and `RemoteEvent.terminalResized` |
| Pane › Code | `changes(paneID:)`, `diff(paneID:, path:)` | `.changes`, `.diff` (hunks with line numbers; lay them out unified or split) |
| Browse files, View full file | `listFiles(paneID:, path:)`, `readFile(paneID:, path:)` | `.files`, `.file` (limited to the pane's repository or folder) |
| Tab › Note | `note(tabID:)`, `noteAsset(tabID:, path:)` for each image | `.note` (Markdown), `.asset` (image data) |
| Search | `searchHistory(HistoryQuery(text:))` | `.historyResults` |
| New tab, split, close | `newTab`, `splitPane`, `closeTab`, `closePane` | `.tabOpened`, `.paneOpened`, `.ok` |
| Keep-awake pill | `setKeepAwake(.untilAgentsFinish)` | `.ok`; the overview's `mac.keepAwake` follows |
| Readable / Raw | `feed(paneID:)` | `.unavailable` for now (see below) |

These answers can come back instead:

- `.denied`: the device is set to read-only on the Mac. Check `overview.mac.access` and
  hide typing in that case. `RemoteEvent.accessChanged` reports changes.
- `.unavailable`: the request needs the Nems app on the Mac, and it's closed.
  `overview.mac.isAppRunning` tells you in advance. Terminals keep working either way.

The terminal shows at the Mac's size by default (`RemoteTerminalInfo.columns`/`rows`;
"Mac size 132 × 40"). Render at that size, with pinch to zoom and pan. Only
`fitTerminal` changes the size, and it returns to the Mac's size when the phone closes the
pane, turns fitting off, or the Mac resizes the pane.

## Security

- **Pairing:** the QR code (`nems://pair?d=…`) holds the Mac's public key and a one-time
  secret that expires after 5 minutes. The phone proves it saw the code by signing this
  connection's handshake with that secret (`PairingProof`).
- **Every connection:** a fresh X25519 key exchange that mixes the phones' and the Mac's
  one-time and long-term keys. Only the real Mac and the real device can derive the keys,
  and each connection gets new ones.
- **Strangers:** until a device is admitted a record is at most 64 KB, and unauthenticated
  connections have their own slots, so they can't push out paired devices.
- **Every record after that:** ChaCha20-Poly1305 with a counter per direction, so a
  tampered, replayed or reordered record is rejected.
- **On the Mac:** each device is set to full access or read-only, and every connection and
  remote command is logged in Settings › iPhone & iPad.
- **To add in the app:** Face ID before the first keystroke in a session and before
  approvals (spec 7.3).

## Not there yet

- **Moving between local and relay** while connected: a connection stays on the path it
  started on until it drops.
- **Push notifications:** devices can send their APNs token (`registerPushToken`), and the
  Mac keeps it with the device. Sending pushes needs the relay.
- **The readable feed:** `RemoteFeedItem` describes it (messages, tool calls, edits,
  approvals with `RemoteChoice` keys). The Mac answers `feed` with `.unavailable` until it
  reads agent transcripts. Until then, use Raw, with quick replies through `typeText`.
- **Approvals** from the phone: arrive with the feed.

## Versions

`nemsRemoteProtocolVersion` goes in every handshake. The Mac refuses a phone with a newer
version than its own; the phone should ask the user to update Nems on the Mac. Bump the
version whenever a message changes incompatibly.

## Testing without the iOS app

`Tests/NemsKitTests/RemoteProtocolTests.swift` runs both ends in memory.
`RemoteHostTests.swift` runs a real server with a fake app and a fake phone over TCP. Both
are good examples of the client code.

## Different versions on the phone and the Mac

People update the Mac app and the phone app at different times, so every message has to
work across releases. `RemoteCompatibility.swift` has the details; in short:

- **Protocol version.** The hellos carry each side's newest and oldest version. With no
  version in common the Mac answers with a refusal (`ServerHello.isRefusal`) instead of
  keys, and the phone shows "Update Nems on your Mac" or "Update this app".
- **Features.** `RemoteMacInfo.features` lists what the Mac can do. The phone hides what's
  missing; the Mac answers a request for a feature it doesn't offer, or a request it can't
  read at all, with `.unsupported` right away. An answer the phone can't read fails only
  that request.
- **Lenient decoding.** Unknown enum values fall back to safe ones, and `LossyArray` drops
  an item it can't read instead of failing the overview.
- **Fixtures.** `Tests/NemsKitTests/Fixtures/v<N>` holds every message of a release; they
  must keep decoding. Add a release's set with
  `NEMS_WRITE_FIXTURES=1 swift test --filter writeFixturesForThisRelease`.

Rules: new fields are optional; new requests come with a feature; never rename or remove
a field, case or raw value.

## Pairing with a typed code

On the local network a phone can pair with an address and six digits instead of the QR
code (never through the relay, which would let anyone guess). The exchange is
`NemsPairing`; its records, keys and labels are at the top of `CodePairing.swift`.

- It runs before the handshake, on the same connection. The host tells it by the first
  record's `codePairing`; a Mac without it closes, as on any bad handshake.
- SPAKE2 (vendored in `CNemsSPAKE2`) turns the digits into a key without letting a
  recording be searched for them. Both sides confirm before the phone learns anything.
- The Mac then sends a sealed `PairingInvitation` without relay fields, good for 30
  seconds, on that connection and for that device's id and key. The handshake and `pair`
  follow unchanged. Its expiry is the Mac's to check: the phone's clock may differ.
- `PairingCodeBook` limits guessing: five minutes per code, renewed only while Settings
  shows it, one device per code, five wrong replace it, ten pause until "New Code",
  thirty an hour at most. A guess is counted before it is checked. QR codes still work
  while typed ones are paused.
- The code goes only to the Mac app's connection (`RemoteServerMessage.pairingCode`),
  never into the status.
