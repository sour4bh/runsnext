# runsnext backend

TypeScript/Hono API for the Mac and iPhone apps, with Neon PostgreSQL, signed provider webhooks, Vercel Queues, Apple authentication, and APNs delivery. The fntune deployment uses Vercel and a dedicated Neon database. Keep Apple keys and local environment files outside Git.

## Local development

Use Node.js 22.19 or later. From `backend/`:

```sh
npm ci
cp .env.example .env.local
# Populate .env.local with the development configuration.
npm run migrate
npm run dev
```

`npm run check` type-checks every API, worker and test. `npm test` runs integration tests against embedded PostgreSQL (PGlite); no external account or database is required. Tests exercise the real SQL schema and transactions with provider/Apple/APNs network boundaries stubbed. They do not establish that live signing, provider permissions, queues, or push delivery work.

`openapi.yaml` is the API contract (JSON syntax, valid YAML 1.2). IDs are opaque, dates are ISO 8601, and error bodies are `{error:{code,message}}`. All normal API routes require an account bearer token. Apple login, refresh/logout, and the OAuth callback have their own credential checks. Native clients use HTTPS and do not require CORS.

## Code map

| Change | Owner |
| --- | --- |
| HTTP validation and authentication requirements | `src/app.ts`; every private route names its session or widget middleware |
| Saved credentials, reconnect, project discovery, watching | `src/connections.ts` |
| Provider request contracts and HTTP translation | `src/providers/contracts.ts`, `src/providers.ts` |
| Idempotent commands and outcome reconciliation | `src/actions.ts` |
| Account-scoped dashboard and activity reads | `src/repositories.ts`, `src/activity.ts` |
| Poll leases, observations, and baseline rules | `src/monitor.ts` |
| Notification payloads, outbox delivery, registrations | `src/notifications.ts`, `src/registrations.ts`; APNs transport in `src/apns.ts` |
| Scheduled jobs and queue wire protocol | `src/jobs.ts`, `src/queue.ts`; platform entry points in `api/` |

`src/migrations.ts` discovers the same ordered migrations for production and embedded test databases. `/v1/projects` reports `watchLimit` from the policy enforced by watch mutations. A provider authentication failure marks only the credential version used by that request, so a late failure cannot revoke a newer replacement. A denied CircleCI project, run, or action leaves monitoring active when the token still works. A CircleCI `401` pauses the connection only if the identity endpoint also returns `401`. Opening a run on a paused CircleCI connection checks the saved token with the identity endpoint and resumes monitoring when the check succeeds.

## Account and credentials

The iOS client generates a cryptographically random raw nonce, gives its SHA-256 hex digest to Sign in with Apple, and sends the raw nonce, identity token, and authorization code to `/v1/auth/apple`. The server checks Apple's JWKS, issuer, client ID, nonce, expiry, and token age. It also verifies the exchanged authorization-code identity belongs to the same Apple subject and nonce. Identity tokens are consumed once in the database, so a lost login response requires a new Apple authorization.

Access sessions expire after 15 minutes. Refresh tokens rotate atomically, expire after 30 days, and are stored as SHA-256 digests. Clients must serialize refresh attempts. A refresh revokes the preceding access session immediately. Account deletion first revokes the encrypted Apple refresh token, then cascades account data, provider credentials, sessions, events, device registrations, widget credentials, and activities. Failed Apple revocation preserves the account so deletion can be retried.

Provider tokens and Apple refresh tokens use AES-256-GCM with account/connection-bound authenticated data. Keep `CREDENTIAL_ENCRYPTION_KEY` outside the database in the deployment's secret configuration, independently generated from `SESSION_SIGNING_KEY`. Back up the encryption key securely; replacing it without re-encrypting existing rows invalidates stored credentials. Provider payloads and secrets are never logged or returned to clients.

APNs uses `APNS_KEY_ID` and `APNS_PRIVATE_KEY` by default. If this key is Sandbox-only, configure `APNS_PRODUCTION_KEY_ID` and `APNS_PRODUCTION_PRIVATE_KEY` together for TestFlight and App Store notifications. Production registrations use that override; Sandbox registrations continue using the default pair. Leave both override variables unset when the default key supports both environments. An incomplete override fails rather than silently using the wrong credential. Signing tokens are cached separately by environment and credential. These APNs settings do not replace `APPLE_KEY_ID` or `APPLE_PRIVATE_KEY`, which authenticate Sign in with Apple.

Vercel supports manual API tokens and integration installation OAuth. Register the exact callback `PUBLIC_BASE_URL/v1/connections/vercel/oauth/callback`; enable read access for projects, deployments, teams and user identity as needed by the token's scope. The app starts the external installation flow, and a single-use, ten-minute state binds the callback to its initiating account. Saved tokens never appear in callback URLs. Manual tokens enumerate the personal account and available teams; OAuth team installations use the returned team scope.

CircleCI uses a personal API token and currently discovers legacy followed GitHub/Bitbucket projects through API v1.1, matching the Mac app. Workflow reads/actions use API v2. CircleCI's newer GitHub App/API v3 project-discovery flow is not included in this beta. Ensure required projects are followed in CircleCI.

## Monitoring and actions

Webhooks are shared: one source per provider, remote project and kind (`webhook_sources`), with a subscription for each watched project (`webhook_subscriptions`). The endpoint `/v1/webhooks/{sourceId}` verifies the signature and remote project, saves one receipt keyed by provider event ID, and queues one delivery per subscribed watched project (`webhook_deliveries`). Each delivery reads the run again with that project's own token: a 401 marks the connection for reconnecting, while a 403, a 404 or a run from another Vercel team is processed with no observations. Changed states create activity and notification outbox rows in the same transaction. Push work is published after commit, with delayed retries and hourly recovery. Outside device mode, the hourly job also reads a webhook project again when one of its runs has been queued or running for an hour without an update, in case the finishing event was lost or arrived as the project switched to webhooks.

`PUT /v1/projects/{id}/monitoring` with `webhook` reuses a shared source if one exists. Otherwise the server registers the provider webhook with the requesting account's token (CircleCI API v2 `/api/v2/webhook`, Vercel `/v1/webhooks` in the project's team), and the project keeps polling with `pending: true` until verification. With app checks enabled, each subscriber must confirm its own delivery. A provider refusal (a 4xx other than 429) returns 409 `webhook_setup_required` with a message for the person and leaves the manual `POST /v1/projects/{id}/hooks` flow available. Registration needs `PUBLIC_BASE_URL` for the delivery URL. `POST /v1/monitoring/webhooks` runs the same flow for every watched project and returns one outcome each. When a source loses its last subscriber, the server deletes the remote webhook with the registering connection's token, else the leaving project's; a refused deletion is recorded on the source and the row kept. Configure and verify webhook coverage in [Project monitoring](../docs/monitoring.md).

The conditional `GET /v1/workspace` reads the saved catalog, connection health, watchlist, and bounded dashboard. The matching account ETag skips the dashboard query work. Updated workspaces include the latest observed build update time. Catalog discovery runs on connection, reconnection, or explicit refresh. The workspace projection includes up to thirty builds per watched project.

For a new deployment, use `RUNSNEXT_LEGACY_POLLING=device` to let visible apps check watched projects without verified webhooks. An authenticated app sends one `POST /v1/monitoring/check` for the account. The server uses its saved provider tokens. The first successful check establishes a silent baseline. Manual watches require **Refresh project**. The default watch limit is ten per account.

For an upgrade, keep the existing schedule until every fallback watch has a successful device check. Follow the [monitoring rollout](../docs/monitoring.md#staging-and-cutover) for migration 013, the transition setting, the readiness checks and rollback.

CircleCI approval revalidates the specific pending job immediately before the request. If CircleCI denies an automatic approval, runsnext skips that gate until auto-approval is turned off and armed again. Other gates remain eligible. Cancel, retry (whole workflow), and branch deployment are also revalidated against current provider access. The optional deployment environment is passed as the `env` pipeline parameter only when supplied. Vercel deployments are read-only and link to the provider dashboard.

Every action requires an `Idempotency-Key`. Reusing a key with the same input returns the saved result. The API rejects different input under that key. Network or server errors after dispatch are saved as `uncertain`. Approval and cancellation can reconcile from subsequent job or workflow evidence. Inspect provider state before intentionally repeating an uncertain retry or deployment. `/v1/actions/{id}` exposes the outcome. The API treats pending requests older than five minutes as uncertain and hourly recovery persists that state.

Activity events and push outbox data are retained for 30 days. Completed builds older than 30 days and action records older than 30 days are removed during maintenance. APNs delivery retries with persisted backoff, gives up after ten attempts, and discards invalid/rotated registrations. Monitor unsent outbox rows with `attempts >= 10`, project `last_error`/`failure_count`, stale project leases, and `actions.status='uncertain'` in operational dashboards. APNs is at-least-once: a crash after successful send but before marking delivery can resend; stable APNs IDs/collapse IDs limit visible duplication.

Live Activity registration accepts a device ActivityKit push token for an owned build. Updates use the agreed numeric Unix-second content state `{status,branch,projectName,updatedAt}` and end on completion. Expired registrations are removed after eight hours. Notification links use `runsnext://build?id=...` and also include `buildId` directly.

Current widgets display an account-scoped snapshot saved by the iPhone app. The separate 90-day read-only credential contract remains available for earlier iPhone builds. `POST /v1/widgets/token` issues or rotates a credential for `GET /v1/widgets/summary`. Device unregistration and account deletion revoke it.

## Provisioning and release

1. Create a Vercel project with root directory `backend` and Node.js 24. Keep staging and production separate. The temporary legacy schedule requires every-minute cron support.
2. Connect a Neon database in the same region (`iad1` by default), set environment values, and run `npm run migrate` for each environment. Production builds apply forward-only migrations under a database lock before deployment. Preview builds never apply migrations; provision a separate database before testing schema changes in preview.
3. Configure Sign in with Apple for the iOS bundle identifier; supply its signing key, key ID, and team ID. Configure the app's Push Notifications capability and an APNs signing key. Use the matching sandbox/production registration environment.
4. Set the iOS backend URL, bundle ID, team, App Group and shared Keychain identifiers consistently. Vercel API tokens work without an integration. For optional browser authorization, register the Vercel integration and callback, then enable the client flag described in [iOS configuration](../ios/README.md#open-and-configure).
5. Link the staging Vercel project locally and pull its environment before testing queue publishing (`vercel link`, `vercel env pull .env.local`). `vercel.json` registers the event, poll, and push consumers and the maintenance schedules. The queue SDK validates platform delivery.
6. Deploy staging, verify `/health`, complete real Apple login, both provider connections, project watching, actions against a disposable project, and notifications/Live Activities on a physical phone. Confirm invalid credentials show reconnect state and account deletion removes data.
7. Review the [rate limits](#rate-limits) for the expected testers, costs, database backups, the [privacy and support pages](#public-pages), and APNs monitoring. Then distribute via TestFlight.

The local tests and type checks are complete; live Apple/Vercel/Neon/APNs integration and physical-device delivery require the owner's service registrations and credentials.

### App versions

`GET /v1/app-versions` returns the App Store ID and update versions for iPhone and Mac without a session. When `ASC_ISSUER_ID`, `ASC_KEY_ID`, and `ASC_PRIVATE_KEY` are configured, the server queries the App Store Connect API for the newest `READY_FOR_SALE` App Store versions and `IN_BETA_TESTING` TestFlight builds (`ASC_TESTFLIGHT_CHANNEL` defaults to `external`; set `internal` or `any` to include internal-only builds), caches the result in Postgres for five minutes, and falls back to `app-versions.json` if Apple is unavailable or the key is not configured. Without ASC credentials, `app-versions.json` is served directly. The response is cached for up to five minutes.

## Rate limits

The API counts requests in fixed windows stored in the `rate_limits` table, because serverless instances share no memory. Sign-in, session refresh, logout, and the Vercel OAuth callback count per client address, read from `x-forwarded-for` (first entry) or `x-real-ip` as Vercel sets them. Every other `POST`, `PUT`, and `DELETE` route counts per authenticated account after the session check, before any provider or database work. Account deletion has its own, stricter bucket. Signed webhook ingress (`/v1/webhooks/{id}`) and the cron and queue entry points in `api/` are not user-rate-limited; they have their own credentials.

| Policy | Key | Default | Variables |
| --- | --- | --- | --- |
| Sign-in (`POST /v1/auth/apple`) | Client address | 20 per 10 minutes | `RATE_LIMIT_SIGN_IN_MAX`, `RATE_LIMIT_SIGN_IN_WINDOW_SECONDS` |
| Session (refresh, logout, OAuth callback) | Client address | 120 per 10 minutes | `RATE_LIMIT_SESSION_MAX`, `RATE_LIMIT_SESSION_WINDOW_SECONDS` |
| Writes (actions, deploys, auto-approve, connections, monitoring, watchlist, refreshes, registrations, preferences, widget tokens) | Account | 120 per minute | `RATE_LIMIT_WRITE_MAX`, `RATE_LIMIT_WRITE_WINDOW_SECONDS` |
| Account deletion | Account | 5 per hour | `RATE_LIMIT_ACCOUNT_DELETION_MAX`, `RATE_LIMIT_ACCOUNT_DELETION_WINDOW_SECONDS` |

Values must be positive whole numbers; an invalid value fails the request rather than silently using the default. Testers behind one office network share its address, so raise the sign-in and session limits if many people sign in at once. A request over the limit receives `429` with a `Retry-After` header in seconds and `{"error":{"code":"rate_limited","message":"…"}}`. The apps show that message and do not retry on their own. A provider's own `429` keeps the `provider_unavailable` code and also carries `Retry-After`.

Counter rows hold an HMAC digest of the policy and its subject, keyed from `CREDENTIAL_ENCRYPTION_KEY`, never the raw address or account ID. Account deletion removes that account's counters, and the daily retention job deletes every counter whose window has ended.

## Public pages

`public/` is Vercel's static output for this project. `/` serves `public/index.html`; `vercel.json` rewrites `/privacy` and `/support` to `public/privacy.html` and `public/support.html`. Set the apps' `RUNSNEXT_PRIVACY_URL` and `RUNSNEXT_SUPPORT_URL` to `PUBLIC_BASE_URL/privacy` and `PUBLIC_BASE_URL/support`, and use the same URLs in App Store Connect. The privacy page describes what this code stores and sends; update it in the same change whenever data handling changes. `tests/public-pages.test.ts` checks the rewrites and page basics, fails when `src/` reaches a host or SDK the page does not name, and pins the stated retention periods to the jobs and schema that enforce them. Static serving itself is Vercel's and is not exercised by the tests. [App Store privacy answers](../docs/app-store-privacy.md) are derived from the same facts.

## Reference contracts

- [Vercel Functions fetch handlers](https://vercel.com/docs/functions/functions-api-reference)
- [Vercel Queues SDK and trigger configuration](https://vercel.com/docs/queues/sdk)
- [Vercel external integration installation](https://vercel.com/docs/integrations/create-integration/submit-integration)
- [Vercel integration token exchange](https://vercel.com/docs/integrations/create-integration/vercel-api-integrations)
- [CircleCI API v2](https://circleci.com/docs/api/v2/)
- [Apple account deletion and token revocation](https://developer.apple.com/documentation/technotes/tn3194-handling-account-deletions-and-revoking-tokens-for-sign-in-with-apple)
- [ActivityKit push updates](https://developer.apple.com/documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications)
