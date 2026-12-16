# Development

## Requirements

Use macOS 13 or later and Apple's Command Line Tools. No package manager or third-party runtime is required.

```sh
xcode-select --install
git clone https://github.com/iyk2h/nearclip.git
cd nearclip
python3 scripts/setup-local-signing.py
bash build.sh
open build/NearClip.app
```

The build script creates one universal app for Apple Silicon and Intel. The build uses `SIGNING_IDENTITY`, or the persistent local identity configured below. Without either, an ad-hoc build can run previews and synthetic tests, but cannot read or save real pairing keys. The bundle ID is `dev.nearclip.mac`; changing it can change permission and settings behavior.

## Tests

```sh
bash test.sh
```

Tests use temporary pasteboards and local TCP connections. They do not read or write the general clipboard. Run them in a macOS GUI session with access to local networking and the pasteboard service. Network-restricted sandboxes can block integration tests.

The suite covers text and image round trips, concurrent copies, pause, reconnection, framing limits, authentication, replay, numeric pairing, direct pairing, address validation, shutdown, file consent/integrity/cleanup, screen layout convergence, mouse handoff, watchdog return, and legacy capability negotiation. Intel builds are compiled; runtime tests depend on the host architecture.

On each push and pull request, the macOS tests hold back the final packet of a returning PNG until the pointer is home. They check that the original bytes appear once at the file URL advertised during the drag.

## Preview

```sh
build/NearClip.app/Contents/MacOS/NearClip --preview --light
build/NearClip.app/Contents/MacOS/NearClip --render-preview /tmp/nearclip.png --dark --settings
```

Preview mode uses sample UI state. It does not access the Keychain, general clipboard, or network. Use `--sharing --connected` for the file/mouse page. Use `--nearby`, `--connected`, `--offline`, `--paused`, or `--advanced` for other states. Combine `--connected --paused` to show a paused saved connection.

## Bundled diagnostics

Run the app bundle diagnostics after a build. These use synthetic data, not the general clipboard or saved pairing secrets.

```sh
build/NearClip.app/Contents/MacOS/NearClip --smoke-test
build/NearClip.app/Contents/MacOS/NearClip --lifecycle-smoke
build/NearClip.app/Contents/MacOS/NearClip --update-check
```

The update check contacts only the public GitHub release API and prints the latest tag and whether it is newer; it does not touch the Keychain or clipboard. The first smoke test checks Bonjour, encrypted clipboard/file transfer, and shared layout under the actual app identity. The second checks menu entries, inline mouse expansion, focused settings, pause/resume, input consent, hiding/reopening, stable geometry, and quit cleanup. Both exit when complete. Render and diagnostic modes keep their windows offscreen and use accessory activation so they do not occupy the Dock or steal focus. Tests create native mouse event objects but never post them, install real input hooks, move the system cursor, or request input permissions.

## Release

```sh
bash scripts/package.sh
```

The script creates a DMG with an Applications shortcut, a ZIP, and SHA-256 checksums. Set `SIGNING_IDENTITY` to a Developer ID Application identity to sign. Set `NOTARY_PROFILE` to a stored `notarytool` profile to notarize. Package builds fail if no stable identity is configured. A persistent self-signed beta identity is still unnotarized.

Before publishing, run the tests, inspect light and dark previews, and verify menu-bar controls and quit. Test two physical Macs for discovery, text/image sharing, sleep/wake, and a network change. Record anything that could not be tested. Do not claim two-device coverage from loopback tests.

Tag the tested commit, then attach the packages and checksums to a GitHub prerelease. Do not commit build products, local logs, credentials, addresses, or device identifiers.

## Stable beta signing without Developer ID

```sh
python3 scripts/setup-local-signing.py
bash scripts/package.sh
bash scripts/verify-update-identity.sh /path/to/previous/NearClip.app build/NearClip.app
```

Setup creates one non-extractable signing key in the login Keychain. Only `/usr/bin/codesign` is pre-authorized. Temporary key files are removed; the public certificate and fingerprint go to `~/Library/Application Support/NearClip Signing`. No root trust is added. Keep this Keychain identity; do not generate a new key for each version or on each CI run. Never commit or distribute private keys. A missing or locked configured identity fails the build instead of changing signing identity.

The upgrade check verifies that both app versions satisfy each other’s designated code requirement. This catches the changing `cdhash` requirement from ad-hoc builds. It does not replace testing Accessibility and Input Monitoring on a real Mac. The first migration from an old ad-hoc signature can require approval once. Keep the app ID, Keychain service/account, and install location stable.

Self-signing provides continuity, not Apple trust or notarization. For public Gatekeeper validation, use Developer ID and notarization. See [Apple’s code-signing guide](https://developer.apple.com/library/archive/technotes/tn2206/).

## Source map

| File | Responsibility |
| --- | --- |
| `App.swift` | App lifecycle, window, menu bar, settings |
| `Clipboard.swift` | Pasteboard formats, polling, conflict resolution |
| `Core.swift` | Restricted Keychain helper client, message types, framing, encryption |
| `Helpers/NearClipKeyStore.m` | Stable signed Keychain access, authenticated parent only |
| `Pairing.swift` | Discovery and two-sided numeric pairing |
| `Transport.swift` | Authenticated clipboard sessions and reconnect |
| `Preferences.swift` | Address parsing, saved route model, and pairing access policy |
| `SharingProtocol.swift` | Portable file/mouse message schema and layout state |
| `ScreenArrangementView.swift` | Draggable Mac arrangement canvas and keyboard alternative |
| `MouseGeometry.swift` | Display edge and position calculations |
| `MouseSharing.swift` | Input session state and macOS event adapter |
| `FileTransfer.swift` | Transfer state, background I/O, and safe destination commit |

Pairing and clipboard discovery share `_nearclip._tcp`. Pairing advertisements start with `pair-`; clipboard advertisements start with a group hint. Both peers can dial directly, so duplicate connections use a deterministic device-ID order.

## Keychain helper continuity

Build 16 moves access to the existing pairing item into `Contents/Helpers/NearClipKeyStore`. The helper verifies the live parent’s certificate-bound code requirement and requires private stdin/stdout pipes. The app verifies the helper’s certificate and identifier before launch. Pairing keys never appear in arguments, preferences, or diagnostic output.

Keep `build/keystore-cache` between release builds, or set `NEARCLIP_HELPER_CACHE` to a persistent private build directory. Cache entries are keyed by helper source and signing identity, checked by SHA-256, and signature-verified. Ordinary app edits and version increments reuse the same signed helper bytes. A helper change or new signing identity may require Keychain approval again. Do not re-sign nested helpers during an app-only update. A new build machine must use the same verified helper artifact or validate its hashes before claiming approval continuity.

After initial authorization, run `NearClip.app/Contents/MacOS/NearClip --keychain-check`. This checks the existing item without prompting and prints only success/failure. Use `bash scripts/verify-keychain-update.sh OLD_APP NEW_APP` to check signing requirements, identical helper bytes, and prompt-free reads from both app builds. It does not create, reset, print, or export pairing keys.

For patch builds of the same app version, use a release tag such as `v0.4.3-build17`. The update checker compares the three numeric version components, then the explicit build number. Use the existing `NearClip-VERSION-macOS.dmg` asset name. Keep draft or unvalidated builds unpublished; a local package is not automatically a GitHub release.

## Publish an in-app update

Use the same signing certificate and stable Keychain helper. Increase `CFBundleVersion` for every release, including same-version beta builds. Do not reuse a published build number or replace its assets.

1. Run `bash scripts/package.sh PATH_TO_PACKAGE` and the regression/lifecycle checks.
2. Copy the ZIP and DMG to filenames `NearClip-VERSION-buildBUILD-macOS.zip` and `.dmg` in the package directory. Recreate `SHA256SUMS.txt` for those two files.
3. Commit the reviewed source and release notes.
4. Run `bash scripts/release-update.sh PATH_TO_PACKAGE PATH_TO_RELEASE_NOTES`.

Before publishing, the release script tests the packaged app against a local WebKit attachment field. Run it in an unlocked desktop session on the signing Mac with NearClip's usual input permissions. Leave the pointer still while it runs. The checks cover PNG drops in both directions, a retry after a drag ends, rejection, and cancellation. Each case checks the receiving field and the receipt on the sender. To repeat them independently, run `python3 scripts/check-file-drops.py PATH_TO_PACKAGE/NearClip.app`.

The release script verifies the app signature and public update key, signs the archive and appcast, uploads a GitHub prerelease, then commits and pushes the signed feed. The feed is served from GitHub's raw HTTPS endpoint; no separate server or Pages configuration is required. A failure leaves the previous feed intact. Inspect any draft/release before retrying; the script does not overwrite existing assets.

The `dev.nearclip.updates` keychain account holds the Ed25519 release key. Generate it once with Sparkle's `generate_keys --account dev.nearclip.updates`. Never commit or export the private key into the repository. `sign_update` may need a first-use Keychain approval on the signing Mac. End-user Macs use only the public key.

`prepare-update-test.sh` creates an isolated older bundle with a test-only loopback feed override. Distribution builds do not define `NEARCLIP_UPDATE_TESTING`. Run the test fixture only against synthetic, signed archives. Do not ship it. The production helper accepts no arbitrary feed or target-path arguments.

Unsigned/ad-hoc CI builds can run synthetic diagnostics but intentionally cannot launch the real updater. Production validation includes `--update-component-check` on the main executable and `--configuration-check` on its updater executable.

Release publishing checks package versions, SHA-256 sums, both CPU architectures, and updater component validation before upload. It rejects stale packages.

## Pointer benchmark

Run `bash test.sh build --pointer-benchmark` for the same optimized replay used in macOS CI. It creates native events without posting them. The seven-run median measures local processing of 8,192 decoded moves. Compare like-sized batches on the same runner. The test asserts final position and event count. CI warns if batches of eight take over 120% of the single-event baseline. Measure network latency separately on paired devices.
