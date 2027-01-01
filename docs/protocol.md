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
| New optional message | Use a tag from 129 to 255. Older peers skip it. Limit 8 KiB. |
| New field in an offer or in settings | Add an optional JSON key. Older peers ignore it. |
| New field in a fixed-length binary message | Append up to 1 KiB. Not possible for `sample`, `caption`, `tracking` or `mesh`. |
| New behavior that needs both sides | Add a `ProtocolFeature` and check `agreement.supports`. |
| New required message | Use a tag from 18 to 127 and gate it behind a feature. |
| Different crop size, framing or frame rate | Add a `CaptureFormat` with a new ID. Keep producing and reading the old ones. |
| Unavoidable break | Raise `version` and `minimumVersion`. Release the iPhone update before the Mac build that needs it. |

The handshake, framing and key derivation are fixed. First pairings use the committed exchange in [Pairing](pairing.md), which carries the same hello.

## Settings from the Mac

Set `ReadingSession.phoneSettings` to send tunable values and notice text to the iPhone. The iPhone ignores unknown names and clamps known ones to the ranges in `PhoneSettings.Tunable`. A new tunable needs a new iPhone build.

## App Store link

Set `LIPSYNC_APP_STORE_URL` in `Config/release.env` to an `https://apps.apple.com/...` or `https://testflight.apple.com/join/...` link. The build stamps it into the Mac app's Info.plist as `LipSyncAppStoreURL`. The Mac sends it during negotiation, so iPhone builds already installed pick it up.

## Frozen tests

`Tests/FrozenSessions.swift` holds recorded sessions. Add a recording for each release that changes the wire and never edit an existing one. `currentMacAcceptsEveryReleasedPhone` fails if the Mac drops a released iPhone version.
