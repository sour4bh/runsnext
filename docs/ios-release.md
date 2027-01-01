# iPhone beta and release

The iPhone app targets iOS 26 and later. The native iPhone and Mac apps share a runsnext account, watchlist, and server-side provider connections. The iPhone app is free on the [App Store](https://apps.apple.com/in/app/runsnext/id6840628596), with a default limit of ten watched projects per account. Check beta availability through the [public TestFlight link](https://testflight.apple.com/join/28F4VCQ4). See [TestFlight updates](testflight.md) for internal tester setup and the local archive/upload helper. The helper uploads internal-only builds by default.

## Local development

1. Follow [iOS setup](../ios/README.md) to generate the Xcode project and configure the API origin.
2. Follow [backend setup](../backend/README.md) to configure a development database and provider credentials.
3. Run the shared library tests, backend checks, and an unsigned iOS build. CI runs these without production credentials.

```sh
swift test --package-path Packages/RunsnextCore
swift test --package-path ios
npm --prefix backend run check
npm --prefix backend test
./scripts/generate-ios-project.sh
xcodebuild build-for-testing -project ios/Runsnext.xcodeproj -scheme RunsnextiOS -destination 'generic/platform=iOS Simulator' -derivedDataPath build/ios CODE_SIGNING_ALLOWED=NO
```

An unsigned build verifies compilation, not push delivery, Apple sign-in, widget installation, or App Store readiness. Run the Xcode test scheme on an installed iPhone simulator runtime for iOS unit tests. Real-device checks below require signing and configured services.

## Owner configuration

- Register the app and widget bundle identifiers and App Group under the same Apple Developer team. Enable Sign in with Apple and Push Notifications for the app.
- Create the Apple sign-in key and an APNs signing key. Configure secrets on the backend, never in the app or source repository.
- Set the local iOS team, bundle identifier, App Group, API URL, support URL, and privacy URL using the documented configuration file.
- Create a Vercel project rooted at `backend/` and provision a nearby Neon database. Use separate projects/databases for staging and production.
- Apply the database migration and set the environment variables from the backend example. Set up Vercel integration OAuth with the exact deployed callback URL.
- Use a Vercel plan supporting minute-level cron execution and enable the queue consumers. Monitor function execution, database usage, queue failures, and provider throttling during beta.
- TestFlight and App Store builds use production APNs; local development signing uses the sandbox. Device registrations and Live Activity tokens carry that environment explicitly.

## Acceptance on a signed iPhone

Use a small test repository with a harmless pipeline, a manual approval step, and a Vercel test project.

| Scenario | Expected behavior |
| --- | --- |
| Fresh install | Sign in with Apple, connect a provider, discover projects, and choose watches. |
| Vercel connection | Browser integration OAuth and manual-token setup both work; team projects retain their scope. |
| Initial monitoring | Existing terminal builds appear without generating historical alerts. |
| Build transitions | Running, approval, success, failure, and cancellation are reflected in the dashboard and activity. |
| Actions | Approve, retry, cancel, and branch deployment affect the selected build/project. Repeated requests with one key cannot create a second action. |
| Ambiguous action | An interrupted provider response is shown as uncertain rather than silently retried. |
| App closed | New eligible transitions send a single logical alert; tapping it opens the correct build after authentication. |
| Notifications disabled | Monitoring remains usable and Settings explains permission state. |
| Live Activity | Start from a running build, lock the phone, receive updates, and finish the activity when the build completes. |
| Widgets | Small and medium sizes show selected repository or summary data, a timestamp, and a working deep link. |
| Network lost | Previously loaded content remains readable with stale-data indication; mutations report failure. |
| Expired credentials | The affected connection requests reconnection without exposing credentials or hiding other providers. |
| Sign-out and account deletion | Cached private data disappears. Sign-out unregisters that installation; deletion removes server data and revokes Apple authorization. |
| Accessibility | Large Dynamic Type, VoiceOver, dark mode, Reduce Motion, and increased contrast remain usable. |

Provider polling, APNs, WidgetKit, and ActivityKit are subject to platform limits. Alert timing is not a guaranteed one-minute SLA; show freshness and investigate stale jobs.

## TestFlight to public release

1. Validate the matrix above against staging, then production with dedicated test projects.
2. Archive a Release build with production configuration and upload it through [the TestFlight helper](testflight.md#upload-an-update) or Xcode Organizer. The helper marks uploads for internal testing only; external or public release needs a separate upload with the appropriate export settings.
3. Add TestFlight review instructions, a contact, and a usable review path. External testers require Apple's beta review.
4. Inspect polling lag, duplicate transitions, rejected provider actions, refresh failures, and APNs responses during the beta.
5. Before public submission, publish support/privacy pages, complete App Store privacy disclosures from actual data handling, capture device screenshots, and verify account deletion again.
6. After Apple releases a version, change its number in `backend/app-versions.json` so older copies offer the update. See [App versions](../backend/README.md#app-versions).

Automatic approvals, billing, native log streaming, dedicated iPad layouts, and Mac-account synchronization are outside this beta.
