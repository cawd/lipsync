# Building and releasing LipSync for Mac

The Mac app ships in two channels that install side by side.

| | LipSync Lab | LipSync |
| --- | --- | --- |
| Channel | `lab` | `release` |
| Bundle ID | `<prefix>.lipsync.viewer.lab` | `<prefix>.lipsync.viewer` |
| Built by | `scripts/lab`, or CI on `main` | CI on a `vX.Y.Z` tag |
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
| `mac.yml` | Nightly when `main` has changed; pull requests labeled `mac-build`; manual runs | macOS |
| `release.yml` | `vX.Y.Z` tags; manual runs do an unsigned dry run | Linux, then macOS |
| `ota.yml` | `ota-vX.Y.Z` tags and manual runs of iPhone updates ([ota.md](ota.md)) | Linux |

`ci.yml` needs no secrets. It checks syntax, configuration, shell scripts, workflows, the website scripts, the build scripts, the iPhone update publisher and every engine test that runs without MLX. A second job typechecks and tests the iPhone app in `Mobile/` and checks its native fingerprint.

Ordinary pushes to `main` use only Linux. `mac.yml` checks once a night at 08:17 UTC and builds only if `main` has moved since its last successful build. A failed build is tried again the next night. Tags still build on a Mac through `release.yml`.

`mac.yml` runs the Swift and model setup tests and uploads an ad hoc signed DMG as a workflow artifact for seven days. Ad hoc downloads from CI are blocked by Gatekeeper until you allow them in System Settings. To get a Mac build for a pull request from this repository, add the `mac-build` label. To build any branch, run `gh workflow run mac.yml --ref BRANCH`.

These repository variables adjust CI:

| Variable | Effect |
| --- | --- |
| `LIPSYNC_NIGHTLY=false` | Turn off the nightly Mac build |
| `LIPSYNC_MAC_ON_PUSH=true` | Also build on every push to `main` that touches app, engine or build files |
| `LIPSYNC_PUBLISH_LAB=true` | Sign, notarize and publish automatic `main` builds to the lab feed |
| `LIPSYNC_MAC_RUNNER` | Runner label, `xcode-27` by default |
| `LIPSYNC_XCODE_VERSION` | Xcode version, `27.3` by default |

## One-time release setup

Until this is done, ordinary pushes keep working. Automatic lab publishing is skipped with a warning, and a version tag fails within seconds on Linux and lists what is missing.

### 1. Choose the bundle ID

Set `LIPSYNC_BUNDLE_ID_PREFIX` in `Config/release.env` or as a repository variable. The default is `com.jasonstock`, the prefix already used for local iPhone builds. Plain Xcode builds of the Mac app keep the project's `io.parkersmith.lipsync.viewer`. Changing it after the first public release makes macOS treat the app as a different one, which loses permissions, pairing and settings. Local lab builds use `BUNDLE_ID_PREFIX` from `Config/Local.xcconfig` when that is set.

### 2. Hosting

Downloads and update feeds are GitHub Releases in `cawd/lipsync`, which must be public. Workflows upload with their own `GITHUB_TOKEN`, so no access token is needed. Leave immutable releases off, because the lab and iPhone update releases are updated in place. Lab builds are public too.

Pull requests from forks run only `ci.yml`, with a read-only token and no secrets. No workflow uses `pull_request_target`. Only the jobs that publish can write to the repository.

### 3. Add the Developer ID certificate

You need a paid Apple Developer Program membership.

1. In Xcode, open **Settings → Accounts → Manage Certificates → + → Developer ID Application**.
2. In Keychain Access, export that certificate with its private key as a `.p12` file.
3. Store it and your team ID:

```sh
base64 -i Certificates.p12 | gh secret set MACOS_CERTIFICATE_P12
gh secret set MACOS_CERTIFICATE_PASSWORD
gh variable set APPLE_TEAM_ID --body YOURTEAMID
```

### 4. Add notarization credentials

Prefer an App Store Connect API team key (**Users and Access → Integrations**, Developer role):

```sh
gh secret set APPLE_API_KEY_P8 < AuthKey_XXXXXXXXXX.p8
gh secret set APPLE_API_KEY_ID
gh secret set APPLE_API_ISSUER_ID
```

The alternative is `APPLE_ID` with an app-specific password in `APPLE_APP_PASSWORD`.

### 5. Create the Sparkle update key

```sh
tools=$(/usr/bin/python3 scripts/lib/lipsync_build.py sparkle-tools)
"$tools/generate_keys" --account lipsync
gh variable set SPARKLE_PUBLIC_KEY --body "$("$tools/generate_keys" --account lipsync -p)"
"$tools/generate_keys" --account lipsync -x sparkle.key
gh secret set SPARKLE_PRIVATE_KEY < sparkle.key
```

Back up `sparkle.key` in a password manager, then delete the file. Installed apps only accept updates signed with this key. You can also commit the public key to `Config/release.env`.

To sign lab builds with a separate key, repeat this with another account and set `SPARKLE_LAB_PUBLIC_KEY` and `SPARKLE_LAB_PRIVATE_KEY`.

### 6. Link the iPhone app

Set `LIPSYNC_APP_STORE_URL` in `Config/release.env`, or as a repository variable, to the App Store link (`https://apps.apple.com/app/id<number>`) or, during beta, a public TestFlight link (`https://testflight.apple.com/join/<code>`). Packaged builds carry it as `LipSyncAppStoreURL` and show it as a QR code during setup. Until it is set, setup shows written instructions. `LIPSYNC_LAB_APP_STORE_URL` does the same for lab builds.

## Publish a release

1. Optionally write notes in `docs/release-notes/X.Y.Z.md`.
2. Rehearse with `gh workflow run release.yml -f version=X.Y.Z`. This builds and packages without credentials and publishes nothing.
3. Tag a commit on `main`:

```sh
git switch main && git pull
git tag v1.0.0 && git push origin v1.0.0
```

The workflow then:

1. Checks the tag, the secrets and existing releases on Linux.
2. Runs the tests and builds the app.
3. Signs every binary with Developer ID, the hardened runtime and a secure timestamp.
4. Notarizes and staples the app.
5. Creates `LipSync-X.Y.Z.aar` for Sparkle and `LipSync.dmg`, which is signed, notarized and stapled too.
6. Signs the `.aar` with the Sparkle key, confirms it matches the public key in the app, and writes `appcast.xml`.
7. Uploads everything to a draft release and publishes it as the latest.

The stable download link is `https://github.com/cawd/lipsync/releases/latest/download/LipSync.dmg`. After the first release, put it in `site/release.js`.

A published version is never replaced. To fix a bad release, tag a higher version. If a run fails before publishing, rerun it. Debug symbols are kept as a workflow artifact for 90 days.

`CFBundleVersion` is the Unix time of the build, so it always increases. `CFBundleShortVersionString` comes from the tag.

### Publish a lab build

Run `gh workflow run mac.yml --ref main -f publish=true`, or set `LIPSYNC_PUBLISH_LAB=true`. Lab builds go to a prerelease tagged `lab`, which never becomes the latest release. The three newest archives are kept.

iPhone updates use `ota-vX.Y.Z` tags and the `ota-release` and `ota-lab` prereleases in this repository. The Mac workflows ignore both. See [ota.md](ota.md).

### Release from your own Mac

```sh
xcrun notarytool store-credentials lipsync   # once
echo LIPSYNC_NOTARY_PROFILE=lipsync >> Config/release.local.env
echo APPLE_TEAM_ID=YOURTEAMID >> Config/release.local.env
SPARKLE_PRIVATE_KEY_FILE=/path/to/sparkle.key scripts/release --version 1.0.4
/usr/bin/python3 scripts/lib/publish.py upload .build/lipsync/release
```

Without `--version`, `scripts/release` uses `LIPSYNC_VERSION` from `Config/release.env`. Publishing creates the tag, which starts `release.yml`. If CI has no release secrets, run `gh workflow disable release.yml` before publishing and `gh workflow enable release.yml` afterwards.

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
