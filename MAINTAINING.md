# Maintaining Orbit by hand

Run these commands from the folder containing `Orbit.xcodeproj`. Replace uppercase placeholders
with your own values. Orbit keeps its signing, storage and pairing separate from Luna.

[Setup](#setup) · [Phone](#install-on-iphone-or-ipad) · [Mac](#install-orbit-mac) · [Build flags](#build-flags) · [Tests](#tests) · [App Store](#ios-archives-and-app-store-connect) · [DMGs](#mac-downloads) · [Maintenance](#routine-maintenance)

| Goal | Use | Result |
| --- | --- | --- |
| Run the editor on a device | `Orbit` → your iPhone or iPad | Orbit with Share and Widget extensions |
| Update the installed Mac app | `OrbitMac` → My Mac | Rebuilds committed source and replaces `~/Applications/Orbit Mac.app` |
| Compile the native Mac target | `OrbitMacBuild` | `OrbitMacClient.app` for development checks |
| Inspect a packaged copy | `./scripts/build_and_run.sh --build-only` | Separate `dist/Orbit Mac.app` with helper, phone source and setup resources |
| Distribute Orbit today | [Mac download](#mac-downloads) | A signed DMG whose wizard installs the phone client with the owner’s Apple account |

## Setup

For a guided first install, run `./scripts/install.sh` from a permanent checkout on the Mac as the
logged-in user. Follow the native setup prompts. For an existing installation, use the checkout
recorded under `sourceRoot` in `~/.orbit/mac-installation.json`. Reuse the original certificate,
local config and state folder.

For manual development on Apple silicon, use macOS 15+ and full Xcode 26.2 or newer with support
for your device. For a shared Luna and Orbit setup, select Xcode 27.2. Open Xcode, finish first
launch, install the iOS platform and a simulator, and select Xcode in Settings → Locations →
Command Line Tools. Add your account in Settings → Accounts. A Personal Team works for the standard
development install.

Install Rust with rustup. With Homebrew available, prepare the rest of the tools and generate the
project.

```sh
xcodebuild -version
brew install go xcodegen python
rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
./scripts/bootstrap.sh
```

Bootstrap prepares the Go transport, device library, Rust transport and Swift dependencies. It also
runs XcodeGen, records the checkout and creates `Config/Local.xcconfig` if missing. Use XcodeGen
2.44 or later. If `xcodebuild -version` reports standalone Command Line Tools, select the full
Xcode app under Locations or set `DEVELOPER_DIR` to its `Contents/Developer` directory.

- **New app identity** — replace the sample `ORBIT_BUNDLE_PREFIX` with a unique reverse-DNS prefix
  and `DEVELOPMENT_TEAM` with the 10-character ID from Xcode. The default phone and Mac IDs append
  `.ios` and `.mac`.
- **Existing installation** — preserve the original ignored file, including any
  `ORBIT_IOS_BUNDLE_IDENTIFIER` override. Copy it privately into a new worktree. Never use a sample
  identity, override the team on the command line or commit this file. A different ID can create a
  second app and strand existing drafts and pairing data.

Run `python3 scripts/local_identity.py`. Success is silent. Resolve a missing or placeholder value
before building either client, including Simulator. Then `open Orbit.xcodeproj`.

## Install on iPhone or iPad

1. Connect an unlocked iOS/iPadOS 26+ device by USB. Accept Trust, enable Settings → Privacy &
   Security → Developer Mode and finish pairing in Xcode’s Devices and Simulators window.
2. Choose **Orbit** and the named device. Check automatic signing on `Orbit`, `OrbitShareExtension`
   and `OrbitWidgetExtension`. The extensions use the phone ID plus `.share` and `.widgets`. Keep
   the shared Keychain group from the entitlements files. The default project requires neither App
   Groups nor iCloud.
3. Press ⌘R. If iOS asks, trust the developer under Settings → General → VPN & Device Management.
   Open the app and check that an existing draft survives. For updates, install over the existing
   app.

For Terminal, copy the hardware UDID from Xcode and the matching CoreDevice identifier from
`xcrun devicectl list devices`. This builds, then installs on success. Tap the icon to open it.

```sh
CONFIG=Debug
UDID='HARDWARE_UDID'
DEVICE='COREDEVICE_IDENTIFIER'
DD="$HOME/Library/Developer/Xcode/DerivedData/OrbitManual"
xcodebuild build -project Orbit.xcodeproj -scheme Orbit \
  -configuration "$CONFIG" -destination "platform=iOS,id=$UDID" \
  -derivedDataPath "$DD" -allowProvisioningUpdates &&
xcrun devicectl device install app --device "$DEVICE" \
  "$DD/Build/Products/$CONFIG-iphoneos/Orbit.app"
```

Use native Xcode or CoreDevice deployment. Never install, launch or use WebDriverAgent or
WebDriverAgentRunner on a phone. Run automated UI tests on Simulator.

## Install Orbit Mac

**Commit the changes you want to run first.** The Mac installer reads the current commit in a
detached worktree. Xcode’s OrbitMac Run action and Orbit’s own rebuild command use that installer.
Finish active phone jobs first.

```sh
git status --short
git log -1 --oneline
security find-identity -v -p codesigning
./scripts/build_and_run.sh
```

If several Apple Development certificates match on **first install**, prefix the last command with
`ORBIT_MAC_SIGNING_IDENTITY='EXACT_NAME_OR_SHA1'`. Updates pin the installed bundle ID, path,
source, state root and certificate. If verification fails, recover the original identity in
Keychain and check the registered source path. Keep `~/.orbit` and the installation record intact.

```sh
APP="$HOME/Applications/Orbit Mac.app"
codesign --verify --deep --strict "$APP"
codesign -dv --verbose=2 "$APP"
plutil -extract OrbitRevision raw -o - "$APP/Contents/Info.plist"
git rev-parse HEAD
```

The two revisions should match. Check that the running app reopened and can show the saved app
list. `--install-only` replaces the installed copy without opening it. `--build-only` writes a
separate review copy under `dist/`.

**Pair once.** Allow Local Network on both devices and folder access on the Mac. Start on the same
Wi-Fi. Choose **Connect a Phone** on Mac, then **More → Mac → Connect a Mac** on the phone. Paste
the code, compare the phone ID and approve on Mac. Open a trusted project and try a build. Confirm
the expected revision is installed on the phone. A successful compile or a connected pipe alone
cannot confirm installation. See [connection options](docs/pipes.md) for remote access.

## Build flags

**Phone.** The shared Orbit scheme uses Debug for Run and Test, Release for Archive. In Xcode
choose Product → Scheme → Edit Scheme → Run → Info → Build Configuration, select Release and run.
Switch back to Debug afterward. In Terminal use `CONFIG=Release` in the device block. Keep Archive
on Release.

```swift
func buildStatus(revision: String) -> String {
    #if DEBUG
    return "Built \(revision)"
    #else
    return "Built"
    #endif
}
```

Swift includes only the selected branch. Use `#if !DEBUG` for Release-only code under the normal
configurations. Orbit defines no automatic `APP_STORE` condition. Local Release, TestFlight and App
Store archives normally take the same branch. For preview code that should only run on a Debug
simulator, see [OrbitTargetBuildPreview.swift](Apps/Orbit/OrbitTargetBuildPreview.swift).

**One optional flag.** Put this inside a function in the phone target. `TRACE_SYNC` is an example name.

```swift
#if DEBUG && TRACE_SYNC
print("Sync started")
#endif
```

```sh
xcodebuild build -project Orbit.xcodeproj -scheme Orbit \
  -destination 'generic/platform=iOS Simulator' -configuration Debug \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) TRACE_SYNC'
```

Omit the final argument and preceding backslash to turn it off. The same argument works before `&&`
in the device command. Single quotes preserve `$(inherited)` and the existing compiler conditions.
Replace `build` with `-showBuildSettings` to inspect `SWIFT_ACTIVE_COMPILATION_CONDITIONS`. Check
the compiler invocation for the specific module in Xcode’s Report navigator.

For a lasting target setting, edit [project.yml](project.yml) under the owning target’s `settings`,
alongside `base`. Regenerate with `xcodegen generate`. Remove the entry and regenerate to turn it
off. Direct project edits can disappear on regeneration.

```yaml
configs:
  Debug:
    SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) TRACE_SYNC"
```

For code under `Sources/` compiled by SwiftPM, add
`swiftSettings: [.define("TRACE_SYNC", .when(configuration: .debug))]` to the owning target in
[Package.swift](Package.swift), merging existing settings. Remove the define to turn it off. An app
target setting alone does not configure a package or extension. For one run use
`swift test -Xswiftc -DTRACE_SYNC`.

### Mac compilation

Compare the actual SwiftPM product with and without `DEBUG` using these compile checks. Neither
installs the client.

```sh
swift build -c debug --product OrbitMacApp
swift build -c release --product OrbitMacApp
```

The packaged app needs special attention. [package_mac_app.sh](scripts/package_mac_app.sh)
currently uses SwiftPM’s default Debug configuration for both the product and `--show-bin-path`.
**`package_dmg.sh --release` changes signing and notarization, and still packages Debug code.** The
OrbitMac Xcode scheme also delegates to this script. To ship optimized code with `DEBUG` off,
change both Swift invocations in the packaging script to pass `-c release` when
`ORBIT_DISTRIBUTION_MODE` is `--release` and `-c debug` otherwise. Commit the change, rebuild, and
verify the build log and product directory before publishing. Changing just one invocation risks
packaging an old binary.

### Optional phone tunnel

`ORBIT_LOCAL_TUNNEL` selects a different phone project in either configuration. With Network
Extension provisioning for the app and tunnel, run
`xcodegen generate --spec project.remote-install.yml` and open `OrbitRemoteInstall.xcodeproj`. The
[spec](project.remote-install.yml) adds the extension, entitlements and flag together. Reopen
`Orbit.xcodeproj` for the standard build. Defining the flag alone leaves out the extension.

### If only distribution archives should differ

For a deliberate split between local Release and store archives, introduce a new condition such as
`ORBIT_STORE`. In the `asc xcode archive` example below, insert this line just above the line
containing `--xcodebuild-flag=-allowProvisioningUpdates`. Keep the trailing backslash.

```text
  '--xcodebuild-flag=SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ORBIT_STORE' \
```

Use it in the app target, for example to omit a local diagnostic.

```swift
#if ORBIT_STORE && !DEBUG
let showLocalDiagnostics = false
#else
let showLocalDiagnostics = true
#endif
```

Omit the argument for the ordinary build. For Xcode Organizer builds, use the YAML example above
with `Release` and `ORBIT_STORE`, then regenerate before archiving. That also affects local Release
runs until removed. Check the archive build log for the condition and test the exact archive
through TestFlight. If you use a store condition, include it consistently on every distribution
build. Exporting an existing archive cannot change compiled code.

## Tests

After setup, run the host suites and both client checks from the repository root. Stop on any
failure. The packaged Mac check uses committed code.

```sh
swift test
python3 -m unittest discover -s Tests/Python -v
go -C Transport/Go test -race -count=1 ./...
go -C tools/apple-adapter test -race -count=1 ./...
go -C tools/apple-adapter vet ./...
xcodebuild build -project Orbit.xcodeproj -scheme Orbit \
  -configuration Debug -destination 'generic/platform=iOS Simulator'
./scripts/build_and_run.sh --build-only
```

For simulator tests, use ⌘U with **OrbitMonitor** for the build monitor or **Orbit** for UI tests.
In Terminal choose an available iOS 26+ simulator UDID.

```sh
xcrun simctl list devices available
SIM='SIMULATOR_UDID'
xcodebuild test -project Orbit.xcodeproj -scheme OrbitMonitor \
  -destination "platform=iOS Simulator,id=$SIM"
xcodebuild test -project Orbit.xcodeproj -scheme Orbit \
  -destination "platform=iOS Simulator,id=$SIM"
```

For a focused Swift run try `swift test --filter OrbitSetupTests`. For installer, editor or relay
changes use `scripts/test_setup_installer.sh`, `scripts/test_code_intelligence.sh` or
`scripts/iroh/test_relay_policy.sh` respectively. [Testing](docs/testing.md) covers fixtures and
expected results. Keep real phones and Apple sign-in out of unattended tests.

Before a release, manually check fresh setup and an in-place update. Reopen an edited file, import
a trusted widget, check its permissions, reconnect both clients and verify a phone install by
revision and profile expiry. For changes to refresh, also test interruption and recovery with a
disposable target.

## iOS archives and App Store Connect

Orbit currently distributes the phone app through personal development signing. The project has a
Release archive action, but no separate App Store edition. Before treating an archive as a
submission candidate, review installation, phone-side signing and refresh, downloadable scripts,
background work and entitlements against
[Apple’s review guidelines](https://developer.apple.com/app-store/review/guidelines/) including
2.5.2. Resolve any incompatible behavior and test that build. Switching to Release alone leaves
these features in place.

1. Use the standard `Orbit.xcodeproj` and the owning Apple Developer Program team. Verify the phone
   bundle ID matches the App Store Connect record. Check distribution provisioning for the app,
   Share, Widget and their Keychain groups.
2. Set `MARKETING_VERSION` and a unique `CURRENT_PROJECT_VERSION` in `project.yml`, run
   `xcodegen generate`, review the generated changes and commit. Check the app and extension
   versions agree. Run the tests and the Release device check.
3. Select **Orbit → Any iOS Device**. Check Edit Scheme → Archive → Release. Choose
   **Product → Archive**. In Organizer verify the version, build, team and bundle ID, then
   **Validate App**. Save the archive and dSYMs. For a local IPA, use custom distribution with
   **App Store Connect → Export**.
4. When ready to upload, choose **Distribute App → App Store Connect → Upload**. For a build
   intended for review, avoid internal-only distribution. Wait for
   [processing](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/),
   resolve compliance questions and check the TestFlight install. Complete privacy, metadata,
   screenshots and review instructions before selecting the build and submitting it for review.

Optional Terminal equivalent for creating a local archive with `asc`. This stops before validation
and upload.

```sh
ARCHIVE="$HOME/Desktop/Orbit-$(date +%Y%m%d-%H%M%S).xcarchive"
asc xcode archive --project Orbit.xcodeproj --scheme Orbit \
  --configuration Release --archive-path "$ARCHIVE" \
  --xcodebuild-flag=-destination --xcodebuild-flag=generic/platform=iOS \
  --xcodebuild-flag=-allowProvisioningUpdates && open "$ARCHIVE"
```

Orbit Mac can also deploy **registered projects** to an internal TestFlight group. That workflow
uses a Release archive and uploads it. Check the selected project, App Store Connect app ID, group
and build number before starting it. Routine device jobs use Debug.

## Mac downloads

Orbit Mac uses a [Developer ID download](https://developer.apple.com/developer-id/). Its native
target disables App Sandbox and depends on build tools, filesystem access and installation helpers.
Check [Mac App Store guideline 2.4.5](https://developer.apple.com/app-store/review/guidelines/)
before planning a sandboxed version. See [distribution details](docs/distribution.md).

1. Review the Mac version and build in the plist generated by `scripts/package_mac_app.sh`,
   independently of `project.yml`. Resolve the [packaging configuration](#mac-compilation) before
   relying on Release behavior. Commit the intended source, refresh native artifacts and finish the
   tests.
2. For a local inspection DMG, run the first command below with an exact Apple Development
   certificate. Inspect `dist/Orbit-review.dmg`. The bundled phone project should contain the
   intended committed revision and native archives.
3. For public distribution, use the second command with a **Developer ID Application** certificate
   name and a configured `notarytool` Keychain profile. This sends the app and DMG to Apple for
   notarization.

```sh
ORBIT_MAC_SIGNING_IDENTITY='EXACT_APPLE_DEVELOPMENT_NAME_OR_SHA1' \
  ./scripts/package_dmg.sh --review
```

```sh
ORBIT_MAC_SIGNING_IDENTITY='Developer ID Application: EXACT NAME (TEAM_ID)' \
ORBIT_NOTARY_PROFILE='KEYCHAIN_PROFILE' \
  ./scripts/package_dmg.sh --release
```

Wait for signature, Gatekeeper and stapling checks. Verify `dist/Orbit-release.dmg` and its
checksum with `(cd dist && shasum -a 256 -c Orbit-release.dmg.sha256)`. Test the wizard on a clean
Mac before hosting it. The executable targets the build host architecture. Keep the public signing
identity separate from the installed development client.

## Routine maintenance

For a build failure, open the job log and identify the first failed step. Check the selected Xcode,
source revision and target scheme before changing signing. For a successful build that never
reaches the phone, check trust, Developer Mode, device reachability and the installation result.
Keep the last working client available while diagnosing an update.

- **Source and generation.** Edit app shells in `Apps/`, shared Swift targets in `Sources/` and
  project configuration in `project.yml`. Regenerate after changes to file membership or targets.
  Review the project, schemes and plists together. Keep [architecture](docs/architecture.md),
  [tests](docs/testing.md) and [notices](THIRD_PARTY_NOTICES.md) current.
- **Native dependencies.** Bootstrap skips an existing OrbitNet framework. After editing
  `Transport/Go` run `./scripts/build_transport.sh` explicitly. For device library or Iroh pin
  changes run `python3 scripts/bootstrap_refresh.py` or
  `scripts/iroh/build_iroh_direct.sh Vendor/IrohDirect`. Check Swift and Go lockfile diffs. Keep
  generated frameworks out of Git.
- **Install health.** Check profile lifetime and the latest confirmed installation before expiry.
  The free-account schedule defaults to 144 hours. Keep the Mac awake, logged in and reachable for
  scheduled builds. [Phone-only refresh](docs/local-refresh.md) renews a cached build. Source
  changes need a new build. Reconcile an interrupted job before retrying.
- **Private state.** Protect `~/.orbit`, drafts, signing keys and pairing records. Keep secrets out
  of tickets, logs, Git and DMGs. Diagnose using [client logs](README.md#client-logs) before
  resetting anything. Never delete the app or pairing state as a routine rebuild step.
