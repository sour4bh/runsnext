import { randomUUID } from 'node:crypto';
import type { Database, Query } from './storage.js';
import { one } from './storage.js';
import { applyObservations } from './observations.js';
import { executeArmedAutoApprovals } from './actions.js';
import { Connections, providerProject, reconnectProjectError } from './connections.js';
import { activeStatuses, ApiError, ProviderError, type Build, type Connection, type Project, type StoredBuild } from './types.js';
import type { ProviderClient } from './providers/contracts.js';

export const pollPolicy = { leaseSeconds: 300, deadlineMilliseconds: 240000 } as const;
export const legacyPollingEnabled = () => process.env.RUNSNEXT_LEGACY_POLLING !== '0';
export type MonitoringMode = 'legacy' | 'webhook' | 'manual';

type MonitoredProject = Project & { lease_id: string | null; monitoring_mode: MonitoringMode };
const clearLease = (tx: Query, projectId: string, leaseId: string) => tx.query(
    'UPDATE projects SET lease_until=NULL,lease_id=NULL WHERE id=$1 AND lease_id=$2', [projectId, leaseId]);

export async function pollProject(db: Database, providers: ProviderClient, projectId: string, accountId?: string): Promise<string[]> {
    const manual = accountId !== undefined;
    const legacy = legacyPollingEnabled();
    const leaseId = randomUUID();
    const connections = new Connections(db, providers);
    const project = await one<MonitoredProject>(db, `UPDATE projects SET lease_until=now()+$3*interval '1 second',lease_id=$2
        WHERE id=$1 AND watched AND (lease_until IS NULL OR lease_until<now())
        AND ($4::uuid IS NOT NULL OR ($5::boolean AND monitoring_mode='legacy') OR (sync_until IS NOT NULL AND sync_until>now()))
        AND EXISTS(SELECT 1 FROM connections c
            WHERE c.id=projects.connection_id AND NOT c.needs_reconnect AND ($4::uuid IS NULL OR c.account_id=$4))
        RETURNING *`, [projectId, leaseId, pollPolicy.leaseSeconds, accountId ?? null, legacy]);
    if (!project) {
        if (manual) throw new ApiError(409, 'refresh_unavailable', 'This project is being refreshed or its connection needs attention.');
        return [];
    }
    const connection = await one<Connection>(db, 'SELECT * FROM connections WHERE id=$1 AND NOT needs_reconnect', [project.connection_id]);
    if (!connection) {
        await clearLease(db, project.id, leaseId);
        if (manual) throw new ApiError(409, 'provider_reconnect', 'Reconnect the provider before refreshing.');
        return [];
    }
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
            const credential = await one<Pick<Connection, 'credential' | 'needs_reconnect'>>(tx, 'SELECT credential,needs_reconnect FROM connections WHERE id=$1 FOR SHARE', [connection.id]);
            const current = await one<MonitoredProject>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [project.id]);
            if (current?.lease_id !== leaseId) return { pushIds: [] as string[], observedBuilds: [] as Build[] };
            const actionSync = current.sync_until != null && new Date(current.sync_until).getTime() > Date.now();
            if (!current.watched || (!manual && !(legacy && current.monitoring_mode === 'legacy') && !actionSync) || credential?.needs_reconnect || credential?.credential !== connection.credential) {
                await clearLease(tx, project.id, leaseId);
                return { pushIds: [] as string[], observedBuilds: [] as Build[] };
            }
            const { pushIds, observedBuilds } = await applyObservations(tx, current, connection.account_id, builds.map(build => ({ build, at: startedAt })),
                { receivedAt: new Date(), notifyDevices: !manual || current.monitoring_mode === 'webhook', legacyHeartbeat: !manual && current.monitoring_mode === 'legacy', connectionLabel: connection.label });
            await tx.query(`UPDATE projects SET baseline_at=COALESCE(baseline_at,$2),last_polled_at=now(),
                next_poll_at=date_trunc('minute',now())+interval '1 minute',failure_count=0,last_error=NULL,
                lease_until=NULL,lease_id=NULL WHERE id=$1`, [project.id, startedAt]);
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
                await tx.query(`UPDATE projects SET failure_count=failure_count+1,last_error=$2,next_poll_at=$3,lease_until=NULL,lease_id=NULL
                    WHERE id=$1 AND lease_id=$4`, [project.id, lastError,
                    new Date(Date.now() + delay * 1000), leaseId]);
            } else {
                await clearLease(tx, project.id, leaseId);
            }
        });
        if (manual) throw error;
        return [];
    }
}
