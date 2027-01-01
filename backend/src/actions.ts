import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { z } from 'zod';
import type { Database, Query } from './storage.js';
import { one } from './storage.js';
import { hash } from './crypto.js';
import { Connections, providerProject, type OwnedBuild, type OwnedProject } from './connections.js';
import { livePayload } from './notifications.js';
import { deviceOnly } from './polling.js';
import { applyObservations, reconcileActions } from './observations.js';
import type { ProviderAccess, ProviderClient, ProviderCommand } from './providers/contracts.js';
import { activeStatuses, ApiError, ProviderError, providerName, terminal, type Build, type Connection, type Preferences, type Project, type ProviderBuild, type PushEnvironment, type WorkflowAction } from './types.js';

export { reconcileActions };
export interface ActionResult {
    id: string;
    status: string;
    message?: string;
    buildId?: string;
    pipelineId?: string;
    pipelineNumber?: number;
}
export interface ActionLiveResult {
    actionId: string;
    status: string;
    projectId: string;
    projectName: string;
    branch: string;
    environment?: string;
    pipelineNumber?: number;
    build: (Build & { autoApproveArmed: boolean }) | null;
}
interface StoredAction {
    id: string;
    status: string;
    message: string | null;
    request_hash: string;
    kind: string;
    build_id: string | null;
    provider_response: Record<string, unknown> | null;
}
interface ActionLookupRow {
    id: string;
    account_id: string;
    project_id: string;
    build_id: string | null;
    kind: string;
    status: string;
    request: Record<string, unknown>;
    provider_response: Record<string, unknown> | null;
}
interface WorkflowRequest { action: WorkflowAction; approvalRequestId?: string }
interface PipelineRequest { branch: string; environment?: string }
type ActionIntent =
    | { kind: 'deploy'; owned: OwnedProject; input: PipelineRequest }
    | { kind: WorkflowAction; owned: OwnedBuild; input: { approvalRequestId?: string } };
type PreparedAction = { command: ProviderCommand; fresh?: ProviderBuild };

const UUID = z.string().uuid();

function asRecord(value: unknown): Record<string, unknown> | undefined {
    return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : undefined;
}

function actionResultFromRow(row: Pick<StoredAction, 'id' | 'status' | 'message' | 'kind' | 'build_id' | 'provider_response'>): ActionResult {
    const base: ActionResult = { id: row.id, status: row.status, ...(row.message ? { message: row.message } : {}) };
    if (row.status !== 'succeeded') return base;
    const provider = asRecord(row.provider_response);
    if ((row.kind === 'approve' || row.kind === 'cancel') && row.build_id) {
        base.buildId = row.build_id;
    } else if (row.kind === 'deploy') {
        if (row.build_id) base.buildId = row.build_id;
        if (typeof provider?.id === 'string') base.pipelineId = provider.id;
        if (typeof provider?.number === 'number' && Number.isInteger(provider.number)) base.pipelineNumber = provider.number;
    } else if (row.kind === 'retry') {
        if (typeof provider?.resolvedBuildId === 'string') base.buildId = provider.resolvedBuildId;
    }
    return base;
}

function applyApprovedGate(build: ProviderBuild, approvalRequestId: string, now: Date): ProviderBuild {
    const jobs = build.jobs.map(job =>
        job.status === 'approval' && job.approvalRequestId === approvalRequestId
            ? { ...job, status: 'success' as const }
            : job,
    );
    const hasPendingApproval = jobs.some(job => job.status === 'approval');
    const status = hasPendingApproval ? 'approval' : (build.status === 'approval' ? 'running' : build.status);
    const availableActions: WorkflowAction[] = [
        ...(status === 'approval' ? ['approve' as const] : []),
        ...(activeStatuses.includes(status) ? ['cancel' as const] : []),
        ...(terminal(status) ? ['retry' as const] : []),
    ];
    return { ...build, status, jobs, availableActions, updatedAt: now.toISOString() };
}

function applyCanceledBuild(build: ProviderBuild, now: Date): ProviderBuild {
    const jobs = build.jobs.map(job =>
        activeStatuses.includes(job.status) ? { ...job, status: 'canceled' as const } : job,
    );
    return { ...build, status: 'canceled', jobs, availableActions: ['retry'], updatedAt: now.toISOString() };
}

function buildAfterAction(fresh: ProviderBuild, command: ProviderCommand, project: Project, remoteId: string, now: Date): ProviderBuild | undefined {
    const scoped: ProviderBuild = { ...fresh, remoteId, projectId: project.id, projectName: project.name };
    if (command.kind === 'approve') return applyApprovedGate(scoped, command.approvalRequestId, now);
    if (command.kind === 'cancel') return applyCanceledBuild(scoped, now);
    return undefined;
}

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

    async get(accountId: string, actionId: string): Promise<ActionResult> {
        const action = await one<StoredAction>(this.db, `SELECT id,request_hash,message,kind,build_id,provider_response,
            CASE WHEN status='pending' AND created_at<now()-interval '5 minutes' THEN 'uncertain' ELSE status END AS status
            FROM actions WHERE id=$1 AND account_id=$2`, [UUID.parse(actionId), accountId]);
        if (!action) throw new ApiError(404, 'not_found', 'Action not found.');
        return actionResultFromRow(action);
    }

    private async execute(accountId: string, key: string, intent: ActionIntent): Promise<{ result: ActionResult; accepted: boolean; pushIds: string[]; pollProjectId?: string }> {
        z.string().min(8).max(128).parse(key);
        const { kind, input } = intent;
        const { project, connection } = intent.owned;
        const buildId = intent.kind === 'deploy' ? undefined : intent.owned.build.id;
        const requestHash = hash(JSON.stringify({ kind, projectId: project.id, buildId, input }));
        const existing = await this.find(accountId, key);
        if (existing) return { result: this.repeated(existing, requestHash), accepted: false, pushIds: [] };

        const { command, fresh } = await this.connections.request(connection, access => this.prepare(intent, access));
        const actionId = randomUUID();
        const inserted = await this.db.query(`INSERT INTO actions(id,account_id,project_id,build_id,idempotency_key,request_hash,kind,request) VALUES($1,$2,$3,$4,$5,$6,$7,$8)
            ON CONFLICT(account_id,idempotency_key) DO NOTHING RETURNING id`, [actionId, accountId, project.id, buildId ?? null, key, requestHash, kind, JSON.stringify(input)]);
        if (!inserted.rows.length) {
            return { result: this.repeated((await this.find(accountId, key))!, requestHash), accepted: false, pushIds: [] };
        }
        try {
            const result = await this.connections.request(connection, access => this.providers.action(command, providerProject(project), access));
            const now = new Date();
            const updatedBuild = intent.kind !== 'deploy' && fresh
                ? buildAfterAction(fresh, command, project, intent.owned.build.remote_id, now)
                : undefined;
            const needsDiscoveryPoll = !deviceOnly() && (kind === 'deploy' || kind === 'retry');
            const pushIds = await this.db.transaction(async tx => {
                await tx.query("UPDATE actions SET status='succeeded',provider_response=$2 WHERE id=$1", [actionId, JSON.stringify(result)]);
                if (needsDiscoveryPoll) {
                    await tx.query("UPDATE projects SET next_poll_at=now(),sync_until=GREATEST(COALESCE(sync_until,now()),now()+interval '2 minutes') WHERE id=$1", [project.id]);
                } else {
                    await tx.query('UPDATE projects SET next_poll_at=now() WHERE id=$1', [project.id]);
                }
                if (!updatedBuild) return [] as string[];
                const currentProject = await one<Project>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [project.id]);
                if (!currentProject) return [] as string[];
                const outcome = await applyObservations(tx, currentProject, accountId, [{ build: updatedBuild, at: now }], {
                    receivedAt: now,
                    notifyDevices: false,
                    connectionLabel: connection.label,
                });
                return outcome.pushIds;
            });
            const actionResult = actionResultFromRow({
                id: actionId,
                status: 'succeeded',
                message: null,
                kind,
                build_id: buildId ?? null,
                provider_response: asRecord(result) ?? null,
            });
            return {
                result: actionResult,
                accepted: true,
                pushIds,
                ...(needsDiscoveryPoll ? { pollProjectId: project.id } : {}),
            };
        } catch (error) {
            const certain = error instanceof ProviderError && error.status >= 400 && error.status < 500;
            const status = certain ? 'failed' : 'uncertain';
            const message = certain && error.detail ? `${providerName(connection.provider)} rejected this request: ${error.detail}` : undefined;
            await this.db.query('UPDATE actions SET status=$2,error=$3,message=$4 WHERE id=$1', [actionId, status,
                certain ? 'Provider rejected the action.' : 'Provider outcome is unknown; check the provider before trying again.', message ?? null]);
            return { result: { id: actionId, status, ...(message ? { message } : {}) }, accepted: true, pushIds: [] };
        }
    }

    private async prepare(intent: ActionIntent, access: ProviderAccess): Promise<PreparedAction> {
        const { project, connection } = intent.owned;
        if (intent.kind === 'deploy') {
            if (connection.provider !== 'circleci') throw new ApiError(422, 'unsupported_action', 'Branch deployment is available for CircleCI projects.');
            const accessible = await this.providers.projects(access);
            if (!accessible.some(candidate => candidate.remoteId === project.remote_id)) throw new ApiError(403, 'provider_permission', 'This project is no longer available to your provider account.');
            return { command: { kind: 'deploy', ...intent.input } };
        }
        const workflowId = intent.owned.build.remote_id;
        const fresh = await this.providers.detail(workflowId, providerProject(project), access);
        if (!fresh.availableActions.includes(intent.kind)) throw new ApiError(409, 'action_unavailable', 'This action is no longer available. Refresh the build.');
        if (intent.kind === 'approve') {
            const approvalRequestId = intent.input.approvalRequestId;
            if (!approvalRequestId || !fresh.jobs.some(job => job.status === 'approval' && job.approvalRequestId === approvalRequestId)) throw new ApiError(409, 'approval_unavailable', 'This approval is no longer pending.');
            return { command: { kind: 'approve', workflowId, approvalRequestId }, fresh };
        }
        return { command: { kind: intent.kind, workflowId }, fresh };
    }

    private find(accountId: string, key: string) {
        return one<StoredAction>(this.db, `SELECT id,request_hash,message,kind,build_id,provider_response,
            CASE WHEN status='pending' AND created_at<now()-interval '5 minutes' THEN 'uncertain' ELSE status END AS status
            FROM actions WHERE account_id=$1 AND idempotency_key=$2`, [accountId, key]);
    }

    private repeated(action: StoredAction, requestHash: string): ActionResult {
        if (action.request_hash !== requestHash) throw new ApiError(409, 'idempotency_conflict', 'This request key was already used for another action.');
        return actionResultFromRow(action);
    }

    async isAutoApproveArmed(accountId: string, buildId: string): Promise<boolean> {
        return Boolean(await one(this.db, 'SELECT build_id FROM auto_approvals WHERE build_id=$1 AND account_id=$2', [buildId, accountId]));
    }

    async reconcileDetail(accountId: string, owned: OwnedBuild, detail: ProviderBuild): Promise<ProviderBuild> {
        if (terminal(detail.status)) return detail;
        const pendingApprovalIds = detail.jobs
            .filter(job => job.status === 'approval' && job.approvalRequestId)
            .map(job => job.approvalRequestId!);
        const [approvedActions, canceledAction] = await Promise.all([
            pendingApprovalIds.length
                ? this.db.query<{ gate_id: string }>(
                    `SELECT request->>'approvalRequestId' AS gate_id FROM actions
                     WHERE account_id=$1 AND build_id=$2 AND kind='approve' AND status='succeeded'
                       AND request->>'approvalRequestId'=ANY($3::text[])`,
                    [accountId, owned.build.id, pendingApprovalIds],
                )
                : Promise.resolve({ rows: [] as { gate_id: string }[] }),
            one<{ id: string }>(
                this.db,
                `SELECT id FROM actions WHERE account_id=$1 AND build_id=$2 AND kind='cancel' AND status='succeeded' LIMIT 1`,
                [accountId, owned.build.id],
            ),
        ]);
        const now = new Date();
        if (canceledAction) return applyCanceledBuild(detail, now);
        const approvedIds = new Set<string>(approvedActions.rows.map(row => row.gate_id));
        for (const storedJob of owned.build.data.jobs) {
            if (storedJob.status === 'success' && storedJob.approvalRequestId && pendingApprovalIds.includes(storedJob.approvalRequestId)) {
                approvedIds.add(storedJob.approvalRequestId);
            }
        }
        let next = detail;
        for (const gateId of approvedIds) {
            next = applyApprovedGate(next, gateId, now);
        }
        return next;
    }

    async syncBuildDetail(accountId: string, owned: OwnedBuild, rawDetail: ProviderBuild): Promise<{ detail: ProviderBuild; pushIds: string[] }> {
        const reconciled = await this.reconcileDetail(accountId, owned, rawDetail);
        const scoped: ProviderBuild = {
            ...reconciled,
            remoteId: owned.build.remote_id,
            projectId: owned.project.id,
            projectName: owned.project.name,
        };
        const { remoteId: _remoteId, ...fields } = scoped;
        const candidate: Build = {
            ...JSON.parse(JSON.stringify(fields)),
            id: owned.build.id,
            updatedAt: owned.build.data.updatedAt,
        };
        if (isDeepStrictEqual(candidate, owned.build.data)) {
            return { detail: scoped, pushIds: [] };
        }
        const now = new Date();
        const pushIds = await this.db.transaction(async tx => {
            const currentProject = await one<Project>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [owned.project.id]);
            if (!currentProject) return [] as string[];
            const outcome = await applyObservations(tx, currentProject, accountId, [{ build: scoped, at: now }], {
                receivedAt: now,
                notifyDevices: false,
                connectionLabel: owned.connection.label,
            });
            return outcome.pushIds;
        });
        return { detail: scoped, pushIds };
    }

    async live(accountId: string, actionId: string): Promise<{ live: ActionLiveResult; pushIds: string[] }> {
        const row = await one<ActionLookupRow>(this.db, `SELECT id,account_id,project_id,build_id,kind,request,provider_response,
            CASE WHEN status='pending' AND created_at<now()-interval '5 minutes' THEN 'uncertain' ELSE status END AS status
            FROM actions WHERE id=$1 AND account_id=$2`, [UUID.parse(actionId), accountId]);
        if (!row) throw new ApiError(404, 'not_found', 'Action not found.');
        const { project, connection } = await this.connections.ownedProject(accountId, row.project_id);
        const requestData = asRecord(row.request);
        const provider = asRecord(row.provider_response);
        const requestBranch = typeof requestData?.branch === 'string' ? requestData.branch : undefined;
        const requestEnvironment = typeof requestData?.environment === 'string' && requestData.environment.trim() ? requestData.environment.trim() : undefined;
        const pipelineNumber = typeof provider?.number === 'number' && Number.isInteger(provider.number) ? provider.number : undefined;

        const baseMeta = (branch: string, environment?: string): Omit<ActionLiveResult, 'status' | 'build'> => ({
            actionId: row.id,
            projectId: project.id,
            projectName: project.name,
            branch,
            ...(environment ? { environment } : {}),
            ...(pipelineNumber !== undefined ? { pipelineNumber } : {}),
        });

        const loadOwnedLive = async (targetBuildId: string) => {
            const owned = await this.connections.ownedBuild(accountId, targetBuildId);
            const [rawDetail, autoApproveArmed] = await Promise.all([
                this.connections.detail(owned),
                this.isAutoApproveArmed(accountId, owned.build.id),
            ]);
            const { detail, pushIds } = await this.syncBuildDetail(accountId, owned, rawDetail);
            const { remoteId: _remoteId, ...rest } = detail;
            const buildDetail: Build & { autoApproveArmed: boolean } = {
                ...rest,
                id: owned.build.id,
                autoApproveArmed,
                updatedAt: new Date().toISOString(),
            };
            return {
                live: { ...baseMeta(buildDetail.branch, buildDetail.environment ?? requestEnvironment), status: 'ready', build: buildDetail },
                pushIds,
            };
        };

        if (row.status !== 'succeeded') {
            let branch = requestBranch ?? 'unknown';
            let environment = requestEnvironment;
            if (row.build_id) {
                const stored = await one<{ data: Build }>(this.db, 'SELECT data FROM builds WHERE id=$1 AND project_id=$2', [row.build_id, project.id]);
                if (stored) {
                    branch = stored.data.branch;
                    environment ??= stored.data.environment;
                }
            }
            return { live: { ...baseMeta(branch, environment), status: row.status, build: null }, pushIds: [] };
        }

        if ((row.kind === 'approve' || row.kind === 'cancel') && row.build_id) {
            return loadOwnedLive(row.build_id);
        }

        if (row.kind === 'retry') {
            const resolvedId = typeof provider?.resolvedBuildId === 'string' ? provider.resolvedBuildId : undefined;
            if (resolvedId) return loadOwnedLive(resolvedId);
            const fallbackBuild = row.build_id
                ? await one<{ data: Build }>(this.db, 'SELECT data FROM builds WHERE id=$1 AND project_id=$2', [row.build_id, project.id])
                : undefined;
            const branch = fallbackBuild?.data.branch ?? requestBranch ?? 'unknown';
            const environment = fallbackBuild?.data.environment ?? requestEnvironment;
            const workflowId = typeof provider?.workflow_id === 'string' ? provider.workflow_id : undefined;
            if (!workflowId) {
                return { live: { ...baseMeta(branch, environment), status: 'starting', build: null }, pushIds: [] };
            }
            let rerun: ProviderBuild;
            try {
                rerun = await this.connections.request(connection, access => this.providers.detail(workflowId, providerProject(project), access));
            } catch (error) {
                if (error instanceof ProviderError && error.status === 404) {
                    return { live: { ...baseMeta(branch, environment), status: 'starting', build: null }, pushIds: [] };
                }
                throw error;
            }
            const now = new Date();
            const scoped: ProviderBuild = {
                ...rerun,
                projectId: project.id,
                projectName: project.name,
                ...(environment && !rerun.environment ? { environment } : {}),
            };
            const persisted = await this.db.transaction(async tx => {
                const currentProject = await one<Project>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [project.id]);
                if (!currentProject) return null;
                const outcome = await applyObservations(tx, currentProject, accountId, [{ build: scoped, at: now }], {
                    receivedAt: now,
                    notifyDevices: false,
                    connectionLabel: connection.label,
                });
                const stored = outcome.observedBuilds[0];
                if (stored) {
                    await tx.query('UPDATE actions SET provider_response=COALESCE(provider_response,\'{}\'::jsonb)||jsonb_build_object(\'resolvedBuildId\',$2::text) WHERE id=$1',
                        [row.id, stored.id]);
                }
                return { stored, pushIds: outcome.pushIds };
            });
            if (!persisted?.stored) {
                return { live: { ...baseMeta(branch, environment), status: 'starting', build: null }, pushIds: [] };
            }
            const autoApproveArmed = await this.isAutoApproveArmed(accountId, persisted.stored.id);
            return {
                live: {
                    ...baseMeta(persisted.stored.branch, persisted.stored.environment ?? environment),
                    status: 'ready',
                    build: { ...persisted.stored, autoApproveArmed, updatedAt: now.toISOString() },
                },
                pushIds: persisted.pushIds,
            };
        }

        if (row.kind === 'deploy') {
            if (row.build_id) return loadOwnedLive(row.build_id);
            const branch = requestBranch ?? 'unknown';
            const pipelineId = typeof provider?.id === 'string' ? provider.id : undefined;
            if (!pipelineId) {
                return { live: { ...baseMeta(branch, requestEnvironment), status: 'starting', build: null }, pushIds: [] };
            }
            let candidates: ProviderBuild[];
            try {
                candidates = await this.connections.request(connection, async access => {
                    if (this.providers.pipelineWorkflows) {
                        return this.providers.pipelineWorkflows(pipelineId, providerProject(project), access);
                    }
                    const listed = await this.providers.builds(providerProject(project), access);
                    return listed.filter(item =>
                        (pipelineNumber !== undefined && item.buildNumber === pipelineNumber)
                        || (requestBranch !== undefined && item.branch === requestBranch),
                    );
                });
            } catch (error) {
                if (error instanceof ProviderError && error.status === 404) {
                    return { live: { ...baseMeta(branch, requestEnvironment), status: 'starting', build: null }, pushIds: [] };
                }
                throw error;
            }
            if (!candidates.length) {
                return { live: { ...baseMeta(branch, requestEnvironment), status: 'starting', build: null }, pushIds: [] };
            }
            const now = new Date();
            const scoped = candidates.map(item => ({
                ...item,
                projectId: project.id,
                projectName: project.name,
                ...(requestEnvironment && !item.environment ? { environment: requestEnvironment } : {}),
            }));
            const persisted = await this.db.transaction(async tx => {
                const currentProject = await one<Project>(tx, 'SELECT * FROM projects WHERE id=$1 FOR UPDATE', [project.id]);
                if (!currentProject) return null;
                const outcome = await applyObservations(tx, currentProject, accountId, scoped.map(build => ({ build, at: now })), {
                    receivedAt: now,
                    notifyDevices: false,
                    connectionLabel: connection.label,
                });
                const chosen = outcome.observedBuilds.find(item =>
                    requestEnvironment && item.environment?.toLowerCase() === requestEnvironment.toLowerCase(),
                ) ?? outcome.observedBuilds.find(item => !terminal(item.status)) ?? outcome.observedBuilds[0];
                if (chosen) {
                    await tx.query('UPDATE actions SET build_id=$2 WHERE id=$1 AND build_id IS NULL', [row.id, chosen.id]);
                }
                return { chosen, pushIds: outcome.pushIds };
            });
            if (!persisted?.chosen) {
                return { live: { ...baseMeta(branch, requestEnvironment), status: 'starting', build: null }, pushIds: [] };
            }
            const autoApproveArmed = await this.isAutoApproveArmed(accountId, persisted.chosen.id);
            return {
                live: {
                    ...baseMeta(persisted.chosen.branch, persisted.chosen.environment ?? requestEnvironment),
                    status: 'ready',
                    build: { ...persisted.chosen, autoApproveArmed, updatedAt: now.toISOString() },
                },
                pushIds: persisted.pushIds,
            };
        }

        return { live: { ...baseMeta(requestBranch ?? 'unknown', requestEnvironment), status: row.status, build: null }, pushIds: [] };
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
        let currentBuild: Build = build;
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
                const now = new Date();
                const transitioned = applyApprovedGate({ ...currentBuild, remoteId: row.remote_id }, gateId, now);
                const nextBuild: Build = {
                    ...currentBuild,
                    status: transitioned.status,
                    jobs: transitioned.jobs,
                    availableActions: transitioned.availableActions,
                    updatedAt: now.toISOString(),
                };
                await tx.query('UPDATE auto_approvals SET approved_gate_ids=array_append(approved_gate_ids,$2) WHERE build_id=$1 AND NOT ($2=ANY(approved_gate_ids))', [row.build_id, gateId]);
                await tx.query('UPDATE builds SET status=$2,data=$3,observed_at=$4,source_at=GREATEST(COALESCE(source_at,$4),$4) WHERE id=$1', [row.build_id, nextBuild.status, JSON.stringify(nextBuild), now]);
                await tx.query('UPDATE projects SET next_poll_at=now() WHERE id=$1', [project.id]);
                const account = await one<{ preferences: Preferences }>(tx, 'SELECT preferences FROM accounts WHERE id=$1', [accountId]);
                const devices = await tx.query<{ id: string; token: string; environment: PushEnvironment; platform: string }>('SELECT id,token,environment,platform FROM devices WHERE account_id=$1', [accountId]);
                const activities = await tx.query<{ id: string; token: string; environment: PushEnvironment }>(
                    'SELECT id,token,environment FROM live_activities WHERE account_id=$1 AND build_id=$2 AND expires_at>now()',
                    [accountId, build.id],
                );
                const outgoing: { id: string; event_id: string | null; target_id: string; target_kind: 'device' | 'activity'; token: string; environment: PushEnvironment; payload: unknown }[] = [];
                let eventId: string | null = null;
                if (account?.preferences.approval && devices.rows.length) {
                    eventId = randomUUID();
                    const occurredAt = now.toISOString();
                    await tx.query('INSERT INTO events(id,account_id,build_id,status,occurred_at,data) VALUES($1,$2,$3,$4,$5,$6)', [
                        eventId, accountId, build.id, nextBuild.status, occurredAt,
                        JSON.stringify({ id: eventId, buildId: build.id, projectName: project.name, branch: build.branch, status: nextBuild.status, occurredAt }),
                    ]);
                    for (const device of devices.rows) {
                        outgoing.push({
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
                        });
                    }
                } else {
                    for (const device of devices.rows) {
                        if (device.platform === 'macos') {
                            outgoing.push({
                                id: randomUUID(), event_id: null, target_id: device.id, target_kind: 'device',
                                token: device.token, environment: device.environment,
                                payload: { aps: { 'content-available': 1 }, sync: true },
                            });
                        }
                    }
                }
                for (const activity of activities.rows) {
                    outgoing.push({
                        id: randomUUID(), event_id: eventId, target_id: activity.id, target_kind: 'activity',
                        token: activity.token, environment: activity.environment,
                        payload: livePayload(nextBuild, Math.floor(now.getTime() / 1000)),
                    });
                }
                currentBuild = nextBuild;
                if (!outgoing.length) return [] as string[];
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

export async function expireInterruptedActions(db: Query) {
    await db.query("UPDATE actions SET status='uncertain',error='Worker interrupted; verify the provider outcome before retrying.' WHERE status='pending' AND created_at<now()-interval '5 minutes'");
}
