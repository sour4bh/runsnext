import { deviceOnly, pollingPolicy } from './polling.js';
import type { Database, Query } from './storage.js';
import { one } from './storage.js';
import { applyObservations } from './observations.js';
import { executeArmedAutoApprovals } from './actions.js';
import { Connections, providerProject, reconnectProjectError } from './connections.js';
import { activeStatuses, ApiError, ProviderError, type Build, type Connection, type Project, type StoredBuild } from './types.js';
import type { ProviderClient } from './providers/contracts.js';

export const pollPolicy = { leaseSeconds: 300, deadlineMilliseconds: 240000 } as const;
export type MonitoringMode = 'legacy' | 'webhook' | 'manual';

type MonitoredProject = Project & { lease_id: string | null; monitoring_mode: MonitoringMode };
const clearLease = (tx: Query, projectId: string, leaseId: string) => tx.query(
    'UPDATE projects SET lease_until=NULL,lease_id=NULL WHERE id=$1 AND lease_id=$2', [projectId, leaseId]);

type Claimed = MonitoredProject & { lease_id: string; connection: Connection };

// Claim and read the connection together. A second device cannot start the same provider read.
const claim = `UPDATE projects p SET lease_until=now()+$1*interval '1 second',lease_id=gen_random_uuid()
    FROM connections c WHERE c.id=p.connection_id AND NOT c.needs_reconnect AND p.watched
    AND (p.lease_until IS NULL OR p.lease_until<now())`;
const claimed = 'RETURNING p.*,to_jsonb(c) AS connection';

export async function checkFromDevice(db: Database, providers: ProviderClient, accountId: string) {
    const policy = pollingPolicy();
    if (!policy.device) return [];
    // During transition the server can keep next_poll_at in the future. Allow one device check
    // per watch period regardless of the cron, but respect provider backoff.
    const projects = await db.query<Claimed>(`${claim}
        AND c.account_id=$2 AND p.monitoring_mode='legacy'
        AND (p.next_poll_at<=now() OR ($3 AND p.failure_count=0 AND
            (p.device_checked_at IS NULL OR p.device_checked_at<p.monitoring_since)))
        ${claimed}`, [pollPolicy.leaseSeconds, accountId, policy.server]);
    const pushes = await Promise.all(projects.rows.map(project => readClaimed(db, providers, project, 'device')));
    return pushes.flat();
}

export async function pollProject(db: Database, providers: ProviderClient, projectId: string, accountId?: string): Promise<string[]> {
    if (accountId === undefined && deviceOnly()) return [];
    const project = await one<Claimed>(db, `${claim} AND p.id=$2 AND ($3::uuid IS NULL OR c.account_id=$3)
        AND ($3::uuid IS NOT NULL OR ($4::boolean AND p.monitoring_mode='legacy') OR p.sync_until>now())
        ${claimed}`, [pollPolicy.leaseSeconds, projectId, accountId ?? null, pollingPolicy().server]);
    if (!project) {
        if (accountId !== undefined) throw new ApiError(409, 'refresh_unavailable', 'This project is being refreshed or its connection needs attention.');
        return [];
    }
    return readClaimed(db, providers, project, accountId === undefined ? 'queue' : 'manual');
}

async function readClaimed(db: Database, providers: ProviderClient, project: Claimed, origin: 'manual' | 'device' | 'queue'): Promise<string[]> {
    const { connection, lease_id: leaseId } = project;
    const connections = new Connections(db, providers);
    const startedAt = new Date();
    try {
        const builds = await connections.request(connection, async access => {
            const projectContext = providerProject(project);
            const builds = await providers.builds(projectContext, access);
            const active = await db.query<StoredBuild>('SELECT remote_id FROM builds WHERE project_id=$1 AND status=ANY($2::text[]) ORDER BY observed_at LIMIT 20', [project.id, activeStatuses]);
            for (const old of active.rows) {
                if (!builds.some(build => build.remoteId === old.remote_id)) builds.push(await providers.detail(old.remote_id, projectContext, access));
            }
            return builds;
        });
        const outcome = await db.transaction(async tx => {
            const credential = await one<Connection>(tx, 'SELECT * FROM connections WHERE id=$1 AND account_id=$2 FOR SHARE', [connection.id, connection.account_id]);
            const current = await one<MonitoredProject>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [project.id]);
            if (current?.lease_id !== leaseId) return { pushIds: [] as string[], observedBuilds: [] as Build[] };
            const actionSync = current.sync_until != null && new Date(current.sync_until).getTime() > Date.now();
            const policy = pollingPolicy();
            const permitted = origin === 'manual' || (origin === 'queue' && actionSync && !deviceOnly())
                || (current.monitoring_mode === 'legacy' && (origin === 'device' ? policy.device : policy.server));
            if (!current.watched || !permitted || current.connection_id !== connection.id || !credential ||
                credential.needs_reconnect || credential.credential !== connection.credential || credential.scope_id !== connection.scope_id) {
                await clearLease(tx, project.id, leaseId);
                return { pushIds: [] as string[], observedBuilds: [] as Build[] };
            }
            const { pushIds, observedBuilds } = await applyObservations(tx, current, connection.account_id, builds.map(build => ({ build, at: startedAt })),
                { receivedAt: new Date(), notifyDevices: origin !== 'manual' || current.monitoring_mode === 'webhook',
                    legacyHeartbeat: origin === 'queue' && policy.server && current.monitoring_mode === 'legacy', connectionLabel: connection.label });
            await tx.query(`UPDATE projects SET baseline_at=COALESCE(baseline_at,$2),last_polled_at=now(),
                next_poll_at=CASE WHEN $3 THEN now() ELSE date_trunc('minute',now()) END + interval '1 minute',
                device_checked_at=CASE WHEN $3 THEN now() ELSE device_checked_at END,failure_count=0,last_error=NULL,
                lease_until=NULL,lease_id=NULL WHERE id=$1`, [project.id, startedAt, origin === 'device']);
            return { pushIds, observedBuilds };
        });
        const autoPushes = await executeArmedAutoApprovals(db, connections, providers, connection.account_id, project, connection, outcome.observedBuilds);
        return [...outcome.pushIds, ...autoPushes];
    } catch (error) {
        const retry = error instanceof ProviderError ? error.retryAfter : 60;
        const delay = Math.max(retry, Math.min(3600, 60 * 2 ** Math.min(project.failure_count, 6)));
        let lastError = 'Provider temporarily unavailable.';
        if (error instanceof ProviderError) {
            if (error.requiresReconnect) lastError = reconnectProjectError;
            else if (error.status === 403) lastError = 'The provider account does not have permission for this project or run.';
        }
        await db.transaction(async tx => {
            const current = await one<{ credential: string }>(tx, 'SELECT credential FROM connections WHERE id=$1 FOR SHARE', [connection.id]);
            if (current?.credential === connection.credential) {
                await tx.query(`UPDATE projects SET failure_count=failure_count+1,last_error=$2,next_poll_at=$3,lease_until=NULL,lease_id=NULL,
                    device_checked_at=CASE WHEN $5 THEN NULL ELSE device_checked_at END
                    WHERE id=$1 AND lease_id=$4`, [project.id, lastError,
                    new Date(Date.now() + delay * 1000), leaseId, origin === 'device']);
            } else {
                await clearLease(tx, project.id, leaseId);
            }
        });
        if (origin === 'manual') throw error;
        return [];
    }
}
