import { parseArgs } from 'node:util';
import { z } from 'zod';
import { Connections, providerAccess, providerProject } from './connections.js';
import type { MonitoringMode } from './monitor.js';
import { applyObservations, type Observation } from './observations.js';
import type { ProviderAccess, ProviderClient, ProviderProject } from './providers/contracts.js';
import type { Database } from './storage.js';
import { historyRetentionDays, one } from './storage.js';
import { ApiError, ProviderError, terminal, type Connection, type Project, type ProviderBuild, type Status } from './types.js';
import { webhookSourceKey } from './webhook-payload.js';

// One-time recovery of CircleCI workflows that completed while webhook deliveries were lost. The operator names the
// account, the project and each workflow; nothing here lists or sweeps a provider's history.

export const maxWorkflows = 20;
const retentionMilliseconds = historyRetentionDays * 86400000;

const uuid = z.string().uuid().transform(value => value.toLowerCase());
const recoveryRequest = z.object({
    accountId: uuid,
    projectId: uuid,
    workflowIds: z.array(uuid).min(1).max(maxWorkflows)
        .refine(ids => new Set(ids).size === ids.length, 'List each workflow ID once.'),
    apply: z.boolean(),
});
export type RecoveryRequest = z.input<typeof recoveryRequest>;

export type RecoveryOutcome = 'restored' | 'would_restore' | 'exists' | 'not_terminal' | 'before_monitoring'
    | 'outside_retention' | 'wrong_project' | 'not_visible';
export interface RecoveryItem { workflowId: string; outcome: RecoveryOutcome; status?: Status; finishedAt?: string }
export interface RecoveryReport { apply: boolean; projectId: string; items: RecoveryItem[] }

type Target = Project & { monitoring_mode: MonitoringMode; monitoring_since: Date };
type Read = ProviderBuild | 'wrong_project' | 'not_visible';

export function recoveryArguments(argv: string[]): RecoveryRequest {
    const { values } = parseArgs({ args: argv, strict: true, allowPositionals: false, options: {
        account: { type: 'string' }, project: { type: 'string' },
        workflow: { type: 'string', multiple: true }, apply: { type: 'boolean', default: false },
    } });
    const workflowIds = (values.workflow ?? []).flatMap(value => value.split(',')).map(value => value.trim()).filter(Boolean);
    return recoveryRequest.parse({ accountId: values.account, projectId: values.project, workflowIds, apply: values.apply });
}

function checkTarget(project: Target, connection: Connection) {
    if (connection.provider !== 'circleci') throw new ApiError(422, 'unsupported_provider', 'History recovery reads CircleCI workflows only.');
    if (!project.watched) throw new ApiError(409, 'not_watched', 'The project is not watched.');
    if (project.monitoring_mode !== 'webhook') throw new ApiError(409, 'not_webhook', 'The project is not monitored with webhooks.');
    if (connection.needs_reconnect) throw new ApiError(409, 'provider_reconnect', 'Reconnect the provider account before recovering history.');
}

function eligibility(build: ProviderBuild, project: Target, now: Date): RecoveryOutcome | 'eligible' {
    const finishedAt = build.finishedAt ? Date.parse(build.finishedAt) : Number.NaN;
    if (!terminal(build.status) || !Number.isFinite(finishedAt)) return 'not_terminal';
    if (finishedAt < new Date(project.monitoring_since).getTime()) return 'before_monitoring';
    if (finishedAt < now.getTime() - retentionMilliseconds) return 'outside_retention';
    return 'eligible';
}

// Reads the workflow with the project's own connection; webhookDetail refuses a workflow of another project.
async function readWorkflow(writer: Connections | undefined, providers: ProviderClient, connection: Connection,
    project: ProviderProject, workflowId: string): Promise<Read> {
    const { webhookDetail } = providers;
    if (!webhookDetail) throw new Error('Missing CircleCI workflow verification adapter');
    try {
        const read = (access: ProviderAccess) => webhookDetail.call(providers, workflowId, project, access);
        // A dry run cannot pause a connection, even if CircleCI refuses a read.
        const build = await (writer ? writer.request(connection, read, true) : read(providerAccess(connection)));
        return build.remoteId === workflowId ? build : 'wrong_project';
    } catch (error) {
        if (error instanceof ApiError && error.code === 'wrong_webhook_project') return 'wrong_project';
        if (error instanceof ProviderError && (error.status === 403 || error.status === 404)) return 'not_visible';
        throw error;
    }
}

/** Restores missing completed workflows of one watched webhook project; writes only when apply is set. */
export async function recoverHistory(db: Database, providers: ProviderClient, input: RecoveryRequest, now = new Date()): Promise<RecoveryReport> {
    const { accountId, projectId, workflowIds, apply } = recoveryRequest.parse(input);
    const connections = new Connections(db, providers);
    const found = await one<Target>(db, 'SELECT p.* FROM projects p JOIN connections c ON c.id=p.connection_id WHERE p.id=$1 AND c.account_id=$2',
        [projectId, accountId]);
    if (!found) throw new ApiError(404, 'not_found', 'Project not found.');
    const connection = await connections.owned(accountId, found.connection_id);
    checkTarget(found, connection);
    const target = providerProject(found);
    const reads = new Map<string, Read>();
    // One at a time: a refused credential stops the run before another read uses it.
    for (const workflowId of workflowIds) reads.set(workflowId, await readWorkflow(apply ? connections : undefined, providers, connection, target, workflowId));

    return db.transaction(async tx => {
        const current = await one<Connection>(tx, 'SELECT * FROM connections WHERE id=$1 AND account_id=$2 FOR SHARE', [connection.id, accountId]);
        const project = await one<Target>(tx, 'SELECT * FROM projects WHERE id=$1 AND connection_id=$2 FOR UPDATE', [found.id, connection.id]);
        if (!current || !project) throw new ApiError(404, 'not_found', 'Project not found.');
        if (current.credential !== connection.credential || current.scope_id !== connection.scope_id) {
            throw new ApiError(409, 'connection_changed', 'The provider connection changed during the reads. Run the recovery again.');
        }
        checkTarget(project, current);
        if (project.remote_id !== found.remote_id || webhookSourceKey('circleci', project) !== webhookSourceKey('circleci', found)) {
            throw new ApiError(409, 'project_changed', 'The project changed during the reads. Run the recovery again.');
        }
        // The project lock serializes this with polling and webhook processing, the other writers of new builds.
        const stored = await tx.query<{ remote_id: string }>('SELECT remote_id FROM builds WHERE project_id=$1 AND remote_id=ANY($2::text[])',
            [project.id, workflowIds]);
        const existing = new Set(stored.rows.map(row => row.remote_id));
        const items: RecoveryItem[] = [];
        const incoming: Observation[] = [];
        for (const workflowId of workflowIds) {
            const read = reads.get(workflowId)!;
            if (typeof read === 'string') {
                items.push({ workflowId, outcome: read });
                continue;
            }
            const summary = { status: read.status, ...(read.finishedAt ? { finishedAt: read.finishedAt } : {}) };
            const verdict = existing.has(workflowId) ? 'exists' : eligibility(read, project, now);
            if (verdict !== 'eligible') {
                items.push({ workflowId, outcome: verdict, ...summary });
                continue;
            }
            if (!apply) {
                items.push({ workflowId, outcome: 'would_restore', ...summary });
                continue;
            }
            incoming.push({ build: { ...read, projectId: project.id, projectName: project.name }, at: new Date(read.finishedAt!) });
            items.push({ workflowId, outcome: 'restored', ...summary });
        }
        if (incoming.length) {
            await applyObservations(tx, project, accountId, incoming, { receivedAt: now, notifyDevices: false, historyOnly: true });
        }
        return { apply, projectId: project.id, items };
    });
}
