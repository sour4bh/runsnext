import { readFile } from 'node:fs/promises';
import { randomUUID } from 'node:crypto';
import { PGlite } from '@electric-sql/pglite';
import { SignJWT } from 'jose';
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { createApp } from '../src/app.js';
import type { Database } from '../src/storage.js';
import { one } from '../src/storage.js';
import { authenticate, login, refresh } from '../src/auth.js';
import { decrypt, encrypt, hash } from '../src/crypto.js';
import { HTTPProviders, circleJobs, normalizeStatus } from '../src/providers.js';
import type { ProviderClient } from '../src/providers/contracts.js';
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
beforeAll(async () => {
    process.env.CREDENTIAL_ENCRYPTION_KEY = Buffer.alloc(32, 7).toString('base64');
    process.env.SESSION_SIGNING_KEY = Buffer.alloc(32, 9).toString('base64');
    process.env.VERCEL_INTEGRATION_SLUG = 'build-notifier';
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
    it('accepts access tokens signed before the runsnext rename until they expire', async () => {
        const owner = await account();
        const session = await one<{ id: string }>(db, 'SELECT id FROM sessions WHERE account_id=$1', [owner.id]);
        const legacy = await new SignJWT({ sid: session!.id }).setProtectedHeader({ alg: 'HS256' })
            .setIssuer('build-notifier').setAudience('build-notifier-ios').setSubject(owner.id)
            .setIssuedAt().setExpirationTime('15m').sign(Buffer.from(process.env.SESSION_SIGNING_KEY!, 'base64'));
        expect(await authenticate(db, legacy)).toBe(owner.id);
        const foreign = await new SignJWT({ sid: session!.id }).setProtectedHeader({ alg: 'HS256' })
            .setIssuer('someone-else').setAudience('runsnext').setSubject(owner.id)
            .setIssuedAt().setExpirationTime('15m').sign(Buffer.from(process.env.SESSION_SIGNING_KEY!, 'base64'));
        await expect(authenticate(db, foreign)).rejects.toMatchObject({ code: 'session_expired' });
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
        const oldRequest = { ...providers, projects: async () => {
            began();
            await pending;
            throw new ProviderError(401);
        } };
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
        const revoked = { ...providers, projects: async () => { throw new ProviderError(401); } };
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
    it('uses one-time OAuth state and redirects without access tokens', async () => {
        const owner = await account(), exchange = vi.fn(async () => ({ access_token: 'oauth-token', team_id: 'team_1' }));
        const app = createApp({ db, providers, oauthExchange: exchange });
        const response = await request(app, owner.accessToken, '/v1/connections/vercel/oauth', 'POST');
        const url = new URL((await response.json()).url);
        const state = url.searchParams.get('state');
        const callback = `/v1/connections/vercel/oauth/callback?state=${state}&code=code-1`;
        const first = await app.request(callback);
        expect(first.status).toBe(302);
        expect(first.headers.get('location')).toBe('buildnotifier://oauth/complete');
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
    it('persists provider backoff and marks revoked connections', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        const limited = { ...providers, builds: vi.fn(async () => { throw new ProviderError(429, 600); }) };
        await pollProject(db, limited, project.id);
        const polled = await one<{ next_poll_at: Date; failure_count: number }>(db, 'SELECT next_poll_at,failure_count FROM projects WHERE id=$1', [project.id]);
        expect(polled!.next_poll_at.getTime() - Date.now()).toBeGreaterThan(590000);
        expect(polled!.failure_count).toBe(1);
        await pollProject(db, { ...providers, builds: async () => { throw new ProviderError(401); } }, project.id);
        expect((await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1', [connection.id]))!.needs_reconnect).toBe(true);
    });
    it('does not restore obsolete backoff when an old poll fails after credential replacement', async () => {
        const owner = await account(), { project, connection } = await seed(owner.id);
        await db.query("UPDATE projects SET failure_count=5,next_poll_at=now()+interval '1 hour',last_error='Old provider failure' WHERE id=$1", [project.id]);
        let release!: () => void, began!: () => void;
        const pending = new Promise<void>(resolve => { release = resolve; });
        const started = new Promise<void>(resolve => { began = resolve; });
        const oldRequest = { ...providers, builds: async () => {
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
    it('returns the provider reason for a rejected action on the first answer, a repeat and a lookup', async () => {
        const owner = await account(), { project } = await seed(owner.id);
        const action = vi.fn(async () => { throw new ProviderError(400, 60, 'Unexpected argument(s): environment'); });
        const app = createApp({ db, providers: { ...providers, action } });
        const send = () => request(app, owner.accessToken, `/v1/projects/${project.id}/deploy`, 'POST', { branch: 'main', environment: 'production' }, { 'Idempotency-Key': 'rejected-key-1' });
        const first = await send();
        expect(first.status).toBe(202);
        const rejected = await first.json();
        expect(rejected).toEqual({ id: rejected.id, status: 'failed', message: 'CircleCI rejected this request: Unexpected argument(s): environment' });
        expect(await (await send()).json()).toEqual(rejected);
        expect(await (await request(app, owner.accessToken, `/v1/actions/${rejected.id}`)).json()).toEqual(rejected);
        expect(action).toHaveBeenCalledTimes(1);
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
    it('requires a session on every private route regardless of its declaration position', async () => {
        const app = createApp({ db, providers }), id = randomUUID();
        const routes: [string, string][] = [
            ['POST', '/v1/widgets/token'], ['DELETE', '/v1/account'], ['GET', '/v1/connections'], ['POST', '/v1/connections'],
            ['PUT', `/v1/connections/${id}`], ['DELETE', `/v1/connections/${id}`], ['POST', '/v1/connections/vercel/oauth'],
            ['GET', '/v1/projects'], ['PUT', `/v1/projects/${id}/watch`], ['GET', '/v1/repositories'], ['GET', `/v1/builds/${id}`],
            ['POST', `/v1/builds/${id}/actions`], ['POST', `/v1/projects/${id}/deploy`], ['GET', `/v1/actions/${id}`],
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
    // Replaces every string with its type, so a fixture with other version numbers still pins the shape.
    const shape = (value: unknown) => JSON.stringify(value, (_key, item) => typeof item === 'string' ? 'string' : item);
    it('tells a signed-out app the newest App Store version of each platform', async () => {
        const response = await createApp({ db, providers }).request('/v1/app-versions');
        expect(response.status).toBe(200);
        expect(response.headers.get('cache-control')).toBe('public, max-age=300, s-maxage=300');
        const body = await response.json();
        expect(body).toEqual({ appStoreID: released.appStoreID, ios: { latestVersion: released.ios }, macos: { latestVersion: released.macos } });
        const fixture = JSON.parse(await readFile(new URL('../../contracts/examples/app-versions.json', import.meta.url), 'utf8'));
        expect(shape(body)).toBe(shape(fixture));
    });
    it('holds versions the apps can compare and a numeric App Store ID', () => {
        expect(released.appStoreID).toMatch(/^\d+$/);
        for (const version of [released.ios, released.macos]) expect(version).toMatch(/^\d+(\.\d+)*$/);
    });
});
