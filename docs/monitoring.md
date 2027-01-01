# Project monitoring

Both apps share the same watched projects, monitoring modes, and notification preferences. Open **Settings → Project monitoring** on iPhone or **Settings** on Mac to see each project's mode, how its webhook was set up, and its last delivery. Keep signed URLs and secrets in the provider settings or secret store.

## Checks from the app

Use a verified webhook for alerts when both apps are closed. The provider sends each event to the server. The server checks the signature and confirms project access with each subscriber's saved token. This is webhook delivery.

In device mode, the app starts automatic checks only for watched projects on **Scheduled checks** with a working connection. This includes projects waiting for webhook verification. The first check starts when the iPhone app is active or when a Mac window or menu opens. Further checks run at 00, 15, 30 and 45 minutes past the hour. The app skips checks less than a minute apart. Hiding the app cancels the task. A request the server has already received can still finish. This is foreground polling.

The app sends one request for the signed-in account. The server reads due projects with their saved credentials. It reserves each project during the read so that a second device cannot start the same work. This reservation is a lease. The server observes provider retry delays. The app reloads only when its saved workspace revision is out of date. **Manual refresh** stays manual. An active build view can still check its own run more often.

## Use webhooks

Select **Use webhooks** on a project's monitoring screen. The server adds the webhook to the project in CircleCI or Vercel with the token saved for that connection, then keeps the previous monitoring mode until verification. The screen reads "Waiting for the first delivery. Polling continues until then." When that delivery is verified, the project switches to **Webhooks** by itself. To speed this up, run a disposable workflow or deployment to completion.

**Switch all projects to webhooks** in the same settings area runs this for every watched project and lists one result each: **Webhooks**, waiting for the first delivery, or the reason a project needs setting up by hand.

One webhook serves everyone who watches the same CircleCI or Vercel project. When app checks are enabled, even a shared source waits for this account to confirm a delivery. The first confirmed completion after monitoring starts can send an alert before the app checks the project. Without app checks, the first delivery verifies the source and switches all waiting subscribers. In either case, each account reads the run with its own token. When the last watcher leaves, the server removes the webhook it added.

The provider can refuse to add a webhook. CircleCI may require a token with admin access to the project. Vercel may require a token with access to the project's team. For a CircleCI HTTP 404, the screen distinguishes a missing project lookup from a failure to create the webhook. If lookup failed, refresh the project list and check token access. If creation failed, check webhook access or follow the manual steps below. An old 404 record cannot identify the failed step. A refusal does not mark the connection for reconnecting.

## Set up by hand

Use this when the server cannot add the webhook, or when you prefer to manage it yourself. A webhook that is already set up, by you or a teammate, keeps its signing key; the server does not show it again. A signing key can be replaced only before the first verified delivery.

### CircleCI

For a project with an ID-based address, RunsNext reads the organization and project IDs from the CircleCI repository URL. CircleCI calls this address the [project slug](https://circleci.com/docs/guides/toolkit/how-to-find-ids/#find-a-project-slug). If an earlier version saved a Bitbucket address for this project, the next poll uses the IDs from the saved URL. **Refresh projects** saves the corrected address. The watch and its history stay in place.

1. Create the CircleCI webhook endpoint in runsnext. In CircleCI **Project Settings → Webhooks**, enter that URL and signing secret and select **Workflow Completed** and **Job Completed**.
2. Run a disposable workflow to completion. In runsnext confirm the last delivery and **Verified** status. A project that asked for webhooks switches to **Webhooks** when the delivery is verified; otherwise select **Use webhooks**. Run another workflow and check the resulting run, Activity entry, and alert.
3. For a project with an approval gate, finish its preceding jobs and confirm runsnext sees the pending approval. Job completion prompts a read of that workflow. Approval timing depends on the provider's workflow state.

Workflow completion covers externally triggered builds such as `SC@develop`. A start alert requires an optional signed pipeline signal. [CircleCI outbound webhooks](https://circleci.com/docs/guides/integration/outbound-webhooks/)

#### Optional pipeline signals

Create the optional CircleCI signal endpoint in runsnext and set `RUNSNEXT_WEBHOOK_URL` and `RUNSNEXT_WEBHOOK_SECRET` as protected project environment variables. Add [the signal script](../scripts/circleci-signal.sh) to the monitored repository and use a runner with Python 3.9 or later. Run it after checkout as early as possible in the first executing job. Run the approval variant after the work in a gate's preceding job.

```yaml
- run:
    name: Signal workflow start
    command: bash scripts/circleci-signal.sh workflow-start || echo "runsnext signal unavailable"
```

Use `bash scripts/circleci-signal.sh approval-ready` for the gate. The script signs the request body and uses a stable ID for each signal. The backend checks the workflow in CircleCI before changing state or sending an alert. Grant the signing secret only to jobs in your trusted pipeline configuration. [CircleCI configuration reference](https://circleci.com/docs/reference/configuration-reference/)

### Vercel

1. Create the Vercel endpoint in runsnext. In Vercel's Webhooks settings, scope a new webhook to that project and choose deployment created, succeeded, error, and canceled.
2. Save the signing secret Vercel issues in runsnext. Trigger a deployment and wait for a final outcome to verify the endpoint.
3. Select **Use webhooks** in runsnext if the project is not already on **Webhooks**, and verify that a new deployment reaches the workspace, Activity, and the enabled devices.

Moving a Vercel project to another team clears its webhook's signing secret. The next **Use webhooks** adds the webhook again in the new team.

Use **Manual refresh** if the project team cannot configure webhooks. **Refresh project** checks recent runs on demand. **Refresh projects** updates the provider catalog and can discover newly accessible projects. [Vercel webhook setup](https://vercel.com/docs/webhooks)

## After a monitoring outage

Compare each account's run history with CircleCI for the same period. Check each watch separately, even if two accounts use the same webhook. A poll reads up to five recent pipelines with workflows from the first page and up to four workflows per pipeline. It also checks up to 20 known active runs. **Refresh project** uses the same limits.

The hourly task retries saved deliveries from the past 24 hours and missed pushes. In device mode it does not query build providers. If a final webhook was lost and a build still appears active, use **Refresh project**. If no delivery arrived, retrying saved deliveries cannot recover that build. Check the next alert on a device. A completed push queue entry alone cannot confirm receipt.

For missing completed CircleCI workflows, obtain the workflow IDs from the affected project in CircleCI. Use the account and project IDs from that RunsNext workspace. In the backend directory, run the command in the target environment with database access and the credential encryption key. The default operation lists eligible completions without changing the database. This is a dry run.

```sh
pnpm exec tsx --env-file-if-exists=.env.local scripts/recover-history.ts \
  --account "$ACCOUNT_ID" --project "$PROJECT_ID" --workflow "$WORKFLOW_IDS"
```

Supply 1 to 20 distinct workflow IDs separated by commas. Inspect the results marked `would_restore`. Repeat with `--apply` only after approval. The command uses the selected account's token. It restores only missing terminal builds from the current webhook monitoring period within 30 days. Activity uses the completion time. Recovery sends no alerts and executes no actions. Repeat the dry run and verify `exists` for each restored build.

## Staging and cutover

1. Deploy the backend in an isolated Vercel environment with a separate Neon database or branch. Confirm the database endpoint is isolated before running `npm run migrate` in `backend/` using that environment's credentials. Set staging session and encryption keys. Configure an appropriate webhook ingress and Apple/APNs credentials for signed device checks.
2. Test signed deliveries, duplicates, out-of-order deliveries, wrong-project rejection, secret replacement, queue interruption, and push retry. Check that the current iPhone build still reads and updates the existing `/v1` resources. Run the checks first on disposable CircleCI and Vercel projects.
3. Stage signed builds with the same Apple account on both platforms. Edit the watchlist from each device, test production push and run deep links, then run the [release checks](testflight.md).
4. Apply database migration 013 before deploying the server code. It records the last successful device check per project. An unset `RUNSNEXT_LEGACY_POLLING` or a value of `1` keeps the old schedule. A value of `0` retains the older webhooks and manual refresh configuration. For a new installation with current apps, use `device` and omit the minute cron.
5. For existing accounts, release compatible apps first. Set `RUNSNEXT_LEGACY_POLLING=transition` and keep the minute cron in place. On each account, open a current app. Select **Use webhooks** for projects that can receive events. Confirm a real run and alert on each relevant device. Older apps cannot start checks.
6. Call `GET /api/cron?check=cutover` with the cron authorization header. The result covers all accounts. The `legacy` count includes fallback watches. The `pending` count is the subset awaiting a webhook. The `deviceVerified` count includes only healthy fallback watches with a successful device check since monitoring started. Resolve any reconnect or failed watch. Require `deviceReady: true` before moving to device mode. This requires all fallback watches to qualify and zero unverified webhook watches. The separate `ready` field still requires zero fallback watches.
7. Set `RUNSNEXT_LEGACY_POLLING=device` and deploy. Verify readiness again. Old queued polls now return without contacting a provider. The minute endpoint returns 204 without opening the database. Remove the minute `/api/cron` entry from `backend/vercel.json` and redeploy. Keep hourly recovery and daily retention. Verify database suspension during a quiet period. Measure compute, provider errors and alert latency for a full day.
8. To roll back, restore the minute cron entry and set `RUNSNEXT_LEGACY_POLLING=1`. This restores scheduled checks for fallback watches. It does not change manual projects or disable webhooks.

Migration 007 turns each existing project webhook into a shared source that keeps its ID, so configured delivery URLs keep working. When two accounts had set up the same remote project, the first verified webhook is kept and the other project subscribes to it; the dropped webhook's URL stops verifying and can be deleted in the provider.

A database query every minute prevents [Neon from suspending after five idle minutes](https://neon.com/docs/introduction/scale-to-zero). At 0.25 compute units, a 31-day month then uses at least 186 CU-hours. [Neon Free](https://neon.com/docs/introduction/plans) includes 100 CU-hours per project. Hourly maintenance alone accounts for about 15.5 CU-hours at minimum size if each job finishes immediately. Actual usage also includes queries, webhooks, open apps, job duration and any increase in compute size.
