# iPhone over-the-air updates

The iPhone app in `Mobile/` is an Expo app. Its interface is TypeScript and can be updated without an App Store release. Updates are signed files in this repository's GitHub Releases, beside the Mac releases,, and the app fetches them quietly in the background.

```sh
scripts/ota publish lab        # send this commit to LipSync Lab
scripts/ota promote            # ship that exact lab update to everyone
scripts/ota publish release    # or build and ship to everyone directly
scripts/ota rollback release   # go back to the previous good update
scripts/ota status             # see what is live
```

An update can change screens, copy, layout, gestures, haptics, local storage and the messages the app exchanges with the Mac. New native modules, iOS permissions, capture formats, pairing and crypto, the fixed consent wording, the app icon and new network hosts still need an App Store build.

## Build the app

You need Xcode, Node 22.13 or newer and CocoaPods.

```sh
scripts/phone                              # LipSync Lab on a connected iPhone, with fast refresh
scripts/phone --simulator                  # the same in a simulator
scripts/phone --simulator --standalone     # embed the bundle, as a store build does
scripts/phone --preview ready              # show a fixed interface state in a simulator
scripts/phone --release --archive          # App Store archive in .build/phone/release/
scripts/testflight                         # archive, check and upload to App Store Connect
```

`--archive` stops if the native fingerprint doesn't match `Mobile/runtime.json`. Uploading is described in [releasing.md](releasing.md#ship-the-iphone-app-through-testflight).

Signing and the bundle ID prefix come from `Config/Local.xcconfig` and `Config/release.env`. Interface states are listed in `Mobile/modules/lipsync/src/mock/fixtures.ts`. `--preview native-consent`, `native-paused` and `native-ready` drive the real native code instead. Pairing consent always appears on a native screen of its own, which only `native-consent` and `native-pair` show. Approving `native-pair` connects.

The interface lives in `Mobile/src/`. `Mobile/modules/lipsync/src/contract.ts` describes what native code offers. Run `npm run typecheck` and `npm test` in `Mobile/`.

The app follows the system's light or dark appearance. Colors live in `palettes` in `Mobile/src/theme/index.ts`. Builds without the `ui.appearance` capability are locked dark, so keep every screen working in dark.

The reading light estimates how hard a finger presses. Builds with the `core.touch` capability report the contact radius and, where the hardware has it, force. Earlier builds estimate it from hold time and movement. Tuning for the light and its haptics is in `Mobile/src/theme/index.ts`.

Builds with the `core.macs` capability list saved Macs in `pairing.macs` and accept `connectMac` and `forgetSavedMac`. Earlier builds keep one unnamed Mac.

## One-time setup

Until setup is done, builds run their embedded bundle with updates off, CI stays green and the update workflow skips with a warning.

1. Make sure `cawd/lipsync` is public. Workflows upload with their own `GITHUB_TOKEN`. See [releasing.md](releasing.md).
2. Create the signing keys:

   ```sh
   scripts/ota keygen
   ```

   This makes one RSA key per channel in `~/.config/lipsync/ota/` and writes the public certificates to `Mobile/certs/`. It never prints a key and never replaces an existing one. Choose another folder with `--dir`. `scripts/setup-ci` stores the keys as `OTA_PRIVATE_KEY` and `OTA_LAB_PRIVATE_KEY` in the `release` environment on GitHub. `--upload` does the same once that environment exists.
3. Back up that folder offline, for example in a password manager, then delete `release.key` from your computer. Any dependency you build with could otherwise read it. Installed apps accept only updates signed by the key that matches their certificate.
4. Record the native fingerprint: `scripts/ota fingerprint --record`.
5. Commit `Mobile/certs/*.crt` and `Mobile/runtime.json`, then ship an App Store build from that commit. Build it with `LIPSYNC_OTA=require` to fail if the certificate is missing. `LIPSYNC_OTA=off` builds without updates.
6. Run `scripts/ota doctor` to confirm everything is in place.

Certificates last ten years. `scripts/ota lint` warns in the last year.

### Replacing a key

1. Delete the old key file and `Mobile/certs/<channel>.crt`.
2. Run `scripts/ota keygen <channel> --upload` and back up the new key.
3. Run `scripts/ota fingerprint --bump`. Builds and publishing refuse a changed key on the same runtime, because phones would keep updates cached under the old one.
4. Commit and ship a new App Store build. Older installs keep what they have.

## Commands

`scripts/ota` needs Node 22.13 or newer and finds one under nvm if the default is older.

| Command | Effect |
| --- | --- |
| `publish lab\|release [-m "note"]` | Builds, signs and publishes the current commit. Skips an unchanged bundle. |
| `promote [--id ID]` | Shows the live lab update, or an earlier one, then copies exactly that update to release and signs it with the release key. |
| `rollback lab\|release` | Returns to the previous good update. |
| `rollback lab\|release --to ID` | Returns to a chosen update from `status`. |
| `rollback lab\|release --embedded` | Returns to the bundle inside the installed app. |
| `status [lab\|release]` | Lists the live update and recent history. |
| `fingerprint` | Shows or maintains the native fingerprint. See below. |
| `keygen`, `doctor` | Setup. |

By default, publish, promote and rollback start `.github/workflows/ota.yml` on GitHub Actions through `gh` and wait for it. Until `scripts/setup-ci` has run, a machine that holds the key signs locally. Publishing needs a pushed, clean branch. Commands that affect release ask for confirmation. `--yes` skips it and is required when there is no terminal.

- `--dry-run` shows what would happen and uploads nothing. A publish dry run builds and signs with a throwaway key into `.build/ota-dry-run/`. Promote and rollback dry runs read the public feed.
- `--local` signs on this machine with the keys from `keygen`. `--remote` forces GitHub Actions. Lab updates from a branch other than `main` are signed locally.
- `--runtime N` targets another runtime. Promote, rollback and status work from any checkout. Publishing needs a checkout of that runtime.
- `--force` overrides the refusals listed below, except those about `main` and native code.
- `--version X.Y.Z` labels an update.
- Local only: `--allow-dirty` (lab) and `--extra '{"key": "value"}'` (values the app reads in `UpdateStatus.extra`).

**Everything in an update is public**, including lab updates and the note given with `-m`. Commit messages are not copied.

### Safeguards

- Release updates must be built from a commit on `main`, or on the branch `ota-runtime-N` for an older runtime N. This holds for promotion and for local signing too.
- `promote` prints the update's id, commit and note before asking, and then ships exactly that update even if lab moves on.
- An update is refused when its native fingerprint doesn't belong to the runtime.
- Unless forced, an update is refused when its commit is older than the last one published, its version isn't higher, or the same bundle was rolled back before. Automatic lab runs skip these with a warning.
- Promotion also refuses updates built from uncommitted changes.

Because the same bundle runs on both channels, read the channel at run time from `core.info.channel`. The publisher removes every `EXPO_PUBLIC_*` variable before building.

## Continuous integration

`ota.yml` runs on Linux with Node 24.

| Trigger | Result |
| --- | --- |
| Push to `main` touching the iPhone app or shared code ([paths](releasing.md#which-files-belong-to-which-app)), when turned on | Publishes to the chosen channel, unless the bundle is unchanged |
| Manual run | Dry run, unless `publish` is set |

Automatic updates are off by default. After `scripts/setup-ci` has finished, turn them on with:

```sh
gh variable set LIPSYNC_OTA_AUTO -R cawd/lipsync --body release
```

Use `lab` to publish to LipSync Lab, or `off` to stop. They also stop while `LIPSYNC_CI_RELEASE` is `paused`. Automatic updates skip the confirmation, so check the [Apple rules](#apple-rules) when reviewing each pull request.

```sh
gh workflow run ota.yml                                              # lab dry run
gh workflow run ota.yml -f action=promote -f publish=true -f target=FULL_UPDATE_ID
gh workflow run ota.yml -f action=rollback -f channel=release -f publish=true -f target=embedded
```

- One job builds and tests without secrets. Another signs and uploads without installing dependencies. Each run receives only the key for its channel and the workflow's `GITHUB_TOKEN`.
- The keys live in the `release` environment, which only `main` can use. Manual publishing is limited to `LIPSYNC_RELEASERS` in `Config/release.env`.
- Each channel applies one change at a time and never cancels one midway. GitHub keeps one waiting run per channel, so a newer request replaces an older one that hasn't started.
- GitHub Actions signs only on `main`. To serve an `ota-runtime-N` branch from there, an admin adds that branch to the `release` environment and protects it like `main`. Rerunning `scripts/setup-ci` removes it again.
- While a channel has no certificate or no signing key secret, runs end green with a warning that lists what is missing, and `scripts/ota` reports that as a failure. After that, any other setup problem fails the run. Automatic lab runs only warn.
- Whoever can change `main` can use the keys. To keep `OTA_PRIVATE_KEY` out of GitHub, run `scripts/setup-ci --skip-ota` and publish with `--local` from a trusted machine.
- The Mac workflows ignore `ota-*` tags and releases.

`ci.yml` needs no secrets. `scripts/check` validates the update configuration and runs the publisher tests. A separate job installs `Mobile/`, checks the fingerprint, typechecks and runs Jest.

## Native compatibility

`Mobile/runtime.json` holds a runtime number and a fingerprint of the native code. Apps only accept updates for their own runtime, named `release-1`, `lab-1` and so on.

The fingerprint covers native dependencies and their versions, `Mobile/modules/lipsync/ios/`, the module config, config plugins, the functional parts of the Expo config, `Mobile/patches/`, and the files `Mobile/scripts/prepare-native.sh` copies. From `Shared/` it takes only the files the phone code refers to. Name other inputs by their repository path in that script.

It ignores comments and formatting, untracked files, `.gitignore`, npm scripts, `contract.ts`, the icon, colors, names, versions, the bundle ID, the App Store link and the wording of permission prompts. It is computed with a fixed environment, so macOS and Linux agree.

Until a certificate exists, `scripts/ota fingerprint --check` only warns and `--record` simply updates the hash. Afterwards a mismatch or a missing fingerprint fails CI and lists what changed. Publishing always requires a match. Before archiving an App Store build, run `scripts/ota fingerprint --check --strict`.

When native code changes:

```sh
scripts/ota fingerprint --bump                              # new runtime; ship a new App Store build
scripts/ota fingerprint --accept-compatible "reason"        # same runtime; installed apps can run this
```

Accept a change only when every installed build of that runtime can run the new JavaScript, for example a fix inside native code or an addition the app checks for in `info.capabilities`. The reason and the earlier hash are kept in `runtime.json`. Commit that file either way.

To keep serving older installs, create a branch named `ota-runtime-N` from the last commit of runtime N and publish there. An app ignores updates published before its own binary was built, so run `scripts/ota publish release --force` after shipping a new build on the same runtime.

When upgrading `expo-updates`, recreate `Mobile/patches/expo-updates+<version>.patch`. `scripts/ota lint` fails if the versions differ.

## How updates reach the phone

- The app checks at launch without waiting, and again on returning to the foreground if 15 minutes have passed.
- A downloaded update applies on the next cold start, or on return after 30 seconds or more in the background. If a reading or pairing is in progress, it waits for a later return or cold start.
- If the Mac says the phone needs an update, the app checks at once and applies what it finds.
- The phone keeps three working updates and leaves them out of backups. A build with a different signing certificate discards them.

## Rollback

**By hand.** `scripts/ota rollback` signs the previous good update again with a new id and time, so phones take it as a normal update. Running it again steps further back and skips every update that was rolled back. Updates whose files are missing or damaged are skipped. If they can't be downloaded, the rollback stops and changes nothing. With nothing earlier left, phones return to the embedded bundle. The ten newest distinct updates per runtime are kept. If a rollback was interrupted, running it again finishes that one.

Every feed lists the updates withdrawn so far. Phones remember the newest list and never fall back to a withdrawn update. After a return to the embedded bundle, they never fall back to anything published before it, even if they missed that change.

**On the phone.** Each launch of a downloaded update is on trial. The trial passes when the app has called `useMarkHealthy()` and then stayed alive for 5 seconds, or gone to the background cleanly. A failure is a fatal error, no `useMarkHealthy()` within 20 seconds of foreground time, or the app dying in the foreground during a trial.

- An update that has never passed is quarantined at its first fatal error. After a missed deadline the app tries it once more. Two missed deadlines or deaths in a row, within a day, quarantine it.
- An update that has passed before is restarted after a failure. Only the third failure within 24 hours quarantines it, and there two deaths in a row count as one failure.

The app then relaunches into the previous update or the embedded bundle, without waiting for downloads, and never loads that id again. `UpdateStatus.rolledBackFrom` names it.

The embedded bundle is not on trial. A fatal error after `useMarkHealthy()` restarts it. A fatal error before that, or the third within 24 hours, shows a native screen with **Try Again** and **Disconnect**. Try Again checks for a fix and relaunches. A fix that finishes downloading while the screen is up applies by itself.

What app code must do:

- Call `useMarkHealthy()` from `src/updates` once the first real screen is interactive, in every state, including errors and previews.
- Keep stored data readable by older bundles, since users can move backwards.
- Keep the embedded bundle fully usable offline.

## Apple rules

`scripts/ota` prints this list before every release publish or promotion (Apple Developer Program License Agreement 3.3.1(B), App Review Guideline 2.5.2):

- [ ] The update stays within LipSync's advertised purpose as a lip-reading companion.
- [ ] It uses only public APIs.
- [ ] It adds no storefront and no way to load other code.
- [ ] It never evaluates remote or Mac-supplied strings as code.
- [ ] It has no hidden switches that change behavior for App Review.
- [ ] Data it stores can still be read by older versions.
- [ ] Messages between the iPhone and the Mac stay within what the pairing consent text discloses (see [protocol.md](protocol.md)). Face data, transcripts and anything derived from them go to the Mac only when that text covers them.
- [ ] It keeps transcripts and face data out of network requests.

## Network limits

App code can see transcripts and face geometry, so release builds allow JavaScript network access only over HTTPS and secure WebSockets to hosts fixed in the binary: `cawd.dev` and `www.cawd.dev`. Adding a host takes an App Store build. Debug builds are not filtered, so Metro works.

`Mobile/modules/lipsync/ios/Core/Egress.swift` and `LSEgressHooks.m` enforce this from process start. The rules are in `Phone/Core/BridgeEgress.swift`.

- Every URL session in the process refuses other hosts, including redirects. This covers `fetch`, `expo/fetch`, `XMLHttpRequest`, worklet networking, `expo-file-system` transfers, `expo-asset`, React Native and `expo-image` images, Skia data and Lottie. Background transfers run in the foreground so the same filter applies.
- WebSockets and Skia video follow the same host list.
- `Linking.openURL`, `openURL`, `Share.share` and `share` need a touch within the last second, or assistive technology such as VoiceOver. Links must use HTTPS.
- The updater may make plain GET requests, without a query string, inside its own `ota-<channel>` release folder and follow GitHub's redirect to its asset hosts. It sends no client id or error text.

**Known gaps.**

- Anything sent to `cawd.dev` leaves the phone, so keep transcripts and face data out of those requests.
- After a touch, app code can open any HTTPS link or offer text through the share sheet. `copyText` can put text on the clipboard at any time.
- App code can make GET requests to file names inside the update folder on GitHub.
- The paired Mac can receive whatever app code sends over the script channel, including face signals and mesh. Native code gives app code that data only during a reading, which is what the consent text covers.
- The filter hooks system and library entry points. Recheck it when adding a native library or upgrading Expo.

## Format

Each channel is a fixed prerelease in `cawd/lipsync`, tagged `ota-release` or `ota-lab` and never marked latest. Leave immutable releases off.

| File | Contents |
| --- | --- |
| `manifest-<channel>-<n>.multipart` | The live feed for one runtime |
| `history-<channel>-<n>-<ms>-<id>.multipart` | Copies of recent feeds |
| `<sha256>.<ext>` | Bundles (`.hbc`) and assets, uploaded before the feed |

A feed is an Expo Updates v1 `multipart/mixed` body of at most 1 MiB with the fixed boundary `lipsync-ota` and exactly one part:

```
--lipsync-ota
content-disposition: form-data; name="manifest"
content-type: application/json; charset=utf-8
expo-signature: sig="<base64 RSA PKCS#1 v1.5 SHA-256>", keyid="main"

{"id":"…","createdAt":"…","runtimeVersion":"release-1","launchAsset":{…},"assets":[…],
 "metadata":{"channel":"release"},"extra":{"expoClient":{…},"lipsync":{…}}}
--lipsync-ota--
```

Returning to the embedded bundle uses a `directive` part of type `rollBackToEmbedded`, with `id`, `channel`, `runtimeVersion` and `lipsync` in its `extra`. Lab manifests also carry `extra.promotion`, the release config used by `promote`. `extra.lipsync` records the commit, the fingerprint, a hash of the bundle's source (`content`) the updates withdrawn so far (`revoked`) and the time in milliseconds of the last return to the embedded bundle (`floor`).

GitHub serves these files as `application/octet-stream`. The patch in `Mobile/patches/` makes `expo-updates` read them as multipart, treat a 404 as no update, and drop the `EAS-Client-ID`, `Expo-Fatal-Error` and update id headers. It rejects a feed for another channel or runtime and any asset without a SHA-256 hash or outside the feed's folder. Expo verifies signatures and hashes. A build step fails if updates are on without a certificate.

Replacing a feed removes the old file just before renaming the new one. A phone that checks in that instant tries again later, and the publisher recovers from the history copy.

GitHub allows 1,000 files per release. Near that limit the publisher trims history, including that of other runtimes, and keeps room for a rollback. Someone with write access to the repository could serve an older signed feed from history to a fresh install.

## Local testing

```sh
scripts/ota serve                      # in one terminal; creates throwaway keys
scripts/ota publish lab --test         # in another
scripts/ota promote --test
scripts/ota rollback lab --test
scripts/ota status --test
scripts/ota fault bad-signature        # until `scripts/ota fault none`
```

Run `LIPSYNC_OTA_TEST=1 scripts/phone --simulator --standalone` to try it. Device builds refuse the local server. State lives in `.build/ota-test/`; change it with `LIPSYNC_OTA_TEST_DIR` and the port (8787) with `LIPSYNC_OTA_TEST_PORT`. Deleting that folder creates new keys, which needs a rebuild.

Faults: `bad-signature`, `unsigned`, `wrong-channel`, `wrong-runtime`, `no-hash`, `tampered-asset`. The server logs `LEAKED` if a request carries an identifying header.

On the simulator, launch with `SIMCTL_CHILD_LIPSYNC_OTA_APPLY_AFTER=0` to skip the 30 second wait, and `SIMCTL_CHILD_LIPSYNC_OTA_DEADLINE=5` to shorten the 20 second deadline. Logs use subsystem `LipSync` and category `updates`:

```sh
xcrun simctl spawn booted log stream --predicate 'subsystem == "LipSync" AND category == "updates"'
```

`scripts/ota self-test` runs the publisher tests. They need no dependencies, secrets or network.

`sh Mobile/ota/native-test/run.sh` tests the launch guard rules on a Mac, and `scripts/ci/mac-tests.sh` includes it.

`Mobile/ota/native-test/e2e.sh` builds a Release simulator app with a stand-in interface and runs the whole flow against a local server: applying updates, rejecting each fault, rolling back by hand and after crashes, recovering from a broken embedded bundle, and a real `scripts/ota publish`. It replaces `Mobile/ios/` and keeps its files in `.build/ota-e2e/`.
