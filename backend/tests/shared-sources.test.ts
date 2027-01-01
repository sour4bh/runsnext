import { createHmac, randomUUID } from 'node:crypto';
import { PGlite } from '@electric-sql/pglite';
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { createApp } from '../src/app.js';
import { authenticate, login } from '../src/auth.js';
import { sealProviderCredential } from '../src/connections.js';
import { encrypt } from '../src/crypto.js';
import { RetryWork, runEventJob, type WorkKind } from '../src/jobs.js';
import { migrations } from '../src/migrations.js';
import { HTTPProviders } from '../src/providers.js';
import type { ProviderClient, ProviderProject } from '../src/providers/contracts.js';
import { one, type Database } from '../src/storage.js';
import { ProviderError, type Provider, type ProviderBuild } from '../src/types.js';
import { webhookSourceKey } from '../src/webhook-payload.js';
import { pollProject } from '../src/monitor.js';
import { cutoverReadiness, Webhooks } from '../src/webhooks.js';

let pg: PGlite;
let db: Database;
const enqueue = vi.fn(async (_kind: WorkKind, _id: string, _key: string, _delay?: number) => {});
const timestamp = (offset = 0) => new Date(Date.now() + offset).toISOString();
const readable = async (remoteId: string, project: ProviderProject): Promise<ProviderBuild> => ({ remoteId, projectId: project.id,
    provider: project.metadata.slug ? 'circleci' : 'vercel', projectName: project.name, branch: 'main', status: 'success',
    updatedAt: timestamp(), jobs: [], availableActions: [] });
// Each stub decides per account token, so one account can lose access while another keeps it.
function stub(read: (token: string) => 'ok' | number = () => 'ok', register: (token: string) => 'ok' | number = () => 'ok'): ProviderClient {
    const check = (remoteId: string, project: ProviderProject, token: string) => {
        const outcome = read(token);
        if (outcome !== 'ok') throw new ProviderError(outcome, 30);
        return readable(remoteId, project);
    };
    return {
        validate: async () => 'Team', projects: async () => [], builds: vi.fn(async () => []), action: vi.fn(),
        detail: vi.fn(async (remoteId, project, access) => check(remoteId, project, access.token)),
        webhookDetail: vi.fn(async (remoteId, project, access) => check(remoteId, project, access.token)),
        registerWebhook: vi.fn(async (_project, target, access) => {
            const outcome = register(access.token);
            if (outcome !== 'ok') throw new ProviderError(outcome, 30);
            return { id: `hook-${randomUUID()}`, ...(target.secret ? {} : { secret: `vercel-${randomUUID()}` }) };
        }),
        updateWebhook: vi.fn(async webhookId => ({ id: webhookId })),
        removeWebhook: vi.fn(async () => {}),
    };
}
type Mocked = ReturnType<typeof vi.fn>;
const mock = (value: unknown) => value as Mocked;
// The signing secret runsnext handed CircleCI, or the one Vercel issued, on the latest registration.
async function registeredSecret(providers: ProviderClient) {
    const call = mock(providers.registerWebhook).mock.calls.at(-1)!;
    return call[1].secret ?? (await mock(providers.registerWebhook).mock.results.at(-1)!.value).secret as string;
}

function database(instance: PGlite): Database {
    return { query: (sql, values) => instance.query(sql, values), transaction: body => instance.transaction(tx => body({ query: (sql, values) => tx.query(sql, values) })) };
}

beforeAll(async () => {
    process.env.CREDENTIAL_ENCRYPTION_KEY = Buffer.alloc(32, 7).toString('base64');
    process.env.SESSION_SIGNING_KEY = Buffer.alloc(32, 9).toString('base64');
    process.env.PUBLIC_BASE_URL = 'https://runsnext.example';
    pg = new PGlite();
    for (const migration of await migrations()) await pg.exec(migration.sql);
    db = database(pg);
});
beforeEach(async () => {
    await pg.exec('TRUNCATE accounts,consumed_apple_tokens,webhook_sources CASCADE');
    vi.clearAllMocks();
});
afterAll(async () => pg.close());

async function member(kind: Provider = 'circleci', options: { remoteId?: string; slug?: string; teamId?: string; token?: string } = {}) {
    const { accessToken } = await login(db, randomUUID(), { subject: randomUUID(), expiresAt: new Date(Date.now() + 600000) }, 'apple-token');
    const accountId = await authenticate(db, accessToken);
    const connectionId = randomUUID(), projectId = randomUUID(), token = options.token ?? `token-${randomUUID()}`;
    await db.query('INSERT INTO connections(id,account_id,provider,label,credential) VALUES($1,$2,$3,$4,$5)',
        [connectionId, accountId, kind, 'Team', sealProviderCredential(token, accountId, connectionId)]);
    const metadata = kind === 'circleci' ? { slug: options.slug ?? 'gh/fntune/app' } : options.teamId === undefined ? { teamId: 'team_run' } : options.teamId ? { teamId: options.teamId } : {};
    await db.query('INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata) VALUES($1,$2,$3,$4,true,$5)',
        [projectId, connectionId, options.remoteId ?? (kind === 'circleci' ? 'github/fntune/app' : 'prj_run'), 'App', JSON.stringify(metadata)]);
    await db.query("INSERT INTO devices(id,account_id,token,environment) VALUES('phone',$1,$2,'sandbox')", [accountId, randomUUID().replaceAll('-', '')]);
    return { accountId, connectionId, projectId, accessToken, token };
}

function circleEvent(workflowId = randomUUID(), at = timestamp(), slug = 'gh/FnTune/app') {
    return { id: randomUUID(), type: 'workflow-completed', happened_at: at, project: { slug },
        workflow: { id: workflowId, status: 'success', stopped_at: at, created_at: timestamp(-10000) },
        pipeline: { number: 16, vcs: { branch: 'main', revision: 'abc123' } } };
}

function vercelEvent(id = `dpl_${randomUUID()}`, team: string | null = 'team_run', at = timestamp()) {
    return { id: randomUUID(), type: 'deployment.succeeded', createdAt: Date.parse(at), payload: { project: { id: 'prj_run' },
        ...(team ? { team: { id: team } } : {}), deployment: { id, createdAt: Date.now() - 5000, meta: { githubCommitRef: 'main' } } } };
}

function signed(sourceId: string, value: unknown, secret: string, provider: Provider = 'circleci') {
    const raw = JSON.stringify(value);
    const digest = createHmac(provider === 'vercel' ? 'sha1' : 'sha256', secret).update(raw).digest('hex');
    const header: Record<string, string> = provider === 'vercel' ? { 'x-vercel-signature': digest } : { 'circleci-signature': `v1=${digest}` };
    return new Request(`https://runsnext.example/v1/webhooks/${sourceId}`, { method: 'POST', body: raw, headers: { 'Content-Type': 'application/json', ...header } });
}

async function deliveries(eventKey: string) {
    return (await db.query<{ id: string; project_id: string; processed_at: Date | null }>(`SELECT d.id,d.project_id,d.processed_at
        FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id WHERE e.event_key=$1 ORDER BY d.project_id`, [eventKey])).rows;
}

async function processAll(hooks: Webhooks, eventKey: string) {
    for (const delivery of await deliveries(eventKey)) {
        await db.query('UPDATE webhook_deliveries SET next_attempt_at=now() WHERE id=$1', [delivery.id]);
        await hooks.process(delivery.id);
    }
}

// The manual path for the first member, verified by one delivery, then webhooks for everyone listed.
async function sharedCircleSource(providers: ProviderClient, ...members: Awaited<ReturnType<typeof member>>[]) {
    const hooks = new Webhooks(db, providers, enqueue);
    const hook = await hooks.configure(members[0]!.accountId, members[0]!.projectId, 'provider');
    const key = (await one<{ remote_key: string }>(db, 'SELECT remote_key FROM webhook_sources WHERE id=$1', [hook.id]))!.remote_key;
    const probe = circleEvent(undefined, undefined, key);
    await hooks.receive(hook.id, signed(hook.id, probe, hook.secret!));
    await processAll(hooks, probe.id);
    for (const each of members) await hooks.setMode(each.accountId, each.projectId, 'webhook');
    return { hooks, hook, secret: hook.secret! };
}

describe('shared webhook sources', () => {
    it('uses CircleCI IDs for app projects while retaining the catalog identity and GitHub and Bitbucket paths', async () => {
        const ids = `${randomUUID()}/${randomUUID()}`;
        const project = { username: 'Team', reponame: 'App' };
        const http = new HTTPProviders(async () => Response.json([
            { ...project, vcs_type: 'github' },
            { ...project, vcs_type: 'bitbucket' },
            { ...project, vcs_type: 'circleci', vcs_url: `//circleci.com/${ids}` },
        ]));
        const catalog = await http.projects({ provider: 'circleci', token: 'test' });
        expect(catalog.map(p => [p.remoteId, p.metadata.slug])).toEqual([
            ['github/Team/App', 'gh/Team/App'],
            ['bitbucket/Team/App', 'bb/Team/App'],
            ['circleci/Team/App', `circleci/${ids}`],
        ]);
    });

    it.each([
        `//circleci.com/${randomUUID()}`,
        '//circleci.com/Team/App',
        `https://example.org/${randomUUID()}/${randomUUID()}`,
    ])('rejects an invalid CircleCI app address %s', async address => {
        const http = new HTTPProviders(async () => Response.json([
            { vcs_type: 'circleci', username: 'Team', reponame: 'App', vcs_url: address },
        ]));
        await expect(http.projects({ provider: 'circleci', token: 'test' })).rejects.toMatchObject({ code: 'invalid_provider_response' });
    });

    it('polls a saved CircleCI app watch and switches only after a verified completion without rediscovery', async () => {
        const ids = `${randomUUID()}/${randomUUID()}`, slug = `circleci/${ids}`;
        const owner = await member('circleci', { remoteId: 'circleci/Team/App', slug: 'bb/Team/App' });
        await db.query('UPDATE projects SET repository=$2, failure_count=3 WHERE id=$1', [owner.projectId, `//circleci.com/${ids}`]);
        const http = new HTTPProviders(async url => {
            expect(String(url)).toBe(`https://circleci.com/api/v2/project/${slug}/pipeline`);
            return Response.json({ items: [] });
        });
        await pollProject(db, http, owner.projectId);
        expect(await one(db, 'SELECT failure_count,baseline_at IS NOT NULL AS started FROM projects WHERE id=$1', [owner.projectId]))
            .toEqual({ failure_count: 0, started: true });
        const providers = stub(), hooks = new Webhooks(db, providers, enqueue);
        const waiting = await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        expect(waiting).toMatchObject({ mode: 'legacy', pending: true });
        expect(providers.registerWebhook).toHaveBeenCalledWith(expect.objectContaining({ metadata: { slug } }), expect.anything(), expect.anything());
        const source = waiting.hooks[0]!.id, secret = await registeredSecret(providers);
        const wrong = circleEvent(undefined, undefined, 'bb/Team/App');
        await expect(hooks.receive(source, signed(source, wrong, secret))).rejects.toMatchObject({ code: 'wrong_webhook_project' });
        const completeWorkflow = async () => {
            const event = circleEvent(undefined, timestamp(1000), slug);
            await hooks.receive(source, signed(source, event, secret));
            await processAll(hooks, event.id);
            return event.workflow.id;
        };
        await completeWorkflow();
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true, legacy: 0, pending: 0, unverified: 0 });
        const workflow = await completeWorkflow();
        const builds = await db.query("SELECT data->>'url' AS url FROM builds WHERE project_id=$1", [owner.projectId]);
        expect(builds.rows).toEqual([{ url: `https://app.circleci.com/pipelines/${slug}/16/workflows/${workflow}` }]);
        expect((await db.query('SELECT id FROM outbox WHERE account_id=$1', [owner.accountId])).rows).toHaveLength(1);
    });

    it('derives one source key per remote project', () => {
        const circle = (remote_id: string, slug?: string) => webhookSourceKey('circleci', { remote_id, metadata: slug ? { slug } : {} });
        expect(circle('github/FnTune/App')).toBe('gh/fntune/app');
        expect(circle('github/fntune/app', 'gh/FnTune/App')).toBe('gh/fntune/app');
        expect(circle('bitbucket/Team/Repo')).toBe('bb/team/repo');
        expect(circle('circleci/AbC/Def')).toBe('circleci/AbC/Def');
        expect(webhookSourceKey('vercel', { remote_id: 'prj_Run', metadata: { teamId: 'team_run' } })).toBe('prj_Run');
    });

    it('fans one CircleCI event out to every subscribed account, each with its own build, activity and push', async () => {
        const providers = stub(), first = await member(), second = await member('circleci', { remoteId: 'github/FnTune/App', slug: 'gh/FnTune/App' });
        const { hooks, hook, secret } = await sharedCircleSource(providers, first, second);
        expect((await db.query('SELECT id FROM webhook_sources')).rows).toEqual([{ id: hook.id }]);
        expect((await hooks.get(second.accountId, second.projectId))).toMatchObject({ mode: 'webhook', hooks: [{ id: hook.id, verified: true }] });
        enqueue.mockClear();
        const event = circleEvent();
        await hooks.receive(hook.id, signed(hook.id, event, secret));
        const received = await deliveries(event.id);
        expect(received.map(row => row.project_id).sort()).toEqual([first.projectId, second.projectId].sort());
        expect(enqueue.mock.calls.map(call => call[1]).sort()).toEqual(received.map(row => row.id).sort());
        await hooks.receive(hook.id, signed(hook.id, event, secret));
        expect(await deliveries(event.id)).toHaveLength(2);
        await processAll(hooks, event.id);
        for (const each of [first, second]) {
            const build = await one<{ data: ProviderBuild }>(db, 'SELECT data FROM builds WHERE project_id=$1', [each.projectId]);
            expect(build?.data).toMatchObject({ projectId: each.projectId, status: 'success', branch: 'main' });
            expect((await db.query('SELECT id FROM events WHERE account_id=$1', [each.accountId])).rows).toHaveLength(1);
            expect((await db.query('SELECT id FROM outbox WHERE account_id=$1', [each.accountId])).rows).toHaveLength(1);
        }
        expect((await one<{ data: ProviderBuild }>(db, 'SELECT data FROM builds WHERE project_id=$1', [second.projectId]))!.data.url)
            .toBe(`https://app.circleci.com/pipelines/gh/FnTune/App/16/workflows/${event.workflow.id}`);
        // Each account's own token read the run.
        expect(new Set((providers.webhookDetail as ReturnType<typeof vi.fn>).mock.calls.map(call => call[2].token))).toEqual(new Set([first.token, second.token]));
    });

    it('gives nothing to an account whose token cannot read the run and keeps its connection connected', async () => {
        const blocked = new Map<string, number>();
        const revoked = new Set<string>();
        const providers: ProviderClient = {
            ...stub(token => blocked.get(token) ?? 'ok'),
            validate: async (_provider, token) => {
                if (revoked.has(token)) throw new ProviderError(401, 30);
                return 'Team';
            },
        };
        const first = await member(), second = await member();
        const { hooks, hook, secret } = await sharedCircleSource(providers, first, second);
        for (const status of [401, 403, 404]) {
            blocked.set(second.token, status);
            const event = circleEvent();
            await hooks.receive(hook.id, signed(hook.id, event, secret));
            await processAll(hooks, event.id);
            expect((await deliveries(event.id)).every(row => row.processed_at)).toBe(true);
        }
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [first.projectId])).rows).toHaveLength(3);
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [second.projectId])).rows).toHaveLength(0);
        expect((await db.query('SELECT id FROM outbox WHERE account_id=$1', [second.accountId])).rows).toHaveLength(0);
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [second.connectionId])).toEqual({ needs_reconnect: false });
        // A rejected token is still the connection's problem.
        revoked.add(second.token);
        blocked.set(second.token, 401);
        const event = circleEvent();
        await hooks.receive(hook.id, signed(hook.id, event, secret));
        const target = (await deliveries(event.id)).find(row => row.project_id === second.projectId)!;
        await expect(runEventJob(db, providers, target.id, enqueue)).rejects.toBeInstanceOf(RetryWork);
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [second.connectionId])).toEqual({ needs_reconnect: true });
    });

    it('retries only the delivery whose provider read failed for a moment', async () => {
        const failing = new Set<string>();
        const providers = stub(token => failing.has(token) ? 503 : 'ok');
        const first = await member(), second = await member();
        const { hooks, hook, secret } = await sharedCircleSource(providers, first, second);
        failing.add(first.token);
        const event = circleEvent();
        await hooks.receive(hook.id, signed(hook.id, event, secret));
        const [a, b] = await deliveries(event.id);
        const byProject = new Map([[a!.project_id, a!], [b!.project_id, b!]]);
        await expect(runEventJob(db, providers, byProject.get(first.projectId)!.id, enqueue)).rejects.toMatchObject({ seconds: 30 });
        await runEventJob(db, providers, byProject.get(second.projectId)!.id, enqueue);
        const state = await db.query<{ project_id: string; processed_at: Date | null; next_attempt_at: Date }>(
            'SELECT project_id,processed_at,next_attempt_at FROM webhook_deliveries WHERE id=ANY($1::uuid[])', [[a!.id, b!.id]]);
        const after = new Map(state.rows.map(row => [row.project_id, row]));
        expect(after.get(first.projectId)!.processed_at).toBeNull();
        expect(new Date(after.get(first.projectId)!.next_attempt_at).getTime()).toBeGreaterThan(Date.now() + 20000);
        expect(after.get(second.projectId)!.processed_at).not.toBeNull();
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [second.projectId])).rows).toHaveLength(1);
        failing.clear();
        await db.query('UPDATE webhook_deliveries SET next_attempt_at=now() WHERE id=$1', [byProject.get(first.projectId)!.id]);
        await runEventJob(db, providers, byProject.get(first.projectId)!.id, enqueue);
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [first.projectId])).rows).toHaveLength(1);
        // The probe, the failed read, the other account's read and the retry.
        expect(providers.webhookDetail).toHaveBeenCalledTimes(4);
    });

    it('rejects a wrong secret and an event signed before rotation', async () => {
        const providers = stub(), owner = await member(), hooks = new Webhooks(db, providers, enqueue);
        const hook = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        const app = createApp({ db, providers, enqueue });
        expect((await app.fetch(signed(hook.id, circleEvent(), 'not-the-secret'))).status).toBe(401);
        const early = circleEvent();
        expect((await app.fetch(signed(hook.id, early, hook.secret!))).status).toBe(202);
        const rotated = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        expect(rotated).toMatchObject({ id: hook.id, secret: expect.any(String) });
        expect(rotated.secret).not.toBe(hook.secret);
        expect((await app.fetch(signed(hook.id, circleEvent(), hook.secret!))).status).toBe(401);
        // The delivery stored under the previous generation is never applied.
        const [stale] = await deliveries(early.id);
        await expect(hooks.process(stale!.id)).resolves.toEqual([]);
        expect((await app.fetch(signed(hook.id, circleEvent(), rotated.secret!))).status).toBe(202);
        expect((await app.fetch(signed(randomUUID(), circleEvent(), rotated.secret!))).status).toBe(401);
    });

    it('skips only the Vercel subscriber whose project is in another team', async () => {
        const providers = stub(), here = await member('vercel'), moved = await member('vercel', { teamId: 'team_other' });
        const hooks = new Webhooks(db, providers, enqueue), secret = 's'.repeat(32);
        const hook = await hooks.configure(here.accountId, here.projectId, 'provider', secret);
        expect((await hooks.configure(moved.accountId, moved.projectId, 'provider')).id).toBe(hook.id);
        const probe = vercelEvent();
        await hooks.receive(hook.id, signed(hook.id, probe, secret, 'vercel'));
        await processAll(hooks, probe.id);
        await hooks.setMode(here.accountId, here.projectId, 'webhook');
        await hooks.setMode(moved.accountId, moved.projectId, 'webhook');
        const event = vercelEvent();
        await hooks.receive(hook.id, signed(hook.id, event, secret, 'vercel'));
        await processAll(hooks, event.id);
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [here.projectId])).rows).toHaveLength(1);
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [moved.projectId])).rows).toHaveLength(0);
        expect((await deliveries(event.id)).every(row => row.processed_at)).toBe(true);
        expect((providers.detail as ReturnType<typeof vi.fn>).mock.calls.map(call => call[2].token)).not.toContain(moved.token);
    });

    it('keeps polling a pending project and switches every waiting project on the first verified delivery', async () => {
        const providers = stub(), first = await member(), second = await member();
        const hooks = new Webhooks(db, providers, enqueue);
        const hook = await hooks.configure(first.accountId, first.projectId, 'provider');
        expect(await hooks.setMode(second.accountId, second.projectId, 'webhook')).toMatchObject({ mode: 'legacy', pending: true,
            hooks: [{ id: hook.id, pending: true, shared: true, verified: false, automatic: true }] });
        expect(await hooks.setMode(first.accountId, first.projectId, 'webhook')).toMatchObject({ mode: 'legacy', pending: true });
        expect(await cutoverReadiness(db)).toMatchObject({ ready: false, legacy: 2, pending: 2, unverified: 0 });
        await pollProject(db, providers, second.projectId);
        expect(providers.builds).toHaveBeenCalledTimes(1);
        const event = circleEvent();
        await hooks.receive(hook.id, signed(hook.id, event, hook.secret!));
        const [delivery] = await deliveries(event.id);
        await db.query('UPDATE webhook_deliveries SET next_attempt_at=now() WHERE id=$1', [delivery!.id]);
        await hooks.process(delivery!.id);
        // One verified delivery switched both projects in the same transaction.
        expect((await db.query("SELECT id FROM projects WHERE monitoring_mode='webhook'")).rows).toHaveLength(2);
        expect((await db.query('SELECT project_id FROM webhook_subscriptions WHERE switch_on_verify')).rows).toHaveLength(0);
        expect(await hooks.get(second.accountId, second.projectId)).toMatchObject({ mode: 'webhook', pending: false, hooks: [{ verified: true, pending: false }] });
        await processAll(hooks, event.id);
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(0);
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true, legacy: 0, pending: 0, unverified: 0 });
        await pollProject(db, providers, second.projectId);
        expect(providers.builds).toHaveBeenCalledTimes(1);
        const next = circleEvent();
        await hooks.receive(hook.id, signed(hook.id, next, hook.secret!));
        await processAll(hooks, next.id);
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(2);
    });

    it('in device mode records the first confirmed completion only for the account with access', async () => {
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', 'device');
        try {
            const owner = await member(), denied = await member();
            const providers = stub(token => token === denied.token ? 403 : 'ok');
            const hooks = new Webhooks(db, providers, enqueue);
            const source = (await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).hooks[0]!.id;
            await hooks.setMode(denied.accountId, denied.projectId, 'webhook');
            // The owner closed the app before its first check. Both the event and the push must survive.
            const event = circleEvent();
            await hooks.receive(source, signed(source, event, await registeredSecret(providers)));
            await processAll(hooks, event.id);
            await processAll(hooks, event.id);
            expect(await hooks.get(owner.accountId, owner.projectId)).toMatchObject({ mode: 'webhook', pending: false });
            expect(await hooks.get(denied.accountId, denied.projectId)).toMatchObject({ mode: 'legacy', pending: true });
            expect(await hooks.setMode(denied.accountId, denied.projectId, 'webhook')).toMatchObject({ mode: 'legacy', pending: true });
            const joining = await member();
            expect(await hooks.setMode(joining.accountId, joining.projectId, 'webhook')).toMatchObject({ mode: 'legacy', pending: true });
            expect((await db.query('SELECT project_id,status FROM builds')).rows).toEqual([{ project_id: owner.projectId, status: 'success' }]);
            expect((await db.query('SELECT account_id FROM events')).rows).toEqual([{ account_id: owner.accountId }]);
            expect((await db.query('SELECT account_id FROM outbox')).rows).toEqual([{ account_id: owner.accountId }]);
        } finally { vi.unstubAllEnvs(); }
    });

    it('switches a second account at once when the source is already verified', async () => {
        const providers = stub(), first = await member(), second = await member();
        const { hooks } = await sharedCircleSource(providers, first);
        const reads = (providers.webhookDetail as ReturnType<typeof vi.fn>).mock.calls.length;
        expect(await hooks.setMode(second.accountId, second.projectId, 'webhook')).toMatchObject({ mode: 'webhook', pending: false, hooks: [{ verified: true, shared: true }] });
        expect((providers.webhookDetail as ReturnType<typeof vi.fn>).mock.calls.length).toBe(reads);
        expect(providers.builds).not.toHaveBeenCalled();
        expect(providers.registerWebhook).not.toHaveBeenCalled();
    });

    it('counts webhook projects without a verified source as unverified', async () => {
        const providers = stub(), first = await member(), second = await member();
        await sharedCircleSource(providers, first);
        await db.query("UPDATE projects SET monitoring_mode='webhook' WHERE id=$1", [second.projectId]);
        expect(await cutoverReadiness(db)).toMatchObject({ ready: false, legacy: 0, unverified: 1 });
    });

    it('rejoins the verified source when a webhook project is watched again', async () => {
        const providers = stub(), first = await member(), second = await member();
        const { hook } = await sharedCircleSource(providers, first, second);
        const app = createApp({ db, providers, enqueue });
        const watch = (isWatched: boolean) => app.request(`/v1/projects/${second.projectId}/watch`, { method: 'PUT',
            headers: { Authorization: `Bearer ${second.accessToken}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ isWatched }) });
        expect((await watch(false)).status).toBe(200);
        expect((await db.query('SELECT project_id FROM webhook_subscriptions WHERE source_id=$1', [hook.id])).rows).toEqual([{ project_id: first.projectId }]);
        expect((await watch(true)).status).toBe(200);
        expect((await db.query('SELECT project_id FROM webhook_subscriptions WHERE source_id=$1', [hook.id])).rows).toHaveLength(2);
        expect(await one(db, 'SELECT monitoring_mode FROM projects WHERE id=$1', [second.projectId])).toEqual({ monitoring_mode: 'webhook' });
    });
});

describe('automatic CircleCI registration', () => {
    it('registers one webhook for two accounts and switches both on its first verified delivery', async () => {
        const providers = stub(), first = await member(), second = await member();
        const hooks = new Webhooks(db, providers, enqueue);
        const pending = await hooks.setMode(first.accountId, first.projectId, 'webhook');
        expect(pending).toMatchObject({ mode: 'legacy', pending: true, hooks: [{ automatic: true, configured: true, verified: false, shared: false, setupError: null }] });
        const source = pending.hooks[0]!.id;
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
        const [project, target, access] = mock(providers.registerWebhook).mock.calls[0]!;
        expect(project).toMatchObject({ id: first.projectId, metadata: { slug: 'gh/fntune/app' } });
        expect(target).toEqual({ url: `https://runsnext.example/v1/webhooks/${source}`, secret: expect.any(String) });
        expect(access.token).toBe(first.token);
        expect(await one(db, 'SELECT registered_by FROM webhook_sources WHERE id=$1', [source])).toEqual({ registered_by: first.connectionId });
        expect(await hooks.setMode(second.accountId, second.projectId, 'webhook')).toMatchObject({ mode: 'legacy', pending: true, hooks: [{ id: source, shared: true }] });
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
        // The secret is never handed to a client once runsnext registered the webhook.
        const manual = await hooks.configure(second.accountId, second.projectId, 'provider');
        expect(manual).toMatchObject({ id: source, secret: null, shared: true, automatic: true });
        expect(JSON.stringify(await hooks.get(second.accountId, second.projectId))).not.toContain(await registeredSecret(providers));
        const event = circleEvent();
        await hooks.receive(source, signed(source, event, await registeredSecret(providers)));
        await processAll(hooks, event.id);
        expect((await db.query("SELECT id FROM projects WHERE monitoring_mode='webhook'")).rows).toHaveLength(2);
        const next = circleEvent();
        await hooks.receive(source, signed(source, next, await registeredSecret(providers)));
        await processAll(hooks, next.id);
        expect((await db.query('SELECT DISTINCT project_id FROM builds')).rows).toHaveLength(2);
        expect((await db.query('SELECT DISTINCT account_id FROM outbox')).rows).toHaveLength(2);
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
    });

    it('answers a refused registration with webhook_setup_required and keeps the manual path working', async () => {
        const providers = stub(() => 'ok', () => 403), owner = await member();
        const app = createApp({ db, providers, enqueue });
        const response = await app.request(`/v1/projects/${owner.projectId}/monitoring`, { method: 'PUT',
            headers: { Authorization: `Bearer ${owner.accessToken}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ mode: 'webhook' }) });
        expect(response.status).toBe(409);
        expect(await response.json()).toEqual({ error: { code: 'webhook_setup_required',
            message: 'CircleCI did not allow runsnext to add a webhook to this project. Your token may need admin access. Set it up by hand instead.' } });
        const hooks = new Webhooks(db, providers, enqueue);
        const status = await hooks.get(owner.accountId, owner.projectId);
        expect(status).toMatchObject({ mode: 'legacy', pending: false, hooks: [{ automatic: false, configured: false, setupError: 'CircleCI did not allow runsnext to add a webhook (HTTP 403).' }] });
        const manual = await hooks.configure(owner.accountId, owner.projectId, 'provider');
        expect(manual).toMatchObject({ id: status.hooks[0]!.id, secret: expect.any(String), configured: true });
        const probe = circleEvent();
        await hooks.receive(manual.id, signed(manual.id, probe, manual.secret!));
        await processAll(hooks, probe.id);
        expect(await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).toMatchObject({ mode: 'webhook', hooks: [{ verified: true }] });
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
        // Once verified, the manual path keeps the secret to itself.
        expect(await hooks.configure(owner.accountId, owner.projectId, 'provider')).toMatchObject({ id: manual.id, secret: null, shared: true });
    });

    it.each(['lookup', 'creation'])('identifies the CircleCI %s that returned 404 without retrying setup', async stage => {
        const owner = await member();
        const fetcher = vi.fn(async (_input: Parameters<typeof fetch>[0], init?: RequestInit) => {
            if (stage === 'creation' && init?.method === 'GET') return Response.json({ id: randomUUID() });
            return Response.json({ message: 'private provider details' }, { status: 404 });
        });
        const hooks = new Webhooks(db, new HTTPProviders(fetcher), enqueue);
        const expected = stage === 'lookup' ? /could not find this project/ : /404 when creating the webhook/;
        await expect(hooks.setMode(owner.accountId, owner.projectId, 'webhook')).rejects.toMatchObject({
            code: 'webhook_setup_required', message: expect.stringMatching(expected),
        });
        const status = await hooks.get(owner.accountId, owner.projectId);
        expect(status).toMatchObject({ mode: 'legacy', pending: false, hooks: [{ configured: false, setupError: expect.stringMatching(expected) }] });
        expect(JSON.stringify(status)).not.toContain('private provider details');
        expect(fetcher).toHaveBeenCalledTimes(stage === 'lookup' ? 1 : 2);
    });

    it('reports a provider outage as retryable and leaves nothing behind', async () => {
        const providers = stub(() => 'ok', () => 503), owner = await member();
        const app = createApp({ db, providers, enqueue });
        const response = await app.request(`/v1/projects/${owner.projectId}/monitoring`, { method: 'PUT',
            headers: { Authorization: `Bearer ${owner.accessToken}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ mode: 'webhook' }) });
        expect(response.status).toBe(502);
        expect((await db.query('SELECT id FROM webhook_sources')).rows).toHaveLength(0);
    });

    it('replaces the signing secret of a registered webhook in place', async () => {
        const providers = stub(), owner = await member(), hooks = new Webhooks(db, providers, enqueue);
        const source = (await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).hooks[0]!.id;
        const remote = await one<{ remote_webhook_id: string }>(db, 'SELECT remote_webhook_id FROM webhook_sources WHERE id=$1', [source]);
        await db.query('UPDATE webhook_sources SET secret=NULL WHERE id=$1', [source]);
        await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
        expect(mock(providers.updateWebhook).mock.calls[0]!.slice(0, 2)).toEqual([remote!.remote_webhook_id, expect.objectContaining({ id: owner.projectId })]);
        const secret = mock(providers.updateWebhook).mock.calls[0]![2].secret as string;
        expect(await one(db, 'SELECT generation,remote_webhook_id FROM webhook_sources WHERE id=$1', [source])).toEqual({ generation: 2, remote_webhook_id: remote!.remote_webhook_id });
        const event = circleEvent();
        await hooks.receive(source, signed(source, event, secret));
        expect(await deliveries(event.id)).toHaveLength(1);
    });

    it('keeps the source while another account subscribes and removes the webhook once with the last one', async () => {
        const providers = stub(), registrar = await member(), other = await member();
        const hooks = new Webhooks(db, providers, enqueue);
        const source = (await hooks.setMode(registrar.accountId, registrar.projectId, 'webhook')).hooks[0]!.id;
        await hooks.setMode(other.accountId, other.projectId, 'webhook');
        const app = createApp({ db, providers, enqueue, revokeApple: async () => {} });
        const deleted = await app.request('/v1/account', { method: 'DELETE', headers: { Authorization: `Bearer ${registrar.accessToken}` } });
        expect(deleted.status).toBe(204);
        expect(providers.removeWebhook).not.toHaveBeenCalled();
        expect(await one(db, 'SELECT registered_by FROM webhook_sources WHERE id=$1', [source])).toEqual({ registered_by: null });
        expect(await hooks.get(other.accountId, other.projectId)).toMatchObject({ hooks: [{ id: source, shared: false, automatic: true }] });
        const removed = await app.request(`/v1/connections/${other.connectionId}`, { method: 'DELETE', headers: { Authorization: `Bearer ${other.accessToken}` } });
        expect(removed.status).toBe(204);
        expect(providers.removeWebhook).toHaveBeenCalledTimes(1);
        const [webhookId, , access] = mock(providers.removeWebhook).mock.calls[0]!;
        expect(webhookId).toMatch(/^hook-/);
        expect(access.token).toBe(other.token);
        expect((await db.query('SELECT id FROM webhook_sources')).rows).toHaveLength(0);
    });

    it('records a refused removal and keeps the webhook for the next subscriber', async () => {
        const providers = stub(), owner = await member(), hooks = new Webhooks(db, providers, enqueue);
        const source = (await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).hooks[0]!.id;
        mock(providers.removeWebhook).mockRejectedValueOnce(new ProviderError(403));
        await hooks.setMode(owner.accountId, owner.projectId, 'legacy');
        expect(await one(db, 'SELECT registration_error FROM webhook_sources WHERE id=$1', [source]))
            .toEqual({ registration_error: 'runsnext could not remove the CircleCI webhook (HTTP 403).' });
        expect(await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).toMatchObject({ pending: true, hooks: [{ id: source, automatic: true }] });
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
        await hooks.setMode(owner.accountId, owner.projectId, 'manual');
        expect(providers.removeWebhook).toHaveBeenCalledTimes(2);
        expect((await db.query('SELECT id FROM webhook_sources')).rows).toHaveLength(0);
    });

    it('calls CircleCI API v2 to register, rotate and remove a webhook', async () => {
        const calls: { method: string; url: string; body?: unknown; token: string | null }[] = [];
        const fetcher = vi.fn(async (url: RequestInfo | URL, init?: RequestInit) => {
            calls.push({ method: init?.method ?? 'GET', url: `${url}`, body: init?.body ? JSON.parse(`${init.body}`) : undefined,
                token: new Headers(init?.headers).get('Circle-Token') });
            if (`${url}`.endsWith('/api/v2/project/gh/fntune/app')) return Response.json({ id: 'project-uuid', slug: 'gh/fntune/app' });
            if (init?.method === 'POST') return Response.json({ id: 'webhook-uuid', signing_secret: '********' }, { status: 201 });
            return Response.json({ message: 'ok' });
        });
        const http = new HTTPProviders(fetcher);
        const project = { id: 'p-1', remoteId: 'github/fntune/app', name: 'app', metadata: { slug: 'gh/fntune/app' } };
        const access = { provider: 'circleci' as const, token: 'circle-token' };
        expect(await http.registerWebhook(project, { url: 'https://runsnext.example/v1/webhooks/s-1', secret: 'shh' }, access)).toEqual({ id: 'webhook-uuid' });
        await http.updateWebhook('webhook-uuid', project, { url: 'https://runsnext.example/v1/webhooks/s-1', secret: 'new' }, access);
        await http.removeWebhook('webhook-uuid', project, access);
        expect(calls).toEqual([
            { method: 'GET', url: 'https://circleci.com/api/v2/project/gh/fntune/app', body: undefined, token: 'circle-token' },
            { method: 'POST', url: 'https://circleci.com/api/v2/webhook', token: 'circle-token', body: { name: 'runsnext',
                events: ['workflow-completed', 'job-completed'], url: 'https://runsnext.example/v1/webhooks/s-1', 'verify-tls': true,
                'signing-secret': 'shh', scope: { id: 'project-uuid', type: 'project' } } },
            { method: 'PUT', url: 'https://circleci.com/api/v2/webhook/webhook-uuid', token: 'circle-token',
                body: { url: 'https://runsnext.example/v1/webhooks/s-1', 'signing-secret': 'new' } },
            { method: 'DELETE', url: 'https://circleci.com/api/v2/webhook/webhook-uuid', body: undefined, token: 'circle-token' },
        ]);
    });
});

describe('automatic Vercel registration', () => {
    it('stores the secret Vercel issues and verifies its signed deliveries', async () => {
        const providers = stub(), owner = await member('vercel'), teammate = await member('vercel');
        const hooks = new Webhooks(db, providers, enqueue);
        const pending = await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        expect(pending).toMatchObject({ mode: 'legacy', pending: true, hooks: [{ automatic: true, configured: true }] });
        const source = pending.hooks[0]!.id;
        expect(mock(providers.registerWebhook).mock.calls[0]![1]).toEqual({ url: `https://runsnext.example/v1/webhooks/${source}`, secret: undefined });
        expect(await hooks.setMode(teammate.accountId, teammate.projectId, 'webhook')).toMatchObject({ pending: true, hooks: [{ id: source, shared: true }] });
        // A secret typed in later for this source is ignored, never swapped in.
        expect(await hooks.configure(teammate.accountId, teammate.projectId, 'provider', 'x'.repeat(32))).toMatchObject({ id: source, secret: null, shared: true });
        const secret = await registeredSecret(providers);
        const app = createApp({ db, providers, enqueue });
        expect((await app.fetch(signed(source, vercelEvent(), 'x'.repeat(32), 'vercel'))).status).toBe(401);
        const event = vercelEvent();
        expect((await app.fetch(signed(source, event, secret, 'vercel'))).status).toBe(202);
        await processAll(hooks, event.id);
        expect((await db.query("SELECT id FROM projects WHERE monitoring_mode='webhook'")).rows).toHaveLength(2);
        expect(providers.registerWebhook).toHaveBeenCalledTimes(1);
    });

    it('creates the webhook again in the new team after the project moves', async () => {
        const providers = stub(), owner = await member('vercel'), hooks = new Webhooks(db, providers, enqueue);
        const source = (await hooks.setMode(owner.accountId, owner.projectId, 'webhook')).hooks[0]!.id;
        const first = await one<{ remote_webhook_id: string }>(db, 'SELECT remote_webhook_id FROM webhook_sources WHERE id=$1', [source]);
        const probe = vercelEvent();
        await hooks.receive(source, signed(source, probe, await registeredSecret(providers), 'vercel'));
        await processAll(hooks, probe.id);
        await db.query(`UPDATE projects SET metadata='{"teamId":"team_next"}'::jsonb WHERE id=$1`, [owner.projectId]);
        expect(await hooks.get(owner.accountId, owner.projectId)).toMatchObject({ mode: 'webhook', hooks: [{ configured: false, verified: false, automatic: true }] });
        await hooks.setMode(owner.accountId, owner.projectId, 'webhook');
        expect(mock(providers.removeWebhook).mock.calls[0]![0]).toBe(first!.remote_webhook_id);
        expect(providers.registerWebhook).toHaveBeenCalledTimes(2);
        expect(mock(providers.registerWebhook).mock.calls[1]![0]).toMatchObject({ metadata: { teamId: 'team_next' } });
        const moved = vercelEvent(undefined, 'team_next');
        await hooks.receive(source, signed(source, moved, await registeredSecret(providers), 'vercel'));
        await processAll(hooks, moved.id);
        expect(await cutoverReadiness(db)).toMatchObject({ ready: true });
    });

    it('calls the Vercel webhooks API in the project team', async () => {
        const calls: { method: string; url: string; body?: unknown }[] = [];
        const fetcher = vi.fn(async (url: RequestInfo | URL, init?: RequestInit) => {
            calls.push({ method: init?.method ?? 'GET', url: `${url}`, body: init?.body ? JSON.parse(`${init.body}`) : undefined });
            return init?.method === 'POST' ? Response.json({ id: 'hook_1', secret: 'issued', projectIds: ['prj_run'] }) : new Response(null, { status: 204 });
        });
        const http = new HTTPProviders(fetcher);
        const project = { id: 'p-1', remoteId: 'prj_run', name: 'app', metadata: { teamId: 'team_run' } };
        const access = { provider: 'vercel' as const, token: 'vercel-token' };
        expect(await http.registerWebhook(project, { url: 'https://runsnext.example/v1/webhooks/s-1' }, access)).toEqual({ id: 'hook_1', secret: 'issued' });
        await http.removeWebhook('hook_1', project, access);
        await http.registerWebhook({ ...project, metadata: {} }, { url: 'https://runsnext.example/v1/webhooks/s-1' }, { ...access, scopeId: 'team_scope' });
        expect(calls).toEqual([
            { method: 'POST', url: 'https://api.vercel.com/v1/webhooks?teamId=team_run', body: { url: 'https://runsnext.example/v1/webhooks/s-1',
                events: ['deployment.created', 'deployment.succeeded', 'deployment.error', 'deployment.canceled'], projectIds: ['prj_run'] } },
            { method: 'DELETE', url: 'https://api.vercel.com/v1/webhooks/hook_1?teamId=team_run', body: undefined },
            { method: 'POST', url: 'https://api.vercel.com/v1/webhooks?teamId=team_scope', body: expect.objectContaining({ projectIds: ['prj_run'] }) },
        ]);
    });
});

describe('switch all projects to webhooks', () => {
    async function another(accountId: string, kind: Provider, remoteId: string, metadata: Record<string, string>, name: string, token = `token-${randomUUID()}`) {
        const connectionId = randomUUID(), projectId = randomUUID();
        await db.query('INSERT INTO connections(id,account_id,provider,label,credential) VALUES($1,$2,$3,$4,$5)',
            [connectionId, accountId, kind, 'Team', sealProviderCredential(token, accountId, connectionId)]);
        await db.query('INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata) VALUES($1,$2,$3,$4,true,$5)',
            [projectId, connectionId, remoteId, name, JSON.stringify(metadata)]);
        return { projectId, token };
    }

    it('reports one outcome per watched project, keeps going past failures and repeats without new work', async () => {
        const refusedToken = 'token-refused', flakyToken = 'token-flaky';
        const providers = stub(() => 'ok', token => token === refusedToken ? 403 : token === flakyToken ? 503 : 'ok');
        const teammate = await member('circleci', { slug: 'gh/fntune/shared', remoteId: 'github/fntune/shared' });
        await sharedCircleSource(providers, teammate);
        const owner = await member('circleci');
        const shared = await another(owner.accountId, 'circleci', 'github/fntune/shared', { slug: 'gh/fntune/shared' }, 'B shared');
        const refused = await another(owner.accountId, 'vercel', 'prj_refused', { teamId: 'team_run' }, 'C refused', refusedToken);
        const flaky = await another(owner.accountId, 'circleci', 'github/fntune/flaky', { slug: 'gh/fntune/flaky' }, 'D flaky', flakyToken);
        await db.query("UPDATE projects SET name='A app' WHERE id=$1", [owner.projectId]);
        await db.query('INSERT INTO projects(id,connection_id,remote_id,name,watched) SELECT $1,connection_id,$2,$3,false FROM projects WHERE id=$4',
            [randomUUID(), 'github/fntune/unwatched', 'E unwatched', owner.projectId]);
        mock(providers.registerWebhook).mockClear();
        const app = createApp({ db, providers, enqueue });
        const run = async () => {
            const response = await app.request('/v1/monitoring/webhooks', { method: 'POST', headers: { Authorization: `Bearer ${owner.accessToken}` } });
            expect(response.status).toBe(200);
            return (await response.json()).items;
        };
        const expected = [
            { projectId: owner.projectId, outcome: 'pending' },
            { projectId: shared.projectId, outcome: 'switched' },
            { projectId: refused.projectId, outcome: 'setup_required', message: 'Vercel did not allow runsnext to add a webhook to this project. Your token may need access to the project\'s team. Set it up by hand instead.' },
            { projectId: flaky.projectId, outcome: 'error', message: 'CircleCI is temporarily unavailable. Try again.' },
        ];
        expect(await run()).toEqual(expected);
        expect(providers.registerWebhook).toHaveBeenCalledTimes(3);
        expect((await db.query('SELECT id FROM webhook_sources WHERE remote_webhook_id IS NOT NULL')).rows).toHaveLength(1);
        expect(await run()).toEqual(expected);
        // Only the refused and the unavailable projects asked again; the pending one is already registered.
        expect(providers.registerWebhook).toHaveBeenCalledTimes(5);
        expect((await db.query('SELECT id FROM webhook_sources WHERE remote_webhook_id IS NOT NULL')).rows).toHaveLength(1);
        expect((await db.query('SELECT project_id FROM webhook_subscriptions WHERE switch_on_verify')).rows).toEqual([{ project_id: owner.projectId }]);
    });
});

describe('migration 007', () => {
    const before = async () => {
        const instance = new PGlite();
        const all = await migrations();
        for (const migration of all.filter(item => item.name < '007')) await instance.exec(migration.sql);
        return { instance, latest: all.filter(item => item.name >= '007') };
    };

    it('turns hooks into shared sources that keep their ids, secrets and pending events', async () => {
        const { instance, latest } = await before();
        const local = database(instance);
        const accounts = [randomUUID(), randomUUID(), randomUUID()];
        const connections = [randomUUID(), randomUUID(), randomUUID()];
        const projects = [randomUUID(), randomUUID(), randomUUID()];
        const hooks = [randomUUID(), randomUUID(), randomUUID()];
        for (const [index, account] of accounts.entries()) {
            await local.query('INSERT INTO accounts(id,apple_subject) VALUES($1,$2)', [account, randomUUID()]);
            await local.query("INSERT INTO connections(id,account_id,provider,label,credential) VALUES($1,$2,$3,'Team','sealed')",
                [connections[index], account, index === 2 ? 'vercel' : 'circleci']);
        }
        await local.query("INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata,monitoring_mode) VALUES($1,$2,'github/fntune/app','App',true,'{\"slug\":\"gh/fntune/app\"}','webhook')", [projects[0], connections[0]]);
        await local.query("INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata) VALUES($1,$2,'github/FnTune/App','App',true,'{}')", [projects[1], connections[1]]);
        await local.query("INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata) VALUES($1,$2,'prj_run','App',true,'{\"teamId\":\"team_run\"}')", [projects[2], connections[2]]);
        const secrets = hooks.map((hook, index) => encrypt(`secret-${index}`, `webhook:${accounts[index]}:${hook}`));
        // The second CircleCI hook was configured but never verified; the first was verified.
        await local.query("INSERT INTO webhook_hooks(id,project_id,kind,secret,generation,verified_at,last_delivery_at) VALUES($1,$2,'provider',$3,2,now()-interval '2 days',now())", [hooks[0], projects[0], secrets[0]]);
        await local.query("INSERT INTO webhook_hooks(id,project_id,kind,secret) VALUES($1,$2,'provider',$3)", [hooks[1], projects[1], secrets[1]]);
        await local.query("INSERT INTO webhook_hooks(id,project_id,kind,secret) VALUES($1,$2,'provider',$3)", [hooks[2], projects[2], secrets[2]]);
        const pending = randomUUID(), processed = randomUUID(), stale = randomUUID(), expired = randomUUID(), dropped = randomUUID();
        const event = (id: string, hook: string, generation: number, key: string, extra = '') =>
            local.query(`INSERT INTO webhook_events(id,hook_id,generation,event_key,data${extra ? ',' + extra.split('=')[0] : ''})
                VALUES($1,$2,$3,$4,'{}'::jsonb${extra ? ',' + extra.split('=')[1] : ''})`, [id, hook, generation, key]);
        await event(pending, hooks[0]!, 2, 'evt-pending');
        await event(processed, hooks[0]!, 2, 'evt-processed', 'processed_at=now()');
        await event(stale, hooks[0]!, 1, 'evt-stale');
        await event(expired, hooks[0]!, 2, 'evt-expired', "created_at=now()-interval '2 days'");
        await event(dropped, hooks[1]!, 1, 'evt-pending');
        for (const migration of latest) await instance.exec(migration.sql);

        const sources = (await local.query<{ id: string; remote_key: string; secret_context: string; generation: number; verified_at: Date | null }>(
            'SELECT id,remote_key,secret_context,generation,verified_at FROM webhook_sources ORDER BY remote_key')).rows;
        expect(sources).toEqual([
            { id: hooks[0], remote_key: 'gh/fntune/app', secret_context: `webhook:${accounts[0]}:${hooks[0]}`, generation: 2, verified_at: expect.any(Date) },
            { id: hooks[2], remote_key: 'prj_run', secret_context: `webhook:${accounts[2]}:${hooks[2]}`, generation: 1, verified_at: null },
        ]);
        const subscriptions = (await local.query<{ project_id: string; source_id: string }>('SELECT project_id,source_id FROM webhook_subscriptions')).rows;
        expect(new Map(subscriptions.map(row => [row.project_id, row.source_id]))).toEqual(new Map([[projects[0], hooks[0]], [projects[1], hooks[0]], [projects[2], hooks[2]]]));
        const moved = (await local.query<{ id: string; project_id: string; processed_at: Date | null; event_key: string; generation: number }>(
            `SELECT d.id,d.project_id,d.processed_at,e.event_key,e.generation FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id ORDER BY d.id`)).rows;
        expect(new Set(moved.map(row => row.id))).toEqual(new Set([pending, processed, dropped]));
        expect(moved.find(row => row.id === dropped)).toMatchObject({ project_id: projects[1], event_key: 'evt-pending', generation: 2, processed_at: null });
        expect((await local.query('SELECT id FROM webhook_events')).rows).toHaveLength(2);
        expect(await local.query("SELECT to_regclass('webhook_hooks') AS hooks")).toMatchObject({ rows: [{ hooks: null }] });

        // The secret still opens with its old context, so the configured URL keeps verifying.
        const migrated = new Webhooks(local, stub(), enqueue);
        const body = circleEvent(), raw = JSON.stringify(body);
        await migrated.receive(hooks[0]!, new Request('https://runsnext.example', { method: 'POST', body: raw,
            headers: { 'circleci-signature': `v1=${createHmac('sha256', 'secret-0').update(raw).digest('hex')}` } }));
        expect((await local.query('SELECT id FROM webhook_deliveries')).rows).toHaveLength(5);

        for (const migration of latest) await instance.exec(migration.sql);
        expect((await local.query('SELECT id FROM webhook_sources')).rows).toHaveLength(2);
        await instance.close();
    });

    it('applies to an empty database and again without changes', async () => {
        const { instance, latest } = await before();
        for (const migration of latest) await instance.exec(migration.sql);
        for (const migration of latest) await instance.exec(migration.sql);
        const tables = await instance.query<{ name: string }>(`SELECT tablename AS name FROM pg_tables WHERE tablename LIKE 'webhook_%' ORDER BY 1`);
        expect(tables.rows.map(row => row.name)).toEqual(['webhook_deliveries', 'webhook_events', 'webhook_sources', 'webhook_subscriptions']);
        await instance.close();
    });
});


describe('registration against CircleCI', () => {
    it('answers the ping CircleCI sends while it creates the webhook, signed or not', async () => {
        const providers = stub();
        const hooks = new Webhooks(db, providers, enqueue);
        const one_ = await member();
        await hooks.setMode(one_.accountId, one_.projectId, 'webhook');
        const source = (await one<{ id: string; generation: number }>(db, 'SELECT id,generation FROM webhook_sources'))!;
        const secret = await registeredSecret(providers);
        await expect(hooks.receive(source.id, signed(source.id, { type: 'ping' }, secret))).resolves.toBeUndefined();
        const unsigned = new Request(`https://runsnext.example/v1/webhooks/${source.id}`, { method: 'POST', body: JSON.stringify({ type: 'ping' }) });
        await expect(hooks.receive(source.id, unsigned)).resolves.toBeUndefined();
        const headerOnly = new Request(`https://runsnext.example/v1/webhooks/${source.id}`, { method: 'POST', body: '', headers: { 'CircleCI-Event-Type': 'ping' } });
        await expect(hooks.receive(source.id, headerOnly)).resolves.toBeUndefined();
        // The secret CircleCI was given is the one committed before the call, so the generation did not move.
        expect(source.generation).toBe(1);
        expect((await db.query('SELECT 1 FROM webhook_events')).rows).toHaveLength(0);
    });

    it('still refuses an unsigned event that is not a ping', async () => {
        const providers = stub();
        const hooks = new Webhooks(db, providers, enqueue);
        const one_ = await member();
        await hooks.setMode(one_.accountId, one_.projectId, 'webhook');
        const source = (await one<{ id: string }>(db, 'SELECT id FROM webhook_sources'))!;
        const unsigned = new Request(`https://runsnext.example/v1/webhooks/${source.id}`, { method: 'POST', body: JSON.stringify(circleEvent()),
            headers: { 'circleci-signature': 'v1=00' } });
        await expect(hooks.receive(source.id, unsigned)).rejects.toMatchObject({ status: 401 });
    });

    it('takes over an unverified source someone started by hand and registers it', async () => {
        const providers = stub();
        const hooks = new Webhooks(db, providers, enqueue);
        const one_ = await member();
        const manual = await hooks.configure(one_.accountId, one_.projectId, 'provider');
        expect(manual.secret).toBeTruthy();
        const status = await hooks.setMode(one_.accountId, one_.projectId, 'webhook');
        expect(mock(providers.registerWebhook)).toHaveBeenCalledTimes(1);
        expect(status.pending).toBe(true);
        const source = (await one<{ remote_webhook_id: string | null }>(db, 'SELECT remote_webhook_id FROM webhook_sources'))!;
        expect(source.remote_webhook_id).toMatch(/^hook-/);
    });
});
