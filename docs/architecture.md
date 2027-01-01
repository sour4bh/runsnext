# Architecture and ownership

The backend holds provider credentials, verifies events and saves build changes. In device mode, a visible Mac or iPhone app schedules checks for watched projects without working webhooks. The apps share this schedule through `Packages/RunsnextClient/Sources/RunsnextClient/DeviceChecks.swift`. The same package supplies account transport, cache, build policies, merged repository cards, deploy holds and wire contracts. `RunsnextCore` supplies provider models, deploy environments and repository grouping.

## iOS

| Change | Start here |
| --- | --- |
| Account startup, foreground entry, sign-out, pending links | `ios/Runsnext/App/AppStore.swift` and its focused feature extensions |
| APNs callbacks, Apple authorization, and Live Activities | `ios/Runsnext/App/RunsnextApp.swift` and `ios/Runsnext/Services/Platform/` |
| A screen or a reusable feature component | The owning `ios/Runsnext/Features/<Feature>/UI/` folder |
| Status icons and colors | `ios/Shared/Presentation/BuildStatusPresentation.swift` |
| Widget rendering and App Group persistence | `ios/RunsnextWidgets/` and `ios/Shared/Platform/` |

The app composes platform services. UI code calls the application facade rather than reconstructing startup or foreground service sequences. Platform events are typed and retain cold-start links through one installation-state owner. Portable code has no dependency on SwiftUI, ActivityKit, or app screens, so the same sources run in host tests.

Shared build details contain a summary plus jobs and actions and encode the existing flat API JSON. Widgets read the last saved snapshot from the App Group. The backend continues serving the separate read-only credential for older widgets.

Resource readers share in-flight work. Mutations explicitly invalidate it before asking for fresh data. Account changes invalidate work and select an account-bound cache. Action requests retain immutable parameters and one request identity across retries.

## macOS

The AppKit status item and native workspace window report visibility to the Mac store. The store coalesces reads across visible surfaces and cancels requests when both close. The Mac target owns local push registration, Apple sign-in, and launch at login. Build it with the `RunsnextMac` scheme in the generated Xcode project.

## Backend

| Concern | Owner |
| --- | --- |
| HTTP composition, validation, explicit credential scopes | `src/app.ts` |
| Apple and session authentication | `src/auth.ts` |
| Connection ownership, provider credentials, watch selection/discovery | `src/connections.ts` |
| Provider HTTP formats and typed operations | `src/providers.ts`, `src/providers/contracts.ts` |
| Action idempotency, outcome classification, reconciliation | `src/actions.ts` |
| Conditional workspace, repository projection, activity pagination | `src/workspace.ts`, `src/repositories.ts`, `src/activity.ts` |
| Monitoring settings, provider checks and one-time recovery | `src/polling.ts`, `src/monitor.ts`, `src/history.ts` |
| Signed event receipt, project scope, and monitoring mode | `src/webhooks.ts`, `src/webhook-payload.ts` |
| Observation acceptance, baseline, and terminal-state rules | `src/observations.ts`, `src/monitor.ts` |
| Notification payloads, transactional outbox, delivery state | `src/notifications.ts` |
| APNs HTTP/2 and signing | `src/apns.ts` |
| Dispatch, post-commit publication, recovery and retention | `src/jobs.ts` |
| Vercel queue topics, payloads, retry adapter | `src/queue.ts` |
| Device/widget/Live Activity registration | `src/registrations.ts` |
| Optional Vercel browser authorization | `src/vercel-authorization.ts` |
| Stable database ports versus the Neon/WebSocket adapter | `src/storage.ts`, `src/db.ts` |

The HTTP layer authenticates a request and translates it into a domain operation. Domain code owns its account checks and persisted invariants. Provider adapters receive provider access/project values rather than database rows. Queue entry points call job operations; they do not assemble polling and notification side effects themselves.

Database migrations are forward-only. Production and embedded-database tests discover the same migration set. Tests use stubbed external services and a real embedded PostgreSQL-compatible database, preserving account isolation, leases, idempotency, and outbox behavior without live credentials.

## Verification boundaries

Run the commands in [AGENTS.md](../AGENTS.md). Host tests exercise portable production code; the Xcode target also compiles the native UI and Apple adapters. Compilation does not establish physical-device sign-in, push delivery, widget scheduling, or Live Activity behavior. Those checks remain in the [release checklist](ios-release.md).
