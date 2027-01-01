import { Hono, type Context, type MiddlewareHandler } from 'hono';
import { bodyLimit } from 'hono/body-limit';
import { z } from 'zod';
import type { Database } from './storage.js';
import { one } from './storage.js';
import { authenticate, deleteAccount, exchangeAppleCode, login, refresh, verifyApple } from './auth.js';
import { hash } from './crypto.js';
import { HTTPProviders } from './providers.js';
import type { ProviderClient } from './providers/contracts.js';
import { Connections } from './connections.js';
import { Actions } from './actions.js';
import { repositories } from './repositories.js';
import { workspace, workspaceChanged } from './workspace.js';
import { checkFromDevice } from './monitor.js';
import { publishPushIds, Webhooks } from './webhooks.js';
import type { Enqueue } from './jobs.js';
import { activityPage } from './activity.js';
import { resolveAppVersions, type AppStoreConnectConfig, type FetchAppVersions } from './app-versions.js';
import { Registrations } from './registrations.js';
import { VercelAuthorization } from './vercel-authorization.js';
import { clientAddress, consumeRateLimit, forgetAccountRateLimits, type RateLimitName } from './rate-limits.js';
import { ApiError, ProviderError } from './types.js';
import { productionBranchProblem } from './production-branches.js';

type Env = { Variables: { accountId: string } };
const UUID = z.string().uuid();
const providerSchema = z.enum(['circleci', 'vercel']);
const alertKeys = ['success', 'failure', 'approval', 'started'] as const;
// Older apps replace the four alert switches; newer ones may send productionBranches alone.
// A field left out keeps its stored value, so neither kind of client erases the other's setting.
const preferencesSchema = z.object({
    success: z.boolean().optional(), failure: z.boolean().optional(),
    approval: z.boolean().optional(), started: z.boolean().optional(),
    productionBranches: z.array(z.string().trim()).optional(),
}).strict().refine(value => {
    const alerts = alertKeys.filter(key => value[key] !== undefined).length;
    return (alerts === 0 || alerts === alertKeys.length) && (alerts > 0 || value.productionBranches !== undefined);
});
// The stored alert switches with the production branch patterns, as GET and PUT return them.
const preferencesView = `preferences || jsonb_build_object('productionBranches',to_jsonb(production_branches))`;
const registrationSchema = z.object({ token: z.string().regex(/^[0-9a-f]{32,512}$/i), environment: z.enum(['sandbox', 'production']) });
async function json<T>(c: Context, schema: z.ZodType<T>): Promise<T> {
    try { return schema.parse(await c.req.json()); }
    catch { throw new ApiError(400, 'invalid_request', 'The request is incomplete or invalid.'); }
}
export interface AppDependencies {
    db: Database; providers?: ProviderClient;
    enqueue?: Enqueue;
    verifyIdentity?: typeof verifyApple; exchangeCode?: typeof exchangeAppleCode;
    revokeApple?: (token: string) => Promise<void>;
    oauthExchange?: (code: string) => Promise<{ access_token: string; team_id?: string }>;
    ascConfig?: AppStoreConnectConfig | null;
    fetchAppVersions?: FetchAppVersions;
    now?: () => number;
}
export function createApp(deps: AppDependencies) {
    const { db } = deps;
    const providers = deps.providers ?? new HTTPProviders();
    const connections = new Connections(db, providers);
    const actions = new Actions(db, connections, providers);
    const registrations = new Registrations(db, connections);
    const webhooks = new Webhooks(db, providers, deps.enqueue);
    const vercelAuthorization = new VercelAuthorization(db, connections, deps.oauthExchange);
    const requireSession: MiddlewareHandler<Env> = async (c, next) => {
        const bearer = c.req.header('Authorization');
        if (!bearer?.startsWith('Bearer ')) throw new ApiError(401, 'unauthenticated', 'Please sign in.');
        c.set('accountId', await authenticate(db, bearer.slice(7)));
        await next();
    };
    const requireWidget: MiddlewareHandler<Env> = async (c, next) => {
        const token = c.req.header('Authorization')?.replace(/^Bearer /, '') ?? '';
        c.set('accountId', await registrations.widgetAccount(token));
        await next();
    };
    const now = deps.now ?? Date.now;
    // Public credential exchanges count per client address; account writes count after authentication, per account.
    const limitByAddress = (name: RateLimitName): MiddlewareHandler<Env> => async (c, next) => {
        await consumeRateLimit(db, name, clientAddress(c), now());
        await next();
    };
    const limitByAccount = (name: RateLimitName): MiddlewareHandler<Env> => async (c, next) => {
        await consumeRateLimit(db, name, c.get('accountId'), now());
        await next();
    };
    const signInLimit = limitByAddress('signIn'), sessionLimit = limitByAddress('session');
    const writeLimit = limitByAccount('write'), deletionLimit = limitByAccount('accountDeletion');
    const app = new Hono<Env>();
    app.use('*', bodyLimit({ maxSize: 32768, onError: c => c.json({ error: { code: 'body_too_large', message: 'Request is too large.' } }, 413) }));
    app.use('*', async (c, next) => { c.header('Cache-Control', 'no-store'); await next(); });
    app.onError((error, c) => {
        if (error instanceof ApiError && error.retryAfter !== undefined) c.header('Retry-After', String(error.retryAfter));
        if (error instanceof ApiError) return c.json({ error: { code: error.code, message: error.message } }, error.status as 400);
        if (error instanceof z.ZodError) return c.json({ error: { code: 'invalid_request', message: 'Invalid identifier or request.' } }, 400);
        if (error instanceof ProviderError && error.status === 403 && !error.requiresReconnect) {
            return c.json({ error: { code: 'provider_permission', message: 'The connected provider account does not have permission for this request.' } }, 403);
        }
        if (error instanceof ProviderError && error.status === 429) c.header('Retry-After', String(error.retryAfter));
        if (error instanceof ProviderError) return c.json({ error: { code: error.requiresReconnect ? 'provider_reconnect' : 'provider_unavailable', message: error.requiresReconnect ? 'Reconnect your provider account.' : 'The provider is temporarily unavailable.' } }, error.status === 429 ? 429 : 502);
        // Provider payloads, credentials, headers, and SQL parameters must stay out of logs.
        console.error('request_failed', { path: c.req.path, kind: error.name });
        return c.json({ error: { code: 'internal_error', message: 'The request could not be completed. Try again.' } }, 500);
    });
    app.notFound(c => c.json({ error: { code: 'not_found', message: 'Endpoint not found.' } }, 404));
    app.get('/health', c => c.json({ status: 'ok' }));
    // Public, so a signed-out app can still learn about an update. Synced from App Store Connect when configured.
    app.get('/v1/app-versions', async c => {
        c.header('Cache-Control', 'public, max-age=300, s-maxage=300');
        return c.json(await resolveAppVersions(db, { now, config: deps.ascConfig, fetcher: deps.fetchAppVersions }));
    });
    app.post('/v1/auth/apple', signInLimit, async c => {
        const input = await json(c, z.object({ identityToken: z.string().min(1).max(16000), nonce: z.string().min(16).max(256), authorizationCode: z.string().max(4000).optional() }));
        let identity: Awaited<ReturnType<typeof verifyApple>>;
        try { identity = await (deps.verifyIdentity ?? verifyApple)(input.identityToken, input.nonce); }
        catch { throw new ApiError(401, 'invalid_identity', 'Please sign in with Apple again.'); }
        const appleRefresh = input.authorizationCode ? await (deps.exchangeCode ?? exchangeAppleCode)(input.authorizationCode, identity.subject, input.nonce) : undefined;
        return c.json(await login(db, input.identityToken, identity, appleRefresh));
    });
    app.post('/v1/auth/refresh', sessionLimit, async c => {
        const input = await json(c, z.object({ refreshToken: z.string().min(32).max(256) }));
        return c.json(await refresh(db, input.refreshToken));
    });
    app.post('/v1/auth/logout', sessionLimit, async c => {
        const input = await json(c, z.object({ refreshToken: z.string().min(32).max(256) }));
        await db.query('UPDATE sessions SET revoked_at=now() WHERE refresh_hash=$1', [hash(input.refreshToken)]);
        return c.body(null, 204);
    });
    app.get('/v1/connections/vercel/oauth/callback', sessionLimit, async c => {
        const state = z.string().min(32).max(256).parse(c.req.query('state'));
        return c.redirect(await vercelAuthorization.complete(state, c.req.query('code'), Boolean(c.req.query('error'))));
    });
    app.get('/v1/widgets/summary', requireWidget, async c => c.json(await repositories(db, c.get('accountId'))));
    app.post('/v1/widgets/token', requireSession, writeLimit, async c => {
        const input = await json(c, z.object({ deviceId: z.string().min(1).max(128) }));
        return c.json(await registrations.issueWidgetToken(c.get('accountId'), input.deviceId));
    });
    app.delete('/v1/account', requireSession, deletionLimit, async c => {
        await deleteAccount(db, c.get('accountId'), deps.revokeApple, () => webhooks.releaseConnections(c.get('accountId')));
        await forgetAccountRateLimits(db, c.get('accountId'));
        return c.body(null, 204);
    });
    app.get('/v1/connections', requireSession, async c => c.json({ items: await connections.list(c.get('accountId')) }));
    app.post('/v1/connections', requireSession, writeLimit, async c => {
        const input = await json(c, z.object({ provider: providerSchema, token: z.string().min(1).max(4096) }));
        return c.json(await connections.add(c.get('accountId'), input.provider, input.token.trim()), 201);
    });
    app.put('/v1/connections/:id', requireSession, writeLimit, async c => {
        await connections.owned(c.get('accountId'), c.req.param('id'));
        const input = await json(c, z.object({ token: z.string().trim().min(1).max(4096) }).strict());
        return c.json(await connections.replace(c.get('accountId'), c.req.param('id'), input.token));
    });
    app.delete('/v1/connections/:id', requireSession, writeLimit, async c => {
        const connection = await connections.owned(c.get('accountId'), c.req.param('id'));
        await webhooks.releaseConnections(c.get('accountId'), connection.id);
        await connections.remove(c.get('accountId'), connection.id);
        return c.body(null, 204);
    });
    app.post('/v1/connections/vercel/oauth', requireSession, writeLimit, async c => c.json(await vercelAuthorization.begin(c.get('accountId'))));
    app.get('/v1/projects', requireSession, async c => c.json(await connections.discoverProjects(c.get('accountId'), c.req.query('connectionId') ?? '')));
    app.post('/v1/connections/:id/projects/refresh', requireSession, writeLimit, async c =>
        c.json(await connections.discoverProjects(c.get('accountId'), c.req.param('id'))));
    app.get('/v1/workspace', requireSession, async c => {
        const response = await workspace(db, c.get('accountId'), c.req.header('If-None-Match'));
        c.header('ETag', response.etag);
        return response.data ? c.json(response.data) : c.body(null, 304);
    });
    app.get('/v1/projects/:id/monitoring', requireSession, async c =>
        c.json(await webhooks.get(c.get('accountId'), UUID.parse(c.req.param('id')))));
    app.put('/v1/projects/:id/monitoring', requireSession, writeLimit, async c => {
        const { mode } = await json(c, z.object({ mode: z.enum(['legacy', 'webhook', 'manual']) }).strict());
        return c.json(await webhooks.setMode(c.get('accountId'), UUID.parse(c.req.param('id')), mode));
    });
    app.post('/v1/monitoring/webhooks', requireSession, writeLimit, async c => c.json(await webhooks.switchAll(c.get('accountId'))));
    app.post('/v1/monitoring/check', requireSession, writeLimit, async c => {
        const { workspaceETag } = await json(c, z.object({ workspaceETag: z.string().max(256).optional() }).strict());
        const accountId = c.get('accountId');
        // The native clients time out at 30 seconds. Leave time to commit and publish any changes.
        const reader = deps.providers ?? new HTTPProviders(fetch, Date.now() + 20_000);
        const ids = await checkFromDevice(db, reader, accountId);
        if (deps.enqueue) await publishPushIds(ids, deps.enqueue);
        return c.json({ changed: await workspaceChanged(db, accountId, workspaceETag) });
    });
    app.post('/v1/projects/:id/hooks', requireSession, writeLimit, async c => {
        const { kind, secret } = await json(c, z.object({
            kind: z.enum(['provider', 'circleci-signal']),
            secret: z.string().trim().min(1).max(512).optional(),
        }).strict());
        return c.json(await webhooks.configure(c.get('accountId'), UUID.parse(c.req.param('id')), kind, secret));
    });
    app.post('/v1/webhooks/:id', async c => {
        await webhooks.receive(UUID.parse(c.req.param('id')), c.req.raw);
        return c.body(null, 202);
    });
    app.post('/v1/projects/:id/refresh', requireSession, writeLimit, async c => {
        await webhooks.refresh(c.get('accountId'), UUID.parse(c.req.param('id')));
        return c.body(null, 204);
    });
    app.put('/v1/projects/order', requireSession, writeLimit, async c => {
        const { projectIds } = await json(c, z.object({ projectIds: z.array(UUID).min(1).max(100) }).strict());
        return c.json(await connections.reorderProjects(c.get('accountId'), projectIds));
    });
    app.put('/v1/projects/:id/watch', requireSession, writeLimit, async c => {
        const input = await json(c, z.object({
            isWatched: z.boolean().optional(),
            followMode: z.enum(['all', 'mine']).optional(),
        }).refine(value => value.isWatched !== undefined || value.followMode !== undefined));
        const project = await connections.setWatched(c.get('accountId'), c.req.param('id'), input.isWatched, input.followMode);
        if (input.isWatched === false) await webhooks.releaseProject(c.get('accountId'), project.id);
        if (input.isWatched === true) await webhooks.rewatched(c.get('accountId'), project.id);
        return c.json(project);
    });
    app.get('/v1/repositories', requireSession, async c => c.json(await repositories(db, c.get('accountId'))));
    const scheduleActionPoll = async (projectId: string | undefined, actionId: string) => {
        if (!projectId || !deps.enqueue) return;
        await deps.enqueue('poll', projectId, `action-poll:${actionId}:5s`, 5);
        await deps.enqueue('poll', projectId, `action-poll:${actionId}:20s`, 20);
    };
    app.get('/v1/builds/:id', requireSession, async c => {
        const owned = await connections.ownedBuild(c.get('accountId'), c.req.param('id'));
        const [rawDetail, autoApproveArmed] = await Promise.all([
            connections.detail(owned),
            actions.isAutoApproveArmed(c.get('accountId'), owned.build.id),
        ]);
        const sync = c.req.query('sync') === '1';
        let reconciled = rawDetail;
        if (sync) {
            const synced = await actions.syncBuildDetail(c.get('accountId'), owned, rawDetail);
            reconciled = synced.detail;
            if (synced.pushIds.length && deps.enqueue) await publishPushIds(synced.pushIds, deps.enqueue);
        } else {
            reconciled = await actions.reconcileDetail(c.get('accountId'), owned, rawDetail);
        }
        const { remoteId: _remoteId, ...detail } = reconciled;
        return c.json({ ...detail, id: owned.build.id, autoApproveArmed, updatedAt: new Date().toISOString() });
    });
    app.post('/v1/builds/:id/auto-approve', requireSession, writeLimit, async c => {
        const result = await actions.armAutoApprove(c.get('accountId'), c.req.param('id'));
        if (result.pushIds.length && deps.enqueue) await publishPushIds(result.pushIds, deps.enqueue);
        return c.json({ buildId: result.buildId, armed: result.armed });
    });
    app.delete('/v1/builds/:id/auto-approve', requireSession, writeLimit, async c => {
        await actions.disarmAutoApprove(c.get('accountId'), c.req.param('id'));
        return c.body(null, 204);
    });
    app.post('/v1/builds/:id/actions', requireSession, writeLimit, async c => {
        const input = await json(c, z.object({ action: z.enum(['approve', 'retry', 'cancel']), approvalRequestId: z.string().uuid().optional() }));
        const action = await actions.workflow(c.get('accountId'), c.req.param('id'), input, c.req.header('Idempotency-Key') ?? '');
        if (action.pushIds.length && deps.enqueue) await publishPushIds(action.pushIds, deps.enqueue);
        await scheduleActionPoll(action.pollProjectId, action.result.id);
        return c.json(action.result, action.accepted ? 202 : 200);
    });
    app.post('/v1/projects/:id/deploy', requireSession, writeLimit, async c => {
        const input = await json(c, z.object({ branch: z.string().trim().min(1).max(250), environment: z.string().trim().max(100).optional() }));
        const action = await actions.pipeline(c.get('accountId'), c.req.param('id'), input, c.req.header('Idempotency-Key') ?? '');
        if (action.pushIds.length && deps.enqueue) await publishPushIds(action.pushIds, deps.enqueue);
        await scheduleActionPoll(action.pollProjectId, action.result.id);
        return c.json(action.result, action.accepted ? 202 : 200);
    });
    app.get('/v1/actions/:id', requireSession, async c => c.json(await actions.get(c.get('accountId'), c.req.param('id'))));
    app.get('/v1/actions/:id/live', requireSession, async c => {
        const { live, pushIds } = await actions.live(c.get('accountId'), c.req.param('id'));
        if (pushIds.length && deps.enqueue) await publishPushIds(pushIds, deps.enqueue);
        return c.json(live);
    });
    app.get('/v1/activity', requireSession, async c => c.json(await activityPage(db, c.get('accountId'), c.req.query('cursor'))));
    app.get('/v1/preferences', requireSession, async c => c.json((await one<{ preferences: unknown }>(db,
        `SELECT ${preferencesView} AS preferences FROM accounts WHERE id=$1`, [c.get('accountId')]))!.preferences));
    app.put('/v1/preferences', requireSession, writeLimit, async c => {
        const { productionBranches, ...input } = await json(c, preferencesSchema);
        const problem = productionBranches && productionBranchProblem(productionBranches);
        if (problem) throw new ApiError(400, 'invalid_production_branches', problem);
        const alerts = input.success === undefined ? null
            : JSON.stringify({ success: input.success, failure: input.failure, approval: input.approval, started: input.started });
        const saved = await one<{ preferences: unknown }>(db, `UPDATE accounts
            SET preferences=COALESCE($2::jsonb,preferences),production_branches=COALESCE($3::text[],production_branches)
            WHERE id=$1 RETURNING ${preferencesView} AS preferences`, [c.get('accountId'), alerts, productionBranches ?? null]);
        return c.json(saved!.preferences);
    });
    app.put('/v1/devices', requireSession, writeLimit, async c => {
        const input = await json(c, registrationSchema.extend({
            deviceId: z.string().min(1).max(128),
            platform: z.enum(['ios', 'macos']).optional(),
        }));
        await registrations.device(c.get('accountId'), input.deviceId, input);
        return c.body(null, 204);
    });
    app.delete('/v1/devices/:id', requireSession, writeLimit, async c => { await registrations.removeDevice(c.get('accountId'), c.req.param('id')); return c.body(null, 204); });
    app.put('/v1/live-activities/:id', requireSession, writeLimit, async c => {
        const input = await json(c, registrationSchema.extend({ buildId: UUID }));
        const activityId = z.string().min(1).max(64).parse(c.req.param('id'));
        await registrations.activity(c.get('accountId'), activityId, input.buildId, input);
        return c.body(null, 204);
    });
    app.delete('/v1/live-activities/:id', requireSession, writeLimit, async c => { await registrations.removeActivity(c.get('accountId'), c.req.param('id')); return c.body(null, 204); });
    return app;
}
