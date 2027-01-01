import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { executeArmedAutoApprovals } from './actions.js';
import { Connections, providerAccess, providerProject } from './connections.js';
import { decrypt, encrypt, opaqueToken, safeEqual } from './crypto.js';
import type { Enqueue } from './jobs.js';
import { required } from './environment.js';
import { pollProject, type MonitoringMode } from './monitor.js';
import { fallbackMonitoring, pollingPolicy } from './polling.js';
import { applyObservations } from './observations.js';
import type { ProviderClient } from './providers/contracts.js';
import type { Database, Query } from './storage.js';
import { one } from './storage.js';
import { ApiError, ProviderError, providerName, type Build, type Connection, type Project, type Provider, type ProviderBuild } from './types.js';
import { bindBuild, hookProjectMatches, isCirclePing, parseHookEvent, validSignature, webhookSourceKey, type HookEvent, type HookKind } from './webhook-payload.js';

const uuid = z.string().uuid();
const sourceContext = (id: string) => `webhook-source:${id}`;
type Watched = Project & { monitoring_mode: MonitoringMode; monitoring_since: Date };
type Source = {
    id: string; provider: Provider; remote_key: string; kind: HookKind; secret: string | null; secret_context: string;
    generation: number; remote_webhook_id: string | null; registered_by: string | null; registration_error: string | null;
    verified_at: Date | null; last_delivery_at: Date | null;
};
type Subscribed = Source & { switch_on_verify: boolean; subscribers: number };
type HookOwner = Watched & Pick<Connection, 'account_id' | 'credential' | 'provider' | 'scope_id' | 'label' | 'needs_reconnect'>;
// A subscription a project just left; its source is released once nobody subscribes.
type Left = { source_id: string; project_id: string };
type Delivery = { id: string; event_id: string; project_id: string; next_attempt_at: Date; processed_at: Date | null; outbox_ids: string[] };
type Receipt = Delivery & { data: HookEvent; received_at: Date; source_id: string; provider: Provider; kind: HookKind };
const ownerSQL = `SELECT p.*,c.account_id,c.credential,c.provider,c.scope_id,c.label,c.needs_reconnect
    FROM projects p JOIN connections c ON c.id=p.connection_id`;
const subscribedSQL = `SELECT s.*,w.switch_on_verify,
    (SELECT count(*)::integer FROM webhook_subscriptions o WHERE o.source_id=s.id) AS subscribers
    FROM webhook_subscriptions w JOIN webhook_sources s ON s.id=w.source_id`;
const connectionOf = (owner: HookOwner): Connection => ({ id: owner.connection_id, account_id: owner.account_id, provider: owner.provider,
    label: owner.label, credential: owner.credential, scope_id: owner.scope_id, needs_reconnect: owner.needs_reconnect });

// shared says only that another project subscribes, never whose.
function hookJSON(hook: Subscribed) {
    return { id: hook.id, kind: hook.kind, configured: hook.secret !== null, verified: hook.verified_at !== null,
        lastDeliveryAt: hook.last_delivery_at ? new Date(hook.last_delivery_at).toISOString() : null,
        automatic: hook.remote_webhook_id !== null, pending: hook.switch_on_verify, shared: hook.subscribers > 1,
        setupError: hook.registration_error };
}

// The apps show this message beside the manual setup steps.
export function setupRequired(message: string) { return new ApiError(409, 'webhook_setup_required', message); }

async function ownedProject(db: Query, accountId: string, projectId: string, lock = false) {
    const project = await one<HookOwner>(db, `${ownerSQL} WHERE p.id=$1 AND c.account_id=$2${lock ? ' FOR UPDATE OF p' : ''}`,
        [uuid.parse(projectId), accountId]);
    if (!project) throw new ApiError(404, 'not_found', 'Project not found.');
    return project;
}

async function statusFor(db: Query, project: Watched) {
    const hooks = await db.query<Subscribed>(`${subscribedSQL} WHERE w.project_id=$1 ORDER BY s.kind`, [project.id]);
    const provider = hooks.rows.find(hook => hook.kind === 'provider');
    return { mode: project.monitoring_mode, pending: provider?.switch_on_verify ?? false, hooks: hooks.rows.map(hookJSON) };
}

// Find or create the shared source and lock it. Locks go source first, then project, everywhere.
async function lockSource(tx: Query, provider: Provider, key: string, kind: HookKind): Promise<Source | undefined>;
async function lockSource(tx: Query, provider: Provider, key: string, kind: HookKind, create: true): Promise<Source & { created: boolean }>;
async function lockSource(tx: Query, provider: Provider, key: string, kind: HookKind, create = false) {
    const find = () => one<Source>(tx, 'SELECT * FROM webhook_sources WHERE provider=$1 AND remote_key=$2 AND kind=$3 FOR UPDATE', [provider, key, kind]);
    const found = await find();
    if (found || !create) return found && { ...found, created: false };
    const id = randomUUID();
    await tx.query(`INSERT INTO webhook_sources(id,provider,remote_key,kind,secret_context) VALUES($1,$2,$3,$4,$5)
        ON CONFLICT DO NOTHING`, [id, provider, key, kind, sourceContext(id)]);
    const source = (await find())!;
    return { ...source, created: source.id === id };
}

// A project holds one subscription per kind. Returns the source it left, if its key changed.
// Asking to switch on verification sets the flag; the manual path never clears a pending switch.
async function subscribe(tx: Query, projectId: string, source: Source, switchOnVerify: boolean) {
    const left = await tx.query<Left>('DELETE FROM webhook_subscriptions WHERE project_id=$1 AND kind=$2 AND source_id<>$3 RETURNING source_id,project_id',
        [projectId, source.kind, source.id]);
    await tx.query(`INSERT INTO webhook_subscriptions(project_id,source_id,kind,switch_on_verify) VALUES($1,$2,$3,$4)
        ON CONFLICT(project_id,source_id) DO UPDATE SET switch_on_verify=webhook_subscriptions.switch_on_verify OR EXCLUDED.switch_on_verify`,
        [projectId, source.id, source.kind, switchOnVerify]);
    return left.rows;
}

async function switchToWebhooks(tx: Query, projectIds: string[], activeSince?: Date) {
    await tx.query(`UPDATE projects SET monitoring_mode='webhook',monitoring_since=COALESCE($2,now()),baseline_at=COALESCE(baseline_at,$2,now()),
        next_poll_at=now(),lease_id=NULL,lease_until=NULL WHERE id=ANY($1::uuid[]) AND monitoring_mode<>'webhook'`, [projectIds, activeSince ?? null]);
}

async function joinVerifiedSource(tx: Query, project: Watched, source: Source) {
    // A teammate's token may have verified this source. Keep the fallback until this account can read a delivery.
    const pending = pollingPolicy().device && project.monitoring_mode !== 'webhook';
    const left = await subscribe(tx, project.id, source, pending);
    if (!pending) await switchToWebhooks(tx, [project.id]);
    return { left, status: await statusFor(tx, pending ? project : { ...project, monitoring_mode: 'webhook' }) };
}

// Top-level keys and the type field of a JSON body, for diagnostics.
function bodyShape(raw: Uint8Array) {
    try {
        const value = JSON.parse(Buffer.from(raw).toString('utf8'));
        return value && typeof value === 'object' ? { keys: Object.keys(value).sort().join(','), type: typeof value.type === 'string' ? value.type : null } : typeof value;
    } catch { return 'not-json'; }
}

async function readBody(request: Request): Promise<Uint8Array> {
    const max = 32768;
    const reader = request.body?.getReader();
    if (!reader) return new Uint8Array();
    const chunks: Uint8Array[] = [];
    let size = 0;
    for (;;) {
        const part = await reader.read();
        if (part.done) return Buffer.concat(chunks, size);
        size += part.value.byteLength;
        if (size > max) {
            await reader.cancel();
            throw new ApiError(413, 'body_too_large', 'The webhook body is too large.');
        }
        chunks.push(part.value);
    }
}

export class Webhooks {
    constructor(private db: Database, private providers: ProviderClient, private enqueue?: Enqueue) {}

    async get(accountId: string, projectId: string) { return statusFor(this.db, await ownedProject(this.db, accountId, projectId)); }

    // The manual path: subscribe to the shared source and hand out a signing secret only when this call made one.
    async configure(accountId: string, projectId: string, kind: HookKind, secret?: string) {
        const found = await ownedProject(this.db, accountId, projectId);
        if (kind === 'circleci-signal' && found.provider !== 'circleci') {
            throw new ApiError(422, 'unsupported_signal', 'Pipeline signals are available for CircleCI.');
        }
        if (secret !== undefined && (found.provider !== 'vercel' || secret.length < 16 || secret.length > 512)) {
            throw new ApiError(422, 'invalid_hook_secret', 'Enter the signing secret issued by Vercel.');
        }
        const result = await this.db.transaction(async tx => {
            const source = await lockSource(tx, found.provider, webhookSourceKey(found.provider, found), kind, true);
            const project = await ownedProject(tx, accountId, projectId, true);
            const left = await subscribe(tx, project.id, source, false);
            // Rotating a source that works, or one runsnext registered, would break every other subscriber.
            const rotatable = source.verified_at === null && source.remote_webhook_id === null;
            const supplied = project.provider === 'circleci' ? opaqueToken() : secret;
            const unchanged = source.secret && supplied && safeEqual(decrypt(source.secret, source.secret_context), supplied);
            if (!supplied || !rotatable || unchanged) {
                const hook = (await one<Subscribed>(tx, `${subscribedSQL} WHERE w.project_id=$1 AND s.id=$2`, [project.id, source.id]))!;
                return { left, hook: { ...hookJSON(hook), secret: null, ...(source.created ? {} : { shared: true }) } };
            }
            await tx.query(`UPDATE webhook_sources SET secret=$2,secret_context=$3,
                generation=CASE WHEN secret IS NULL THEN generation ELSE generation+1 END,
                verified_at=NULL,last_delivery_at=NULL WHERE id=$1`, [source.id, encrypt(supplied, sourceContext(source.id)), sourceContext(source.id)]);
            const hook = (await one<Subscribed>(tx, `${subscribedSQL} WHERE w.project_id=$1 AND s.id=$2`, [project.id, source.id]))!;
            return { left, hook: { ...hookJSON(hook), secret: project.provider === 'circleci' ? supplied : null } };
        });
        await this.release(result.left);
        return result.hook;
    }

    async setMode(accountId: string, projectId: string, mode: MonitoringMode) {
        if (mode === 'legacy' && fallbackMonitoring() === 'manual') {
            throw new ApiError(409, 'legacy_monitoring_disabled', 'This workspace uses webhooks or manual refresh.');
        }
        const found = await ownedProject(this.db, accountId, projectId);
        if (mode === 'webhook') return this.useWebhooks(accountId, found);
        const result = await this.db.transaction(async tx => {
            const project = await ownedProject(tx, accountId, projectId, true);
            if (project.monitoring_mode !== mode) {
                await tx.query(`UPDATE projects SET monitoring_mode=$2,monitoring_since=now(),
                    next_poll_at=now(),lease_id=NULL,lease_until=NULL WHERE id=$1`, [projectId, mode]);
            }
            const left = await tx.query<Left>('DELETE FROM webhook_subscriptions WHERE project_id=$1 RETURNING source_id,project_id', [project.id]);
            return { left: left.rows, status: await statusFor(tx, { ...project, monitoring_mode: mode }) };
        });
        await this.release(result.left);
        return result.status;
    }

    // Webhooks for one project. A verified source (perhaps a teammate's) switches at once. Otherwise the source is
    // registered with the provider using this account's token, unless runsnext already registered it, and the project
    // subscribes with a pending switch: polling carries on until the first verified delivery. A refused registration is
    // recorded and answered with the manual setup. A hand-made CircleCI source that never received a delivery is taken over.
    private async useWebhooks(accountId: string, found: HookOwner) {
        if (found.needs_reconnect) throw new ApiError(409, 'provider_reconnect', 'Reconnect the provider account before switching to webhooks.');
        const key = webhookSourceKey(found.provider, found);
        const automatic = Boolean(this.providers.registerWebhook && process.env.PUBLIC_BASE_URL);
        // First commit the source and, for CircleCI, the signing secret: CircleCI pings the URL while it creates the
        // webhook, and that ping must find a committed source to answer.
        const prepared = await this.db.transaction(async tx => {
            const source = await lockSource(tx, found.provider, key, 'provider', true);
            const project = await ownedProject(tx, accountId, found.id, true);
            if (source.verified_at) return joinVerifiedSource(tx, project, source);
            // A CircleCI secret someone set up by hand that never received a delivery is taken over and registered
            // with the same secret, so a hook that was pasted after all keeps working.
            const takeover = automatic && source.provider === 'circleci' && source.secret !== null
                && source.remote_webhook_id === null && source.last_delivery_at === null;
            if (source.secret !== null && !takeover) {
                const left = await subscribe(tx, project.id, source, project.monitoring_mode !== 'webhook');
                return { left, status: await statusFor(tx, project) };
            }
            const wroteSecret = source.provider === 'circleci' && source.secret === null;
            if (wroteSecret) {
                await tx.query('UPDATE webhook_sources SET secret=$2,secret_context=$3 WHERE id=$1',
                    [source.id, encrypt(opaqueToken(), sourceContext(source.id)), sourceContext(source.id)]);
            }
            return { register: source.id, created: source.created, wroteSecret, takeover, rotating: source.remote_webhook_id !== null };
        });
        if ('status' in prepared) {
            await this.release(prepared.left);
            return prepared.status;
        }
        const plan = prepared;
        let result;
        try {
            result = await this.db.transaction(async tx => {
                // The row lock keeps a second account from registering too; the ping's plain read is not blocked by it.
                const source = await one<Source>(tx, 'SELECT * FROM webhook_sources WHERE id=$1 FOR UPDATE', [plan.register]);
                if (!source) throw new ApiError(409, 'webhook_busy', 'Another switch to webhooks was undone. Try again.');
                const project = await ownedProject(tx, accountId, found.id, true);
                const waiting = project.monitoring_mode !== 'webhook';
                if (source.verified_at) return joinVerifiedSource(tx, project, source);
                // Another account may have registered it while this one waited for the lock.
                const needed = plan.wroteSecret ? plan.rotating || source.remote_webhook_id === null
                    : plan.takeover ? source.remote_webhook_id === null && source.last_delivery_at === null
                    : source.secret === null;
                if (needed) {
                    const refused = await this.register(tx, source, project);
                    if (refused) {
                        if (plan.takeover) {
                            // The hand-made setup stands: wait for its first delivery as before.
                            const left = await subscribe(tx, project.id, source, waiting);
                            return { left, status: await statusFor(tx, project) };
                        }
                        await tx.query(`UPDATE webhook_sources SET registration_error=$2,
                            secret=CASE WHEN $3 THEN NULL ELSE secret END WHERE id=$1`, [source.id, refused.reason, plan.wroteSecret]);
                        const left = await subscribe(tx, project.id, source, false);
                        return { left, refused: refused.message };
                    }
                }
                const left = await subscribe(tx, project.id, source, waiting);
                return { left, status: await statusFor(tx, project) };
            });
        } catch (error) {
            await this.undoPrepared(plan);
            throw error;
        }
        await this.release(result.left);
        if ('refused' in result) throw setupRequired(result.refused!);
        return result.status;
    }

    // A failed registration leaves the source as it found it: a source it created goes, a secret it wrote is cleared.
    private async undoPrepared(prepared: { register: string; created: boolean; wroteSecret: boolean }) {
        if (!prepared.created && !prepared.wroteSecret) return;
        await this.db.transaction(async tx => {
            const source = await one<Source>(tx, 'SELECT * FROM webhook_sources WHERE id=$1 FOR UPDATE', [prepared.register]);
            if (!source || source.remote_webhook_id !== null || source.verified_at) return;
            const subscribed = await one(tx, 'SELECT 1 FROM webhook_subscriptions WHERE source_id=$1 LIMIT 1', [source.id]);
            if (prepared.created && !subscribed) await tx.query('DELETE FROM webhook_sources WHERE id=$1', [source.id]);
            else if (prepared.wroteSecret) await tx.query('UPDATE webhook_sources SET secret=NULL WHERE id=$1', [source.id]);
        });
    }

    // Registers the source's webhook, or replaces the secret of one registered earlier whose secret was cleared:
    // CircleCI takes a new secret in place; a Vercel webhook is removed and created again, since Vercel issues the secret.
    // Runs inside the caller's transaction, holding the source lock, so two accounts never both register it.
    private async register(tx: Query, source: Source, project: HookOwner): Promise<{ reason: string; message: string } | undefined> {
        const name = providerName(source.provider);
        const manual = { reason: `runsnext cannot add ${name} webhooks automatically.`,
            message: `runsnext cannot add a ${name} webhook to this project automatically. Set it up by hand instead.` };
        const { registerWebhook } = this.providers;
        if (!registerWebhook || !process.env.PUBLIC_BASE_URL) return manual;
        const url = `${required('PUBLIC_BASE_URL').replace(/\/$/, '')}/v1/webhooks/${source.id}`;
        const access = providerAccess(connectionOf(project)), target = providerProject(project);
        const secret = source.provider === 'circleci' ? (source.secret ? decrypt(source.secret, source.secret_context) : opaqueToken()) : undefined;
        let registered;
        try {
            if (source.remote_webhook_id !== null && source.provider === 'vercel') {
                // The old webhook may already be gone, for example with the team the project left.
                await this.providers.removeWebhook?.(source.remote_webhook_id, target, access).catch(error => {
                    console.warn('webhook_removal_failed', { source: source.id, status: error instanceof ProviderError ? error.status : undefined });
                });
            }
            registered = source.remote_webhook_id !== null && this.providers.updateWebhook && source.provider === 'circleci'
                ? await this.providers.updateWebhook(source.remote_webhook_id, target, { url, secret }, access).catch(error => {
                    if (error instanceof ProviderError && error.status === 404) return registerWebhook.call(this.providers, target, { url, secret }, access);
                    throw error;
                })
                : await registerWebhook.call(this.providers, target, { url, secret }, access);
        } catch (error) {
            const status = error instanceof ProviderError ? error.status : error instanceof ApiError ? error.status : undefined;
            if (status === undefined || status === 429 || status >= 500) throw error;
            if (source.provider === 'circleci' && status === 404) {
                const message = error instanceof ApiError && error.code === 'circleci_project_not_found'
                    ? error.message
                    : 'CircleCI found the project but returned HTTP 404 when creating the webhook. Check webhook access or set it up by hand.';
                return { reason: message, message };
            }
            return { reason: `${name} did not allow runsnext to add a webhook (HTTP ${status}).`, message: source.provider === 'circleci'
                ? 'CircleCI did not allow runsnext to add a webhook to this project. Your token may need admin access. Set it up by hand instead.'
                : 'Vercel did not allow runsnext to add a webhook to this project. Your token may need access to the project\'s team. Set it up by hand instead.' };
        }
        const signing = registered.secret ?? secret;
        if (!signing) throw new ApiError(502, 'invalid_provider_response', `${name} did not return a signing secret.`);
        await tx.query(`UPDATE webhook_sources SET secret=$2,secret_context=$3,remote_webhook_id=$4,registered_by=$5,registration_error=NULL,
            generation=CASE WHEN remote_webhook_id IS NULL AND (secret IS NULL OR $6) THEN generation ELSE generation+1 END,verified_at=NULL,last_delivery_at=NULL
            WHERE id=$1`, [source.id, encrypt(signing, sourceContext(source.id)), sourceContext(source.id), registered.id, project.connection_id, source.provider === 'circleci']);
        return undefined;
    }

    // Switch all: the webhook flow for every watched project of the account, one outcome each. A project already in
    // webhook mode reports switched without any work, so repeating the call repeats the answer and adds nothing.
    async switchAll(accountId: string) {
        const projects = await this.db.query<HookOwner>(`${ownerSQL} WHERE c.account_id=$1 AND p.watched ORDER BY p.name,p.id`, [accountId]);
        const items: { projectId: string; outcome: 'switched' | 'pending' | 'setup_required' | 'error'; message?: string }[] = [];
        for (const project of projects.rows) {
            if (project.monitoring_mode === 'webhook') {
                items.push({ projectId: project.id, outcome: 'switched' });
                continue;
            }
            try {
                const status = await this.useWebhooks(accountId, project);
                items.push({ projectId: project.id, outcome: status.mode === 'webhook' ? 'switched' : 'pending' });
            } catch (error) {
                if (error instanceof ApiError) {
                    items.push({ projectId: project.id, outcome: error.code === 'webhook_setup_required' ? 'setup_required' : 'error', message: error.message });
                } else {
                    // Provider payloads and credentials stay out of logs and responses.
                    if (!(error instanceof ProviderError)) console.error('switch_all_failed', { kind: error instanceof Error ? error.name : typeof error });
                    items.push({ projectId: project.id, outcome: 'error', message: error instanceof ProviderError
                        ? `${providerName(project.provider)} is temporarily unavailable. Try again.` : 'This project could not be switched. Try again.' });
                }
            }
        }
        return { items };
    }

    async refresh(accountId: string, projectId: string) {
        await ownedProject(this.db, accountId, projectId);
        const ids = await pollProject(this.db, this.providers, projectId, accountId);
        if (this.enqueue) await publishPushIds(ids, this.enqueue);
    }

    // Unwatching a project drops its subscriptions; a source nobody subscribes to is released.
    async releaseProject(accountId: string, projectId: string) {
        const left = await this.db.query<Left>(`DELETE FROM webhook_subscriptions w USING projects p JOIN connections c ON c.id=p.connection_id
            WHERE w.project_id=p.id AND p.id=$1 AND c.account_id=$2 RETURNING w.source_id,w.project_id`, [uuid.parse(projectId), accountId]);
        await this.release(left.rows);
    }

    // Unwatching released the subscription. A project rewatched in webhook mode rejoins its verified source,
    // or falls back to polling (manual refresh once legacy polling is off) until someone sets webhooks up again.
    async rewatched(accountId: string, projectId: string) {
        const found = await ownedProject(this.db, accountId, projectId);
        if (!found.watched || found.monitoring_mode !== 'webhook') return;
        const left = await this.db.transaction(async tx => {
            const source = await lockSource(tx, found.provider, webhookSourceKey(found.provider, found), 'provider');
            const project = await ownedProject(tx, accountId, projectId, true);
            if (!project.watched || project.monitoring_mode !== 'webhook') return [] as Left[];
            if (source?.verified_at) return subscribe(tx, project.id, source, false);
            if (await one(tx, "SELECT 1 FROM webhook_subscriptions WHERE project_id=$1 AND kind='provider'", [project.id])) return [] as Left[];
            await tx.query(`UPDATE projects SET monitoring_mode=$2,monitoring_since=now(),next_poll_at=now(),lease_id=NULL,lease_until=NULL
                WHERE id=$1`, [project.id, fallbackMonitoring()]);
            return [] as Left[];
        });
        await this.release(left);
    }

    // Run before a connection or account is deleted, while its token can still remove what it registered.
    async releaseConnections(accountId: string, connectionId?: string) {
        const left = await this.db.query<Left>(`DELETE FROM webhook_subscriptions w USING projects p JOIN connections c ON c.id=p.connection_id
            WHERE w.project_id=p.id AND c.account_id=$1 AND ($2::uuid IS NULL OR c.id=$2) RETURNING w.source_id,w.project_id`, [accountId, connectionId ?? null]);
        await this.release(left.rows);
    }

    // A source nobody subscribes to is deleted. One runsnext registered is removed from the provider first, with the
    // registering connection's token while it exists, else with the token of the project that left last. A removal
    // the provider refuses is recorded on the source, which stays so a later subscriber can reuse the webhook.
    private async release(left: Left[]) {
        for (const { source_id: id, project_id: projectId } of new Map(left.map(row => [row.source_id, row])).values()) {
            const leaving = await one<HookOwner>(this.db, `${ownerSQL} WHERE p.id=$1`, [projectId]);
            await this.db.transaction(async tx => {
                const source = await one<Source>(tx, `SELECT * FROM webhook_sources s WHERE id=$1
                    AND NOT EXISTS(SELECT 1 FROM webhook_subscriptions w WHERE w.source_id=s.id) FOR UPDATE`, [id]);
                if (!source) return;
                if (source.remote_webhook_id !== null) {
                    const registrar = source.registered_by
                        ? await one<Connection>(tx, 'SELECT * FROM connections WHERE id=$1', [source.registered_by]) : undefined;
                    const connection = registrar ?? (leaving ? connectionOf(leaving) : undefined);
                    const problem = await this.removeRemote(source, connection, leaving);
                    if (problem) {
                        await tx.query('UPDATE webhook_sources SET registration_error=$2 WHERE id=$1', [id, problem]);
                        return;
                    }
                }
                await tx.query('DELETE FROM webhook_sources WHERE id=$1', [id]);
            });
        }
    }

    // Returns a short reason when the provider did not remove the webhook; a webhook already gone counts as removed.
    private async removeRemote(source: Source, connection: Connection | undefined, project: HookOwner | undefined) {
        const { removeWebhook } = this.providers;
        if (!connection || !project || !removeWebhook) return `runsnext could not remove the ${providerName(source.provider)} webhook.`;
        try {
            await removeWebhook.call(this.providers, source.remote_webhook_id!, providerProject(project), providerAccess(connection));
            return undefined;
        } catch (error) {
            if (error instanceof ProviderError && error.status === 404) return undefined;
            console.warn('webhook_removal_failed', { source: source.id, status: error instanceof ProviderError ? error.status : undefined });
            return `runsnext could not remove the ${providerName(source.provider)} webhook${error instanceof ProviderError ? ` (HTTP ${error.status})` : ''}.`;
        }
    }

    async receive(sourceId: string, request: Request) {
        const raw = await readBody(request);
        const invalid = () => new ApiError(401, 'invalid_webhook_signature', 'The webhook signature could not be verified.');
        const source = await one<Source>(this.db, 'SELECT * FROM webhook_sources WHERE id=$1', [uuid.parse(sourceId)]);
        // CircleCI pings the URL while it creates the webhook and refuses a non-2xx answer. A ping changes nothing here,
        // so it is answered for any CircleCI source whether or not it carries a signature.
        const circle = source?.provider === 'circleci' && source.kind === 'provider';
        if (circle && (request.headers.get('circleci-event-type')?.toLowerCase() === 'ping' || isCirclePing(raw))) return;
        const signed = ['circleci-signature', 'x-runsnext-signature', 'x-vercel-signature'].some(header => request.headers.has(header));
        if (!signed || !source?.secret || !validSignature(request.headers, raw, decrypt(source.secret, source.secret_context), source.provider, source.kind)) {
            // The shape of a refused CircleCI request, never its body or signature, so a changed ping can be recognised.
            if (circle) console.warn('webhook_rejected', { source: source.id, signed, configured: Boolean(source.secret), bytes: raw.byteLength,
                eventType: request.headers.get('circleci-event-type'), encoding: request.headers.get('content-encoding'),
                contentType: request.headers.get('content-type'), agent: request.headers.get('user-agent'),
                headers: [...request.headers.keys()].sort().join(','), json: bodyShape(raw) });
            throw invalid();
        }
        const event = parseHookEvent(raw, source);
        // CircleCI checks endpoint reachability before any project-scoped delivery.
        if (!event) return;
        const now = Date.now(), claimedAt = Date.parse(event.occurredAt);
        if (!Number.isFinite(claimedAt) || claimedAt < now - 30 * 86400000 || claimedAt > now + 300000) {
            throw new ApiError(400, 'invalid_webhook_time', 'The event time is outside the accepted window.');
        }
        // A completed job can arrive just before CircleCI marks the next approval ready.
        const delay = 'detailId' in event && event.expectedStatus !== 'running' ? 5 : 0;
        const deliveries = await this.db.transaction(async tx => {
            if (!await one(tx, 'SELECT id FROM webhook_sources WHERE id=$1 AND generation=$2 FOR NO KEY UPDATE', [source.id, source.generation])) throw invalid();
            const inserted = await one<{ id: string }>(tx, `INSERT INTO webhook_events(id,source_id,generation,event_key,data)
                VALUES($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING RETURNING id`,
                [randomUUID(), source.id, source.generation, event.id, JSON.stringify(event)]);
            if (inserted) {
                await tx.query('UPDATE webhook_sources SET last_delivery_at=now() WHERE id=$1', [source.id]);
                // Snapshot the subscribers now: one delivery per watched project, pending switches included.
                return (await tx.query<{ id: string }>(`INSERT INTO webhook_deliveries(id,event_id,project_id,next_attempt_at)
                    SELECT gen_random_uuid(),$1,w.project_id,now()+$3*interval '1 second'
                    FROM webhook_subscriptions w JOIN projects p ON p.id=w.project_id WHERE w.source_id=$2 AND p.watched
                    ORDER BY w.project_id RETURNING id`, [inserted.id, source.id, delay])).rows;
            }
            return (await tx.query<{ id: string }>(`SELECT d.id FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id
                WHERE e.source_id=$1 AND e.generation=$2 AND e.event_key=$3 AND d.processed_at IS NULL ORDER BY d.project_id`,
                [source.id, source.generation, event.id])).rows;
        });
        if (this.enqueue) for (const delivery of deliveries) await this.enqueue('event', delivery.id, `event:${delivery.id}`, delay);
    }

    // Reads the run with this project's own credential. Null means this account cannot see it.
    private async confirmRun(owner: HookOwner, event: HookEvent): Promise<{ build: ProviderBuild; at: Date } | null> {
        const connections = new Connections(this.db, this.providers), project = providerProject(owner);
        const remoteId = 'build' in event ? event.build.remoteId : event.detailId;
        try {
            if (owner.provider === 'vercel') {
                await connections.request(connectionOf(owner), access => this.providers.detail(remoteId, project, access), true);
                return 'build' in event ? { build: bindBuild(event.build, owner), at: new Date(event.occurredAt) } : null;
            }
            const { webhookDetail } = this.providers;
            if (!webhookDetail) throw new Error('Missing CircleCI workflow verification adapter');
            const detail = await connections.request(connectionOf(owner), access => webhookDetail.call(this.providers, remoteId, project, access), true);
            if (detail.remoteId !== remoteId) return null;
            // A completion read straight after the event can still show the workflow running; the payload's outcome is final.
            if ('build' in event) return { build: bindBuild(event.build, owner), at: new Date(event.occurredAt) };
            return !event.expectedStatus || event.expectedStatus === detail.status ? { build: detail, at: new Date() } : null;
        } catch (error) {
            if (error instanceof ApiError && error.code === 'wrong_webhook_project') return null;
            if (error instanceof ProviderError && (error.status === 403 || error.status === 404)) return null;
            throw error;
        }
    }

    async process(id: string) {
        const receipt = await one<Receipt>(this.db, `SELECT d.*,e.data,e.created_at AS received_at,e.source_id,s.provider,s.kind
            FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id
            JOIN webhook_sources s ON s.id=e.source_id AND s.generation=e.generation WHERE d.id=$1`, [uuid.parse(id)]);
        if (!receipt) return [];
        if (receipt.processed_at) return receipt.outbox_ids;
        const wait = Math.ceil((new Date(receipt.next_attempt_at).getTime() - Date.now()) / 1000);
        if (wait > 0) throw new ProviderError(503, wait);
        const original = await one<HookOwner>(this.db, `${ownerSQL} WHERE p.id=$1`, [receipt.project_id]);
        if (!original) return [];
        if (original.needs_reconnect) throw new ProviderError(503, 3600);
        const event = receipt.data, eventAt = new Date(event.occurredAt);
        // A Vercel team or CircleCI slug that differs for this project skips only this delivery.
        const confirmed = original.provider === receipt.provider && hookProjectMatches(original.provider, original, event.projectScope)
            ? await this.confirmRun(original, event) : null;
        const verifying = confirmed !== null && event.verifiesHook;
        const empty = { pushes: [] as string[], observedBuilds: [] as Build[], connection: null as Connection | null, project: null as Watched | null };
        const outcome = await this.db.transaction(async tx => {
            await tx.query(`SELECT id FROM webhook_sources WHERE id=$1 ${verifying ? 'FOR NO KEY UPDATE' : 'FOR SHARE'}`, [receipt.source_id]);
            const connection = await one<Connection>(tx, 'SELECT * FROM connections WHERE id=$1 FOR SHARE', [original.connection_id]);
            const project = await one<Watched>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [original.id]);
            const delivery = await one<Delivery>(tx, `SELECT d.* FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id
                JOIN webhook_sources s ON s.id=e.source_id AND s.generation=e.generation WHERE d.id=$1 FOR UPDATE OF d`, [id]);
            if (!delivery) return empty;
            if (delivery.processed_at) return { ...empty, pushes: delivery.outbox_ids };
            if (!project || !connection) return empty;
            if (connection.credential !== original.credential || connection.needs_reconnect || connection.scope_id !== original.scope_id) {
                throw new ProviderError(503, 60);
            }
            const receivedAt = new Date();
            let pushes: string[] = [];
            let observedBuilds: Build[] = [];
            const monitoringSince = new Date(project.monitoring_since);
            const verified = confirmed && hookProjectMatches(connection.provider, project, event.projectScope) ? confirmed : undefined;
            const device = pollingPolicy().device;
            const current = project.watched && new Date(receipt.received_at) >= monitoringSince && eventAt >= monitoringSince;
            // Without an hourly provider check, losing this completion would leave the build running.
            // Activate only this subscriber, after its own credential confirmed the event.
            const activate = device && current && verified && event.verifiesHook && project.monitoring_mode !== 'webhook'
                && await one(tx, `UPDATE webhook_subscriptions SET switch_on_verify=false
                    WHERE source_id=$1 AND project_id=$2 AND switch_on_verify RETURNING project_id`, [receipt.source_id, project.id]);
            if (activate) await switchToWebhooks(tx, [project.id], monitoringSince);
            if (verified && current && (project.monitoring_mode === 'webhook' || activate)) {
                // A signed completion after the watch started is live even before the app's first snapshot.
                const watched = activate ? { ...project, baseline_at: project.baseline_at ?? monitoringSince } : project;
                const notifyDevices = verified.build.status !== 'running' || ('detailId' in event && event.expectedStatus === 'running');
                const result = await applyObservations(tx, watched, connection.account_id,
                    [{ build: { ...verified.build, projectId: project.id, projectName: project.name }, at: verified.at }],
                    { receivedAt, eventAt, notifyDevices, partialBuild: 'build' in event, connectionLabel: connection.label });
                pushes = result.pushIds;
                observedBuilds = result.observedBuilds;
                if (result.changed) await tx.query('UPDATE projects SET last_polled_at=now() WHERE id=$1', [project.id]);
            }
            if (verified && event.verifiesHook) {
                await tx.query('UPDATE webhook_sources SET verified_at=now() WHERE id=$1 AND verified_at IS NULL', [receipt.source_id]);
            }
            if (!device && verified && event.verifiesHook) {
                // Older deployments switch all waiting subscribers and use the first delivery for verification only.
                const waiting = await tx.query<{ id: string }>(`SELECT p.id FROM webhook_subscriptions w JOIN projects p ON p.id=w.project_id
                    JOIN connections c ON c.id=p.connection_id
                    WHERE w.source_id=$1 AND w.switch_on_verify AND p.watched AND NOT c.needs_reconnect ORDER BY p.id FOR UPDATE OF p`, [receipt.source_id]);
                const ids = waiting.rows.map(row => row.id);
                if (ids.length) {
                    await switchToWebhooks(tx, ids);
                    await tx.query('UPDATE webhook_subscriptions SET switch_on_verify=false WHERE source_id=$1 AND project_id=ANY($2::uuid[])', [receipt.source_id, ids]);
                }
            }
            await tx.query('UPDATE webhook_deliveries SET processed_at=now(),outbox_ids=$2 WHERE id=$1', [id, pushes]);
            return { pushes, observedBuilds, connection, project };
        });
        if (outcome.connection && outcome.project && outcome.observedBuilds.length) {
            const connections = new Connections(this.db, this.providers);
            const autoPushes = await executeArmedAutoApprovals(this.db, connections, this.providers, outcome.connection.account_id, outcome.project, outcome.connection, outcome.observedBuilds);
            return [...outcome.pushes, ...autoPushes];
        }
        return outcome.pushes;
    }
}

export async function publishPushIds(ids: string[], enqueue: Enqueue) {
    const bucket = Math.floor(Date.now() / 60000);
    for (const id of ids) await enqueue('push', id, `push:${id}:${bucket}`);
}

// legacy counts every polled project; pending is the part of it already waiting for its source's first delivery.
export async function cutoverReadiness(db: Query) {
    const count = await one<{ legacy: number; pending: number; unverified: number; deviceVerified: number }>(db, `SELECT
        (count(*) FILTER (WHERE p.monitoring_mode='legacy'))::integer AS legacy,
        (count(*) FILTER (WHERE p.monitoring_mode='legacy' AND NOT c.needs_reconnect AND p.failure_count=0
            AND p.device_checked_at>=p.monitoring_since))::integer AS "deviceVerified",
        (count(*) FILTER (WHERE p.monitoring_mode='legacy' AND w.switch_on_verify))::integer AS pending,
        (count(*) FILTER (WHERE p.monitoring_mode='webhook' AND (c.needs_reconnect OR s.verified_at IS NULL)))::integer AS unverified
        FROM projects p JOIN connections c ON c.id=p.connection_id
        LEFT JOIN webhook_subscriptions w ON w.project_id=p.id AND w.kind='provider'
        LEFT JOIN webhook_sources s ON s.id=w.source_id WHERE p.watched`);
    if (!count) throw new Error('Missing monitoring counts');
    const policy = pollingPolicy();
    return { ready: count.legacy === 0 && count.unverified === 0,
        deviceReady: policy.device && count.legacy === count.deviceVerified && count.unverified === 0,
        ...count, legacyPollingEnabled: policy.server };
}
