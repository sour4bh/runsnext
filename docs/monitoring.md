# Project monitoring

Both apps share the same watched projects, monitoring modes, and notification preferences. Open **Settings → Project monitoring** on iPhone or **Settings** on Mac to see each project's mode, how its webhook was set up, and its last delivery. Keep signed URLs and secrets in the provider settings or secret store.

## Use webhooks

Select **Use webhooks** on a project's monitoring screen. The server adds the webhook to the project in CircleCI or Vercel with the token saved for that connection, then keeps polling until the first signed delivery arrives. The screen reads "Waiting for the first delivery. Polling continues until then." When that delivery is verified, the project switches to **Webhooks** by itself. To speed this up, run a disposable workflow or deployment to completion.

**Switch all projects to webhooks** in the same settings area runs this for every watched project and lists one result each: **Webhooks**, waiting for the first delivery, or the reason a project needs setting up by hand.

One webhook serves everyone who watches the same CircleCI or Vercel project. A project your teammates already set up switches at once and shows **Shared with other runsnext users**; it is set up only once. Each person's events are still read with their own token, so a teammate's webhook never shows runs that person's token cannot read. When the last watcher leaves a project, the server removes the webhook it added, using the token that added it.

The provider can refuse to add a webhook. CircleCI may require a token with admin access to the project. Vercel may require a token with access to the project's team. The monitoring screen then shows the provider's reason, the project keeps polling, and the manual setup below is offered. A refusal does not mark the connection for reconnecting.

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

The hourly task retries saved deliveries from the past 24 hours. It checks webhook projects with queued or running builds that have had no update for an hour. If RunsNext received no events for a completed workflow, this task can miss it. Record any gaps before switching monitoring modes. Check the next alert on a device. A completed push queue entry alone cannot confirm receipt.

## Staging and cutover

1. Deploy the backend in an isolated Vercel environment with a separate Neon database or branch. Confirm the database endpoint is isolated before running `npm run migrate` in `backend/` using that environment's credentials. Set staging session and encryption keys. Configure an appropriate webhook ingress and Apple/APNs credentials for signed device checks.
2. Test signed deliveries, duplicates, out-of-order deliveries, wrong-project rejection, secret replacement, queue interruption, and push retry. Check that the current iPhone build still reads and updates the existing `/v1` resources. Run the checks first on disposable CircleCI and Vercel projects.
3. Stage signed builds with the same Apple account on both platforms. Edit the watchlist from each device, test production push and run deep links, then run the [release checks](testflight.md).
4. After deploying the migration to production, wait at least one hour for older polling messages to expire. Use **Switch all projects to webhooks** in each account. Check each result. Keep polling until a verified delivery arrives or the owner explicitly chooses **Manual refresh**. The first verified completion switches a waiting watch. Use a second completion to check the run, Activity entry and alert. The cron-authorized `GET /api/cron?check=cutover` checks all accounts. Require `ready: true` with both `legacy` and `unverified` at zero. `pending` counts the polling watches that still need their first verified delivery.
5. Set production `RUNSNEXT_LEGACY_POLLING=0`, deploy, and check the readiness response again. Remove the minute `/api/cron` entry from `backend/vercel.json` and deploy. Hourly recovery republishes stranded deliveries and pushes. Daily retention deletes bounded batches. Keep the old dispatcher and worker available during the rollback window.
6. Verify Neon enters Idle during a quiet period. Collect before/after compute time, database writes, and alert latency over a full day, then distribute the internal TestFlight builds.

Migration 007 turns each existing project webhook into a shared source that keeps its ID, so configured delivery URLs keep working. When two accounts had set up the same remote project, the first verified webhook is kept and the other project subscribes to it; the dropped webhook's URL stops verifying and can be deleted in the provider.

Keep a record of each project's chosen mode and last verified delivery. During the rollback window, restore the dispatcher schedule and enable `RUNSNEXT_LEGACY_POLLING` for projects deliberately returned to legacy monitoring. Repair or rotate a failed webhook to keep event delivery for projects in Webhooks mode. [Neon scale to zero](https://neon.com/docs/introduction/scale-to-zero)
