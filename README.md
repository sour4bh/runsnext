<div align="center">
  <img src="ios/Runsnext/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" height="112" alt="runsnext app icon">

  <h1>runsnext</h1>

  <p><strong>Your builds on Mac and iPhone.</strong></p>
  <p>Follow CircleCI builds and Vercel deployments in one workspace.<br>See the branch that needs attention and open its latest run.</p>

  <p>
    <img src="https://img.shields.io/badge/iOS-26%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="Requires iOS 26 or later">
    <img src="https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="Requires macOS 14 or later">
    <img src="https://img.shields.io/badge/Built_with-SwiftUI-147EFB?style=flat-square&logo=swift&logoColor=white" alt="Built with SwiftUI">
    <img src="https://img.shields.io/badge/Status-Developer_preview-F59E0B?style=flat-square" alt="Developer preview">
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-22C55E?style=flat-square" alt="MIT license"></a>
  </p>

  <p>
    <a href="#try-the-preview"><strong>Try the preview</strong></a> ·
    <a href="docs/iphone-install.md">Install on iPhone</a> ·
    <a href="backend/README.md">Backend setup</a> ·
    <a href="docs/ios-release.md">Release checklist</a>
  </p>
</div>

## A clear view of every release

<table>
  <tr>
    <td align="center" width="33%"><a href="docs/images/dashboard.png"><img src="docs/images/dashboard.png" width="240" alt="Projects screen with runs needing attention and a compact watchlist"></a><br><strong>Every project at a glance</strong></td>
    <td align="center" width="33%"><a href="docs/images/project-detail.png"><img src="docs/images/project-detail.png" width="240" alt="Project details with branch statuses and recent runs"></a><br><strong>Follow every branch</strong></td>
    <td align="center" width="33%"><a href="docs/images/build-detail.png"><img src="docs/images/build-detail.png" width="240" alt="Build details with status, duration, and a workflow awaiting approval"></a><br><strong>Keep the workflow moving</strong></td>
  </tr>
  <tr>
    <td align="center" width="33%"><a href="docs/images/activity.png"><img src="docs/images/activity.png" width="240" alt="Activity events grouped by day, showing project, branch, and build status"></a><br><strong>Know what changed</strong></td>
    <td align="center" width="33%"><a href="docs/images/settings.png"><img src="docs/images/settings.png" width="240" alt="Settings with provider connections, notification status, and appearance choices"></a><br><strong>Make it yours</strong></td>
    <td align="center" width="33%"><a href="docs/images/dark-dashboard.png"><img src="docs/images/dark-dashboard.png" width="240" alt="Runs needing attention and the watchlist in dark mode"></a><br><strong>Ready for dark mode</strong></td>
  </tr>
</table>

<p align="center"><sub>Native app screenshots captured on iPhone 17 Pro Simulator running iOS 27.2, using illustrative demo fixtures. Live monitoring requires a configured backend and connected provider accounts.</sub></p>

## One workspace

```mermaid
flowchart LR
    C["CircleCI<br/>Builds & workflows"] -->|Signed events| S["runsnext service<br/>Watch · Detect · Notify"]
    V["Vercel<br/>Deployments"] -->|Signed events| S
    S --> M["Mac<br/>Menu bar · Workspace"]
    S --> I["iPhone<br/>Projects · Branches · Activity"]
    S --> N["APNs<br/>Alerts & Live Activities"]
    I --> W["Widgets<br/>Last saved snapshot"]
    classDef provider fill:#eff6ff,stroke:#3b82f6,color:#172554
    classDef service fill:#172554,stroke:#60a5fa,color:#ffffff
    classDef surface fill:#ecfdf5,stroke:#10b981,color:#064e3b
    class C,V provider
    class S service
    class M,I,N,W surface
```

On Mac, open the menu-bar popover for approvals, failures, and recent runs. Open the full workspace for Projects, Activity, and Settings. On iPhone, Projects shows the same watchlist, organized by repository and branch. Sign in with the same Apple account to share provider connections, watched projects, and notification preferences.

Native lists, grouped forms, system colors, and familiar iPhone navigation keep the focus on your builds. Choose **System**, **Light**, or **Dark** in Settings.

Run the [local demo](#try-the-preview) to explore these screens, or follow the [screenshot guide](docs/screenshots.md) to capture the app on a simulator or your iPhone.

The [native polish review](docs/native-polish-review.md) records the readability, layout, feedback, and accessibility work, with repeatable long-text and empty-workspace scenarios.

## Less checking. More context.

| | What you can do |
| --- | --- |
| **Unified repository cards** | CircleCI workflows and Vercel deployments for the same repository appear together, with PR badges, commit subjects, branch preview links, and live environment badges (`devnet`, `sigma`). |
| **Deploy holds & attention** | Quiet deploy-hold strips keep scheduled deploy gates separate from urgent approvals and failures, with inline **Deploy**, **Reject**, and **Superseded** indicators. |
| **A path from alert to action** | Inspect workflow jobs, commits, authors, and durations. Approve, reject, retry, cancel, deploy a branch with an optional `env` parameter, or arm **server-side auto-approve** for active CircleCI workflows. |
| **Per-project follow mode & alerts** | Choose **All builds** or **My builds only** per project, and configure push alerts for failures, successes, approvals, and build starts. Notification taps open the matching run. |
| **Rich Mac menu bar & workspace** | Search repos and branches (`S`), act inline from the menu-bar popover, copy branch names, open PRs and Vercel previews, or open the full Mac workspace window with zero background polling when closed. |
| **A glance from Home or Lock Screen** | Home Screen widgets show watched-project summaries. Start a Live Activity from a running build to follow its progress on the Lock Screen. |
| **Context when offline** | Read saved summaries and build details with an explicit last-updated time. Refresh your connection before taking an action. |

Set each watched project to **Webhooks** after a verified delivery, or choose **Manual refresh**. CircleCI supports optional signed signals for build starts and approval gates. Follow the [monitoring guide](docs/monitoring.md) for setup and rollout.

## Connect the tools you already use

| Provider | Connect with | Available in the app |
| --- | --- | --- |
| **CircleCI** | Personal API token | Monitor workflows and jobs; approve, retry, cancel, and deploy a branch with an optional `env` parameter. |
| **Vercel** | Personal API token; browser authorization appears only when the integration is configured | Monitor deployments and open the provider dashboard for further actions. |

CircleCI project discovery currently supports followed projects through the legacy GitHub/Bitbucket API, matching the Mac app. See the [backend guide](backend/README.md#account-and-credentials) for connection details and limits.

Once the service is configured:

1. **Sign in with Apple**, then connect CircleCI or Vercel using the service-specific token instructions.
2. **Choose your projects** in the searchable watchlist. The preview defaults to ten watched projects per account.
3. **Set up notifications** now or later. Settings shows provider connection health and flags accounts that need reconnecting.
4. **Follow your releases** from Projects, Activity, widgets, or a running build’s Live Activity.

With [verified webhooks](docs/monitoring.md), the backend sends alerts through APNs even when both apps are closed. In device mode, the app checks other watched projects when you open it and every 15 minutes while it is visible. Manual projects update only on request. Account sessions live in each device's Keychain. iPhone widgets show the last saved account snapshot and its update time.

## Install and test runsnext

The fntune backend is deployed with Apple sign-in and separate Sandbox and Production APNs credentials. Physical-iPhone testing verified sign-in, registration, and real CircleCI builds. An internal TestFlight notification was also confirmed on the iPhone and opened the matching run details. Each verification is a point-in-time check; APNs acceptance alone does not establish delivery.

Install the iPhone app for free from the [App Store](https://apps.apple.com/in/app/runsnext/id6840628596). It requires iOS 26 or later. To check beta availability, open the [public TestFlight link](https://testflight.apple.com/join/28F4VCQ4). The [TestFlight guide](docs/testflight.md) covers beta installation, automatic updates, and the maintainers' script that uploads builds without connecting an iPhone. Run the native interface locally with demo data, or configure your own backend.

With **Xcode 26+**, an **iOS 26+ Simulator**, and **XcodeGen** installed:

```sh
git clone https://github.com/sour4bh/runsnext.git
cd runsnext
./scripts/generate-ios-project.sh
open ios/Runsnext.xcodeproj
```

In Xcode, choose the **RunsnextiOS** scheme and an iPhone simulator. Under **Product → Scheme → Edit Scheme → Run → Arguments**, add `--demo` to the launch arguments, then run. Demo mode uses illustrative fixtures, requires no account or backend, and cannot perform provider actions. It is available only in Debug builds.

Choose **RunsnextMac → My Mac** to build the menu-bar app. For a connected app, follow [app configuration](ios/README.md#open-and-configure) and [backend provisioning](backend/README.md#provisioning-and-release). For signing and distribution, follow the [TestFlight guide](docs/testflight.md).

## Built to be worked on

The native apps share Swift networking, session, cache, and build policies. Each target owns its navigation and Apple platform services.

See the [architecture and ownership map](docs/architecture.md) for where to make a change, and the [refactor decision log](docs/untangle-decisions.md) for the structural decisions and verification evidence.

<details>
<summary><strong>Architecture and repository map</strong></summary>

| Path | Purpose |
| --- | --- |
| `ios/` | SwiftUI iPhone app, WidgetKit extension, ActivityKit integration, and client tests |
| `macos/` | Native menu-bar app, workspace window, and visibility tests |
| `backend/` | TypeScript/Hono API, Neon PostgreSQL migrations, webhooks, Vercel Queues, and APNs |
| `Packages/RunsnextClient/` | Shared API client, account sessions, workspace cache, merged repository cards, deploy holds, and client policies |
| `Packages/RunsnextCore/` | Portable Swift provider models, statuses, deploy environments, and repository grouping |
| `contracts/examples/` | JSON fixtures shared by backend and client tests |
| `assets/app-icon/` | App icon sources; `scripts/generate-app-icon.sh` renders them into both asset catalogs |
| `docs/ios-release.md` | Signing, service setup, and device-validation checklist |

`ios/project.yml` and the checked-in configuration files are the Xcode project's source of truth. Generate the project with `./scripts/generate-ios-project.sh`; the generated project is ignored.

Both apps read a conditional workspace over the `/v1` API. A signed event can update runs, write activity, and queue alerts in one transaction. Provider actions run on the backend with account checks and idempotency keys. See the [API contract](backend/openapi.yaml) and [backend guide](backend/README.md).

</details>

<details>
<summary><strong>Run local checks</strong></summary>

Use a Mac with Xcode 26+, XcodeGen, and Node.js 22.19+.

```sh
swift test --package-path Packages/RunsnextCore
swift test --package-path Packages/RunsnextDesign
swift test --package-path ios
npm --prefix backend ci
npm --prefix backend run check
npm --prefix backend test
./scripts/generate-ios-project.sh
xcodebuild build-for-testing \
  -project ios/Runsnext.xcodeproj \
  -scheme RunsnextiOS \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/ios \
  CODE_SIGNING_ALLOWED=NO
```

Backend tests use embedded PostgreSQL and stub external service boundaries. Local tests and compilation do not establish that Apple sign-in, provider permissions, queues, or APNs work against live services. See the [iOS guide](ios/README.md#build-and-test) for Simulator tests and the [release checklist](docs/ios-release.md) for device validation.

</details>

<details>
<summary><strong>Current boundaries</strong></summary>

- Build history starts from observed runs. Use **Refresh project** to load recent runs from a provider.
- Vercel deployments are read-only in the app (with direct links to branch previews and the Vercel dashboard). Build actions and auto-approve are available for CircleCI.
- Activity history is retained for 30 days by default. Apple controls notification delivery and widget scheduling.

</details>

## License

Built by [fntune](https://github.com/fntune) as a fork of [Build Notifier](https://github.com/anuj-delta/build-notifier-mac), the Mac menu-bar app runsnext grew from. Released under the [MIT License](LICENSE).
