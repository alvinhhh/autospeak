# Distributing Autospeak for macOS

For direct downloads outside the Mac App Store, share the **notarized disk image** and its SHA-256 checksum. Files marked `LOCAL-TEST` are for development on the build Mac. They are not notarized. Keep the developer app in `dist/Autospeak.app` local, too.

## What recipients need

- macOS 14 or later. The default image contains Apple silicon and Intel binaries for the app, inference helper and llama.cpp. Test the app on each Mac architecture you intend to support.
- A configured [command-line tool](docs/guide.md#command-line-tools) for CLI replies and More Details. Each person uses their own installation and account. The optional 731 MB on-device model downloads separately in setup or Settings → Models.
- Permission to control the editor and read the active window. Each person grants these in Setup. The disk image contains no accounts, message history, model weights or permissions from the build Mac.

## Build from source

Use Xcode with a Swift 6 toolchain and the macOS command-line tools. The initial release uses Xcode 26.3. If an older `install_name_tool` rejects the helper’s `__LINKEDIT` layout, select Xcode 26.3 in Xcode → Settings → Locations. The first build needs the checksum-pinned llama.cpp framework, which SwiftPM can reuse from its cache.

Run these commands from the repository root to build `dist/Autospeak.app` for the current Mac.

~~~sh
swift test
./scripts/bundle-app.sh
~~~

To install the development build, quit Autospeak and run `./scripts/bundle-app.sh --install`. It can replace an ad hoc build or a copy with a [compatible signing identity](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements). If the signatures conflict, the installed app stays in Applications and the new build stays in `dist`.

Use `./scripts/bundle-app.sh --install --replace-signing-identity` only when you intend to switch identities. macOS may keep permission switches enabled for the previous build. See [Repairing permissions](docs/guide.md#setup-still-asks-for-permission).

The model weights download separately. See the [llama.cpp license](LocalModel/Licenses/llama.cpp.txt) and [model license](LocalModel/Licenses/LiquidAI.txt).

## Check the build locally

~~~sh
swift test --jobs 3
swift test -c release --jobs 3 -Xswiftc -Osize
swift test --package-path LocalModel -c release --jobs 3 -Xswiftc -Osize
./scripts/benchmark.sh --check --soak
for check in Tests/Packaging/*.sh; do /bin/bash "$check" || exit 1; done
./scripts/distribute.sh --test
~~~

The last command builds a read-only, LZMA-compressed disk image, mounts it without opening Finder, copies the app to a temporary folder and ejects the image. It compares the copied files and symbolic links with the signed app and verifies the signatures, version, licenses and icon. It rejects bundled model weights and development files.

Before running the app, the verifier checks its bundle identifier, application type and launch executable. For each CPU architecture, it checks linked libraries, search paths and the minimum macOS version in both the binaries and the app’s launch settings. Test on macOS 14 separately to confirm the app runs on the oldest supported system.

The app must offer the installation guide on the mounted image and clear that step after copying. The copy must load its own inference framework, initialize a sampler and produce nine sample renders. The check runs on the build Mac’s processor without downloading weights, reading chats or contacting a provider. Test on both Apple silicon and Intel before advertising support for both. Use `--test --native` for a single-architecture build.

Local builds use an Apple Development certificate if available. To test without accessing a signing identity, run `AUTOSPEAK_SIGN_IDENTITY=- ./scripts/distribute.sh --test --native`. This uses ad hoc signatures, also the default without a development certificate. Only the ad hoc inference helper runs without the hardened runtime because it has no signing team to validate the bundled framework against. Release builds require Developer ID, the hardened runtime and a secure timestamp for the application, helper and framework.

If the local model is installed, copy the verified disk image’s app to a temporary directory and eject the image. Test that copy with the matching source checkout. This leaves Applications and the development build in `dist` untouched.

~~~sh
./scripts/benchmark.sh --app "/path/to/Autospeak.app" --full-offline --soak
~~~

Record the helper’s SHA-256 from the output with the results. The benchmark links the checkout’s core and exercises the selected app’s inference helper. Omitting `--app` selects `dist/Autospeak.app`.

To inspect light, dark and compact versions of the native windows, set `AUTOSPEAK_INTERFACE_PREVIEWS` to an empty output folder in a logged-in Mac session.

~~~sh
preview_dir="$(mktemp -d)"
AUTOSPEAK_INTERFACE_PREVIEWS="$preview_dir" swift test --filter 'InterfaceTests|InstallGuideTests'
open "$preview_dir"
~~~

For an offline check of the three message fields, render fictional chats in an empty directory.

~~~sh
swift build
output="$(mktemp -d)"
.build/debug/AutospeakApp --simulate-render "$output"
open "$output"
~~~

The separate `--simulate-live` mode reads the active chat and uses canned replies. Tab inserts a real draft. To check emoji insertion, focus an empty Discord message field, press Option–R, then Option–Tab once, then Tab. Check that the draft appears once and More Details stays closed. Clear the draft without sending.

See [Performance checks](Benchmarks/README.md) for the offline workloads, local model timings, and idle measurements.

## Update screenshots

The [README](README.md) and [guide](docs/guide.md) use jsDelivr links pinned to the Git commit containing the images. After pushing new PNGs, update the commit in the affected `src` and `srcset` URLs. Check both themes on GitHub and follow the setup link from the release page.

## Set up Apple signing once

1. Use an Apple Developer Program team. Have the Account Holder create a [Developer ID Application certificate](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/). Install it with its private key in the signing Mac’s Keychain. Apple Development and Developer ID Installer certificates cannot sign this release.
2. Run `security find-identity -v -p codesigning`. If more than one Developer ID Application identity is available, set `AUTOSPEAK_SIGN_IDENTITY` to the certificate SHA-1 fingerprint printed for the intended identity.
3. Run `xcrun notarytool store-credentials "Autospeak"` in Terminal and follow Apple’s prompts. Keep the credentials in Keychain. The build reads the profile name only. See Apple’s [notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) and [command-line workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).

## Build a release

Update `CFBundleShortVersionString` and increment `CFBundleVersion` in [Info.plist](scripts/packaging/Info.plist). Keep the bundle identifier and signing team stable for upgrades. Official releases require the same Developer ID team as 0.7.1 (`4CQS5J4848`). The verifier checks the disk image and every architecture of the app, helper and framework before running the mounted app. Local test builds accept development and ad hoc signatures. Commit and push the tested source revision before publishing the corresponding image.

~~~sh
export AUTOSPEAK_NOTARY_PROFILE=Autospeak
./scripts/distribute.sh --release
~~~

This is the **online** step. It uses the Developer ID Application identity to sign the framework, helper and app in that order, with hardened runtime and secure timestamps. It submits an archive of the app to Apple, staples and validates the accepted ticket, and repeats notarization for the signed disk image. It checks the image and the copied app with Gatekeeper. A failed check stops the release. For an invalid submission, use the identifier printed by the command with `xcrun notarytool log SUBMISSION_ID --keychain-profile Autospeak`.

The app ticket, framework links, Applications shortcut and installation instructions must be readable across accounts. Packaging checks them before creating the image and again after mounting it, including when the signing shell uses a private file mask.

Only after a successful release run, take the new `dist/Autospeak-<version>-universal.dmg` and matching `.dmg.sha256`. Keep the checksum beside the image. Verify from the directory containing both files with `shasum -a 256 -c Autospeak-<version>-universal.dmg.sha256`, replacing `<version>` with the version number.

When replacing an existing image, the build keeps the old pair in a hidden `.dmg.publish` folder until the new checksum matches. Use a filesystem that supports hard links. If a build stops and reports that folder, confirm no other build is running. Verify the pair in the folder and the pair in `dist` separately. Keep a verified copy before moving an incomplete pair or removing the folder.

## Verify the release files

Use the SHA-256 recorded on the signing Mac after stapling. Keep both downloaded files in the same directory. The verifier checks the digest and the checksum file before mounting the image. For a release built with `--native`, verify the `arm64` or `x86_64` image on the matching architecture. GitHub release checks expect a universal image.

~~~sh
version=$(plutil -extract CFBundleShortVersionString raw -o - scripts/packaging/Info.plist)
./scripts/verify-release.sh "$HOME/Downloads/Autospeak-$version-universal.dmg" "$EXPECTED_SHA256"
~~~

It checks the signed image and the copied app, including their notarization tickets, shared file permissions, CPU architectures, install locations, local runtime and sample renders. On macOS, the framework symlinks and the Applications shortcut must also be readable by other users. The verifier checks the links themselves and leaves installed apps untouched.

In GitHub Actions, run **Verify macOS release** from main for the matching app version. Leave the release ID and digest blank to build native test images, run the offline test suite and [replay draft edits](Benchmarks/README.md#workloads) in all three simulated editors. Supply both values to verify a signed distribution image, including a draft. GitHub requires push access to read a draft, so the manual job requests that permission. The download step uses the job token for draft files and anonymous HTTPS for published files. Checkout does not persist credentials. The application runs in a separate step without the token in its environment.

Each disposable Mac opens the install guide, installs the app in Applications under a different owner and checks that Launch Services opens **Set Up Autospeak**. For the upgrade test, it downloads the published 0.7.1 disk image and checks its pinned SHA-256 and Developer ID. For a signed release, each app must also satisfy the other’s designated signing requirement. The test then launches 0.7.1 with a [paused profile](Tests/Fixtures/Settings-0.7.1.json).

After replacing 0.7.1, the test requires **Restore Autospeak Access**. That window opens for an existing profile with missing permissions. The installer, setup and recovery windows have the same dimensions, so each check requires a visible window with the expected title. The test also compares saved settings before launch, while the app is open and after it quits.

The hosted Macs start without permissions. Test permission retention separately by upgrading a Mac that already granted access to the signed app. The workflow has no signing credentials and never submits or publishes an image.

Select **Download and test the optional model** to check the full on-device path on Intel and Apple silicon. Each disposable Mac downloads 731 MB, verifies the model and uses the installed helper to replay fictional chats. The test checks replies, draft completions, reuse of cached results and silence after sending. It fails on any attempted cloud fallback. Leave this option off to verify the installer without downloading weights.

## Check before sharing

1. Download the candidate like a recipient would on a separate Mac or fresh macOS account. Leave Gatekeeper enabled. Verify the checksum, open the image, drag Autospeak to Applications, eject and launch from Applications.
2. Check that setup opens paused. Try the example with Tab and Option–Tab, quit after granting screen access, and reopen. Check recovery when the other permission is denied. Select a model, confirm the app list, then enable suggestions. Verify the menu bar shortcut and test open at login in Settings → Setup. Review the [runtime](LocalModel/Licenses/llama.cpp.txt) and [model](LocalModel/Licenses/LiquidAI.txt) licenses for your distribution.
3. Use a fictional conversation and an empty composer. Check Tab, Option–Tab, Escape, Backspace, app switches and an incoming message while a reply is pending. Test each CLI you intend to advertise with a test account before promising provider compatibility. Confirm the optional on-device download on a fresh installation.
4. Quit, replace the app with the candidate and verify that an existing user’s settings survive. Keep the previous signed release for rollback. To roll back, quit Autospeak and replace the app in Applications with the earlier signed copy. Leave the user’s preferences and model directory in place.
5. Share the verified release image and checksum over HTTPS or as release assets accessible to the intended recipients. A private repository requires repository access. After publishing, update the [README](README.md) download and version links and check both while signed out.

Also try opening the app directly from the disk image. **Show in Finder** should reveal the source and destination before any permission request. The guide should update after copying and close when the installed app opens. Check **Quit & Reopen** if macOS requires a restart after a permission change.

On a test account, open each permission pane from setup. Verify that the arrow points into the app list, the switches remain clickable and the guide disappears when access changes. If the app isn’t listed, drag the icon into the list. Confirm that the entry refers to the installed app. For an [old signing identity](docs/guide.md#setup-still-asks-for-permission), check that canceling **Reset Access…** changes nothing and that confirming it leaves the other permission intact.
