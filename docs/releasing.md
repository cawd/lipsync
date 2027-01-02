# Building and releasing LipSync for Mac

The Mac app ships in two channels that install side by side.

| | LipSync Lab | LipSync |
| --- | --- | --- |
| Channel | `lab` | `release` |
| Bundle ID | `<prefix>.lipsync.viewer.lab` | `<prefix>.lipsync.viewer` |
| Built by | `scripts/lab`, or CI nightly | CI, on request with `scripts/ship` |
| History and corrections | `~/Library/Application Support/LipSync Lab` | `~/Library/Application Support/LipSync` |
| Update feed | `releases/download/lab/appcast.xml` | `releases/latest/download/appcast.xml` |

Both channels share model weights in `~/Library/Application Support/LipSync/Models`. Each channel pairs only with its own iPhone app. See [Pairing](pairing.md#lab-and-release-channels) to build LipSync Lab for iPhone.

## Build locally

You need an Apple silicon Mac, Xcode 27.3 or newer and [uv](https://docs.astral.sh/uv/).

```sh
scripts/lab              # builds .build/lipsync/lab/LipSync Lab.app
scripts/lab --open       # build and launch
scripts/lab --install    # copy to ~/Applications
scripts/lab --help
```

The script compiles the app, bundles the Python and MLX engine, signs everything with the hardened runtime and checks that the engine starts. The first run takes a minute or two. Later runs reuse the cached runtime.

- Signing uses your Apple Development identity, which keeps macOS permissions across rebuilds. Without exactly one such identity the build is ad hoc. Choose one with `--identity NAME` or force ad hoc with `--adhoc`.
- If `Engine/models` in the checkout holds weights, the local build reads them there. Use `--models DIR` for another folder.
- `--no-engine` skips bundling and runs `Engine/` from the checkout. `--debug` builds without optimization. `--flag LIPSYNC_CLIP_PREVIEW` adds a compilation condition.
- Local builds ignore the update feed unless you pass `--updates`.
- `scripts/check` runs the same fast checks as CI. `scripts/doctor` shows your signing and update setup.

## Continuous integration

| Workflow | Runs when | Runner |
| --- | --- | --- |
| `ci.yml` | Every branch push, and pull requests from forks | Linux |
| `preview.yml` | On request: pull requests labeled `preview`, and manual runs | macOS |
| `release.yml` | On request: `scripts/ship` or a manual run | Linux, then macOS |
| `mac.yml` | Nightly when `main` has changed; manual runs | macOS |
| `ota.yml` | Manual runs; optionally pushes to `main` that touch the iPhone app ([ota.md](ota.md)) | Linux |

`ci.yml` needs no secrets. It checks syntax, configuration, shell scripts, workflows, the website scripts, the build scripts, the iPhone update publisher and every engine test that runs without MLX. A second job typechecks and tests the iPhone app in `Mobile/` and checks its native fingerprint.

### Which files belong to which app

`Config/platforms.json` says where each path ships.

| Owner | Paths | Counts toward |
| --- | --- | --- |
| `desktop` | `Mac/`, `Engine/`, `Config/Mac*`, `Config/Entitlements/`, `Config/dmg/`, `LipSync.xcodeproj/`, `scripts/release`, `scripts/lib/lipsync_build.py` | Mac release |
| `ios` | `Mobile/`, `Phone/`, `Config/Phone*`, `Config/Clip*` and the other iPhone config | iPhone update, when automatic updates are on |
| `shared` | `Shared/`, `Config/release.env` | Both |
| `none` | Tests, docs, `site/`, `Tools/`, workflows and other scripts | Neither |

The later rule wins. Mac release notes and the `paths:` filter in `ota.yml` follow this file. After editing it, run `python3 scripts/lib/platforms.py sync`. `python3 scripts/lib/platforms.py of PATH` shows an owner.

`scripts/check` fails when a file has no owner, when the filters are stale, or when one app builds a file that belongs only to the other. Put code both apps use in `Shared/`.

### Pull request previews

Previews are built only on request. Add the `preview` label to a pull request to build **LipSync Preview**. The download is linked in a comment and kept for 14 days. While the label stays on, each new push rebuilds the preview and cancels an unfinished build. `scripts/setup-ci` creates the label.

You can also run **Actions → Mac preview → Run workflow** on any branch:

```sh
gh pr edit 123 --add-label preview
gh workflow run preview.yml --ref BRANCH -f pr=123    # pr is optional and links the download there
```

**Waiting for a preview is optional.** It is not a required check, so you can merge while it runs or after it fails. `scripts/setup-ci` makes no check required. Leave the preview out of required status checks.

- The preview has its own bundle ID (`<prefix>.lipsync.viewer.preview`), history and corrections, and no updater. It shares model weights.
- It pairs with the regular iPhone app and appears there as a separate Mac named `Preview: …`.
- It is ad hoc signed and uses no secrets, so pull requests from forks get one too. Forks can't start a separate run, so their build appears among the checks and its link is only in the run summary. macOS blocks the first launch until you choose **Open Anyway** in System Settings → Privacy & Security.

### Other Mac builds

`mac.yml` checks once a night at 08:17 UTC and builds only if `main` has moved since its last successful build. It runs the Swift and model setup tests and uploads an ad hoc signed LipSync Lab DMG for seven days. To build any branch, run `gh workflow run mac.yml --ref BRANCH`.

These repository variables adjust CI:

| Variable | Effect |
| --- | --- |
| `LIPSYNC_CI_RELEASE` | `on` allows releases. `pending` allows only rehearsals. `paused` stops optional automatic iPhone and lab publishing. Unset means CI releases are off. |
| `LIPSYNC_OTA_AUTO` | `release` or `lab` publishes an iPhone update on every relevant push to `main`. Off when unset ([details](ota.md#continuous-integration)). |
| `LIPSYNC_NIGHTLY=false` | Turn off the nightly Mac build |
| `LIPSYNC_PUBLISH_LAB=true` | Sign, notarize and publish nightly builds to the lab feed |
| `LIPSYNC_MAC_RUNNER` | Runner label, `xcode-27` by default |
| `LIPSYNC_XCODE_VERSION` | Xcode version, `27.3` by default. Releases fail when it is missing. |

## One-time release setup

Until this is done, release from your own Mac as before.

Create an App Store Connect API team key with the Developer role (**Users and Access → Integrations**), download it to `~/Downloads`, then run this on the Mac that holds the signing keys:

```sh
scripts/setup-ci
```

It checks every key, then protects `main`, creates the `release` environment and the `preview` label, uploads the secrets without printing them and waits for a signed rehearsal, which takes about 15 minutes. Releases are allowed only if it passes. Run it again at any time. Replacing Mac signing secrets requires another rehearsal. `--replace` uploads everything again, `--p12` takes an exported certificate, `--apple-id` notarizes with an app-specific password, and `--skip-ota` leaves iPhone updates local.

| Secret in `release` | Source |
| --- | --- |
| `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD` | The Developer ID Application certificate in the keychain |
| `APPLE_API_KEY_P8`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID` | The API key, or `APPLE_ID` and `APPLE_APP_PASSWORD` |
| `SPARKLE_PRIVATE_KEY` | `~/.config/lipsync/sparkle/sparkle.key` |
| `OTA_PRIVATE_KEY`, `OTA_LAB_PRIVATE_KEY` | `~/.config/lipsync/ota/` |

### Who can release

Releases need no further approval, and code on `main` runs beside the signing keys.

- `LIPSYNC_RELEASERS` in `Config/release.env` lists the GitHub accounts. Rerun `scripts/setup-ci` after changing it.
- A ruleset lets only those accounts update `main`. Nobody can force-push or delete it.
- The `release` environment holds every signing secret and serves only `main`. No workflow that runs for pull requests reads secrets, and none uses `pull_request_target`.
- Only those accounts can start releases and iPhone updates.
- Only those accounts can move or delete `v*` tags.

Repository admins can change these rules. Anyone with write access can still edit published release files, though not forge a signed update.

### Fixed settings

- The bundle ID prefix is `com.jasonstock`. Changing it makes macOS treat the app as a different one, which loses permissions, pairing and settings.
- Downloads and update feeds are GitHub Releases in `cawd/lipsync`, which must be public. Workflows upload with their own `GITHUB_TOKEN`. Leave immutable releases off, because the lab and iPhone update releases are updated in place.
- Installed apps accept only updates signed with the existing Sparkle key. Keep a backup of `~/.config/lipsync/`. To create a key for a new app, run `generate_keys` from `$(/usr/bin/python3 scripts/lib/lipsync_build.py sparkle-tools)`. `SPARKLE_LAB_PUBLIC_KEY` and `SPARKLE_LAB_PRIVATE_KEY` give lab builds their own key.

### Link the iPhone app

Set `LIPSYNC_APP_STORE_URL` in `Config/release.env`, or as a repository variable, to the App Store link (`https://apps.apple.com/app/id<number>`) or, during beta, a public TestFlight link (`https://testflight.apple.com/join/<code>`). Packaged builds carry it as `LipSyncAppStoreURL` and show it as a QR code during setup. Until it is set, setup shows written instructions. `LIPSYNC_LAB_APP_STORE_URL` does the same for lab builds.

## Publish a release

Merging publishes nothing. When you're ready to ship everything merged since the last release, run:

```sh
scripts/ship
```

It shows the version and notes and asks once. `--dry-run` only shows them, `--yes` skips the question and `--no-wait` returns right away. It always releases the tip of `main` on GitHub. The workflow then:

1. Chooses the next patch version and writes release notes.
2. Runs the tests and builds the app.
3. Signs every binary with Developer ID, the hardened runtime and a secure timestamp.
4. Notarizes and staples the app.
5. Creates `LipSync-X.Y.Z.aar` for Sparkle and `LipSync.dmg`, which is signed, notarized and stapled too.
6. Signs the `.aar` with the Sparkle key, confirms it matches the public key in the app, and writes `appcast.xml`.
7. Tags the built commit, uploads everything to a draft release and publishes it as the latest.

One release runs at a time. Changes merged while it runs wait for the next one.

- **Version.** The patch number goes up. `scripts/ship minor`, `scripts/ship major` or `scripts/ship 2.0.0` choose another. `[release minor]` or `[release major]` in a pull request title, or a higher `LIPSYNC_VERSION` in `Config/release.env`, work too.
- **Notes.** One bullet for every pull request that changed the desktop app since the last release. `scripts/ship -m "First note | Second note"` or `--notes-file PATH` replaces them. Titles starting with `chore:`, `ci:`, `test:`, `docs:`, `build:`, `refactor:` or `style:` are left out. For your own wording per change, add a `## Release notes` heading with bullets such as `- **Faster setup.** Models download sooner.` to the description. An empty section hides the change. `docs/release-notes/X.Y.Z.md` also overrides generated notes.
- **Nothing new.** When the desktop app hasn't changed since the last release, name a version to release anyway.
- **Failures.** Run `scripts/ship` again. This includes the rare case where a workflow file changed on `main` during the build, which stops GitHub from tagging the commit.

Without a checkout, open **Actions → Release → Run workflow**, or:

```sh
gh workflow run release.yml -R cawd/lipsync --ref main
gh workflow run release.yml -R cawd/lipsync --ref main -f bump=minor -f notes="First note | Second note"
gh workflow run release.yml -R cawd/lipsync --ref main -f mode=rehearse   # sign and notarize, publish nothing
gh workflow run release.yml -R cawd/lipsync --ref main -f mode=dry-run    # unsigned
```

The stable download link is `https://github.com/cawd/lipsync/releases/latest/download/LipSync.dmg`. A published version is never replaced. To fix a bad release, merge a fix and release again. Debug symbols are kept as a workflow artifact for 30 days.

`CFBundleVersion` is the Unix time of the build, so it always increases.

### Website

Every release, from CI or from a Mac, carries `latest.json` with the version, build, download size and the changelog of recent releases. `site/app.js` loads it from the `feed` address in `site/release.js` and shows anything newer than what that file holds.

Browsers can't read release files from GitHub directly, so the host of the site serves that address. On cawd.dev this is a route in `cawd/splash` at `src/app/lipsync/latest.json/route.ts` that fetches `https://github.com/cawd/lipsync/releases/latest/download/latest.json` on the server, returns the JSON with `Cache-Control: public, s-maxage=300, stale-while-revalidate=3600`, and answers 404 or 502 when the file is missing. Until that route exists, the page shows the contents of `site/release.js`.

### Publish a lab build

Run `gh workflow run mac.yml --ref main -f publish=true`, or set `LIPSYNC_PUBLISH_LAB=true`. Lab builds go to a prerelease tagged `lab`, which never becomes the latest release. The three newest archives are kept. Lab builds are public too.

iPhone updates use the `ota-release` and `ota-lab` prereleases in this repository. The Mac workflows ignore them. See [ota.md](ota.md).

### Release from your own Mac

Don't do this while a release is running on GitHub.

```sh
xcrun notarytool store-credentials lipsync   # once
echo LIPSYNC_NOTARY_PROFILE=lipsync >> Config/release.local.env
echo APPLE_TEAM_ID=YOURTEAMID >> Config/release.local.env
SPARKLE_PRIVATE_KEY_FILE=/path/to/sparkle.key scripts/release --version 1.0.0
/usr/bin/python3 scripts/lib/publish.py upload .build/lipsync/release
```

`--notes-file PATH` supplies release notes. Tags start no workflow.

The script only picks a Developer ID certificate from `APPLE_TEAM_ID`, or from `DEVELOPMENT_TEAM` in `Config/Local.xcconfig`. With neither set it stops, unless you name a certificate with `--identity`.

`Config/release.local.env` is ignored by Git and overrides `Config/release.env`. Environment variables override both.

## Ship the iPhone app through TestFlight

`scripts/testflight` archives the public iPhone app from `Mobile/`, checks it and uploads it to App Store Connect. It runs on a Mac with Xcode, Node and CocoaPods.

### One-time setup

1. Confirm `LIPSYNC_BUNDLE_ID_PREFIX` and `LIPSYNC_PHONE_TEAM_ID` in `Config/release.env`. The bundle ID is `<prefix>.lipsync.capture` and can't change after the first upload. The script signs only with that team and stops if `APPLE_TEAM_ID` or `DEVELOPMENT_TEAM` names another, because one Apple login can belong to several teams.
2. In [App Store Connect](https://appstoreconnect.apple.com/apps), choose that team and create an iOS app with that bundle ID. If the bundle ID isn't listed, register it under **Certificates, Identifiers & Profiles → Identifiers** first.
3. Sign in to Xcode with an account on that team. Xcode creates the provisioning profile and uses cloud-managed distribution signing, so no local distribution certificate is needed. To use an App Store Connect API team key with the Admin role instead, set `APPLE_API_KEY_PATH`, `APPLE_API_KEY_ID` and `APPLE_API_ISSUER_ID` in the environment or in `Config/release.local.env`. `APPLE_API_KEY_P8` in the environment also works.
4. Set up over-the-air updates ([ota.md](ota.md)) and commit `Mobile/certs/`. A build without the certificate can never receive updates, so uploads refuse it unless you pass `--without-updates`.

### Upload a build

```sh
scripts/testflight --dry-run          # export a signed .ipa and upload no binary
scripts/testflight                    # build from origin/main and upload
scripts/testflight --internal-only    # internal testers only; any committed branch
```

`--version X.Y.Z` defaults to `LIPSYNC_VERSION`. `--build` defaults to the Unix time, as on the Mac, and Xcode doesn't renumber it. `--allow-branch` uploads a public build from a commit that isn't on `main`. `--archive PATH` reuses an archive this script made, for example after a failed upload.

Before uploading, the script checks the bundle ID, versions, channel, privacy manifest, export compliance answer, update feed and signing certificate, that the pinned team signed the archive, and that no model weights are inside. A dry run also checks the distribution signature of the exported app. Xcode reserves that build number in App Store Connect during a dry run, but no binary is sent. Uploaded archives are kept in `.build/phone/release/archives/` for their debug symbols.

After Apple processes the build, add it to a TestFlight group. Internal testers get it right away. A public link needs an external group, test information and Beta App Review. Then set `LIPSYNC_APP_STORE_URL` as described above. TestFlight builds expire after 90 days.

### Privacy and export compliance

Both answers live in `Mobile/app.config.ts`.

- `ITSAppUsesNonExemptEncryption` is false. Pairing and transport use X25519, HKDF and AES-GCM through Apple's CryptoKit, and updates use the system's TLS and signature checks. Apple asks for no documentation when encryption is limited to what the operating system provides. Revisit this before adding another implementation, such as SQLCipher.
- The privacy manifest declares no tracking and no collected data. Face data and transcripts go only to the user's own Mac, and update downloads carry no identifier. It lists the required-reason APIs used by the native core and by statically linked libraries. Update it, and the App Privacy answers in App Store Connect, if the app starts sending data to a server.
- `Mobile/package.json` builds `expo-image` from source. Its precompiled `SDWebImage.framework` has no privacy manifest, which App Store Connect rejects in a new app.

## How the app is packaged

- `scripts/lib/lipsync_build.py` writes `LipSyncChannel`, `SUFeedURL`, `SUPublicEDKey`, the bundle ID, name and versions into the built `Info.plist`. Without a public key both Sparkle keys are left out and the updater stays off.
- The engine lives in `Contents/Resources/Engine`. It holds a standalone Python in `.venv` with the runtime dependencies from `Engine/uv.lock`, installed from hash-checked wheels for macOS 15. Development dependencies such as PyTorch are excluded. Every engine source and data file is copied except tests, Markdown and lock files.
- Python runs with `-B` so it never writes into the signed bundle. The build fails if a binary is unsigned, links outside the bundle, needs a newer macOS, or if model weights such as the optional OroSense model are inside.
- Each binary is signed individually, from the inside out, including Sparkle's helpers. `Config/Entitlements/` holds the entitlements for the app and for Python. Both are empty because everything is signed by the same team. Ad hoc builds add `disable-library-validation`, since ad hoc code has no team.
- Public releases use the default pairing flow. They leave out the legacy `LipSyncClipURL`, refuse `LIPSYNC_CLIP_PREVIEW` and other development flags, and ignore the `LIPSYNC_ENGINE` and `LIPSYNC_MODELS` overrides.
- A distributable build must contain Sparkle and the first-run model setup files.

### Update archives

Sparkle updates ship as an LZMA-compressed Apple Archive (`.aar`). `aa` unpacks the thousands of files in the bundled engine in parallel, much faster than `ditto` unpacks a zip, and the download is about half the size. The build unpacks each archive once and verifies the app's signature before publishing. Notarization still uploads a zip.

Sparkle installs `.aar` updates only when `SUVerifyUpdateBeforeExtraction` is on in the installed app. Every release since 1.0.0 has it, and the build refuses to ship an app without it. Once an installed app finds an update, it downloads, verifies and unpacks it in the background, so clicking the update button only relaunches. `log show --last 1h --predicate 'subsystem == "LipSync" AND category == "Updates"'` shows how long each step took.

To update the pinned Python, change `LIPSYNC_PYTHON_VERSION`. To update the Sparkle signing tools, change `LIPSYNC_SPARKLE_VERSION` and `LIPSYNC_SPARKLE_SHA256` together.

### Disk image window

The disk image opens to the app, an arrow and the Applications folder, with no toolbar or sidebar. `make_dmg` in `scripts/lib/lipsync_build.py` runs [dmgbuild](https://github.com/dmgbuild/dmgbuild) through uv, pinned with hashes in `Config/dmg/requirements.txt`. dmgbuild writes the Finder layout directly, so it needs no Finder session or automation permission.

- `Config/dmg/layout.json` holds the window size and icon positions. `settings.py` and `background.html` both read it.
- `background.html` draws the light from `site/light.js`. After changing the design, run `node Config/dmg/render.mjs` on a Mac with Google Chrome and commit `background.png` and `background@2x.png`. Builds use only the committed images.
- Finder chooses black or white icon names itself. The plates behind them keep at least 4:1 contrast with both, and a test checks that.
