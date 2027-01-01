import { readFile } from 'node:fs/promises';
import { randomUUID } from 'node:crypto';
import { PGlite } from '@electric-sql/pglite';
import { SignJWT } from 'jose';
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { createApp } from '../src/app.js';
import { appVersions, fetchFromAppStoreConnect, type AppStoreConnectConfig } from '../src/app-versions.js';
import type { Database } from '../src/storage.js';
import { one } from '../src/storage.js';
import { authenticate, login, refresh } from '../src/auth.js';
import { decrypt, encrypt, hash } from '../src/crypto.js';
import { HTTPProviders, circleJobs, normalizeStatus } from '../src/providers.js';
import type { ProviderClient, ProviderCommand, ProviderProject } from '../src/providers/contracts.js';
import { pollProject } from '../src/monitor.js';
import { dispatchPushes, runPollJob } from '../src/jobs.js';
import { deliverPush, livePayload } from '../src/notifications.js';
import { sealProviderCredential } from '../src/connections.js';
import { migrations } from '../src/migrations.js';
import { ProviderError, type Connection, type Project, type ProviderBuild } from '../src/types.js';
import released from '../app-versions.json' with { type: 'json' };

let pg: PGlite, db: Database;
const providers: ProviderClient = {
    validate: vi.fn(async () => 'Example Account'),
    projects: vi.fn(async () => [{ remoteId: 'github/fntune/demo', name: 'demo', metadata: { slug: 'gh/fntune/demo' } }]),
    builds: vi.fn(async () => []),
    detail: vi.fn(),
    action: vi.fn(async () => ({ id: 'provider-action' })),
};
const rejectToken = async () => { throw new ProviderError(401); };
beforeAll(async () => {
    process.env.CREDENTIAL_ENCRYPTION_KEY = Buffer.alloc(32, 7).toString('base64');
    process.env.SESSION_SIGNING_KEY = Buffer.alloc(32, 9).toString('base64');
    process.env.VERCEL_INTEGRATION_SLUG = 'runsnext';
    process.env.PUBLIC_BASE_URL = 'https://build.example.com';
    pg = new PGlite();
    for (const migration of await migrations()) await pg.exec(migration.sql);
    db = { query: (sql, values) => pg.query(sql, values), transaction: body => pg.transaction(tx => body({ query: (sql, values) => tx.query(sql, values) })) };
});
beforeEach(async () => {
    await pg.exec('TRUNCATE accounts,consumed_apple_tokens CASCADE');
    vi.clearAllMocks();
});
afterAll(async () => pg.close());
async function account(subject = randomUUID()) {
    const tokens = await login(db, randomUUID(), { subject, expiresAt: new Date(Date.now() + 600000) }, 'apple-refresh');
    const id = await authenticate(db, tokens.accessToken);
    return { id, ...tokens };
}
async function seed(owner: string) {
    const connectionId = randomUUID(), projectId = randomUUID();
    const connection = (await db.query<Connection>('INSERT INTO connections(id,account_id,provider,label,credential) VALUES($1,$2,$3,$4,$5) RETURNING *',
        [connectionId, owner, 'circleci', 'demo', sealProviderCredential('provider-secret', owner, connectionId)])).rows[0]!;
    const project = (await db.query<Project>('INSERT INTO projects(id,connection_id,remote_id,name,watched) VALUES($1,$2,$3,$4,true) RETURNING *', [projectId, connectionId, 'github/fntune/demo', 'demo'])).rows[0]!;
    return { connection, project };
}
function build(projectId: string, status: ProviderBuild['status'] = 'running', remoteId = 'workflow-1'): ProviderBuild {
    return { remoteId, projectId, provider: 'circleci', projectName: 'demo', branch: 'main', status,
        startedAt: new Date().toISOString(), updatedAt: new Date().toISOString(), jobs: [], availableActions: ['cancel'] };
}
async function observe(projectId: string, builds: ProviderBuild[]) {
    await pollProject(db, { ...providers, builds: async () => builds }, projectId);
}
function request(app: ReturnType<typeof createApp>, token: string, path: string, method = 'GET', body?: unknown, headers: Record<string, string> = {}) {
    return app.request(path, { method, headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json', ...headers }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
}
describe('credentials and sessions', () => {
    it('rejects access tokens with a foreign issuer or audience', async () => {
        const owner = await account();
        const session = await one<{ id: string }>(db, 'SELECT id FROM sessions WHERE account_id=$1', [owner.id]);
        const foreignIssuer = await new SignJWT({ sid: session!.id }).setProtectedHeader({ alg: 'HS256' })
            .setIssuer('someone-else').setAudience('runsnext').setSubject(owner.id)
            .setIssuedAt().setExpirationTime('15m').sign(Buffer.from(process.env.SESSION_SIGNING_KEY!, 'base64'));
        await expect(authenticate(db, foreignIssuer)).rejects.toMatchObject({ code: 'session_expired' });
        const foreignAudience = await new SignJWT({ sid: session!.id }).setProtectedHeader({ alg: 'HS256' })
            .setIssuer('runsnext').setAudience('someone-else').setSubject(owner.id)
            .setIssuedAt().setExpirationTime('15m').sign(Buffer.from(process.env.SESSION_SIGNING_KEY!, 'base64'));
        await expect(authenticate(db, foreignAudience)).rejects.toMatchObject({ code: 'session_expired' });
    });
    it('encrypts credentials with identity-bound authenticated encryption', () => {
        const value = encrypt('secret', 'owner-1');
        expect(value).not.toContain('secret');
        expect(decrypt(value, 'owner-1')).toBe('secret');
        expect(() => decrypt(value, 'owner-2')).toThrow();
        expect(() => decrypt(value.slice(0, -3), 'owner-1')).toThrow();
    });
    it('rejects Apple token replay and rotates revocable refresh tokens', async () => {
        const identity = { subject: 'apple-1', expiresAt: new Date(Date.now() + 600000) };
        const first = await login(db, 'signed-token', identity, 'apple-refresh');
        await expect(login(db, 'signed-token', identity, 'apple-refresh')).rejects.toMatchObject({ code: 'replayed_identity' });
        const second = await refresh(db, first.refreshToken);
        await expect(authenticate(db, first.accessToken)).rejects.toMatchObject({ code: 'session_expired' });
        await expect(refresh(db, first.refreshToken)).rejects.toMatchObject({ code: 'session_expired' });
        expect(await authenticate(db, second.accessToken)).toBeTruthy();
        expect((await one<{ refresh_hash: string }>(db, 'SELECT refresh_hash FROM sessions WHERE revoked_at IS NULL'))?.refresh_hash).toBe(hash(second.refreshToken));
    });
    it('reports a session storage outage as a server failure without invalidating a valid bearer', async () => {
        const owner = await account();
        const unavailable: Database = {
            query: async () => { throw new Error('Session storage unavailable'); },
            transaction: body => db.transaction(body),
        };
        const response = await request(createApp({ db: unavailable, providers }), owner.accessToken, '/v1/connections');
        expect(response.status).toBe(500);
        expect((await response.json()).error.code).toBe('internal_error');
        expect(await authenticate(db, owner.accessToken)).toBe(owner.id);
    });
    it.each([undefined, Buffer.alloc(4).toString('base64')])('reports missing or malformed session signing configuration as a server failure', async key => {
        const owner = await account(), previous = process.env.SESSION_SIGNING_KEY;
        try {
            if (key === undefined) delete process.env.SESSION_SIGNING_KEY;
            else process.env.SESSION_SIGNING_KEY = key;
            const response = await request(createApp({ db, providers }), owner.accessToken, '/v1/connections');
            expect(response.status).toBe(500);
            expect((await response.json()).error.code).toBe('internal_error');
        } finally { process.env.SESSION_SIGNING_KEY = previous; }
        expect(await authenticate(db, owner.accessToken)).toBe(owner.id);
    });
    it('account deletion revokes Apple before cascading credentials and sessions', async () => {
        const owner = await account(); await seed(owner.id);
        const revoke = vi.fn(async () => {});
        const app = createApp({ db, providers, revokeApple: revoke });
        expect((await request(app, owner.accessToken, '/v1/account', 'DELETE')).status).toBe(204);
        expect(revoke).toHaveBeenCalledWith('apple-refresh');
        expect((await db.query('SELECT id FROM connections')).rows).toHaveLength(0);
        await expect(authenticate(db, owner.accessToken)).rejects.toThrow();
    });
    it('retains account if Apple revocation is unavailable', async () => {
        const owner = await account();
        const app = createApp({ db, providers, revokeApple: async () => { throw new Error('Unavailable'); } });
        expect((await request(app, owner.accessToken, '/v1/account', 'DELETE')).status).toBe(500);
        expect(await authenticate(db, owner.accessToken)).toBe(owner.id);
    });
});
describe('account isolation and connection lifecycle', () => {
    it('hides another account projects, builds and credentials', async () => {
        const owner = await account(), other = await account();
        const { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const stored = (await db.query<{ id: string }>('SELECT id FROM builds')).rows[0]!;
        const app = createApp({ db, providers });
        expect((await request(app, other.accessToken, `/v1/projects?connectionId=${connection.id}`)).status).toBe(404);
        expect((await request(app, other.accessToken, `/v1/builds/${stored.id}`)).status).toBe(404);
        expect((await request(app, other.accessToken, `/v1/projects/${project.id}/watch`, 'PUT', { isWatched: false })).status).toBe(404);
        const visible = await (await request(app, owner.accessToken, '/v1/connections')).json();
        expect(JSON.stringify(visible)).not.toContain('credential');
        expect(JSON.stringify(visible)).not.toContain('provider-secret');
    });
    it('disconnect removes monitoring data and stops queued updates', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const app = createApp({ db, providers });
        expect((await request(app, owner.accessToken, `/v1/connections/${connection.id}`, 'DELETE')).status).toBe(204);
        expect((await db.query('SELECT id FROM builds')).rows).toHaveLength(0);
    });
    it('replaces an owned token without removing watched projects or build history', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const before = await one<Project>(db, 'SELECT * FROM projects WHERE id=$1', [project.id]);
        const lease = randomUUID();
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [connection.id]);
        await db.query("UPDATE projects SET next_poll_at=now()+interval '1 hour',failure_count=5,last_error='Reconnect',lease_id=$2,lease_until=now()+interval '5 minutes' WHERE id=$1", [project.id, lease]);
        const response = await request(createApp({ db, providers }), owner.accessToken, `/v1/connections/${connection.id}`, 'PUT', { token: '  replacement-secret  ' });
        expect(response.status).toBe(200);
        expect(await response.json()).toEqual({ id: connection.id, provider: 'circleci', label: 'Example Account', needsReconnect: false });
        expect(providers.validate).toHaveBeenCalledWith('circleci', 'replacement-secret', null);
        const updated = await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]);
        expect(decrypt(updated!.credential, `provider:${owner.id}:${connection.id}`)).toBe('replacement-secret');
        expect(updated!.credential).not.toContain('replacement-secret');
        expect((await db.query('SELECT id FROM connections')).rows).toHaveLength(1);
        const watched = await one<Project & { next_poll_at: Date; lease_id: string; last_error: string | null }>(db, 'SELECT * FROM projects WHERE id=$1', [project.id]);
        expect(watched).toMatchObject({ connection_id: connection.id, watched: true, baseline_at: before!.baseline_at, lease_id: lease, failure_count: 0, last_error: null });
        expect(watched!.next_poll_at.getTime()).toBeLessThanOrEqual(Date.now());
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [project.id])).rows).toHaveLength(1);
    });
    it('keeps the existing Vercel team scope when replacing its token', async () => {
        const owner = await account(), { connection } = await seed(owner.id);
        await db.query("UPDATE connections SET provider='vercel',scope_id='team_existing' WHERE id=$1", [connection.id]);
        const response = await request(createApp({ db, providers }), owner.accessToken, `/v1/connections/${connection.id}`, 'PUT', { token: 'new-vercel-token' });
        expect(response.status).toBe(200);
        expect(providers.validate).toHaveBeenCalledWith('vercel', 'new-vercel-token', 'team_existing');
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.scope_id).toBe('team_existing');
    });
    it('preserves existing credentials and reconnect state when the replacement token is invalid', async () => {
        const owner = await account(), { connection, project } = await seed(owner.id);
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [connection.id]);
        const validate = vi.fn(async () => { throw new ProviderError(401); });
        const response = await request(createApp({ db, providers: { ...providers, validate } }), owner.accessToken, `/v1/connections/${connection.id}`, 'PUT', { token: 'bad-token' });
        expect(response.status).toBe(502);
        expect((await response.json()).error.code).toBe('provider_reconnect');
        expect(await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id])).toMatchObject({ credential: connection.credential, label: connection.label, needs_reconnect: true });
        expect(await one<Project>(db, 'SELECT * FROM projects WHERE id=$1', [project.id])).toMatchObject({ watched: true, failure_count: project.failure_count });
    });
    it('denies cross-account token replacement before contacting the provider', async () => {
        const owner = await account(), other = await account(), { connection } = await seed(owner.id);
        const response = await request(createApp({ db, providers }), other.accessToken, `/v1/connections/${connection.id}`, 'PUT', { token: 'other-account-token' });
        expect(response.status).toBe(404);
        expect(providers.validate).not.toHaveBeenCalled();
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.credential).toBe(connection.credential);
    });
    it('rejects empty tokens and provider changes on replacement', async () => {
        const owner = await account(), { connection } = await seed(owner.id), app = createApp({ db, providers });
        for (const input of [{ token: '   ' }, { token: 'new-token', provider: 'vercel' }]) {
            expect((await request(app, owner.accessToken, `/v1/connections/${connection.id}`, 'PUT', input)).status).toBe(400);
        }
        expect(providers.validate).not.toHaveBeenCalled();
    });
    it('enforces the watched project limit transactionally', async () => {
        const owner = await account();
        for (let i = 0; i < 10; i++) await seed(owner.id);
        const { project } = await seed(owner.id);
        await db.query('UPDATE projects SET watched=false WHERE id=$1', [project.id]);
        const response = await request(createApp({ db, providers }), owner.accessToken, `/v1/projects/${project.id}/watch`, 'PUT', { isWatched: true });
        expect(response.status).toBe(422);
        expect((await response.json()).error.code).toBe('watch_limit');
    });
    it('reports and enforces the configured watch limit from one policy', async () => {
        const owner = await account(), { connection } = await seed(owner.id);
        const { project } = await seed(owner.id);
        await db.query('UPDATE projects SET watched=false WHERE id=$1', [project.id]);
        const previous = process.env.MAX_WATCHED_PROJECTS;
        process.env.MAX_WATCHED_PROJECTS = '1';
        try {
            const app = createApp({ db, providers });
            const discovery = await request(app, owner.accessToken, `/v1/projects?connectionId=${connection.id}`);
            expect((await discovery.json()).watchLimit).toBe(1);
            const watch = await request(app, owner.accessToken, `/v1/projects/${project.id}/watch`, 'PUT', { isWatched: true });
            expect(watch.status).toBe(422);
            expect((await watch.json()).error.code).toBe('watch_limit');
            expect((await one<Project>(db, 'SELECT * FROM projects WHERE id=$1', [project.id]))!.watched).toBe(false);
        } finally {
            if (previous === undefined) delete process.env.MAX_WATCHED_PROJECTS;
            else process.env.MAX_WATCHED_PROJECTS = previous;
        }
    });
    it('does not mark a replacement token revoked when an older request fails afterward', async () => {
        const owner = await account(), { connection } = await seed(owner.id);
        let release!: () => void, began!: () => void;
        const pending = new Promise<void>(resolve => { release = resolve; });
        const started = new Promise<void>(resolve => { began = resolve; });
        const oldRequest: ProviderClient = {
            ...providers,
            validate: async (_provider, token) => token === 'provider-secret' ? rejectToken() : 'Example Account',
            projects: async () => {
                began();
                await pending;
                throw new ProviderError(401);
            },
        };
        const app = createApp({ db, providers: oldRequest });
        const discovery = request(app, owner.accessToken, `/v1/projects?connectionId=${connection.id}`);
        await started;
        const replacement = await request(app, owner.accessToken, `/v1/connections/${connection.id}`, 'PUT', { token: 'replacement-secret' });
        expect(replacement.status).toBe(200);
        release();
        expect((await discovery).status).toBe(502);
        const current = await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]);
        expect(current!.needs_reconnect).toBe(false);
        expect(decrypt(current!.credential, `provider:${owner.id}:${connection.id}`)).toBe('replacement-secret');
    });
    it('marks saved credentials for reconnect consistently across discovery and action reads', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        const revoked = { ...providers, projects: rejectToken, validate: rejectToken };
        const app = createApp({ db, providers: revoked });
        const discovery = await request(app, owner.accessToken, `/v1/projects?connectionId=${connection.id}`);
        expect(discovery.status).toBe(502);
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.needs_reconnect).toBe(true);
        await db.query('UPDATE connections SET needs_reconnect=false WHERE id=$1', [connection.id]);
        const action = await request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST', { branch: 'main' }, { 'Idempotency-Key': 'revoked-credential' });
        expect(action.status).toBe(502);
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.needs_reconnect).toBe(true);
        expect(providers.action).not.toHaveBeenCalled();
    });
    it.each([
        { upstreamStatus: 403, identityStatus: 200, clientStatus: 403, code: 'provider_permission' },
        { upstreamStatus: 401, identityStatus: 200, clientStatus: 403, code: 'provider_permission' },
        { upstreamStatus: 401, identityStatus: 503, clientStatus: 502, code: 'provider_unavailable' },
    ])('reports CircleCI run HTTP $upstreamStatus with identity HTTP $identityStatus without pausing monitoring', async ({ upstreamStatus, identityStatus, clientStatus, code }) => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        const detail = async () => { throw new ProviderError(upstreamStatus, 60, 'Workflow access denied'); };
        const validate = vi.fn(async () => {
            if (identityStatus !== 200) throw new ProviderError(identityStatus);
            return 'Example Account';
        });
        const response = await request(createApp({ db, providers: { ...providers, detail, validate } }), owner.accessToken, `/v1/builds/${stored!.id}`);
        expect(response.status).toBe(clientStatus);
        expect(await response.json()).toMatchObject({ error: { code } });
        expect(validate.mock.calls).toEqual(upstreamStatus === 401 ? [['circleci', 'provider-secret', null]] : []);
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [connection.id])).toEqual({ needs_reconnect: false });
    });
    it('uses one-time OAuth state and redirects without access tokens', async () => {
        const owner = await account(), exchange = vi.fn(async () => ({ access_token: 'oauth-token', team_id: 'team_1' }));
        const app = createApp({ db, providers, oauthExchange: exchange });
        const response = await request(app, owner.accessToken, '/v1/connections/vercel/oauth', 'POST');
        const url = new URL((await response.json()).url);
        const state = url.searchParams.get('state');
        const callback = `/v1/connections/vercel/oauth/callback?state=${state}&code=code-1`;
        const first = await app.request(callback);
        expect(first.status).toBe(302);
        expect(first.headers.get('location')).toBe('runsnext://oauth/complete');
        expect((await app.request(callback)).status).toBe(400);
        expect(exchange).toHaveBeenCalledTimes(1);
    });
});
describe('monitoring and push delivery', () => {
    it('seeds baseline silently, deduplicates transitions, and suppresses historical backfills', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await db.query('INSERT INTO devices(id,account_id,token,environment) VALUES($1,$2,$3,$4)', ['phone', owner.id, 'a'.repeat(64), 'sandbox']);
        await observe(project.id, [build(project.id)]);
        expect((await db.query('SELECT id FROM events')).rows).toHaveLength(0);
        const finished = { ...build(project.id, 'failed'), finishedAt: new Date().toISOString() };
        await observe(project.id, [finished]);
        await observe(project.id, [finished]);
        await observe(project.id, [{ ...build(project.id, 'success', 'old'), startedAt: '2020-01-01T00:00:00Z', finishedAt: '2020-01-01T01:00:00Z' }]);
        expect((await db.query('SELECT id FROM events')).rows).toHaveLength(1);
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(1);
        const enqueue = vi.fn(async () => {});
        expect(await dispatchPushes(db, enqueue)).toBe(1);
        expect(enqueue.mock.calls).toHaveLength(1);
        const schedule = await one<{ next_poll_at: Date; last_polled_at: Date }>(db, 'SELECT next_poll_at,last_polled_at FROM projects WHERE id=$1', [project.id]);
        expect(schedule!.next_poll_at.getTime()).toBe(Math.floor(schedule!.last_polled_at.getTime() / 60000) * 60000 + 60000);
    });
    it('rejects terminal state regression and respects preference filters', async () => {
        const terminalOwner = await account(), terminalProject = await seed(terminalOwner.id);
        await observe(terminalProject.project.id, [build(terminalProject.project.id, 'success')]);
        await observe(terminalProject.project.id, [build(terminalProject.project.id, 'running')]);
        const retained = await (await request(createApp({ db, providers }), terminalOwner.accessToken, '/v1/repositories')).json();
        expect(retained.items[0].builds[0].status).toBe('success');
        const owner = await account(), { project, connection } = await seed(owner.id);
        await db.query('UPDATE accounts SET preferences=$2 WHERE id=$1', [owner.id, JSON.stringify({ success: false, failure: false, approval: false, started: false })]);
        await observe(project.id, [build(project.id)]);
        await observe(project.id, [build(project.id, 'failed')]);
        expect((await db.query('SELECT id FROM events')).rows).toHaveLength(1);
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(0);
    });
    it('sends collapsed silent sync pushes only to macOS devices on non-alert build changes and wakes Macs on alerts', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const app = createApp({ db, providers });
        expect((await request(app, owner.accessToken, '/v1/devices', 'PUT', {
            deviceId: 'iphone-1', token: 'a'.repeat(64), environment: 'production', platform: 'ios',
        })).status).toBe(204);
        expect((await request(app, owner.accessToken, '/v1/devices', 'PUT', {
            deviceId: 'mac-1', token: 'b'.repeat(64), environment: 'production', platform: 'macos',
        })).status).toBe(204);
        // Seed initial baseline silently: no pushes for either device.
        await observe(project.id, [build(project.id, 'success', 'wf-seed')]);
        expect((await db.query('SELECT id FROM outbox')).rows).toHaveLength(0);

        // New running build (started alerts default to false): only mac-1 gets a silent background sync push.
        await observe(project.id, [build(project.id, 'running', 'wf-2')]);
        const runningPushes = (await db.query<{ target_id: string; payload: { aps: Record<string, unknown>; sync?: boolean } }>(
            'SELECT target_id, payload FROM outbox ORDER BY target_id')).rows;
        expect(runningPushes).toEqual([
            { target_id: 'mac-1', payload: { aps: { 'content-available': 1 }, sync: true } },
        ]);

        await db.query('DELETE FROM outbox');
        // Failed build (failure alerts enabled): both devices get alert, mac-1 also includes content-available: 1 and no duplicate sync row.
        await observe(project.id, [{ ...build(project.id, 'failed', 'wf-2'), finishedAt: new Date().toISOString() }]);
        const failedPushes = (await db.query<{ target_id: string; payload: { aps: Record<string, unknown> } }>(
            'SELECT target_id, payload FROM outbox ORDER BY target_id')).rows;
        expect(failedPushes).toHaveLength(2);
        expect(failedPushes.find(row => row.target_id === 'iphone-1')?.payload.aps['content-available']).toBeUndefined();
        expect(failedPushes.find(row => row.target_id === 'mac-1')?.payload.aps['content-available']).toBe(1);
    });
    it('persists provider backoff and marks revoked connections', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        const limited = { ...providers, builds: vi.fn(async () => { throw new ProviderError(429, 600); }) };
        await pollProject(db, limited, project.id);
        const polled = await one<{ next_poll_at: Date; failure_count: number }>(db, 'SELECT next_poll_at,failure_count FROM projects WHERE id=$1', [project.id]);
        expect(polled!.next_poll_at.getTime() - Date.now()).toBeGreaterThan(590000);
        expect(polled!.failure_count).toBe(1);
        await pollProject(db, { ...providers, builds: rejectToken, validate: rejectToken }, project.id);
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.needs_reconnect).toBe(true);
    });
    it('keeps polling other projects when a valid CircleCI token cannot access one project', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        const forbiddenId = randomUUID();
        await db.query('INSERT INTO projects(id,connection_id,remote_id,name,watched) VALUES($1,$2,$3,$4,true)',
            [forbiddenId, connection.id, 'github/fntune/restricted', 'restricted']);
        await observe(project.id, [build(project.id)]);
        const current = { ...providers, builds: async (remoteProject: ProviderProject) => {
            if (remoteProject.id === forbiddenId) throw new ProviderError(403, 60, 'Project access denied');
            return [build(project.id, 'success')];
        } };
        await pollProject(db, current, forbiddenId);
        await pollProject(db, current, project.id);
        expect(await one(db, 'SELECT status FROM builds WHERE project_id=$1', [project.id])).toEqual({ status: 'success' });
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [connection.id])).toEqual({ needs_reconnect: false });
        expect(await one(db, 'SELECT failure_count,lease_id FROM projects WHERE id=$1', [forbiddenId])).toEqual({ failure_count: 1, lease_id: null });
    });
    it('does not restore obsolete backoff when an old poll fails after credential replacement', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await db.query("UPDATE projects SET failure_count=5,next_poll_at=now()+interval '1 hour',last_error='Old provider failure' WHERE id=$1", [project.id]);
        let release!: () => void, began!: () => void;
        const pending = new Promise<void>(resolve => { release = resolve; });
        const started = new Promise<void>(resolve => { began = resolve; });
        const oldRequest = { ...providers, validate: rejectToken, builds: async () => {
            began();
            await pending;
            throw new ProviderError(401);
        } };
        const polling = pollProject(db, oldRequest, project.id);
        await started;
        const replacement = await request(createApp({ db, providers }), owner.accessToken, `/v1/connections/${connection.id}`, 'PUT', { token: 'fresh-provider-token' });
        expect(replacement.status).toBe(200);
        const reset = await one<{ next_poll_at: Date }>(db, 'SELECT next_poll_at FROM projects WHERE id=$1', [project.id]);
        release();
        await polling;
        const after = await one<{ next_poll_at: Date; failure_count: number; last_error: string | null; lease_id: string | null; lease_until: Date | null }>(db, 'SELECT next_poll_at,failure_count,last_error,lease_id,lease_until FROM projects WHERE id=$1', [project.id]);
        expect(after).toMatchObject({ failure_count: 0, last_error: null, lease_id: null, lease_until: null });
        expect(after!.next_poll_at).toEqual(reset!.next_poll_at);
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.needs_reconnect).toBe(false);
    });
    it('build detail does not release a polling lease or advance project freshness', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const stored = (await db.query<{ id: string }>('SELECT id FROM builds')).rows[0]!;
        const lease = randomUUID();
        await db.query("UPDATE projects SET lease_id=$2,lease_until=now()+interval '5 minutes',last_polled_at='2020-01-01' WHERE id=$1", [project.id, lease]);
        const fresh = { ...providers, detail: vi.fn(async () => build(project.id, 'failed')) };
        expect((await request(createApp({ db, providers: fresh }), owner.accessToken, `/v1/builds/${stored.id}`)).status).toBe(200);
        const after = await one<{ lease_id: string; last_polled_at: Date }>(db, 'SELECT lease_id,last_polled_at FROM projects WHERE id=$1', [project.id]);
        expect(after!.lease_id).toBe(lease);
        expect(after!.last_polled_at.getUTCFullYear()).toBe(2020);
    });
    it('resumes monitoring after a successful CircleCI detail read with a previously flagged token', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        const otherProjectId = randomUUID();
        await db.query(`INSERT INTO projects(id,connection_id,remote_id,name,watched,failure_count,last_error,next_poll_at)
            VALUES($1,$2,$3,$4,true,2,'Provider temporarily unavailable.','2100-01-01')`,
            [otherProjectId, connection.id, 'github/fntune/other', 'other']);
        await observe(project.id, [build(project.id)]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [connection.id]);
        await db.query(`UPDATE projects SET failure_count=1,last_error='Reconnect the provider account.',next_poll_at='2100-01-01' WHERE id=$1`, [project.id]);
        const detail = vi.fn(async () => build(project.id, 'success'));
        const app = createApp({ db, providers: { ...providers, detail } });
        const response = await request(app, owner.accessToken, `/v1/builds/${stored!.id}`);
        expect(response.status).toBe(200);
        expect(await response.json()).toMatchObject({ status: 'success' });
        expect(detail).toHaveBeenCalledWith('workflow-1', expect.objectContaining({ id: project.id }),
            { provider: 'circleci', token: 'provider-secret', scopeId: null });
        const recovered = await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]);
        expect(recovered!.needs_reconnect).toBe(false);
        expect(recovered!.credential).not.toBe(connection.credential);
        expect(decrypt(recovered!.credential, `provider:${owner.id}:${connection.id}`)).toBe('provider-secret');
        const resumed = await one<{ next_poll_at: Date }>(db, 'SELECT next_poll_at,failure_count,last_error FROM projects WHERE id=$1', [project.id]);
        expect(resumed).toMatchObject({ failure_count: 0, last_error: null });
        expect(resumed!.next_poll_at.getTime()).toBeLessThanOrEqual(Date.now());
        const unaffected = await one<{ next_poll_at: Date }>(db, 'SELECT next_poll_at,failure_count,last_error FROM projects WHERE id=$1', [otherProjectId]);
        expect(unaffected).toMatchObject({ failure_count: 2, last_error: 'Provider temporarily unavailable.' });
        expect(unaffected!.next_poll_at.toISOString()).toBe('2100-01-01T00:00:00.000Z');
    });
    it('keeps CircleCI paused when a newer identity check confirms revocation during recovery', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [connection.id]);
        let release!: () => void, began!: () => void;
        const pending = new Promise<void>(resolve => { release = resolve; });
        const started = new Promise<void>(resolve => { began = resolve; });
        const validate = vi.fn<ProviderClient['validate']>(rejectToken).mockImplementationOnce(async () => {
            began();
            await pending;
            return 'Example Account';
        });
        const detail = async () => build(project.id, 'success');
        const app = createApp({ db, providers: { ...providers, detail, validate, projects: rejectToken } });
        const recovery = request(app, owner.accessToken, `/v1/builds/${stored!.id}`);
        await started;
        try {
            const revoked = await request(app, owner.accessToken, `/v1/projects?connectionId=${connection.id}`);
            expect(revoked.status).toBe(502);
            expect(await revoked.json()).toMatchObject({ error: { code: 'provider_reconnect' } });
        } finally {
            release();
        }
        expect((await recovery).status).toBe(200);
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [connection.id])).toEqual({ needs_reconnect: true });
    });
    it('retries transient APNs failures only after backoff and deletes invalid tokens', async () => {
        const owner = await account(); const pushId = randomUUID();
        await db.query('INSERT INTO devices(id,account_id,token,environment) VALUES($1,$2,$3,$4)', ['phone', owner.id, 'abc', 'sandbox']);
        await db.query("INSERT INTO outbox(id,account_id,target_id,target_kind,token,environment,payload) VALUES($1,$2,'phone','device','abc','sandbox','{}')", [pushId, owner.id]);
        const send = vi.fn(async () => ({ status: 503 }));
        await deliverPush(db, pushId, send); await deliverPush(db, pushId, send);
        expect(send).toHaveBeenCalledTimes(1);
        await db.query('UPDATE outbox SET next_attempt_at=now() WHERE id=$1', [pushId]);
        await deliverPush(db, pushId, async () => ({ status: 410, reason: 'Unregistered' }));
        expect((await db.query('SELECT id FROM devices')).rows).toHaveLength(0);
        expect((await one<{ delivered_at: Date }>(db, 'SELECT delivered_at FROM outbox WHERE id=$1', [pushId]))?.delivered_at).toBeTruthy();
    });
    it('does not lease projects whose saved credentials already need reconnecting', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [connection.id]);
        await pollProject(db, providers, project.id);
        expect(providers.builds).not.toHaveBeenCalled();
        expect(await one(db, 'SELECT lease_id,lease_until FROM projects WHERE id=$1', [project.id])).toMatchObject({ lease_id: null, lease_until: null });
    });
    it('does not fetch or commit while another worker holds the lease', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const lease = randomUUID();
        await db.query("UPDATE projects SET lease_id=$2,lease_until=now()+interval '5 minutes' WHERE id=$1", [project.id, lease]);
        await pollProject(db, providers, project.id);
        expect(providers.builds).not.toHaveBeenCalled();
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [project.id])).rows).toHaveLength(0);
        expect((await one<{ lease_id: string }>(db, 'SELECT lease_id FROM projects WHERE id=$1', [project.id]))!.lease_id).toBe(lease);
    });
    it('does not commit observations after its lease is replaced during a provider call', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const replacementLease = randomUUID();
        const slow = { ...providers, builds: async () => {
            await db.query('UPDATE projects SET lease_id=$2 WHERE id=$1', [project.id, replacementLease]);
            return [build(project.id)];
        } };
        await pollProject(db, slow, project.id);
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [project.id])).rows).toHaveLength(0);
        expect(await one(db, 'SELECT lease_id,baseline_at FROM projects WHERE id=$1', [project.id])).toMatchObject({ lease_id: replacementLease, baseline_at: null });
    });
    it('does not commit observations after a project is unwatched during a provider call', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const unwatched = { ...providers, builds: async () => {
            await db.query('UPDATE projects SET watched=false WHERE id=$1', [project.id]);
            return [build(project.id)];
        } };
        await pollProject(db, unwatched, project.id);
        expect((await db.query('SELECT id FROM builds WHERE project_id=$1', [project.id])).rows).toHaveLength(0);
    });
    it('publishes a newly committed build alert in the polling job', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await db.query('INSERT INTO devices(id,account_id,token,environment) VALUES($1,$2,$3,$4)', ['phone', owner.id, 'b'.repeat(64), 'sandbox']);
        await observe(project.id, [build(project.id)]);
        const published: string[] = [];
        await runPollJob(db, { ...providers, builds: async () => [build(project.id, 'failed')] }, project.id, async (kind, id, key) => {
            expect(kind).toBe('push');
            expect(key.startsWith(`push:${id}:`)).toBe(true);
            expect((await db.query('SELECT id FROM outbox WHERE id=$1', [id])).rows).toHaveLength(1);
            published.push(id);
        });
        expect(published).toHaveLength(1);
    });
    it('refreshes a known active build after it leaves the recent provider window', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const detail = vi.fn(async () => ({ ...build(project.id, 'success'), finishedAt: new Date().toISOString() }));
        await pollProject(db, { ...providers, detail }, project.id);
        const response = await (await request(createApp({ db, providers }), owner.accessToken, '/v1/repositories')).json();
        expect(response.items[0].builds[0].status).toBe('success');
        expect(detail).toHaveBeenCalledTimes(1);
    });
    it('discards queued pushes for rotated tokens without contacting APNs', async () => {
        const owner = await account(), pushId = randomUUID();
        await db.query('INSERT INTO devices(id,account_id,token,environment) VALUES($1,$2,$3,$4)', ['phone', owner.id, 'new-token', 'sandbox']);
        await db.query("INSERT INTO outbox(id,account_id,target_id,target_kind,token,environment,payload) VALUES($1,$2,'phone','device','old-token','sandbox','{}')", [pushId, owner.id]);
        const send = vi.fn(async () => ({ status: 200 }));
        await deliverPush(db, pushId, send);
        expect(send).not.toHaveBeenCalled();
        expect((await one<{ delivered_at: Date }>(db, 'SELECT delivered_at FROM outbox WHERE id=$1', [pushId]))!.delivered_at).toBeTruthy();
        expect((await db.query('SELECT id FROM devices')).rows).toHaveLength(1);
    });
    it('matches the ActivityKit contract with numeric Unix timestamps', async () => {
        const fixture = JSON.parse(await readFile(new URL('../../contracts/examples/live-activity.json', import.meta.url), 'utf8'));
        const payload = livePayload({ ...build(randomUUID()), id: randomUUID() }, 1720000000);
        expect(payload.aps['content-state']).toEqual({ status: 'running', branch: 'main', projectName: 'demo', updatedAt: 1720000000 });
        expect(Object.keys(payload.aps['content-state']).sort()).toEqual(Object.keys(fixture.aps['content-state']).sort());
    });
});
describe('actions and widget scopes', () => {
    it.each([
        [400, 'Unexpected argument(s): environment'],
        [403, 'Only project admins can run this pipeline'],
    ] as const)('returns the reason for a rejected action (HTTP %i) without pausing CircleCI monitoring', async (status, reason) => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        const action = vi.fn(async () => { throw new ProviderError(status, 60, reason); });
        const app = createApp({ db, providers: { ...providers, action } });
        const send = () => request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST', { branch: 'main', environment: 'production' }, { 'Idempotency-Key': 'rejected-key-1' });
        const first = await send();
        expect(first.status).toBe(202);
        const rejected = await first.json();
        expect(rejected).toEqual({ id: rejected.id, status: 'failed', message: `CircleCI rejected this request: ${reason}` });
        expect(await (await send()).json()).toEqual(rejected);
        expect(await (await request(app, owner.accessToken, `/v1/actions/${rejected.id}`)).json()).toEqual(rejected);
        expect(action).toHaveBeenCalledTimes(1);
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [connection.id])).toEqual({ needs_reconnect: false });
    });
    it('answers a rejection without a provider reason as before', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const app = createApp({ db, providers: { ...providers, action: vi.fn(async () => { throw new ProviderError(404); }) } });
        const response = await request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST', { branch: 'main' }, { 'Idempotency-Key': 'rejected-key-2' });
        const body = await response.json();
        expect(body).toEqual({ id: body.id, status: 'failed' });
        expect(await (await request(app, owner.accessToken, `/v1/actions/${body.id}`)).json()).toEqual(body);
    });
    it('persists ambiguous actions and never repeats their provider side effect', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const action = vi.fn(async () => { throw new Error('Network disconnected after send'); });
        const app = createApp({ db, providers: { ...providers, action } });
        const send = () => request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST', { branch: 'main', environment: 'devnet' }, { 'Idempotency-Key': 'unique-key-1' });
        const first = await (await send()).json(), second = await (await send()).json();
        expect(first.status).toBe('uncertain'); expect(second.id).toBe(first.id); expect(action).toHaveBeenCalledTimes(1);
        const conflict = await request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST', { branch: 'other' }, { 'Idempotency-Key': 'unique-key-1' });
        expect(conflict.status).toBe(409);
    });
    it.each(['blocked job', 'different job'] as const)('rejects approval for a %s', async violation => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id, 'approval')]);
        const stored = (await db.query<{ id: string }>('SELECT id FROM builds')).rows[0]!;
        const approvalRequestId = randomUUID();
        const detail = async () => ({ ...build(project.id, 'approval'), availableActions: ['approve' as const],
            jobs: [{ id: randomUUID(), name: 'deploy', status: violation === 'blocked job' ? 'queued' as const : 'approval' as const, approvalRequestId }] });
        const app = createApp({ db, providers: { ...providers, detail } });
        const response = await request(app, owner.accessToken, `/v1/builds/${stored.id}/actions`, 'POST',
            { action: 'approve', approvalRequestId: violation === 'different job' ? randomUUID() : approvalRequestId }, { 'Idempotency-Key': 'approval-key-1' });
        expect(response.status).toBe(409);
        expect(providers.action).not.toHaveBeenCalled();
    });
    it('approves the requested currently pending job exactly once', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id, 'approval')]);
        const stored = (await db.query<{ id: string }>('SELECT id FROM builds')).rows[0]!;
        const approvalRequestId = randomUUID();
        const detail = async () => ({ ...build(project.id, 'approval'), availableActions: ['approve' as const],
            jobs: [{ id: randomUUID(), name: 'deploy', status: 'approval' as const, approvalRequestId }] });
        const app = createApp({ db, providers: { ...providers, detail } });
        const send = () => request(app, owner.accessToken, `/v1/builds/${stored.id}/actions`, 'POST', { action: 'approve', approvalRequestId }, { 'Idempotency-Key': 'approval-positive' });
        const first = await send(), second = await send();
        expect(first.status).toBe(202);
        expect(await second.json()).toEqual(await first.json());
        expect(providers.action).toHaveBeenCalledTimes(1);
        expect(providers.action).toHaveBeenCalledWith({ kind: 'approve', workflowId: 'workflow-1', approvalRequestId },
            { id: project.id, remoteId: project.remote_id, name: project.name, metadata: project.metadata },
            { provider: 'circleci', token: 'provider-secret', scopeId: null });
    });
    it('immediately transitions workspace, detail, and macOS silent sync after approve and cancel without waiting for a poll', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await db.query("INSERT INTO devices(id,account_id,token,environment,platform) VALUES('mac-1',$1,$2,'sandbox','macos'),('ios-1',$1,$3,'sandbox','ios')",
            [owner.id, 'a'.repeat(64), 'b'.repeat(64)]);
        const gate1 = randomUUID(), gate2 = randomUUID();
        const heldBuild: ProviderBuild = {
            ...build(project.id, 'approval'),
            availableActions: ['approve', 'cancel'],
            jobs: [
                { id: gate1, name: 'approve-devnet', status: 'approval', approvalRequestId: gate1 },
                { id: gate2, name: 'approve-prod', status: 'approval', approvalRequestId: gate2 },
            ],
        };
        await observe(project.id, [heldBuild]);
        await db.query("UPDATE projects SET monitoring_mode='webhook' WHERE id=$1", [project.id]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        await db.query('DELETE FROM outbox WHERE account_id=$1', [owner.id]);

        const enqueued: { kind: string; id: string }[] = [];
        // Simulate CircleCI read-after-write lag: detail() still reports both gates as approval.
        const detail = async () => heldBuild;
        const app = createApp({ db, providers: { ...providers, detail }, enqueue: async (kind, id) => { enqueued.push({ kind, id }); } });

        const beforeRes = await request(app, owner.accessToken, '/v1/workspace');
        const etagBefore = beforeRes.headers.get('ETag')!;

        // Approve gate 1: build remains approval while gate 2 is still open, and gate 1 flips to success.
        const approve1 = await request(app, owner.accessToken, `/v1/builds/${stored!.id}/actions`, 'POST',
            { action: 'approve', approvalRequestId: gate1 }, { 'Idempotency-Key': 'approve-gate-1' });
        expect(approve1.status).toBe(202);
        const after1 = await request(app, owner.accessToken, '/v1/workspace', 'GET', undefined, { 'If-None-Match': etagBefore });
        expect(after1.status).toBe(200);
        const after1Body = await after1.json();
        expect(after1Body.repositories.items[0].builds[0].status).toBe('approval');
        expect(after1Body.repositories.items[0].builds[0].jobs).toEqual([
            { id: gate1, name: 'approve-devnet', status: 'success', approvalRequestId: gate1 },
            { id: gate2, name: 'approve-prod', status: 'approval', approvalRequestId: gate2 },
        ]);
        const detailAfter1 = await (await request(app, owner.accessToken, `/v1/builds/${stored!.id}`)).json();
        expect(detailAfter1.status).toBe('approval');
        expect(detailAfter1.jobs[0].status).toBe('success');
        expect(detailAfter1.jobs[1].status).toBe('approval');

        // Approve gate 2 (simulate provider now showing gate 1 succeeded, gate 2 still lagging as approval).
        heldBuild.jobs[0]!.status = 'success';
        const etagMid = after1.headers.get('ETag')!;
        const approve2 = await request(app, owner.accessToken, `/v1/builds/${stored!.id}/actions`, 'POST',
            { action: 'approve', approvalRequestId: gate2 }, { 'Idempotency-Key': 'approve-gate-2' });
        expect(approve2.status).toBe(202);
        const after2 = await request(app, owner.accessToken, '/v1/workspace', 'GET', undefined, { 'If-None-Match': etagMid });
        expect(after2.status).toBe(200);
        const after2Body = await after2.json();
        expect(after2Body.repositories.items[0].builds[0].status).toBe('running');
        expect(after2Body.repositories.items[0].builds[0].availableActions).toEqual(['cancel']);
        expect(after2Body.repositories.items[0].builds[0].jobs.every((job: { status: string }) => job.status === 'success')).toBe(true);

        // Even while CircleCI detail lags behind, GET /v1/builds/:id reconciles the approved gate.
        const detailAfter2 = await (await request(app, owner.accessToken, `/v1/builds/${stored!.id}`)).json();
        expect(detailAfter2.status).toBe('running');
        expect(detailAfter2.availableActions).toEqual(['cancel']);

        // Only macOS received silent background workspace-sync pushes (no alert banner spam).
        const outbox = await db.query<{ target_id: string; payload: { aps: Record<string, unknown>; sync?: boolean } }>(
            'SELECT target_id,payload FROM outbox WHERE account_id=$1 ORDER BY created_at', [owner.id]);
        expect(outbox.rows.length).toBeGreaterThanOrEqual(2);
        expect(outbox.rows.every(row => row.target_id === 'mac-1' && row.payload.sync === true && row.payload.aps['content-available'] === 1)).toBe(true);
        expect(enqueued.some(item => item.kind === 'push')).toBe(true);

        // Canceling immediately flips workspace and lagging detail to canceled.
        const etagRunning = after2.headers.get('ETag')!;
        const cancelRes = await request(app, owner.accessToken, `/v1/builds/${stored!.id}/actions`, 'POST',
            { action: 'cancel' }, { 'Idempotency-Key': 'cancel-after-approve' });
        expect(cancelRes.status).toBe(202);
        const afterCancel = await request(app, owner.accessToken, '/v1/workspace', 'GET', undefined, { 'If-None-Match': etagRunning });
        expect(afterCancel.status).toBe(200);
        expect((await afterCancel.json()).repositories.items[0].builds[0].status).toBe('canceled');
        const detailAfterCancel = await (await request(app, owner.accessToken, `/v1/builds/${stored!.id}`)).json();
        expect(detailAfterCancel.status).toBe('canceled');
        expect(detailAfterCancel.availableActions).toEqual(['retry']);
    });
    it('immediately transitions stored build to running when auto-approve succeeds even with approval alerts muted', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await db.query("UPDATE accounts SET preferences='{\"success\":true,\"failure\":true,\"approval\":false,\"started\":false}'::jsonb WHERE id=$1", [owner.id]);
        await db.query("INSERT INTO devices(id,account_id,token,environment,platform) VALUES('mac-auto',$1,$2,'sandbox','macos')", [owner.id, 'c'.repeat(64)]);
        const gateId = randomUUID();
        const heldBuild = {
            ...build(project.id, 'approval'),
            availableActions: ['approve' as const, 'cancel' as const],
            jobs: [{ id: gateId, name: 'approve-deploy', status: 'approval' as const, approvalRequestId: gateId }],
        };
        await observe(project.id, [heldBuild]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        await db.query('DELETE FROM outbox WHERE account_id=$1', [owner.id]);

        const enqueued: string[] = [];
        const app = createApp({ db, providers, enqueue: async (_kind, id) => { enqueued.push(id); } });
        const arm = await request(app, owner.accessToken, `/v1/builds/${stored!.id}/auto-approve`, 'POST');
        expect(arm.status).toBe(200);

        const ws = await (await request(app, owner.accessToken, '/v1/workspace')).json();
        expect(ws.repositories.items[0].builds[0].status).toBe('running');
        expect(ws.repositories.items[0].builds[0].jobs[0].status).toBe('success');
        const outbox = await db.query<{ target_id: string; payload: { aps: Record<string, unknown>; sync?: boolean } }>(
            'SELECT target_id,payload FROM outbox WHERE account_id=$1', [owner.id]);
        expect(outbox.rows).toEqual([{ target_id: 'mac-auto', payload: { aps: { 'content-available': 1 }, sync: true } }]);
        expect(enqueued).toHaveLength(1);
    });
    it.each([401, 403])('keeps monitoring connected when CircleCI denies an approval with HTTP %i', async upstreamStatus => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await observe(project.id, [build(project.id, 'approval')]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        const approvalRequestId = randomUUID();
        const approvalPath = `/api/v2/workflow/workflow-1/approve/${approvalRequestId}`;
        const identityPath = '/api/v1.1/me';
        const fetcher = vi.fn<typeof fetch>(async (url, init) => {
            expect(new Headers(init?.headers).get('Circle-Token')).toBe('provider-secret');
            switch (new URL(String(url)).pathname) {
                case '/api/v2/workflow/workflow-1':
                    return Response.json({ status: 'running', pipeline_id: 'pipeline-1', created_at: new Date().toISOString() });
                case '/api/v2/pipeline/pipeline-1':
                    return Response.json({ number: 1, vcs: { branch: 'main' } });
                case '/api/v2/workflow/workflow-1/job':
                    return Response.json({ items: [{ id: approvalRequestId, type: 'approval', name: 'deploy', status: 'on_hold' }] });
                case approvalPath:
                    expect(init?.method).toBe('POST');
                    return Response.json({ message: 'Permission denied' }, { status: upstreamStatus });
                case identityPath:
                    return Response.json({ login: 'example-account' });
                default:
                    throw new Error(`Unexpected CircleCI request: ${String(url)}`);
            }
        });
        const app = createApp({ db, providers: new HTTPProviders(fetcher) });
        const send = () => request(app, owner.accessToken, `/v1/builds/${stored!.id}/actions`, 'POST', { action: 'approve', approvalRequestId }, { 'Idempotency-Key': 'denied-approval' });
        const first = await send();
        expect(first.status).toBe(202);
        const result = await first.json();
        expect(result).toEqual({ id: result.id, status: 'failed', message: 'CircleCI rejected this request: Permission denied' });
        expect(await (await send()).json()).toEqual(result);
        expect(fetcher.mock.calls.map(([url]) => new URL(String(url)).pathname)).toEqual([
            '/api/v2/workflow/workflow-1', '/api/v2/pipeline/pipeline-1', '/api/v2/workflow/workflow-1/job', approvalPath,
            ...(upstreamStatus === 401 ? [identityPath] : []),
        ]);
        expect(await one(db, 'SELECT needs_reconnect FROM connections WHERE id=$1', [connection.id])).toEqual({ needs_reconnect: false });
    });
    it.each([401, 403])('retires one auto-approval denied with HTTP %i and keeps the workflow armed for other gates', async upstreamStatus => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await db.query("INSERT INTO devices(id,account_id,token,environment) VALUES('phone',$1,$2,'sandbox')", [owner.id, 'a'.repeat(64)]);
        await observe(project.id, [build(project.id)]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        const deniedGate = { id: 'gate-1', name: 'Restricted', status: 'approval' as const, approvalRequestId: 'gate-1' };
        const allowedGate = { id: 'gate-2', name: 'Allowed', status: 'approval' as const, approvalRequestId: 'gate-2' };
        const current = { ...build(project.id, 'approval'), jobs: [deniedGate] };
        const action = vi.fn(async (command: ProviderCommand) => {
            if (command.kind === 'approve' && command.approvalRequestId === deniedGate.id) throw new ProviderError(upstreamStatus);
            return {};
        });
        const live = { ...providers, action, builds: async () => [current] };
        const app = createApp({ db, providers: live });
        const arm = await request(app, owner.accessToken, `/v1/builds/${stored!.id}/auto-approve`, 'POST');
        expect(await arm.json()).toEqual({ buildId: stored!.id, armed: true });
        await pollProject(db, live, project.id);
        current.jobs = [deniedGate, allowedGate];
        await pollProject(db, live, project.id);
        await pollProject(db, live, project.id);
        expect(action.mock.calls.map(([command]) => command)).toEqual([
            { kind: 'approve', workflowId: 'workflow-1', approvalRequestId: deniedGate.id },
            { kind: 'approve', workflowId: 'workflow-1', approvalRequestId: allowedGate.id },
        ]);
        const workspace = await request(app, owner.accessToken, '/v1/workspace');
        expect(await workspace.json()).toMatchObject({ armedBuildIds: [stored!.id], connections: [{ needsReconnect: false }] });
        const automaticAlerts = await db.query(`SELECT payload->'aps'->'alert'->>'body' AS body FROM outbox
            WHERE account_id=$1 AND payload->'aps'->'alert'->>'title' LIKE '%: auto-approved'`, [owner.id]);
        expect(automaticAlerts.rows).toEqual([{ body: 'Allowed on main' }]);
    });
    it('does not retire a gate in a replacement arming after an older approval is denied', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const stored = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        const gate = { id: 'gate-1', name: 'Deploy', status: 'approval' as const, approvalRequestId: 'gate-1' };
        const pendingBuild = { ...build(project.id, 'approval'), jobs: [gate] };
        let release!: () => void, began!: () => void;
        const pending = new Promise<void>(resolve => { release = resolve; });
        const started = new Promise<void>(resolve => { began = resolve; });
        const action = vi.fn<ProviderClient['action']>(async () => ({}))
            .mockImplementationOnce(async () => {
                began();
                await pending;
                throw new ProviderError(403);
            })
            .mockRejectedValueOnce(new ProviderError(503));
        const live = { ...providers, action, builds: async () => [pendingBuild] };
        const app = createApp({ db, providers: live }), path = `/v1/builds/${stored!.id}/auto-approve`;
        expect((await request(app, owner.accessToken, path, 'POST')).status).toBe(200);
        await db.query("UPDATE auto_approvals SET armed_at='2000-01-01' WHERE build_id=$1", [stored!.id]);
        const oldPoll = pollProject(db, live, project.id);
        await started;
        try {
            expect((await request(app, owner.accessToken, path, 'DELETE')).status).toBe(204);
            expect((await request(app, owner.accessToken, path, 'POST')).status).toBe(200);
            expect(action).toHaveBeenCalledTimes(2);
        } finally {
            release();
        }
        await oldPoll;
        await pollProject(db, live, project.id);
        expect(action).toHaveBeenCalledTimes(3);
        expect(action.mock.calls[2]![0]).toEqual({ kind: 'approve', workflowId: 'workflow-1', approvalRequestId: gate.id });
    });
    it('reuses an action outcome before revalidating a changed workflow', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id)]);
        const stored = (await db.query<{ id: string }>('SELECT id FROM builds')).rows[0]!;
        const detail = vi.fn(async () => build(project.id));
        const app = createApp({ db, providers: { ...providers, detail } });
        const path = `/v1/builds/${stored.id}/actions`, headers = { 'Idempotency-Key': 'cancel-original' };
        const first = await request(app, owner.accessToken, path, 'POST', { action: 'cancel' }, headers);
        expect(first.status).toBe(202);
        const original = await first.json();
        detail.mockImplementation(async () => ({ ...build(project.id, 'canceled'), availableActions: ['retry'] }));
        const repeated = await request(app, owner.accessToken, path, 'POST', { action: 'cancel' }, headers);
        expect(repeated.status).toBe(200);
        expect(await repeated.json()).toEqual(original);
        expect(detail).toHaveBeenCalledTimes(1);
        expect(providers.action).toHaveBeenCalledTimes(1);
    });
    it('lets the app resolve a deployment without scheduling provider jobs in device mode', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id, 'success')]);
        vi.stubEnv('RUNSNEXT_LEGACY_POLLING', 'device');
        try {
            const enqueue = vi.fn(async () => {});
            const app = createApp({ db, enqueue, providers: { ...providers,
                action: async () => ({ id: randomUUID(), number: 77, state: 'created' }),
                pipelineWorkflows: async () => [build(project.id, 'running', randomUUID())],
            } });
            const response = await request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST',
                { branch: 'feat/live-deploy', environment: 'devnet' }, { 'Idempotency-Key': 'deploy-from-device' });
            expect(response.status).toBe(202);
            expect(enqueue).not.toHaveBeenCalled();
            const action = await response.json();
            const live = await request(app, owner.accessToken, `/v1/actions/${action.id}/live`);
            expect(await live.json()).toMatchObject({ status: 'ready', build: { status: 'running' } });
        } finally { vi.unstubAllEnvs(); }
    });

    it('resolves a deployed pipeline via /v1/actions/:id/live, schedules sync_until polls, and syncs live detail reads back to builds', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [build(project.id, 'success')]);
        await db.query("UPDATE projects SET monitoring_mode='webhook' WHERE id=$1", [project.id]);
        await db.query("INSERT INTO devices(id,account_id,token,environment,platform) VALUES('mac-live',$1,$2,'sandbox','macos')", [owner.id, 'd'.repeat(64)]);
        await db.query('DELETE FROM outbox WHERE account_id=$1', [owner.id]);

        const pipelineId = randomUUID();
        const spawnedWorkflowId = randomUUID();
        let spawnedWorkflows: ProviderBuild[] = [];
        let liveDetail: ProviderBuild = {
            ...build(project.id, 'running'),
            remoteId: spawnedWorkflowId,
            branch: 'feat/live-deploy',
            buildNumber: 77,
            environment: 'devnet',
            jobs: [
                { id: 'j1', name: 'build-image', status: 'running' },
                { id: 'j2', name: 'deploy-devnet', status: 'queued' },
            ],
            availableActions: ['cancel'],
        };
        const enqueued: { kind: string; id: string; key: string; delay?: number }[] = [];
        const liveProviders: ProviderClient = {
            ...providers,
            action: vi.fn(async () => ({ id: pipelineId, number: 77, state: 'created', created_at: new Date().toISOString() })),
            pipelineWorkflows: vi.fn(async () => spawnedWorkflows),
            detail: vi.fn(async () => liveDetail),
            builds: vi.fn(async () => spawnedWorkflows),
        };
        const app = createApp({
            db,
            providers: liveProviders,
            enqueue: async (kind, id, key, delay) => { enqueued.push({ kind, id, key, delay }); },
        });

        const beforeRes = await request(app, owner.accessToken, '/v1/workspace');
        const beforeTag = beforeRes.headers.get('ETag')!;

        const deployRes = await request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST',
            { branch: 'feat/live-deploy', environment: 'devnet' }, { 'Idempotency-Key': 'deploy-live-1' });
        expect(deployRes.status).toBe(202);
        const deployBody = await deployRes.json();
        expect(deployBody).toEqual({ id: deployBody.id, status: 'succeeded', pipelineId, pipelineNumber: 77 });
        expect(enqueued.filter(item => item.kind === 'poll')).toEqual([
            { kind: 'poll', id: project.id, key: `action-poll:${deployBody.id}:5s`, delay: 5 },
            { kind: 'poll', id: project.id, key: `action-poll:${deployBody.id}:20s`, delay: 20 },
        ]);

        // Before CircleCI spawns workflows, /live reports starting with pipeline metadata.
        const startingRes = await request(app, owner.accessToken, `/v1/actions/${deployBody.id}/live`);
        expect(startingRes.status).toBe(200);
        expect(await startingRes.json()).toEqual({
            actionId: deployBody.id,
            status: 'starting',
            projectId: project.id,
            projectName: project.name,
            branch: 'feat/live-deploy',
            environment: 'devnet',
            pipelineNumber: 77,
            build: null,
        });

        // Once CircleCI spawns the workflow, /live persists it and flips workspace ETag even in webhook mode.
        spawnedWorkflows = [liveDetail];
        const readyRes = await request(app, owner.accessToken, `/v1/actions/${deployBody.id}/live`);
        expect(readyRes.status).toBe(200);
        const readyBody = await readyRes.json();
        expect(readyBody.status).toBe('ready');
        expect(readyBody.build.branch).toBe('feat/live-deploy');
        expect(readyBody.build.status).toBe('running');
        expect(readyBody.build.environment).toBe('devnet');
        const buildId: string = readyBody.build.id;

        const afterResolve = await request(app, owner.accessToken, '/v1/workspace', 'GET', undefined, { 'If-None-Match': beforeTag });
        expect(afterResolve.status).toBe(200);
        const tagRunning = afterResolve.headers.get('ETag')!;

        // Unchanged GET /v1/builds/:id?sync=1 does not rewrite builds or bump workspace ETag.
        const unchangedSync = await request(app, owner.accessToken, `/v1/builds/${buildId}?sync=1`);
        expect(unchangedSync.status).toBe(200);
        expect((await request(app, owner.accessToken, '/v1/workspace', 'GET', undefined, { 'If-None-Match': tagRunning })).status).toBe(304);

        // When CircleCI progresses jobs and finishes, ?sync=1 persists the transition and enqueues silent macOS sync.
        await db.query('DELETE FROM outbox WHERE account_id=$1', [owner.id]);
        liveDetail = {
            ...liveDetail,
            status: 'success',
            finishedAt: new Date().toISOString(),
            jobs: [
                { id: 'j1', name: 'build-image', status: 'success' },
                { id: 'j2', name: 'deploy-devnet', status: 'success' },
            ],
            availableActions: ['retry'],
        };
        const finishedSync = await request(app, owner.accessToken, `/v1/builds/${buildId}?sync=1`);
        expect(finishedSync.status).toBe(200);
        expect((await finishedSync.json()).status).toBe('success');
        const afterFinish = await request(app, owner.accessToken, '/v1/workspace', 'GET', undefined, { 'If-None-Match': tagRunning });
        expect(afterFinish.status).toBe(200);
        const outbox = await db.query<{ target_id: string; payload: { aps: Record<string, unknown>; sync?: boolean } }>(
            'SELECT target_id,payload FROM outbox WHERE account_id=$1', [owner.id]);
        expect(outbox.rows).toEqual([{ target_id: 'mac-live', payload: { aps: { 'content-available': 1 }, sync: true } }]);

        // Verify sync_until allows pollProject on a webhook-mode project even with RUNSNEXT_LEGACY_POLLING=0, and stops once expired.
        const priorLegacy = process.env.RUNSNEXT_LEGACY_POLLING;
        process.env.RUNSNEXT_LEGACY_POLLING = '0';
        try {
            const newRemoteId = randomUUID();
            spawnedWorkflows = [{ ...liveDetail, remoteId: newRemoteId, status: 'running', finishedAt: undefined }];
            await pollProject(db, liveProviders, project.id);
            const polled = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1 AND remote_id=$2', [project.id, newRemoteId]);
            expect(polled).toBeTruthy();

            await db.query("UPDATE projects SET sync_until=now()-interval '1 minute' WHERE id=$1", [project.id]);
            const skippedRemoteId = randomUUID();
            spawnedWorkflows = [{ ...liveDetail, remoteId: skippedRemoteId, status: 'running', finishedAt: undefined }];
            await pollProject(db, liveProviders, project.id);
            const skipped = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1 AND remote_id=$2', [project.id, skippedRemoteId]);
            expect(skipped).toBeUndefined();
        } finally {
            if (priorLegacy === undefined) delete process.env.RUNSNEXT_LEGACY_POLLING;
            else process.env.RUNSNEXT_LEGACY_POLLING = priorLegacy;
        }
    });
    it('resolves a retried workflow via /v1/actions/:id/live once CircleCI creates the rerun', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        await observe(project.id, [{ ...build(project.id, 'failed'), availableActions: ['retry'] }]);
        const original = await one<{ id: string }>(db, 'SELECT id FROM builds WHERE project_id=$1', [project.id]);
        const rerunWorkflowId = randomUUID();
        let rerunReady = false;
        const liveProviders: ProviderClient = {
            ...providers,
            detail: vi.fn(async (remoteId: string): Promise<ProviderBuild> => {
                if (remoteId === rerunWorkflowId) {
                    if (!rerunReady) throw new ProviderError(404);
                    return { ...build(project.id, 'running'), remoteId: rerunWorkflowId, availableActions: ['cancel'] };
                }
                return { ...build(project.id, 'failed'), availableActions: ['retry'] };
            }),
            action: vi.fn(async () => ({ workflow_id: rerunWorkflowId })),
        };
        const app = createApp({ db, providers: liveProviders });
        const retryRes = await request(app, owner.accessToken, `/v1/builds/${original!.id}/actions`, 'POST',
            { action: 'retry' }, { 'Idempotency-Key': 'retry-live-1' });
        expect(retryRes.status).toBe(202);
        const retryBody = await retryRes.json();

        const beforeReady = await (await request(app, owner.accessToken, `/v1/actions/${retryBody.id}/live`)).json();
        expect(beforeReady.status).toBe('starting');
        expect(beforeReady.build).toBeNull();

        rerunReady = true;
        const afterReady = await (await request(app, owner.accessToken, `/v1/actions/${retryBody.id}/live`)).json();
        expect(afterReady.status).toBe('ready');
        expect(afterReady.build.status).toBe('running');
        expect(afterReady.build.id).not.toBe(original!.id);
    });
    it('requires a session on every private route regardless of its declaration position', async () => {
        const app = createApp({ db, providers }), id = randomUUID();
        const routes: [string, string][] = [
            ['POST', '/v1/widgets/token'], ['DELETE', '/v1/account'], ['GET', '/v1/connections'], ['POST', '/v1/connections'],
            ['PUT', `/v1/connections/${id}`], ['DELETE', `/v1/connections/${id}`], ['POST', '/v1/connections/vercel/oauth'],
            ['GET', '/v1/projects'], ['PUT', `/v1/projects/${id}/watch`], ['GET', '/v1/repositories'], ['GET', `/v1/builds/${id}`],
            ['POST', `/v1/builds/${id}/actions`], ['POST', `/v1/projects/${id}/deploy`], ['GET', `/v1/actions/${id}`],
            ['GET', `/v1/actions/${id}/live`],
            ['GET', '/v1/activity'], ['GET', '/v1/preferences'], ['PUT', '/v1/preferences'], ['PUT', '/v1/devices'],
            ['DELETE', '/v1/devices/phone'], ['PUT', '/v1/live-activities/one'], ['DELETE', '/v1/live-activities/one'],
        ];
        for (const [method, path] of routes) {
            const response = await app.request(path, { method });
            expect(response.status, `${method} ${path}`).toBe(401);
            expect((await response.json()).error.code).toBe('unauthenticated');
        }
        expect((await app.request('/health')).status).toBe(200);
    });
    it('widget credentials are read-only, rotate, and revoke on device deletion', async () => {
        const owner = await account(), app = createApp({ db, providers });
        const issue = async () => (await (await request(app, owner.accessToken, '/v1/widgets/token', 'POST', { deviceId: 'phone' })).json()).token;
        const first = await issue();
        expect((await request(app, first, '/v1/widgets/summary')).status).toBe(200);
        expect((await request(app, first, '/v1/account', 'DELETE')).status).toBe(401);
        const second = await issue();
        expect((await request(app, first, '/v1/widgets/summary')).status).toBe(401);
        await request(app, owner.accessToken, '/v1/devices/phone', 'DELETE');
        expect((await request(app, second, '/v1/widgets/summary')).status).toBe(401);
    });
});
describe('provider contracts', () => {
    it('maps blocked jobs to queued and only actionable approval holds to approval', () => {
        const jobs = circleJobs([{ id: 'a', type: 'approval', status: 'blocked', name: 'wait' }, { id: 'b', type: 'approval', status: 'on_hold', name: 'release' }]);
        expect(jobs[0]?.status).toBe('queued'); expect(jobs[1]?.status).toBe('approval'); expect(jobs[1]?.approvalRequestId).toBe('b');
        expect(normalizeStatus('READY')).toBe('success');
    });
    it('preserves optional env pipeline parameter and never leaks tokens in URLs', async () => {
        const fetcher = vi.fn(async (_url: any, _init: any) => new Response('{}', { status: 200 }));
        const http = new HTTPProviders(fetcher as typeof fetch);
        const project = { id: randomUUID(), name: 'demo', remoteId: 'github/fntune/demo', metadata: { slug: 'gh/fntune/demo' } };
        await http.action({ kind: 'deploy', branch: 'feature/test', environment: 'devnet' }, project, { provider: 'circleci', token: 'super-secret' });
        const [url, init] = fetcher.mock.calls[0]!;
        expect(url).toBe('https://circleci.com/api/v2/project/gh/fntune/demo/pipeline');
        expect(JSON.parse(init.body)).toEqual({ branch: 'feature/test', parameters: { env: 'devnet' } });
        expect(init.headers['Circle-Token']).toBe('super-secret');
    });
    it.each([
        ['circleci', { message: 'Branch not found' }],
        ['vercel', { error: { code: 'forbidden', message: 'Not authorized' } }],
    ] as const)('keeps the %s reason from a rejected request', async (provider, body) => {
        const fetcher = vi.fn(async () => new Response(JSON.stringify(body), { status: 400 }));
        const http = new HTTPProviders(fetcher as typeof fetch);
        const failure = await http.validate(provider, 'token').catch((error: unknown) => error);
        expect(failure).toBeInstanceOf(ProviderError);
        expect((failure as ProviderError).status).toBe(400);
        expect((failure as ProviderError).detail).toBe(provider === 'circleci' ? 'Branch not found' : 'Not authorized');
    });
    it('lists the five newest CircleCI pipelines that ran workflows and passes over pipelines that ran none', async () => {
        const pipelines = Array.from({ length: 9 }, (_, index) => ({ id: `pipe-${index}`, number: 100 - index,
            trigger: { actor: { login: 'octocat' } }, vcs: { branch: `branch-${index}`, revision: 'abc1234' } }));
        const empty = new Set(['pipe-0', 'pipe-2', 'pipe-3']);
        const fetcher = vi.fn(async (url: any) => {
            const href = String(url);
            if (href === 'https://circleci.com/api/v2/project/gh/fntune/demo/pipeline') return Response.json({ items: pipelines });
            const pipeline = href.match(/\/api\/v2\/pipeline\/(pipe-\d+)\/workflow$/)?.[1];
            if (pipeline) return Response.json({ items: empty.has(pipeline) ? [] : [{ id: `workflow-${pipeline}`, name: 'build', status: 'success', pipeline_id: pipeline }] });
            return new Response('{}', { status: 404 });
        });
        const http = new HTTPProviders(fetcher as typeof fetch);
        const project = { id: randomUUID(), name: 'demo', remoteId: 'github/fntune/demo', metadata: { slug: 'gh/fntune/demo' } };
        const builds = await http.builds(project, { provider: 'circleci', token: 'token' });
        expect(builds.map((build: ProviderBuild) => [build.remoteId, build.branch])).toEqual([
            ['workflow-pipe-1', 'branch-1'], ['workflow-pipe-4', 'branch-4'], ['workflow-pipe-5', 'branch-5'],
            ['workflow-pipe-6', 'branch-6'], ['workflow-pipe-7', 'branch-7']]);
        expect(fetcher.mock.calls.map(([url]) => String(url)).filter(url => url.includes('pipe-8'))).toEqual([]);
    });
    it('leaves the reason empty when the provider answers without one', async () => {
        const http = new HTTPProviders(vi.fn(async () => new Response('<html>Bad gateway</html>', { status: 502 })) as typeof fetch);
        const failure = await http.validate('circleci', 'token').catch((error: unknown) => error);
        expect((failure as ProviderError).detail).toBeUndefined();
    });
});

describe('production branches', () => {
    const put = (app: ReturnType<typeof createApp>, token: string, body: unknown) => request(app, token, '/v1/preferences', 'PUT', body);
    const alerts = { success: false, failure: true, approval: true, started: false };

    it('defaults every account to main and master and returns them beside the alert switches', async () => {
        const owner = await account(), app = createApp({ db, providers });
        expect(await (await request(app, owner.accessToken, '/v1/preferences')).json())
            .toEqual({ success: true, failure: true, approval: true, started: false, productionBranches: ['main', 'master'] });
        const workspace = await (await request(app, owner.accessToken, '/v1/workspace')).json();
        expect(workspace.preferences.productionBranches).toEqual(['main', 'master']);
    });

    it('saves trimmed patterns on their own and keeps them when an older app replaces the alerts', async () => {
        const owner = await account(), other = await account(), app = createApp({ db, providers });
        const saved = await put(app, owner.accessToken, { productionBranches: [' main ', 'release/*', '*-prod'] });
        expect(saved.status).toBe(200);
        expect(await saved.json()).toEqual({ success: true, failure: true, approval: true, started: false,
            productionBranches: ['main', 'release/*', '*-prod'] });

        // The request an older app sends: the four switches and nothing else.
        const older = await put(app, owner.accessToken, alerts);
        expect(older.status).toBe(200);
        expect(await older.json()).toEqual({ ...alerts, productionBranches: ['main', 'release/*', '*-prod'] });

        const repeated = await put(app, owner.accessToken, { productionBranches: ['main', 'release/*', '*-prod'] });
        expect(await repeated.json()).toEqual({ ...alerts, productionBranches: ['main', 'release/*', '*-prod'] });
        expect((await (await request(app, other.accessToken, '/v1/preferences')).json()).productionBranches).toEqual(['main', 'master']);

        const both = await put(app, owner.accessToken, { ...alerts, started: true, productionBranches: ['trunk'] });
        expect(await both.json()).toEqual({ ...alerts, started: true, productionBranches: ['trunk'] });
        expect((await one<{ preferences: object }>(db, 'SELECT preferences FROM accounts WHERE id=$1', [owner.id]))!.preferences)
            .toEqual({ ...alerts, started: true });
    });

    it('accepts the limits and names the problem when a pattern breaks one, leaving the saved patterns as they were', async () => {
        const owner = await account(), app = createApp({ db, providers });
        const longest = 'r'.repeat(250), most = Array.from({ length: 20 }, (_, index) => `release-${index}`);
        expect((await put(app, owner.accessToken, { productionBranches: [longest, '*'] })).status).toBe(200);
        expect((await put(app, owner.accessToken, { productionBranches: most })).status).toBe(200);
        const cases: [string[], string][] = [
            [[], 'Add at least one production branch, such as main.'],
            [[...most, 'one-more'], 'Use 20 production branch patterns or fewer.'],
            [['r'.repeat(251)], 'Keep each production branch pattern to 250 characters or fewer.'],
            [['main', '   '], 'A production branch pattern is empty.'],
            [['release/*/*'], '"release/*/*" has more than one *. Use a single * per pattern.'],
            [['hot fix'], '"hot fix" can\'t contain spaces or any of these characters: ~ ^ : ? [ \\'],
            [['main~1'], '"main~1" can\'t contain spaces or any of these characters: ~ ^ : ? [ \\'],
            [['feature/[x]'], '"feature/[x]" can\'t contain spaces or any of these characters: ~ ^ : ? [ \\'],
            [['Main', 'main'], '"main" is listed twice.'],
        ];
        for (const [productionBranches, message] of cases) {
            const response = await put(app, owner.accessToken, { productionBranches });
            expect(response.status, JSON.stringify(productionBranches)).toBe(400);
            expect(await response.json()).toEqual({ error: { code: 'invalid_production_branches', message } });
        }
        expect((await (await request(app, owner.accessToken, '/v1/preferences')).json()).productionBranches).toEqual(most);
    });

    it('rejects bodies that are neither the four alert switches nor a pattern list', async () => {
        const owner = await account(), app = createApp({ db, providers });
        for (const body of [{}, { success: true }, { ...alerts, extra: true }, { productionBranches: 'main' }, { productionBranches: [7] }]) {
            const response = await put(app, owner.accessToken, body);
            expect(response.status, JSON.stringify(body)).toBe(400);
            expect((await response.json()).error.code).toBe('invalid_request');
        }
    });
});

describe('app versions', () => {
    const appStoreShape = ({ appStoreID, ios, macos }: ReturnType<typeof appVersions>) => ({
        appStoreID: typeof appStoreID,
        ios: { latestVersion: typeof ios.latestVersion },
        macos: { latestVersion: typeof macos.latestVersion },
    });
    it('tells a signed-out app the newest App Store version of each platform', async () => {
        const response = await createApp({ db, providers }).request('/v1/app-versions');
        expect(response.status).toBe(200);
        expect(response.headers.get('cache-control')).toBe('public, max-age=300, s-maxage=300');
        const body = await response.json();
        expect(body).toEqual({
            appStoreID: released.appStoreID,
            ios: { latestVersion: released.ios, ...(released.testFlight.ios === null ? {} : { testFlightVersion: released.testFlight.ios }) },
            macos: { latestVersion: released.macos, ...(released.testFlight.macos === null ? {} : { testFlightVersion: released.testFlight.macos }) },
        });
        const fixture = JSON.parse(await readFile(new URL('../../contracts/examples/app-versions.json', import.meta.url), 'utf8'));
        expect(appStoreShape(body)).toEqual(appStoreShape(fixture));
    });
    it('publishes beta availability independently for each platform', () => {
        const release = { appStoreID: '6840628596', ios: '1.0.0', macos: '1.0.1' };
        expect(appVersions({ ...release, testFlight: { ios: '1.0.2', macos: null } })).toEqual({
            appStoreID: '6840628596',
            ios: { latestVersion: '1.0.0', testFlightVersion: '1.0.2' },
            macos: { latestVersion: '1.0.1' },
        });
        expect(appVersions({ ...release, testFlight: { ios: null, macos: '1.0.3' } })).toEqual({
            appStoreID: '6840628596',
            ios: { latestVersion: '1.0.0' },
            macos: { latestVersion: '1.0.1', testFlightVersion: '1.0.3' },
        });
    });
    it('holds versions the apps can compare and a numeric App Store ID', () => {
        expect(released.appStoreID).toMatch(/^\d+$/);
        for (const version of [released.ios, released.macos]) expect(version).toMatch(/^\d+(\.\d+)*$/);
        for (const version of Object.values(released.testFlight)) {
            if (version !== null) expect(version).toMatch(/^\d+(\.\d+)*$/);
        }
    });
    it('syncs live App Store and TestFlight versions when ASC is configured, caches for 5m, and falls back on outage', async () => {
        await db.query('DELETE FROM app_version_cache');
        const ascConfig: AppStoreConnectConfig = { issuerId: 'issuer-1', keyId: 'KEY1234567', privateKey: 'unused', channel: 'external' };
        let clock = 1_700_000_000_000;
        let fail = false;
        let nextVersion = '1.0.3';
        const fetcher = vi.fn(async () => {
            if (fail) throw new Error('asc down');
            return { appStoreID: released.appStoreID, ios: '1.0.1', macos: '1.0.0', testFlight: { ios: nextVersion, macos: nextVersion } };
        });
        const app = createApp({ db, providers, ascConfig, fetchAppVersions: fetcher, now: () => clock });

        const first = await app.request('/v1/app-versions');
        expect(first.status).toBe(200);
        expect(await first.json()).toEqual({
            appStoreID: released.appStoreID,
            ios: { latestVersion: '1.0.1', testFlightVersion: '1.0.3' },
            macos: { latestVersion: '1.0.0', testFlightVersion: '1.0.3' },
        });
        expect(fetcher).toHaveBeenCalledTimes(1);

        // Within the 5-minute TTL, serves from Postgres cache without calling Apple again.
        clock += 60_000;
        const cached = await app.request('/v1/app-versions');
        expect(await cached.json()).toEqual({
            appStoreID: released.appStoreID,
            ios: { latestVersion: '1.0.1', testFlightVersion: '1.0.3' },
            macos: { latestVersion: '1.0.0', testFlightVersion: '1.0.3' },
        });
        expect(fetcher).toHaveBeenCalledTimes(1);

        // After TTL expires, an outage falls back to the last cached payload.
        clock += 5 * 60_000;
        fail = true;
        const staleFallback = await app.request('/v1/app-versions');
        expect(staleFallback.status).toBe(200);
        expect(await staleFallback.json()).toEqual({
            appStoreID: released.appStoreID,
            ios: { latestVersion: '1.0.1', testFlightVersion: '1.0.3' },
            macos: { latestVersion: '1.0.0', testFlightVersion: '1.0.3' },
        });
        expect(fetcher).toHaveBeenCalledTimes(2);

        // When Apple recovers, refreshes and updates cache.
        fail = false;
        nextVersion = '1.0.4';
        const refreshed = await app.request('/v1/app-versions');
        expect(await refreshed.json()).toEqual({
            appStoreID: released.appStoreID,
            ios: { latestVersion: '1.0.1', testFlightVersion: '1.0.4' },
            macos: { latestVersion: '1.0.0', testFlightVersion: '1.0.4' },
        });
        expect(fetcher).toHaveBeenCalledTimes(3);
    });
    it('parses App Store READY_FOR_SALE and TestFlight channel states from App Store Connect responses', async () => {
        const { generateKeyPairSync } = await import('node:crypto');
        const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
        const pem = privateKey.export({ format: 'pem', type: 'pkcs8' }).toString();
        const originalFetch = globalThis.fetch;
        vi.stubGlobal('fetch', vi.fn(async (input: string | URL) => {
            const url = String(input);
            if (url.includes('/appStoreVersions')) {
                return new Response(JSON.stringify({
                    data: [
                        { attributes: { platform: 'IOS', versionString: '1.0.0' } },
                        { attributes: { platform: 'IOS', versionString: '1.0.2' } },
                        { attributes: { platform: 'MAC_OS', versionString: '1.0.1' } },
                    ],
                }), { status: 200 });
            }
            return new Response(JSON.stringify({
                data: [
                    { relationships: { preReleaseVersion: { data: { id: 'pr-ios-ext' } }, buildBetaDetail: { data: { id: 'bd-ios-ext' } } } },
                    { relationships: { preReleaseVersion: { data: { id: 'pr-ios-int' } }, buildBetaDetail: { data: { id: 'bd-ios-int' } } } },
                    { relationships: { preReleaseVersion: { data: { id: 'pr-mac-old' } }, buildBetaDetail: { data: { id: 'bd-mac-old' } } } },
                ],
                included: [
                    { type: 'preReleaseVersions', id: 'pr-ios-ext', attributes: { platform: 'IOS', version: '1.0.3' } },
                    { type: 'preReleaseVersions', id: 'pr-ios-int', attributes: { platform: 'IOS', version: '1.0.4' } },
                    { type: 'preReleaseVersions', id: 'pr-mac-old', attributes: { platform: 'MAC_OS', version: '0.9.0' } },
                    { type: 'buildBetaDetails', id: 'bd-ios-ext', attributes: { externalBuildState: 'IN_BETA_TESTING', internalBuildState: 'IN_BETA_TESTING' } },
                    { type: 'buildBetaDetails', id: 'bd-ios-int', attributes: { externalBuildState: 'WAITING_FOR_BETA_REVIEW', internalBuildState: 'IN_BETA_TESTING' } },
                    { type: 'buildBetaDetails', id: 'bd-mac-old', attributes: { externalBuildState: 'IN_BETA_TESTING', internalBuildState: 'IN_BETA_TESTING' } },
                ],
            }), { status: 200 });
        }));
        try {
            const external = await fetchFromAppStoreConnect('6840628596', { issuerId: 'iss', keyId: 'KID1', privateKey: pem, channel: 'external' });
            expect(external).toEqual({ appStoreID: '6840628596', ios: '1.0.2', macos: '1.0.1', testFlight: { ios: '1.0.3', macos: null } });

            const internal = await fetchFromAppStoreConnect('6840628596', { issuerId: 'iss', keyId: 'KID1', privateKey: pem, channel: 'internal' });
            expect(internal).toEqual({ appStoreID: '6840628596', ios: '1.0.2', macos: '1.0.1', testFlight: { ios: '1.0.4', macos: null } });
        } finally {
            vi.stubGlobal('fetch', originalFetch);
        }
    });
});
