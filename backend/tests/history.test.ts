import { randomUUID } from 'node:crypto';
import { PGlite } from '@electric-sql/pglite';
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { authenticate, login } from '../src/auth.js';
import { sealProviderCredential } from '../src/connections.js';
import { maxWorkflows, recoverHistory, recoveryArguments } from '../src/history.js';
import { migrations } from '../src/migrations.js';
import type { ProviderClient, ProviderProject } from '../src/providers/contracts.js';
import type { Database } from '../src/storage.js';
import { ApiError, ProviderError, type Build, type Provider, type ProviderBuild, type Status } from '../src/types.js';

let pg: PGlite;
let db: Database;
const hour = 3600000, day = 24 * hour;
const ago = (milliseconds: number) => new Date(Date.now() - milliseconds).toISOString();
const slug = 'gh/fntune/app';

// What CircleCI holds for each workflow ID. A workflow absent here answers 404, as CircleCI does.
interface Remote { status: Status; finishedAt?: string; slug?: string; error?: number }
let remote: Map<string, Remote>;
// Runs inside a read, to change the database between the reads and the write.
let during: (() => Promise<void>) | undefined;

function provider(validate: ProviderClient['validate'] = async () => 'Team'): ProviderClient {
    return {
        validate, projects: async () => [], builds: vi.fn(async () => []), detail: vi.fn(), action: vi.fn(),
        webhookDetail: vi.fn(async (remoteId: string, project: ProviderProject): Promise<ProviderBuild> => {
            await during?.();
            const workflow = remote.get(remoteId);
            if (!workflow) throw new ProviderError(404);
            if (workflow.error) throw new ProviderError(workflow.error);
            if ((workflow.slug ?? slug) !== project.metadata.slug) throw new ApiError(403, 'wrong_webhook_project', 'The workflow belongs to a different provider project.');
            return { remoteId, projectId: project.id, provider: 'circleci', projectName: project.name, branch: 'main', status: workflow.status,
                commit: 'abc123', workflowName: 'build', buildNumber: 42, startedAt: ago(30 * day + 1), finishedAt: workflow.finishedAt,
                updatedAt: workflow.finishedAt ?? ago(0), jobs: [{ id: randomUUID(), name: 'test', status: workflow.status }],
                availableActions: workflow.finishedAt ? ['retry'] : ['cancel'], url: `https://app.circleci.com/pipelines/${slug}/42/workflows/${remoteId}` };
        }),
    };
}
const reads = (providers: ProviderClient) => (providers.webhookDetail as ReturnType<typeof vi.fn>).mock.calls;

beforeAll(async () => {
    process.env.CREDENTIAL_ENCRYPTION_KEY = Buffer.alloc(32, 7).toString('base64');
    process.env.SESSION_SIGNING_KEY = Buffer.alloc(32, 9).toString('base64');
    pg = new PGlite();
    for (const migration of await migrations()) await pg.exec(migration.sql);
    db = { query: (sql, values) => pg.query(sql, values), transaction: body => pg.transaction(tx => body({ query: (sql, values) => tx.query(sql, values) })) };
});
beforeEach(async () => {
    await pg.exec('TRUNCATE accounts,consumed_apple_tokens CASCADE');
    remote = new Map();
    during = undefined;
});
afterAll(async () => pg.close());

async function seed({ kind = 'circleci', mode = 'webhook', watched = true, since = 3 * day }: {
    kind?: Provider; mode?: 'webhook' | 'legacy'; watched?: boolean; since?: number } = {}) {
    const { accessToken } = await login(db, randomUUID(), { subject: randomUUID(), expiresAt: new Date(Date.now() + 600000) }, 'apple-token');
    const accountId = await authenticate(db, accessToken);
    const connectionId = randomUUID(), projectId = randomUUID(), token = `token-${randomUUID()}`;
    await db.query('INSERT INTO connections(id,account_id,provider,label,credential) VALUES($1,$2,$3,$4,$5)',
        [connectionId, accountId, kind, 'owner', sealProviderCredential(token, accountId, connectionId)]);
    await db.query(`INSERT INTO projects(id,connection_id,remote_id,name,watched,metadata,monitoring_mode,monitoring_since,baseline_at)
        VALUES($1,$2,$3,'App',$4,$5,$6,$7,$7)`, [projectId, connectionId, kind === 'circleci' ? 'github/fntune/app' : 'prj_app', watched,
        JSON.stringify(kind === 'circleci' ? { slug } : { teamId: 'team' }), mode, ago(since)]);
    await db.query("INSERT INTO devices(id,account_id,token,environment,platform) VALUES($1,$2,$3,'sandbox','macos')",
        [`mac-${accountId}`, accountId, randomUUID().replaceAll('-', '')]);
    return { accountId, connectionId, projectId, token };
}

async function storeBuild(projectId: string, remoteId: string, status: Status, branch = 'main') {
    const data: Build = { id: randomUUID(), projectId, provider: 'circleci', projectName: 'App', branch, status,
        updatedAt: ago(hour), jobs: [], availableActions: [] };
    await db.query('INSERT INTO builds(id,project_id,remote_id,status,data,observed_at) VALUES($1,$2,$3,$4,$5,$6)',
        [data.id, projectId, remoteId, status, JSON.stringify(data), ago(hour)]);
    return data;
}

const count = async (table: string) => Number((await db.query<{ count: string }>(`SELECT count(*)::text AS count FROM ${table}`)).rows[0]!.count);
const iso = (value: Date) => new Date(value).toISOString();

describe('history recovery', () => {
    it('reports eligible workflows in a dry run and writes nothing', async () => {
        const owner = await seed(), providers = provider(), workflow = randomUUID(), finishedAt = ago(day);
        remote.set(workflow, { status: 'success', finishedAt });
        const report = await recoverHistory(db, providers, { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [workflow], apply: false });
        expect(report).toEqual({ apply: false, projectId: owner.projectId, items: [{ workflowId: workflow, outcome: 'would_restore', status: 'success', finishedAt }] });
        for (const table of ['builds', 'events', 'outbox']) expect(await count(table)).toBe(0);
    });

    it('restores a missing completion at the time it finished, with no push, action or auto-approval', async () => {
        const owner = await seed(), providers = provider(), passed = randomUUID(), failed = randomUUID();
        const passedAt = ago(day), failedAt = ago(2 * hour);
        remote.set(passed, { status: 'success', finishedAt: passedAt }).set(failed, { status: 'failed', finishedAt: failedAt });
        const report = await recoverHistory(db, providers, { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [passed, failed], apply: true });
        expect(report.items.map(item => item.outcome)).toEqual(['restored', 'restored']);

        const builds = await db.query<{ remote_id: string; status: string; data: Build; observed_at: Date; source_at: Date }>(
            'SELECT remote_id,status,data,observed_at,source_at FROM builds WHERE project_id=$1 ORDER BY observed_at', [owner.projectId]);
        expect(builds.rows.map(row => [row.remote_id, row.status, iso(row.observed_at), iso(row.source_at), row.data.updatedAt, row.data.finishedAt]))
            .toEqual([[passed, 'success', passedAt, passedAt, passedAt, passedAt], [failed, 'failed', failedAt, failedAt, failedAt, failedAt]]);
        expect(builds.rows[0]!.data).toMatchObject({ projectId: owner.projectId, projectName: 'App', buildNumber: 42, availableActions: ['retry'] });
        const events = await db.query<{ status: string; occurred_at: Date; data: { occurredAt: string } }>(
            'SELECT status,occurred_at,data FROM events WHERE account_id=$1 ORDER BY occurred_at', [owner.accountId]);
        expect(events.rows.map(row => [row.status, iso(row.occurred_at), row.data.occurredAt])).toEqual([['success', passedAt, passedAt], ['failed', failedAt, failedAt]]);
        for (const table of ['outbox', 'actions', 'auto_approvals', 'webhook_deliveries']) expect(await count(table)).toBe(0);
        expect(providers.action).not.toHaveBeenCalled();
    });

    it('is idempotent and never overwrites a stored build', async () => {
        const owner = await seed(), providers = provider(), missing = randomUUID(), stuck = randomUUID();
        remote.set(missing, { status: 'success', finishedAt: ago(day) }).set(stuck, { status: 'failed', finishedAt: ago(hour) });
        const stored = await storeBuild(owner.projectId, stuck, 'running');
        const request = { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [missing, stuck], apply: true };
        expect((await recoverHistory(db, providers, request)).items.map(item => item.outcome)).toEqual(['restored', 'exists']);
        const first = await db.query('SELECT id,status,data,observed_at FROM builds ORDER BY remote_id');
        expect((await recoverHistory(db, providers, request)).items.map(item => item.outcome)).toEqual(['exists', 'exists']);
        expect((await db.query('SELECT id,status,data,observed_at FROM builds ORDER BY remote_id')).rows).toEqual(first.rows);
        expect((await db.query<{ data: Build }>('SELECT data FROM builds WHERE remote_id=$1', [stuck])).rows[0]!.data).toEqual(stored);
        expect(await count('events')).toBe(1);
    });

    it('skips running, pre-monitoring, expired, foreign and unreadable workflows', async () => {
        const owner = await seed({ since: 40 * day }), providers = provider();
        const running = randomUUID(), early = randomUUID(), expired = randomUUID(), foreign = randomUUID();
        const missing = randomUUID(), denied = randomUUID(), canceled = randomUUID();
        remote.set(running, { status: 'running' })
            .set(early, { status: 'success', finishedAt: ago(41 * day) })
            .set(expired, { status: 'success', finishedAt: ago(35 * day) })
            .set(foreign, { status: 'success', finishedAt: ago(day), slug: 'gh/fntune/other' })
            .set(denied, { status: 'success', error: 403 })
            .set(canceled, { status: 'canceled', finishedAt: ago(day) });
        const report = await recoverHistory(db, providers, { accountId: owner.accountId, projectId: owner.projectId,
            workflowIds: [running, early, expired, foreign, missing, denied, canceled], apply: true });
        expect(report.items.map(item => [item.workflowId, item.outcome])).toEqual([[running, 'not_terminal'], [early, 'before_monitoring'],
            [expired, 'outside_retention'], [foreign, 'wrong_project'], [missing, 'not_visible'], [denied, 'not_visible'], [canceled, 'restored']]);
        expect((await db.query('SELECT remote_id FROM builds')).rows).toEqual([{ remote_id: canceled }]);
        expect((await db.query<{ needs_reconnect: boolean }>('SELECT needs_reconnect FROM connections')).rows[0]!.needs_reconnect).toBe(false);
    });

    it('reads only with the target account token and never reaches another account', async () => {
        const owner = await seed(), other = await seed(), providers = provider(), workflow = randomUUID(), finishedAt = ago(day);
        remote.set(workflow, { status: 'success', finishedAt });
        // Another account watches the same CircleCI project and already holds this workflow.
        const theirs = await storeBuild(other.projectId, workflow, 'success', 'their-branch');
        await expect(recoverHistory(db, providers, { accountId: other.accountId, projectId: owner.projectId, workflowIds: [workflow], apply: true }))
            .rejects.toMatchObject({ status: 404, code: 'not_found' });
        expect(reads(providers)).toHaveLength(0);

        const report = await recoverHistory(db, providers, { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [workflow], apply: true });
        expect(report.items[0]!.outcome).toBe('restored');
        expect(reads(providers).map(call => call[2].token)).toEqual([owner.token]);
        const rows = await db.query<{ project_id: string; data: Build }>('SELECT project_id,data FROM builds ORDER BY project_id=$1', [owner.projectId]);
        expect(rows.rows.map(row => [row.project_id, row.data.branch])).toEqual([[other.projectId, 'their-branch'], [owner.projectId, 'main']]);
        expect(rows.rows[0]!.data).toEqual(theirs);
        expect((await db.query('SELECT account_id FROM events')).rows).toEqual([{ account_id: owner.accountId }]);
    });

    it('refuses a project that is not a watched CircleCI webhook project with a usable connection', async () => {
        const cases = [
            [await seed({ mode: 'legacy' }), 'not_webhook'],
            [await seed({ watched: false }), 'not_watched'],
            [await seed({ kind: 'vercel' }), 'unsupported_provider'],
        ] as const;
        const paused = await seed();
        await db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [paused.connectionId]);
        const providers = provider(), workflow = randomUUID();
        remote.set(workflow, { status: 'success', finishedAt: ago(day) });
        for (const [owner, code] of [...cases, [paused, 'provider_reconnect'] as const]) {
            await expect(recoverHistory(db, providers, { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [workflow], apply: true }))
                .rejects.toMatchObject({ code });
        }
        expect(reads(providers)).toHaveLength(0);
        expect(await count('builds')).toBe(0);
    });

    it('writes nothing when the credential, watch state or project changes during the reads', async () => {
        const workflow = randomUUID();
        remote.set(workflow, { status: 'success', finishedAt: ago(day) });
        const changes: [string, (owner: Awaited<ReturnType<typeof seed>>) => Promise<unknown>][] = [
            ['connection_changed', owner => db.query('UPDATE connections SET credential=$2 WHERE id=$1',
                [owner.connectionId, sealProviderCredential('rotated-token', owner.accountId, owner.connectionId)])],
            ['provider_reconnect', owner => db.query('UPDATE connections SET needs_reconnect=true WHERE id=$1', [owner.connectionId])],
            ['not_watched', owner => db.query('UPDATE projects SET watched=false WHERE id=$1', [owner.projectId])],
            ['not_webhook', owner => db.query("UPDATE projects SET monitoring_mode='legacy' WHERE id=$1", [owner.projectId])],
            ['project_changed', owner => db.query(`UPDATE projects SET metadata='{"slug":"gh/fntune/renamed"}' WHERE id=$1`, [owner.projectId])],
        ];
        for (const [code, change] of changes) {
            const owner = await seed();
            during = async () => { await change(owner); };
            await expect(recoverHistory(db, provider(), { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [workflow], apply: true }))
                .rejects.toMatchObject({ code });
        }
        for (const table of ['builds', 'events', 'outbox']) expect(await count(table)).toBe(0);
    });

    it('leaves the connection unchanged if CircleCI refuses a dry run', async () => {
        const owner = await seed(), workflow = randomUUID();
        remote.set(workflow, { status: 'success', error: 401 });
        const revoked = provider(async () => { throw new ProviderError(401); });
        await expect(recoverHistory(db, revoked, { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [workflow], apply: false }))
            .rejects.toMatchObject({ status: 401 });
        expect((await db.query('SELECT needs_reconnect FROM connections WHERE id=$1', [owner.connectionId])).rows).toEqual([{ needs_reconnect: false }]);
    });

    it('stops without writing when a read fails, and pauses a token CircleCI confirms revoked', async () => {
        const owner = await seed(), readable = randomUUID(), unavailable = randomUUID();
        remote.set(readable, { status: 'success', finishedAt: ago(day) }).set(unavailable, { status: 'success', error: 503 });
        await expect(recoverHistory(db, provider(), { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [readable, unavailable], apply: true }))
            .rejects.toMatchObject({ status: 503 });
        expect(await count('builds')).toBe(0);

        remote.set(unavailable, { status: 'success', error: 401 });
        const revoked = provider(async () => { throw new ProviderError(401); });
        await expect(recoverHistory(db, revoked, { accountId: owner.accountId, projectId: owner.projectId, workflowIds: [unavailable, readable], apply: true }))
            .rejects.toMatchObject({ status: 401 });
        expect(reads(revoked)).toHaveLength(1);
        expect((await db.query<{ needs_reconnect: boolean }>('SELECT needs_reconnect FROM connections WHERE id=$1', [owner.connectionId])).rows[0]!.needs_reconnect).toBe(true);
        expect(await count('builds')).toBe(0);
    });

    it('takes explicit, bounded operator input and defaults to a dry run', () => {
        const account = randomUUID(), project = randomUUID(), first = randomUUID(), second = randomUUID();
        expect(recoveryArguments(['--account', account, '--project', project, '--workflow', first.toUpperCase()]))
            .toEqual({ accountId: account, projectId: project, workflowIds: [first], apply: false });
        expect(recoveryArguments(['--account', account, '--project', project, '--workflow', `${first},${second}`, '--apply']).workflowIds).toEqual([first, second]);
        expect(recoveryArguments(['--account', account, '--project', project, '--workflow', first, '--workflow', second, '--apply']))
            .toMatchObject({ workflowIds: [first, second], apply: true });
        const many = Array.from({ length: maxWorkflows + 1 }, () => randomUUID()).join(',');
        for (const argv of [
            ['--project', project, '--workflow', first],
            ['--account', account, '--workflow', first],
            ['--account', account, '--project', project],
            ['--account', account, '--project', project, '--workflow', many],
            ['--account', account, '--project', project, '--workflow', `${first},${first}`],
            ['--account', account, '--project', project, '--workflow', 'not-a-uuid'],
            ['--account', account, '--project', project, '--workflow', first, '--all'],
        ]) expect(() => recoveryArguments(argv)).toThrow();
    });
});
