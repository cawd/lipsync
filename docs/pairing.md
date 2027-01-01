# Pairing

The Mac and the full iPhone app find each other over Bonjour. The user confirms that six digits match on both screens. Code is in `Shared/NearbyPairing.swift`.

## Flow

1. The Mac opens setup and starts looking for an iPhone. If `LipSyncAppStoreURL` is set, it shows a QR code for that App Store or TestFlight link. The same link appears beside the first-run model download.
2. An unpaired iPhone advertises itself as soon as the app opens.
3. The iPhone shows the Mac's name. Both screens show the same six digits.
4. The user clicks **Pair** on the Mac and taps **Allow Lip Reading** on the iPhone, in either order.
5. Only then does the iPhone ask for the camera. It sends its approval once the camera is running.
6. The Mac loads its reader, both sides [negotiate the protocol](protocol.md) and save a credential. Later sessions reconnect on their own.

The QR code only leads to the install page and carries no secret.

## Handshake

| | From | Message | Contents |
| --- | --- | --- | --- |
| 1 | Mac | `LSPairHi1` | Random Mac ID for this launch |
| 2 | iPhone | `LSPairCommit1` | SHA-256 of the iPhone's hello and a 32-byte nonce |
| 3 | Mac | `LSPairKey1` | Mac hello, 32-byte nonce, Mac ID, Mac name |
| 4 | iPhone | `LSPairOpen1` | iPhone hello and nonce, checked against the commitment |
| 5 | Mac | `LSPairOK1` | Proof, after **Pair** |
| 6 | iPhone | `LSPairAllow1` | Proof and encrypted consent, after **Allow Lip Reading** |

- Each side fixes its key and nonce before seeing the other's, so neither can search for matching digits. An attacker gets one guess in a million per attempt.
- The digits and both proofs cover the channel, the commitment and every byte of steps 3 and 4, including the Mac's name.
- The hello is the same 35 bytes used for reconnection. Both hellos must offer protocol negotiation.
- There is no fallback. The older comparison exchange and reconnection messages are refused while pairing.
- Each device allows 10 attempts in 15 minutes. The count survives relaunching and clears after a successful pairing.
- `LSPairEnd1` reports a cancel, timeout, refusal or denied camera. After step 4 it is authenticated.

## Several devices

An iPhone waiting to pair advertises a name starting with `pair-`. A Mac in setup connects only to those, and a Mac reconnecting skips them. An iPhone talks to one Mac at a time and tells others it is busy. **Not My Mac** and **Not This iPhone** skip that device until the user starts over.

## Lab and release channels

| Channel | Mac | iPhone scheme | Bonjour service |
| --- | --- | --- | --- |
| `release` | `scripts/release`, or **LipSync Mac** in Xcode | **LipSync Phone** | `_lipsync._tcp` |
| `lab` | `scripts/lab` | **LipSync Phone Lab** | `_lipsync-lab._tcp` |

LipSync Lab for iPhone has the bundle ID suffix `.lab` and installs beside the public app. Pairings saved by earlier builds keep reconnecting on the `release` channel.

## Install link

Set `LIPSYNC_APP_STORE_URL` in `Config/release.env`. See [Building and releasing](releasing.md#6-link-the-iphone-app). Without a link, setup shows written instructions and no QR code.

## Development builds

`LIPSYNC_CLIP_PREVIEW`, `LIPSYNC_MESH_PHONE` and the App Clip keep their earlier setup paths.

## Tests

`swift test --filter NearbyPairingTests` covers the handshake. `sh Tools/test-pairing.sh` runs both apps' pairing code over loopback.
