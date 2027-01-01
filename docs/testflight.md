# TestFlight updates

To use the released iPhone app, install runsnext from the [App Store](https://apps.apple.com/in/app/runsnext/id6840628596). To try beta builds, open the [public TestFlight link](https://testflight.apple.com/join/28F4VCQ4) after you install TestFlight. The remaining instructions cover internal testing and the upload script for maintainers.

TestFlight installs runsnext updates over the internet. The iPhone does not need to stay connected to the Mac. A developer still archives and uploads each new build; this repository includes a local release helper that uses the Apple account already signed into Xcode.

## One-time setup

The app uses Apple Developer team `6STBABMQGJ`, app bundle `com.fntune.runsnext`, and widget bundle `com.fntune.runsnext.widgets`. In Xcode Settings → Accounts, sign into the paid team with access to its App Store Connect app. Accept any outstanding Apple agreements in the account before uploading.

Configure `ios/Config/Local.xcconfig` as described in [iOS setup](../ios/README.md). Release builds need the live HTTPS backend and production push registration. TestFlight uses production APNs, so the backend's APNs key must support production for this App ID. Never add Apple private keys, provider tokens, signing certificates, or account passwords to the app or repository.

### Bundle ID move (29 Nov 2026)

The app moved from `com.fntune.buildnotifier.ios` to `com.fntune.runsnext`. An App Store Connect record cannot change its bundle ID, so the move needed a second record:

- The App Store Connect record **runsnext** (Apple ID 6840628596, SKU `runsnext`) holds the iOS and macOS builds from build 1 onward, with the internal group **runsnext Internal**. The earlier record for the old bundle ID is renamed **runsnext legacy** and keeps its old builds.
- Sign in with Apple on `com.fntune.runsnext` is grouped with the primary App ID `com.fntune.buildnotifier.ios`. The backend's Sign in with Apple key belongs to that primary, so it signs client secrets for the new ID without a new key. Do not delete the old App ID.
- The production APNs key is topic specific. Its topics list both bundle IDs; add a topic there if the bundle ID changes again.
- The backend's `APPLE_CLIENT_ID` and `APNS_BUNDLE_ID` are `com.fntune.runsnext`. Builds of the old bundle ID can no longer sign in or receive notifications.

In [App Store Connect](https://appstoreconnect.apple.com/), create the runsnext app record for the registered app bundle if it does not exist. Under TestFlight → Internal Testing, create an internal group, enable **automatic distribution**, and add the owner's App Store Connect user as a tester. The user must have access to this app. Internal testers are App Store Connect users; inviting someone outside that team requires a separate external-testing setup and may require beta review. [Apple's internal tester instructions](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers)

On the iPhone, install Apple's TestFlight app, accept the internal invitation, and install runsnext. Open TestFlight → runsnext and enable **Automatic Updates**. After the first installation, updates arrive through TestFlight without Xcode or a USB connection. Each TestFlight build remains available for 90 days, so upload a fresh build before it expires. [Apple's TestFlight overview](https://developer.apple.com/testflight/)

## Upload an update

Run the normal project checks and signed-device acceptance checks in [iOS release](ios-release.md) for the change. Install XcodeGen (`brew install xcodegen`) and select the full Xcode installation under Xcode Settings → Locations → Command Line Tools.

Choose a build number that has never been uploaded for the current marketing version. The helper accepts a small positive integer from `1` through `9999`; increment it for every upload. The marketing version comes from `MARKETING_VERSION` in `ios/project.yml`. Both the app and widget derive their versions from the same build settings.

```sh
./scripts/release-testflight.sh --build-number 3
```

This regenerates the Xcode project, archives Release for a generic iOS device, validates the archive, and uploads using automatic App Store Connect signing. Xcode can create or update signing assets through the logged-in account. The helper passes no API key or password, and preserves the explicit build number during export. No connected iPhone is needed.

By default the upload is marked **TestFlight internal testing only**, and that binary cannot later be distributed to external testers or the App Store. Add `--external` to upload a build that can join external TestFlight groups after beta review and be submitted to the App Store. [Apple's distribution guide](https://developer.apple.com/documentation/Xcode/distributing-your-app-for-beta-testing-and-releases)

To review the archive before uploading:

```sh
./scripts/release-testflight.sh --build-number 3 --archive-only
./scripts/release-testflight.sh --build-number 3 \
  --upload-archive build/testflight/runsnext-3.xcarchive
```

Use `--archive-path PATH.xcarchive` to choose a different archive location. The helper refuses to overwrite an existing archive. Archives and export records default to ignored `build/testflight/`; keep them until Apple has processed the upload. If an upload fails, inspect the Xcode error and retry with `--upload-archive` after fixing the account or signing problem. If Apple already accepted that build, use a new build number instead.

## Verify the release

The helper checks the app and widget bundle IDs, matching version and build numbers, iPhone-only device family, embedded privacy manifests, valid archive signatures, expected signing team, HTTPS backend configuration, and production push registration. A development-signed archive may have `aps-environment=development`; App Store Connect export re-signs it for distribution. Apple validates the distribution signatures and profiles during export and upload. Archive checks alone do not prove notification delivery.

After upload, wait for Apple processing and resolve any compliance or processing warnings in App Store Connect. Confirm the build is available to the internal group, then install it from TestFlight. Verify Apple sign-in, real project/build loading, widgets, and a new build notification while the app is closed. Tap the notification and confirm it opens that run's details. The backend should have this TestFlight installation registered with the `production` environment.

Automatic tester distribution and automatic iPhone updates are separate settings: the group setting makes an uploaded build available to testers, and the TestFlight setting lets the phone install available updates. Apple processing and device update scheduling can take time.

## Add the Mac build

Add macOS to the existing runsnext record using the same app bundle identifier. Use team `6STBABMQGJ` with Mac provisioning for App Sandbox, the private Keychain group, Sign in with Apple, and APNs. [Apple's platform setup](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms/)

You can archive, validate, and upload the Mac build directly with the release helper (or in Xcode Organizer):

```sh
./scripts/release-testflight.sh --platform macos --build-number 1
```

This validates the bundle identifier, team, App Sandbox, privacy manifest, signing, APNs entitlement, and HTTPS backend configuration before uploading for internal TestFlight. Select the internal TestFlight export after staging and monitoring cutover pass.

Before distribution, sign in independently on both platforms with the same Apple account. Change a watch from either device and reopen or refresh the other to check it appears there. Verify production alerts reach both devices while closed, then tap each notification and check that it opens the same run. Test keyboard-only navigation, VoiceOver, large text on iPhone, Dark Mode, and recovery after disconnecting each device from the network.

Record a 30-minute Release trace with the Mac popover and window closed and the iPhone locked. Check for zero app-scheduled HTTP requests, repeating timers, cache writes, and animation during the idle window. Record the test versions and results alongside [backend cutover](monitoring.md#staging-and-cutover).
