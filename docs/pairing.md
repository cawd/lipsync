# Pairing

The Mac and the full iPhone app find each other over Bonjour. Both screens show six digits, and one tap on the iPhone completes pairing. Code is in `Shared/NearbyPairing.swift`.

## Flow

1. The Mac opens setup and starts looking for an iPhone. If `LipSyncAppStoreURL` is set, it shows a QR code for that App Store or TestFlight link. The same link appears beside the first-run model download.
2. An unpaired iPhone advertises itself as soon as the app opens.
3. The iPhone shows the Mac's name. Both screens show the same six digits.
4. If the digits match, the user taps **Allow Lip Reading** on the iPhone. The Mac asks for no click.
5. Only then does the iPhone ask for the camera. It sends its approval once the camera is running, and the Mac answers with its own.
6. The Mac loads its reader, both sides [negotiate the protocol](protocol.md) and save a credential. Later sessions reconnect on their own.

To pair again later, choose **Pair Again** on the Mac while it waits for the saved iPhone (right-click the status box, or use the button that appears after 20 seconds), or **iPhone Setup** from the connected indicator.

After **Pair Again**, the Mac also accepts its saved iPhone. An iPhone that still has this Mac selected reconnects without a new code. To pair an iPhone that is waiting for a different Mac, tap **Add Mac** on the iPhone. **iPhone Setup** and **Pair Another iPhone** look only for a new pairing.

The QR code only leads to the install page and carries no secret.

## Handshake

| | From | Message | Contents |
| --- | --- | --- | --- |
| 1 | Mac | `LSPairHi1` | Random Mac ID for this launch |
| 2 | iPhone | `LSPairCommit1` | SHA-256 of the iPhone's hello and a 32-byte nonce |
| 3 | Mac | `LSPairKey1` | Mac hello, 32-byte nonce, Mac ID, Mac name |
| 4 | iPhone | `LSPairOpen1` | iPhone hello and nonce, checked against the commitment |
| 5 | iPhone | `LSPairAllow1` | Proof and encrypted consent, after **Allow Lip Reading** |
| 6 | Mac | `LSPairOK1` | Proof, in answer to step 5 |

- Each side fixes its key and nonce before seeing the other's, so neither can search for matching digits. An attacker gets one guess in a million per attempt.
- The digits and both proofs cover the channel, the commitment and every byte of steps 3 and 4, including the Mac's name.
- The Mac accepts only while its setup page is open and showing the code, for one iPhone at a time. Closing or cancelling setup ends the search, and the Mac refuses while its window is minimized, hidden or on another Space, or the screen is locked. The search doesn't start until models and typing access are ready.
- Because the Mac no longer asks, any device nearby that completes the exchange while setup is open can pair. The user checks the digits on the iPhone, and **Not This iPhone** or **Cancel** on the Mac turns a device away.
- Steps 5 and 6 are valid in either order, so this works with earlier builds. An earlier Mac still asks for **Pair**.
- The hello is the same 35 bytes used for reconnection. Both hellos must offer protocol negotiation.
- There is no fallback. The older comparison exchange and reconnection messages are refused on a pairing connection.
- Each device allows 10 attempts in 15 minutes. The count survives relaunching and clears after a successful pairing.
- `LSPairEnd1` reports a cancel, timeout, refusal or denied camera. After step 4 it is authenticated.

## Several devices

An iPhone waiting to pair advertises a name starting with `pair-`. A Mac in setup connects to those first, and a Mac reconnecting skips them. After **Pair Again**, the Mac also tries other iPhones with its saved credential, at most twice per advertised name. Those connections accept only the reconnection exchange and give way to an iPhone waiting to pair. An iPhone talks to one Mac at a time and tells others it is busy. **Not My Mac** and **Not This iPhone** skip that device until the user starts over.

## Several saved Macs

The iPhone keeps every Mac it has paired with and connects to one at a time. `SavedMacs` in `Shared/PairingStore.swift` stores the list in the Keychain and hands `PhoneStream` only the selected credential, so other Macs are turned away as before and the protocol is unchanged. The most recent Mac reconnects on launch. A Mac keeps one pairing and has no lasting ID, so pairing again under the same name replaces the earlier entry. A pairing from an earlier build is kept as "Mac" until a Mac that sends its name in the [protocol offer](protocol.md#negotiation) connects. Each connection refreshes the name.

## Lab and release channels

| Channel | Mac | iPhone scheme | Bonjour service |
| --- | --- | --- | --- |
| `release` | `scripts/release`, or **LipSync Mac** in Xcode | **LipSync Phone** | `_lipsync._tcp` |
| `lab` | `scripts/lab` | **LipSync Phone Lab** | `_lipsync-lab._tcp` |

LipSync Lab for iPhone has the bundle ID suffix `.lab` and installs beside the public app. LipSync Preview builds from pull requests use the `release` channel. Pairings saved by earlier builds keep reconnecting on the `release` channel.

## Install link

Set `LIPSYNC_APP_STORE_URL` in `Config/release.env`. See [Building and releasing](releasing.md#link-the-iphone-app). Without a link, setup shows written instructions and no QR code.

## Development builds

`LIPSYNC_CLIP_PREVIEW`, `LIPSYNC_MESH_PHONE` and the App Clip keep their earlier setup paths.

## Tests

`swift test --filter NearbyPairingTests` covers the handshake. `sh Tools/test-pairing.sh` runs both apps' pairing code over loopback.
