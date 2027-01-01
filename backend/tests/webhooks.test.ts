import { createHmac, randomUUID } from 'node:crypto';
import { PGlite } from '@electric-sql/pglite';
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { createApp } from '../src/app.js';
import { authenticate, login } from '../src/auth.js';
import { sealProviderCredential } from '../src/connections.js';
import { dispatch, retainRecentHistory, recover, RetryWork, runEventJob, runPollJob, runPushJob, type WorkKind } from '../src/jobs.js';
import { migrations } from '../src/migrations.js';
import { pollProject } from '../src/monitor.js';
import { HTTPProviders, normalizeStatus } from '../src/providers.js';
import type { ProviderClient, ProviderProject } from '../src/providers/contracts.js';
import { one, type Database } from '../src/storage.js';
import { workspace } from '../src/workspace.js';
import { ApiError, ProviderError, type Build, type Provider, type ProviderBuild } from '../src/types.js';
import { cutoverReadiness, Webhooks } from '../src/webhooks.js';

let pg: PGlite;
let db: Database;
// Each account's run read: the run exists and this account's token can see it.
const readable = async (remoteId: string, project: ProviderProject): Promise<ProviderBuild> => ({ remoteId, projectId: project.id,
    provider: project.metadata.slug ? 'circleci' : 'vercel', projectName: project.name, branch: 'main', status: 'success',
    updatedAt: new Date().toISOString(), jobs: [], availableActions: [] });
const provider: ProviderClient = {
    validate: async () => 'Team', projects: async () => [], builds: vi.fn(async () => []), detail: vi.fn(readable), action: vi.fn(), webhookDetail: vi.fn(readable),
};
const enqueue = vi.fn(async (_kind: WorkKind, _id: string, _key: string, _delay?: number) => {});
const circleSlug = 'gh/fntune/app';
const vercelProject = 'prj_run';
const teamId = 'team_run';
const timestamp = (offset = 0) => new Date(Date.now() + offset).toISOString();

beforeAll(async () => {
    process.env.CREDENTIAL_ENCRYPTION_KEY = Buffer.alloc(32, 7).toString('base64');
    process.env.SESSION_SIGNING_KEY = Buffer.alloc(32, 9).toString('base64');
    pg = new PGlite();
    for (const migration of await migrations()) await pg.exec(migration.sql);
    db = { query: (sql, values) => pg.query(sql, values), transaction: body => pg.transaction(tx => body({ query: (sql, values) => tx.query(sql, values) })) };
});
beforeEach(async () => {
    await pg.exec('TRUNCATE accounts,consumed_apple_tokens CASCADE');
    vi.clearAllMocks();
});
afterAll(async () => pg.close());

async function seed(kind: Provider = 'circleci') {
    const { accessToken } = await login(db, randomUUID(), { subject: randomUUID(), expiresAt: new Date(Date.now() + 600000) }, 'apple-token');
    const accountId = await authenticate(db, accessToken);
    const connectionId = randomUUID(), projectId = randomUUID();
    await db.query('INSERT INTO connections(id,account_id,provider,label,credential) VALUES($1,$2,$3,$4,$5)',
        [connectionId, accountId, kind, 'Team', sealProviderCredential('provider-token', accountId, connectionId)]);
    await db.query('INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata) VALUES($1,$2,$3,$4,true,$5)',
        [projectId, connectionId, kind === 'circleci' ? 'github/fntune/app' : vercelProject, 'App', JSON.stringify(kind === 'circleci' ? { slug: circleSlug } : { teamId })]);
    await db.query("INSERT INTO devices(id,account_id,token,environment) VALUES('phone',$1,$2,'sandbox')", [accountId, randomUUID().replaceAll('-', '')]);
    return { accountId, connectionId, projectId, accessToken };
}

function circleEvent(type: 'workflow-completed' | 'job-completed', workflowId = randomUUID(), project = 'github/fntune/app', at = timestamp()) {
    return { id: randomUUID(), type, happened_at: at, project: { slug: project }, workflow: { id: workflowId,
        ...(type === 'workflow-completed' ? { status: 'success', stopped_at: at } : {}), created_at: timestamp(-10000) },
        pipeline: { number: 16, vcs: { branch: 'main', revision: 'abc123' } } };
}

function vercelEvent(type: 'deployment.created' | 'deployment.succeeded', id = 'dpl_run', team = teamId, start = Date.now(), at = timestamp()) {
    return { id: randomUUID(), type, createdAt: Date.parse(at), payload: { project: { id: vercelProject }, team: { id: team },
        deployment: { id, createdAt: start, meta: { githubCommitRef: 'develop', githubCommitSha: 'abc123' } },
        links: { deployment: 'https://vercel.com/fntune/app/abc123' } } };
}

function signed(hookId: string, value: unknown, secret: string, kind: Provider | 'signal' = 'circleci') {
    // The spaces test hashing exact bytes instead of hashing a parsed and re-encoded object.
    const raw = JSON.stringify(value, null, 2);
    const digest = createHmac(kind === 'vercel' ? 'sha1' : 'sha256', secret).update(raw).digest('hex');
    const name = kind === 'vercel' ? 'x-vercel-signature' : kind === 'signal' ? 'x-runsnext-signature' : 'circleci-signature';
    return new Request(`https://example.test/v1/webhooks/${hookId}`, { method: 'POST', body: raw,
        headers: { 'Content-Type': 'application/json', [name]: kind === 'vercel' ? digest : `v1=${digest}` } });
}

// Returns the first subscribed project's delivery of the event.
async function deliver(hookId: string, event: { id: string }, secret: string, kind: Provider | 'signal' = 'circleci', providers = provider) {
    await new Webhooks(db, providers, enqueue).receive(hookId, signed(hookId, event, secret, kind));
    const row = await one<{ id: string }>(db, `SELECT d.id FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id
        WHERE e.source_id=$1 AND e.event_key=$2 ORDER BY d.project_id LIMIT 1`, [hookId, event.id]);
    return row!.id;
}

describe('provider-event monitoring', () => {
    it('acknowledges a CircleCI setup ping, signed or not, without storing or verifying a delivery', async () => {
        const owner = await seed(), hooks = new Webhooks(db, provider, enqueue);
        const hook = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        const app = createApp({ db, providers: provider, enqueue });
        const ping = { type: 'ping', id: randomUUID(), happened_at: timestamp(), webhook: { id: randomUUID(), name: 'runsnext' } };
        const request = signed(hook.id, ping, hook.secret!);
        request.headers.set('CircleCI-Event-Type', 'ping');
        expect((await app.fetch(signed(hook.id, ping, 'wrong-secret'))).status).toBe(202);
        expect((await app.fetch(request)).status).toBe(202);
        expect(enqueue).not.toHaveBeenCalled();
        expect((await hooks.get(owner.accountId, owner.projectId)).hooks).toEqual([
            { id: hook.id, configured: true, kind: 'provider', lastDeliveryAt: null, verified: false,
                automatic: false, pending: false, shared: false, setupError: null },
        ]);
        expect((await db.query('SELECT id FROM webhook_events')).rows).toHaveLength(0);
    });

    it('requires a processed provider completion before cutover and shadows verification without writing a build', async () => {
        const owner = await seed(), stranger = await seed(), hooks = new Webhooks(db, provider, enqueue);
        const hook = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        await expect(hooks.get(stranger.accountId, owner.projectId)).rejects.toMatchObject({ status: 404 });
        // Before verification the switch waits for the first delivery, and polling carries on.
        expect(await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).toMatchObject({ mode: 'legacy', pending: true, hooks: [{ pending: true }] });
        const app = createApp({ db, providers: provider, enqueue });
        const event = circleEvent('workflow-completed');
        expect((await app.fetch(signed(hook.id, event, 'wrong-secret'))).status).toBe(401);
        expect((await app.fetch(signed(hook.id, { ...event, project: { slug: 'gh/fntune/another' } }, hook.secret!))).status).toBe(403);
        expect((await app.fetch(signed(hook.id, event, hook.secret!))).status).toBe(202);
        expect((await hooks.get(owner.accountId, owner.projectId)).hooks[0]).toMatchObject({ verified: false, configured: true, lastDeliveryAt: expect.any(String) });
        const eventId = enqueue.mock.calls.at(-1)![1];
        await runEventJob(db, provider, eventId, enqueue);
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(0);
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(0);
        expect((await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).hooks[0]).toMatchObject({ verified: true });
        const beforeCutover = circleEvent('workflow-completed', randomUUID(), circleSlug, timestamp(-60000));
        await hooks.process(await deliver(hook.id, beforeCutover, hook.secret!));
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(0);
        await hooks.setMode(stranger.accountId, stranger.projectId, 'manual');
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true, legacy: 0, unverified: 0 });
        expect(await dispatch(db, enqueue)).toMatchObject({ projects: 0 });
        await pollProject(db, provider, owner.projectId);
        expect(provider.builds).not.toHaveBeenCalled();
        // A verified source is shared: the manual path neither rotates it nor hands its secret out again.
        const again = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        expect(again).toMatchObject({ id: hook.id, secret: null, shared: true, verified: true });
        expect((await hooks.get(owner.accountId, owner.projectId)).mode).toBe('webhook');
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true, legacy: 0, unverified: 0 });
        expect((await app.fetch(signed(hook.id, circleEvent('workflow-completed'), hook.secret!))).status).toBe(202);
    });

    it('keeps one stable terminal build and one notification through duplicates, ordering, and post-commit queue failure', async () => {
        const owner = await seed('vercel'), hooks = new Webhooks(db, provider, enqueue);
        const endpoint = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        expect(endpoint.secret).toBeNull();
        expect(endpoint.configured).toBe(false);
        const secret = 'a'.repeat(32), configured = await hooks.configure(owner.accountId, owner.projectId, 'provider', secret);
        expect(configured.id).toBe(endpoint.id);
        // Another team's deployment reaches the source but confirms nothing for this project.
        const bad = vercelEvent('deployment.succeeded', 'dpl_bad', 'other-team');
        await hooks.process(await deliver(endpoint.id, bad, secret, 'vercel'));
        expect(provider.detail).not.toHaveBeenCalled();
        expect((await hooks.get(owner.accountId, owner.projectId)).hooks[0]).toMatchObject({ verified: false });
        const elsewhere = { ...vercelEvent('deployment.succeeded'), payload: { ...vercelEvent('deployment.succeeded').payload, project: { id: 'prj_other' } } };
        await expect(hooks.receive(endpoint.id, signed(endpoint.id, elsewhere, secret, 'vercel'))).rejects.toMatchObject({ code: 'wrong_webhook_project' });
        const probe = await deliver(endpoint.id, vercelEvent('deployment.succeeded', 'dpl_probe'), secret, 'vercel');
        await hooks.process(probe);
        await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        const start = Date.now(), created = vercelEvent('deployment.created', 'dpl_run', teamId, start);
        await hooks.process(await deliver(endpoint.id, created, secret, 'vercel'));
        const before = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [owner.projectId]);
        expect(before).toBeTruthy();
        const completed = vercelEvent('deployment.succeeded', 'dpl_run', teamId, start, timestamp(1000));
        const completeId = await deliver(endpoint.id, completed, secret, 'vercel');
        const failed = vi.fn(async () => { throw new Error('Queue unavailable'); });
        await expect(runEventJob(db, provider, completeId, failed)).rejects.toThrow('Queue unavailable');
        expect((await one<{ data: Build }>(db, 'SELECT data FROM builds WHERE id=$1', [before!.id]))!.data).toMatchObject({ status: 'success', branch: 'develop' });
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(1);
        const replay = vi.fn(async () => {});
        await runEventJob(db, provider, completeId, replay);
        expect(replay).toHaveBeenCalledTimes(1);
        await hooks.receive(endpoint.id, signed(endpoint.id, completed, secret, 'vercel'));
        await hooks.process(await deliver(endpoint.id, { ...created, id: randomUUID() }, secret, 'vercel'));
        expect((await db.query('SELECT id,status FROM builds')).rows).toEqual([{ id: before!.id, status: 'success' }]);
        expect((await db.query('SELECT id FROM events')).rows).toHaveLength(2);
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(1);
    });

    it('invalidates the previous Vercel webhook proof and signing secret when the project team changes', async () => {
        const owner = await seed('vercel'), hooks = new Webhooks(db, provider, enqueue);
        const secret = 'v'.repeat(32), hook = await hooks.configure(owner.accountId, owner.projectId, 'provider', secret);
        await hooks.process(await deliver(hook.id, vercelEvent('deployment.succeeded', 'dpl_probe'), secret, 'vercel'));
        await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        await db.query("UPDATE projects SET metadata=metadata||'{\"unrelated\":\"value\"}'::jsonb WHERE id=$1", [owner.projectId]);
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true });
        const old = await deliver(hook.id, vercelEvent('deployment.succeeded', 'dpl_previous_team'), secret, 'vercel');
        await db.query("UPDATE projects SET metadata='{\"teamId\":\"team_next\"}'::jsonb WHERE id=$1", [owner.projectId]);
        expect(await hooks.get(owner.accountId, owner.projectId)).toMatchObject({ mode: 'webhook', hooks: [
            { id: hook.id, configured: false, verified: false, lastDeliveryAt: null },
        ] });
        expect(await cutoverReadiness(db)).toMatchObject({ ready: false, unverified: 1 });
        await expect(hooks.process(old)).resolves.toEqual([]);
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(0);
        const moved = vercelEvent('deployment.succeeded', 'dpl_new_team', 'team_next');
        await expect(hooks.receive(hook.id, signed(hook.id, moved, secret, 'vercel'))).rejects.toMatchObject({ status: 401 });
        const replacement = 'm'.repeat(32);
        expect((await hooks.configure(owner.accountId, owner.projectId, 'provider', replacement)).id).toBe(hook.id);
        await hooks.process(await deliver(hook.id, moved, replacement, 'vercel'));
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true });
    });

    it('verifies approval signals with the provider and ignores a workflow that belongs to another project', async () => {
        const owner = await seed(), hooks = new Webhooks(db, provider, enqueue);
        const terminal = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        await hooks.process(await deliver(terminal.id, circleEvent('workflow-completed'), terminal.secret!));
        await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        const hook = await hooks.configure(owner.accountId, owner.projectId, 'circleci-signal');
        const workflowId = randomUUID(), pipelineId = randomUUID(), approvalId = randomUUID();
        const signal = { id: `${workflowId}:approval`, type: 'approval-ready', happenedAt: timestamp(), workflowId };
        const deliveryId = await deliver(hook.id, signal, hook.secret!, 'signal');
        expect(enqueue.mock.calls.at(-1)?.[3]).toBe(5);
        const fetcher = vi.fn(async (url: RequestInfo | URL) => {
            if (`${url}`.endsWith(`/workflow/${workflowId}`)) {
                return Response.json({ id: workflowId, project_slug: 'gh/other/private', pipeline_id: pipelineId, status: 'running' });
            }
            throw new Error('Should stop at project mismatch');
        });
        const verifier = new Webhooks(db, new HTTPProviders(fetcher));
        await expect(verifier.process(deliveryId)).rejects.toMatchObject({ retryAfter: expect.any(Number) });
        expect(fetcher).not.toHaveBeenCalled();
        await db.query('UPDATE webhook_deliveries SET next_attempt_at=now() WHERE id=$1', [deliveryId]);
        await verifier.process(deliveryId);
        expect(fetcher).toHaveBeenCalledTimes(1);
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(0);
        expect((await hooks.get(owner.accountId, owner.projectId)).hooks.find(item => item.id === hook.id)?.verified).toBe(false);
        const correct = vi.fn(async (url: RequestInfo | URL) => {
            if (`${url}`.endsWith(`/workflow/${workflowId}`)) return Response.json({ id: workflowId, project_slug: circleSlug,
                pipeline_id: pipelineId, status: 'on_hold', created_at: timestamp(-5000), pipeline_number: 5 });
            if (`${url}`.endsWith(`/pipeline/${pipelineId}`)) return Response.json({ number: 5, vcs: { branch: 'develop' } });
            if (`${url}`.endsWith('/job')) return Response.json({ items: [{ id: approvalId, name: 'Deploy', type: 'approval', status: 'on_hold' }] });
            throw new Error('Unexpected provider read');
        });
        const acceptedId = await deliver(hook.id, { ...signal, id: `${signal.id}:new` }, hook.secret!, 'signal');
        await db.query('UPDATE webhook_deliveries SET next_attempt_at=now() WHERE id=$1', [acceptedId]);
        await new Webhooks(db, new HTTPProviders(correct)).process(acceptedId);
        expect((await one<{ data: Build }>(db, 'SELECT data FROM builds WHERE project_id=$1', [owner.projectId]))!.data).toMatchObject({ status: 'approval', jobs: [{ approvalRequestId: approvalId }] });
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(1);
    });

    it('keeps CircleCI failing workflows active and displays unauthorized outcomes as failed', () => {
        expect(normalizeStatus('failing')).toBe('running');
        expect(normalizeStatus('unauthorized')).toBe('failed');
    });

    it('recovers receipts committed before queue publication and reuses persisted APNs backoff', async () => {
        const owner = await seed(), hooks = new Webhooks(db, provider, async () => { throw new Error('Queue unavailable'); });
        const hook = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        await expect(hooks.receive(hook.id, signed(hook.id, circleEvent('workflow-completed'), hook.secret!))).rejects.toThrow('Queue unavailable');
        expect((await db.query('SELECT id FROM webhook_events')).rows).toHaveLength(1);
        expect(await recover(db, enqueue)).toEqual({ events: 1, projects: 0, notifications: 0 });
        expect(enqueue.mock.calls[0]?.[0]).toBe('event');
        await new Webhooks(db, provider).process(enqueue.mock.calls[0]![1]);
        expect(await recover(db, enqueue)).toEqual({ events: 0, projects: 0, notifications: 0 });
        const push = randomUUID();
        await db.query(`INSERT INTO outbox(id,account_id,target_id,target_kind,token,environment,payload)
            SELECT $1,account_id,id,'device',token,environment,'{}'::jsonb FROM devices WHERE account_id=$2`, [push, owner.accountId]);
        const send = vi.fn(async () => ({ status: 503 }));
        await expect(runPushJob(db, push, send)).rejects.toBeInstanceOf(RetryWork);
        await expect(runPushJob(db, push, send)).rejects.toMatchObject({ seconds: expect.any(Number) });
        expect(send).toHaveBeenCalledTimes(1);
        await db.query('UPDATE outbox SET next_attempt_at=now() WHERE id=$1', [push]);
        await expect(runPushJob(db, push, async () => ({ status: 200 }))).resolves.toBeUndefined();
        await db.query("UPDATE webhook_events SET created_at=now()-interval '31 days'");
        await retainRecentHistory(db);
        expect((await db.query('SELECT id FROM webhook_events')).rows).toHaveLength(0);
    });

    it('re-reads a run whose finishing event was not applied because it switched the project to webhooks', async () => {
        const owner = await seed(), hooks = new Webhooks(db, provider, enqueue), remoteId = randomUUID();
        const run = (status: 'running' | 'success'): ProviderBuild => ({ remoteId, projectId: owner.projectId, provider: 'circleci', projectName: 'App',
            branch: 'main', status, startedAt: timestamp(-60000), updatedAt: timestamp(), jobs: [], availableActions: [],
            ...(status === 'success' ? { finishedAt: timestamp() } : {}) });
        const status = async () => (await one<{ status: string }>(db, 'SELECT status FROM builds WHERE project_id=$1', [owner.projectId]))?.status;
        const hook = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        // The last minute poll sees the run in progress; its completion is the first delivery, so it only makes the switch.
        await pollProject(db, { ...provider, builds: async () => [run('running')] }, owner.projectId);
        await runEventJob(db, provider, await deliver(hook.id, circleEvent('workflow-completed', remoteId), hook.secret!), enqueue);
        expect((await hooks.get(owner.accountId, owner.projectId)).mode).toBe('webhook');
        expect(await status()).toBe('running');

        // A run that changed within the hour is still waiting for its events.
        enqueue.mockClear();
        expect(await recover(db, enqueue)).toMatchObject({ projects: 0 });
        await db.query("UPDATE builds SET observed_at=now()-interval '61 minutes'");
        expect(await recover(db, enqueue)).toMatchObject({ projects: 1 });
        expect(enqueue.mock.calls).toEqual([['poll', owner.projectId, expect.stringMatching(/^recover:poll:/)]]);
        await runPollJob(db, { ...provider, detail: async () => run('success') }, owner.projectId, enqueue);
        expect(await status()).toBe('success');
        expect(await recover(db, enqueue)).toMatchObject({ projects: 0 });
    });

    it('leaves approvals and projects it cannot or should not read out of the hourly re-read', async () => {
        const owner = await seed();
        const store = (status: string) => db.query(`INSERT INTO builds(id,project_id,remote_id,status,data,observed_at)
            VALUES($1,$2,$3,$4,'{}'::jsonb,now()-interval '2 hours')`, [randomUUID(), owner.projectId, randomUUID(), status]);
        await db.query("UPDATE projects SET monitoring_mode='webhook' WHERE id=$1", [owner.projectId]);
        await store('approval');
        expect(await recover(db, enqueue)).toMatchObject({ projects: 0 });
        await store('running');
        for (const [off, on] of [
            ["UPDATE projects SET monitoring_mode='manual'", "UPDATE projects SET monitoring_mode='webhook'"],
            ['UPDATE projects SET watched=false', 'UPDATE projects SET watched=true'],
            ['UPDATE connections SET needs_reconnect=true', 'UPDATE connections SET needs_reconnect=false'],
        ] as const) {
            await db.query(off);
            expect(await recover(db, enqueue)).toMatchObject({ projects: 0 });
            await db.query(on);
        }
        expect(await recover(db, enqueue)).toMatchObject({ projects: 1 });
    });

    it('commits a silent first manual refresh and exposes no minute dispatcher queries after explicit cutover', async () => {
        const owner = await seed();
        const sample: ProviderBuild = { remoteId: randomUUID(), projectId: owner.projectId, provider: 'circleci', projectName: 'App', branch: 'main',
            status: 'failed', startedAt: timestamp(-3000), finishedAt: timestamp(-1000), updatedAt: timestamp(-1000), jobs: [], availableActions: ['retry'] };
        const local = { ...provider, builds: vi.fn(async () => [sample]) };
        const hooks = new Webhooks(db, local, enqueue);
        await hooks.setMode(owner.accountId, owner.projectId, 'manual');
        await hooks.refresh(owner.accountId, owner.projectId);
        await hooks.refresh(owner.accountId, owner.projectId);
        expect((await db.query('SELECT id,source_at FROM builds')).rows).toHaveLength(1);
        expect((await db.query('SELECT id FROM events')).rows).toHaveLength(0);
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(0);
        expect(local.builds).toHaveBeenCalledTimes(2);
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', '0');
        try {
            const idle = { ...db, query: vi.fn(db.query) } as Database;
            expect(await dispatch(idle, enqueue)).toEqual({ projects: 0, notifications: 0 });
            expect(idle.query).not.toHaveBeenCalled();
            await expect(hooks.setMode(owner.accountId, owner.projectId, 'legacy')).rejects.toBeInstanceOf(ApiError);
        } finally { vi.unstubAllEnvs(); }
    });
});

describe('app-initiated monitoring', () => {
    afterEach(() => vi.unstubAllEnvs());

    function check(client: ProviderClient, accessToken?: string, body: Record<string, unknown> = {}) {
        const app = createApp({ db, providers: client, enqueue });
        return app.request('/v1/monitoring/check', { method: 'POST', body: JSON.stringify(body),
            headers: accessToken ? { Authorization: `Bearer ${accessToken}` } : {} });
    }

    it('requires a signed-in session and a server that enabled app checks', async () => {
        const owner = await seed();
        const before = await workspace(db, owner.accountId);
        expect(before.data?.devicePolling).toBe(false);
        expect((await check(provider)).status).toBe(401);
        expect(await (await check(provider, owner.accessToken, { workspaceETag: before.etag })).json()).toEqual({ changed: false });
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', 'device');
        expect((await workspace(db, owner.accountId, before.etag)).data?.devicePolling).toBe(true);
        expect((await check(provider, owner.accessToken, { accountId: randomUUID() })).status).toBe(400);
        expect(provider.builds).not.toHaveBeenCalled();
    });

    it('checks only due fallback watches of this account and skips overlapping checks', async () => {
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', 'device');
        const owner = await seed(), other = await seed();
        const extra = async (mode: string, watched = true) => {
            const id = randomUUID();
            await db.query(`INSERT INTO projects(id,connection_id,name,remote_id,watched,monitoring_mode)
                VALUES($1::uuid,$2,'Extra',$1::uuid::text,$3,$4)`, [id, owner.connectionId, watched, mode]);
            return id;
        };
        await extra('webhook');
        await extra('manual');
        await extra('legacy', false);
        await db.query("UPDATE projects SET next_poll_at=now()+interval '10 minutes' WHERE id=$1", [await extra('legacy')]);
        await db.query("UPDATE projects SET lease_until=now()+interval '1 minute' WHERE id=$1", [await extra('legacy')]);
        const sample = await readable(randomUUID(), { id: owner.projectId, remoteId: circleSlug, name: 'App', metadata: { slug: circleSlug } });
        const builds = vi.fn(async () => [sample]);
        const client = { ...provider, builds };
        const { etag: workspaceETag } = await workspace(db, owner.accountId);
        const response = await check(client, owner.accessToken, { workspaceETag });
        expect(await response.json()).toEqual({ changed: true });
        // Another device missed the change. It still needs the new workspace even though no check is due.
        expect(await (await check(client, owner.accessToken, { workspaceETag })).json()).toEqual({ changed: true });
        const current = await workspace(db, owner.accountId);
        expect(await (await check(client, owner.accessToken, { workspaceETag: current.etag })).json()).toEqual({ changed: false });
        expect(await (await check(client, owner.accessToken, { workspaceETag: `W/${current.etag}` })).json()).toEqual({ changed: false });
        expect(builds).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ id: owner.projectId }), expect.anything());
        expect(enqueue).not.toHaveBeenCalled();
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [other.connectionId]);
        await check(client, other.accessToken);
        expect(builds).toHaveBeenCalledTimes(1);
        await db.query("UPDATE projects SET next_poll_at=now(),baseline_at=now()-interval '1 hour' WHERE id=$1", [owner.projectId]);
        builds.mockResolvedValueOnce([{ ...sample, remoteId: randomUUID(), status: 'failed', finishedAt: timestamp() }]);
        expect(await (await check(client, owner.accessToken, { workspaceETag: current.etag })).json()).toEqual({ changed: true });
        expect(enqueue).toHaveBeenCalledExactlyOnceWith('push', expect.any(String), expect.any(String));
        await db.query('UPDATE projects SET next_poll_at=now() WHERE id=$1', [owner.projectId]);
        const latest = await workspace(db, owner.accountId);
        expect(await (await check(client, owner.accessToken, { workspaceETag: latest.etag })).json()).toEqual({ changed: false });
        expect(enqueue).toHaveBeenCalledTimes(1);
    });

    it('keeps the minute schedule until a real app check succeeds and rejects stale evidence', async () => {
        const owner = await seed();
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', 'transition');
        expect(await dispatch(db, enqueue)).toMatchObject({ projects: 1 });
        await pollProject(db, provider, owner.projectId);
        expect(await cutoverReadiness(db)).toMatchObject({ deviceReady: false, deviceVerified: 0 });
        await check(provider, owner.accessToken);
        expect(await cutoverReadiness(db)).toMatchObject({ deviceReady: true, deviceVerified: 1, ready: false });
        const hooks = new Webhooks(db, provider);
        await hooks.setMode(owner.accountId, owner.projectId, 'manual');
        await hooks.setMode(owner.accountId, owner.projectId, 'legacy');
        expect(await cutoverReadiness(db)).toMatchObject({ deviceReady: false });
        const failing = vi.fn(async () => { throw new ProviderError(429, 600); });
        await check({ ...provider, builds: failing }, owner.accessToken);
        await check({ ...provider, builds: failing }, owner.accessToken);
        expect(failing).toHaveBeenCalledTimes(1);
        expect(await cutoverReadiness(db)).toMatchObject({ deviceReady: false, deviceVerified: 0 });
    });

    it('does not schedule provider reads or honor old minute jobs in device mode', async () => {
        const owner = await seed();
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', 'device');
        const query = vi.fn(async () => { throw new Error('The dispatcher woke the database'); });
        expect(await dispatch({ ...db, query }, enqueue)).toEqual({ projects: 0, notifications: 0 });
        expect(query).not.toHaveBeenCalled();
        await runPollJob(db, provider, owner.projectId, enqueue);
        expect(provider.builds).not.toHaveBeenCalled();
        await db.query("UPDATE projects SET monitoring_mode='webhook' WHERE id=$1", [owner.projectId]);
        await db.query(`INSERT INTO builds(id,project_id,remote_id,status,data,observed_at)
            VALUES($1,$2,$3,'running','{}'::jsonb,now()-interval '2 hours')`, [randomUUID(), owner.projectId, randomUUID()]);
        expect(await recover(db, enqueue)).toMatchObject({ projects: 0 });
        expect(enqueue).not.toHaveBeenCalled();
    });
});
