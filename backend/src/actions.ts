import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import type { Database, Query } from './storage.js';
import { one } from './storage.js';
import { hash } from './crypto.js';
import { Connections, providerProject, type OwnedBuild, type OwnedProject } from './connections.js';
import type { ProviderAccess, ProviderClient, ProviderCommand } from './providers/contracts.js';
import { ApiError, ProviderError, providerName, terminal, type Build, type Connection, type Preferences, type Project, type PushEnvironment, type WorkflowAction } from './types.js';

export interface ActionResult { id: string; status: string; message?: string }
interface StoredAction { id: string; status: string; message: string | null; request_hash: string }
interface WorkflowRequest { action: WorkflowAction; approvalRequestId?: string }
interface PipelineRequest { branch: string; environment?: string }
type ActionIntent =
    | { kind: 'deploy'; owned: OwnedProject; input: PipelineRequest }
    | { kind: WorkflowAction; owned: OwnedBuild; input: { approvalRequestId?: string } };

export class Actions {
    constructor(private db: Database, private connections: Connections, private providers: ProviderClient) {}

    async workflow(accountId: string, buildId: string, input: WorkflowRequest, key: string) {
        const owned = await this.connections.ownedBuild(accountId, buildId);
        return this.execute(accountId, key, { kind: input.action, owned, input: input.approvalRequestId ? { approvalRequestId: input.approvalRequestId } : {} });
    }

    async pipeline(accountId: string, projectId: string, input: PipelineRequest, key: string) {
        const owned = await this.connections.ownedProject(accountId, projectId);
        return this.execute(accountId, key, { kind: 'deploy', owned, input: { branch: input.branch, ...(input.environment ? { environment: input.environment } : {}) } });
    }

    private async execute(accountId: string, key: string, intent: ActionIntent): Promise<{ result: ActionResult; accepted: boolean }> {
        z.string().min(8).max(128).parse(key);
        const { kind, input } = intent;
        const { project, connection } = intent.owned;
        const buildId = intent.kind === 'deploy' ? undefined : intent.owned.build.id;
        const requestHash = hash(JSON.stringify({ kind, projectId: project.id, buildId, input }));
        const existing = await this.find(accountId, key);
        if (existing) return { result: this.repeated(existing, requestHash), accepted: false };

        const command = await this.connections.request(connection, access => this.prepare(intent, access));
        const actionId = randomUUID();
        const inserted = await this.db.query(`INSERT INTO actions(id,account_id,project_id,build_id,idempotency_key,request_hash,kind,request) VALUES($1,$2,$3,$4,$5,$6,$7,$8)
            ON CONFLICT(account_id,idempotency_key) DO NOTHING RETURNING id`, [actionId, accountId, project.id, buildId ?? null, key, requestHash, kind, JSON.stringify(input)]);
        if (!inserted.rows.length) {
            return { result: this.repeated((await this.find(accountId, key))!, requestHash), accepted: false };
        }
        try {
            const result = await this.connections.request(connection, access => this.providers.action(command, providerProject(project), access));
            await this.db.query("UPDATE actions SET status='succeeded',provider_response=$2 WHERE id=$1", [actionId, JSON.stringify(result)]);
            await this.db.query('UPDATE projects SET next_poll_at=now() WHERE id=$1', [project.id]);
            return { result: { id: actionId, status: 'succeeded' }, accepted: true };
        } catch (error) {
            const certain = error instanceof ProviderError && error.status >= 400 && error.status < 500;
            const status = certain ? 'failed' : 'uncertain';
            const message = certain && error.detail ? `${providerName(connection.provider)} rejected this request: ${error.detail}` : undefined;
            await this.db.query('UPDATE actions SET status=$2,error=$3,message=$4 WHERE id=$1', [actionId, status,
                certain ? 'Provider rejected the action.' : 'Provider outcome is unknown; check the provider before trying again.', message ?? null]);
            return { result: { id: actionId, status, ...(message ? { message } : {}) }, accepted: true };
        }
    }

    private async prepare(intent: ActionIntent, access: ProviderAccess): Promise<ProviderCommand> {
        const { project, connection } = intent.owned;
        if (intent.kind === 'deploy') {
            if (connection.provider !== 'circleci') throw new ApiError(422, 'unsupported_action', 'Branch deployment is available for CircleCI projects.');
            const accessible = await this.providers.projects(access);
            if (!accessible.some(candidate => candidate.remoteId === project.remote_id)) throw new ApiError(403, 'provider_permission', 'This project is no longer available to your provider account.');
            return { kind: 'deploy', ...intent.input };
        }
        const workflowId = intent.owned.build.remote_id;
        const fresh = await this.providers.detail(workflowId, providerProject(project), access);
        if (!fresh.availableActions.includes(intent.kind)) throw new ApiError(409, 'action_unavailable', 'This action is no longer available. Refresh the build.');
        if (intent.kind === 'approve') {
            const approvalRequestId = intent.input.approvalRequestId;
            if (!approvalRequestId || !fresh.jobs.some(job => job.status === 'approval' && job.approvalRequestId === approvalRequestId)) throw new ApiError(409, 'approval_unavailable', 'This approval is no longer pending.');
            return { kind: 'approve', workflowId, approvalRequestId };
        }
        return { kind: intent.kind, workflowId };
    }

    private find(accountId: string, key: string) {
        return one<StoredAction>(this.db, `SELECT id,request_hash,message,
            CASE WHEN status='pending' AND created_at<now()-interval '5 minutes' THEN 'uncertain' ELSE status END AS status
            FROM actions WHERE account_id=$1 AND idempotency_key=$2`, [accountId, key]);
    }

    private repeated(action: StoredAction, requestHash: string): ActionResult {
        if (action.request_hash !== requestHash) throw new ApiError(409, 'idempotency_conflict', 'This request key was already used for another action.');
        return { id: action.id, status: action.status, ...(action.message ? { message: action.message } : {}) };
    }

    async isAutoApproveArmed(accountId: string, buildId: string): Promise<boolean> {
        return Boolean(await one(this.db, 'SELECT build_id FROM auto_approvals WHERE build_id=$1 AND account_id=$2', [buildId, accountId]));
    }

    async armAutoApprove(accountId: string, buildId: string): Promise<{ buildId: string; armed: boolean; pushIds: string[] }> {
        const owned = await this.connections.ownedBuild(accountId, buildId);
        if (owned.connection.provider !== 'circleci') {
            throw new ApiError(422, 'unsupported_action', 'Auto-approve is available for CircleCI workflows.');
        }
        if (terminal(owned.build.status)) {
            throw new ApiError(409, 'action_unavailable', 'This workflow has already finished.');
        }
        await this.db.query(`INSERT INTO auto_approvals(build_id,account_id,project_id) VALUES($1,$2,$3)
            ON CONFLICT(build_id) DO NOTHING`, [owned.build.id, accountId, owned.project.id]);
        const pushIds = await executeArmedAutoApprovals(this.db, this.connections, this.providers, accountId, owned.project, owned.connection, [owned.build.data]);
        return { buildId: owned.build.id, armed: true, pushIds };
    }

    async disarmAutoApprove(accountId: string, buildId: string): Promise<void> {
        const owned = await this.connections.ownedBuild(accountId, buildId);
        await this.db.query('DELETE FROM auto_approvals WHERE build_id=$1 AND account_id=$2', [owned.build.id, accountId]);
    }
}

interface ArmedRow { build_id: string; remote_id: string; armed_at: string; approved_gate_ids: string[] }
const resolvedGateStatuses = new Set([400, 403, 404, 409]);

export async function executeArmedAutoApprovals(db: Database, connections: Connections, providers: ProviderClient,
    accountId: string, project: Project, connection: Connection, builds: Build[]): Promise<string[]> {
    if (connection.provider !== 'circleci' || !builds.length) return [];
    const active = builds.filter(build => !terminal(build.status));
    if (!active.length) return [];
    const armed = await db.query<ArmedRow>(`SELECT a.build_id,b.remote_id,a.armed_at::text AS armed_at,a.approved_gate_ids
        FROM auto_approvals a JOIN builds b ON b.id=a.build_id
        WHERE a.account_id=$1 AND a.build_id=ANY($2::uuid[])`, [accountId, active.map(b => b.id)]);
    if (!armed.rows.length) return [];
    const byId = new Map(active.map(build => [build.id, build]));
    const pushIds: string[] = [];
    for (const row of armed.rows) {
        const build = byId.get(row.build_id);
        if (!build) continue;
        const already = new Set(row.approved_gate_ids);
        const pendingGates = build.jobs.filter(job => job.status === 'approval' && job.approvalRequestId && !already.has(job.approvalRequestId));
        if (!pendingGates.length) continue;
        for (const gate of pendingGates) {
            const gateId = gate.approvalRequestId!;
            let accepted = false;
            try {
                await connections.request(connection, access =>
                    providers.action({ kind: 'approve', workflowId: row.remote_id, approvalRequestId: gateId }, providerProject(project), access));
                accepted = true;
            } catch (error) {
                if (error instanceof ProviderError && resolvedGateStatuses.has(error.status)) {
                    // Remember resolved or refused gates for the lifetime of this arming.
                    await db.query(`UPDATE auto_approvals SET approved_gate_ids=array_append(approved_gate_ids,$2)
                        WHERE build_id=$1 AND armed_at=$3::timestamptz AND NOT ($2=ANY(approved_gate_ids))`, [row.build_id, gateId, row.armed_at]);
                }
                continue;
            }
            if (!accepted) continue;
            const createdPushes = await db.transaction(async tx => {
                await tx.query('UPDATE auto_approvals SET approved_gate_ids=array_append(approved_gate_ids,$2) WHERE build_id=$1 AND NOT ($2=ANY(approved_gate_ids))', [row.build_id, gateId]);
                await tx.query('UPDATE projects SET next_poll_at=now() WHERE id=$1', [project.id]);
                const account = await one<{ preferences: Preferences }>(tx, 'SELECT preferences FROM accounts WHERE id=$1', [accountId]);
                if (!account?.preferences.approval) return [] as string[];
                const devices = await tx.query<{ id: string; token: string; environment: PushEnvironment; platform: string }>('SELECT id,token,environment,platform FROM devices WHERE account_id=$1', [accountId]);
                if (!devices.rows.length) return [] as string[];
                const eventId = randomUUID();
                const occurredAt = new Date().toISOString();
                await tx.query('INSERT INTO events(id,account_id,build_id,status,occurred_at,data) VALUES($1,$2,$3,$4,$5,$6)', [
                    eventId, accountId, build.id, 'running', occurredAt,
                    JSON.stringify({ id: eventId, buildId: build.id, projectName: project.name, branch: build.branch, status: 'running', occurredAt }),
                ]);
                const outgoing = devices.rows.map(device => ({
                    id: randomUUID(), event_id: eventId, target_id: device.id, target_kind: 'device',
                    token: device.token, environment: device.environment,
                    payload: {
                        aps: {
                            alert: { title: `${project.name}: auto-approved`, body: `${gate.name} on ${build.branch}` },
                            sound: 'default',
                            'thread-id': project.id,
                            ...(device.platform === 'macos' ? { 'content-available': 1 } : {}),
                        },
                        buildId: build.id, url: `runsnext://build?id=${encodeURIComponent(build.id)}`,
                    },
                }));
                const inserted = await tx.query<{ id: string }>(`INSERT INTO outbox(id,account_id,event_id,target_id,target_kind,token,environment,payload)
                    SELECT id,$1,event_id,target_id,target_kind,token,environment,payload FROM jsonb_to_recordset($2::jsonb)
                    AS jobs(id uuid,event_id uuid,target_id text,target_kind text,token text,environment text,payload jsonb)
                    ON CONFLICT DO NOTHING RETURNING id`, [accountId, JSON.stringify(outgoing)]);
                return inserted.rows.map(r => r.id);
            });
            pushIds.push(...createdPushes);
        }
    }
    return pushIds;
}

export async function reconcileActions(tx: Query, build: Build) {
    // A retry or deployment has no reliable provider-side idempotency lookup.
    await tx.query(`UPDATE actions SET status='succeeded',error=NULL WHERE build_id=$1 AND status IN ('pending','uncertain') AND
        ((kind='cancel' AND $2='canceled') OR (kind='approve' AND request->>'approvalRequestId'=ANY($3::text[])))`,
        [build.id, build.status, build.jobs.filter(job => job.status === 'success' && job.approvalRequestId).map(job => job.approvalRequestId)]);
}

export async function expireInterruptedActions(db: Query) {
    await db.query("UPDATE actions SET status='uncertain',error='Worker interrupted; verify the provider outcome before retrying.' WHERE status='pending' AND created_at<now()-interval '5 minutes'");
}
