# Protocol compatibility

Installed iPhone apps can lag behind the Mac. The Mac stays compatible with every public iPhone version.

## Negotiation

Each app sets the unused top bit of its X25519 public key in the hello. Builds from before negotiation ignore that bit, and it salts the session keys, so removing it in transit breaks the session. When both keys carry it, the Mac sends a `ProtocolOffer` as its first encrypted message and the iPhone replies with its own. Both compute the same `ProtocolOutcome`:

- The session uses the lower of the two versions.
- A feature is on only when both sides list it.
- The session uses the newest capture format both sides list.
- With no shared version or format, both sides show which app needs an update.

A peer without the bit speaks version 1. `version` and `minimumVersion` in the offer must never change name or type.

## Changing the protocol

| Change | How |
| --- | --- |
| New optional message | Use a tag from 129 to 199. Older peers skip it. Limit 8 KiB. Tags 200 to 255 belong to the [script channel](#script-channel). |
| New field in an offer or in settings | Add an optional JSON key. Older peers ignore it. |
| New field in a fixed-length binary message | Append up to 1 KiB. Not possible for `sample`, `caption`, `tracking` or `mesh`. |
| New behavior that needs both sides | Add a `ProtocolFeature` and check `agreement.supports`. For behavior in the iPhone's JavaScript, use a `js.` feature. |
| New required message | Use a tag from 18 to 127 and gate it behind a feature. |
| Different crop size, framing or frame rate | Add a `CaptureFormat` with a new ID. Keep producing and reading the old ones. |
| Unavoidable break | Raise `version` and `minimumVersion`. Release the iPhone update before the Mac build that needs it. |

The handshake, framing and key derivation are fixed. First pairings use the committed exchange in [Pairing](pairing.md), which carries the same hello.

## Settings from the Mac

Set `ReadingSession.phoneSettings` to send tunable values and notice text to the iPhone. The iPhone ignores unknown names and clamps known ones to the ranges in `PhoneSettings.Tunable`. A new tunable needs a new iPhone build.

## Script channel

The iPhone's JavaScript interface and the Mac exchange their own messages over this channel, so a new message needs no App Store build. It is on only when both sides offer the `jsChannel` feature. The Mac always offers it. An iPhone offers it only when it runs the JavaScript interface, so the SwiftUI app and the Clip negotiate as before.

| Tag | Content |
| --- | --- |
| 200 | One chunk of a JSON message. |
| 201–255 | Raw bytes, passed through unchanged. At most 8 KiB. |

A chunk is an 8-byte header followed by at least one byte of payload: `version` (1 byte, always 1), `flags` (1 byte, always 0), then `id`, `index` and `count` as little-endian 16-bit integers. Chunks of one message arrive in order. The joined payload is UTF-8 JSON `{"topic": string, "data": any}` of at most 256 KiB. A topic is 1 to 256 bytes and `data` nests at most 64 levels.

- A receiver assembles up to 4 messages at once and drops the oldest when a fifth starts. A partial message expires 10 seconds after its last chunk.
- Malformed chunks and payloads are dropped. The connection stays open.
- Each sender allows 64 KiB/s with a 256 KiB burst. Every message costs at least 256 bytes and at most 256 records wait in the queue. A send over these limits is refused whole.
- Records leave about every 20 ms, after the session is ready. The iPhone sends them only while no sample is waiting, so capture keeps priority.
- Over USB the Mac uses 2 KiB chunks and refuses raw messages above 2 KiB.
- Queued and partial messages end with the connection.

Features named `js.` plus 1 to 40 of `a-z`, `0-9`, `.` and `-` are negotiated like any other. Each side may list 32. They apply from the next connection.

On the Mac, use `ReadingSession.sendToPhone(topic:data:)`, `onPhoneMessage`, `sendRawToPhone(tag:body:)`, `onPhoneRaw` and `jsFeatures`. On the iPhone, use `send`, `sendRaw`, `setFeatures`, `pending` and the `onMessage` and `onRaw` events of `LipSyncData`. Treat incoming content as untrusted data and never evaluate it as code.

`sh Tools/test-channel.sh` checks the channel between the real transports.

## App Store link

Set `LIPSYNC_APP_STORE_URL` in `Config/release.env` to an `https://apps.apple.com/...` or `https://testflight.apple.com/join/...` link. The build stamps it into the Mac app's Info.plist as `LipSyncAppStoreURL`. The Mac sends it during negotiation, so iPhone builds already installed pick it up.

## Frozen tests

`Tests/FrozenSessions.swift` holds recorded sessions. Add a recording for each release that changes the wire and never edit an existing one. `currentMacAcceptsEveryReleasedPhone` fails if the Mac drops a released iPhone version.
