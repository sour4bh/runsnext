import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import type { Query } from './storage.js';
import { one } from './storage.js';
import { notifyBuilds } from './notifications.js';
import { activeStatuses, terminal, type Build, type Preferences, type Project, type ProviderBuild, type StoredBuild } from './types.js';

export async function reconcileActions(tx: Query, build: Build) {
    // A retry or deployment has no reliable provider-side idempotency lookup.
    await tx.query(`UPDATE actions SET status='succeeded',error=NULL WHERE build_id=$1 AND status IN ('pending','uncertain') AND
        ((kind='cancel' AND $2='canceled') OR (kind='approve' AND request->>'approvalRequestId'=ANY($3::text[])))`,
        [build.id, build.status, build.jobs.filter(job => job.status === 'success' && job.approvalRequestId).map(job => job.approvalRequestId)]);
}

type PreviousBuild = StoredBuild & { source_at: Date | null };
export interface Observation { build: ProviderBuild; at: Date }

function acceptsObservation(previous: PreviousBuild | undefined, next: Observation) {
    if (!previous) return true;
    const old = previous.data, updated = next.build;
    if (terminal(old.status) && !terminal(updated.status)) return false;
    if (old.status !== 'queued' && updated.status === 'queued') return false;
    if (terminal(updated.status) && !terminal(old.status)) return true;
    if (terminal(old.status) && old.finishedAt && updated.finishedAt) {
        const difference = Date.parse(updated.finishedAt) - Date.parse(old.finishedAt);
        if (difference < 0 || (difference === 0 && old.status !== updated.status)) return false;
    }
    return !previous.source_at || next.at >= new Date(previous.source_at);
}

export async function applyObservations(tx: Query, project: Project, accountId: string, incoming: Observation[], options: {
    notifyDevices: boolean;
    receivedAt: Date;
    eventAt?: Date;
    // A completion hook may carry no jobs. Keep the most recent job details from a provider read.
    partialBuild?: boolean;
    legacyHeartbeat?: boolean;
    connectionLabel?: string;
    // For a history import, keep each completion time. Never overwrite a stored run or trigger an action.
    historyOnly?: boolean;
}): Promise<{ pushIds: string[]; changed: boolean; observedBuilds: Build[] }> {
    if (!incoming.length) return { pushIds: [], changed: false, observedBuilds: [] };
    const previous = await tx.query<PreviousBuild>(`SELECT id,remote_id,status,data,source_at FROM builds
        WHERE project_id=$1 AND remote_id=ANY($2::text[])`, [project.id, incoming.map(item => item.build.remoteId)]);
    const byRemoteId = new Map(previous.rows.map(row => [row.remote_id, row]));
    const writes: { remote_id: string; id: string; status: Build['status']; data: Build; observed_at: Date; source_at: Date }[] = [];
    const events: { id: string; build_id: string; status: Build['status']; occurred_at: Date; data: unknown }[] = [];
    const notifications: { build: Build; eventId: string | null }[] = [];
    const observedBuilds: Build[] = [];
    const followMine = project.follow_mode === 'mine' && Boolean(options.connectionLabel);
    const ownerLogin = options.connectionLabel?.toLowerCase();
    for (const item of new Map(incoming.map(item => [item.build.remoteId, item])).values()) {
        const { remoteId, ...fields } = item.build;
        const old = byRemoteId.get(remoteId);
        if ((options.historyOnly && old) || !acceptsObservation(old, item)) continue;
        const observedAt = options.historyOnly ? item.at : options.receivedAt;
        const serializedFields: Omit<Build, 'id'> = JSON.parse(JSON.stringify(fields));
        const build: Build = { ...serializedFields, id: old?.id ?? randomUUID(), updatedAt: old?.data.updatedAt ?? observedAt.toISOString() };
        if (options.partialBuild && old) {
            if (build.branch === 'unknown') build.branch = old.data.branch;
            for (const key of ['startedAt', 'finishedAt', 'commit', 'commitMessage', 'author', 'url',
                'workflowName', 'buildNumber', 'pullRequestNumber', 'pullRequestTitle', 'pullRequestUrl',
                'previewUrl', 'environment'] as const) {
                const value = old.data[key];
                if (build[key] === undefined && value !== undefined) (build as unknown as Record<string, unknown>)[key] = value;
            }
            if (!build.jobs.length) build.jobs = old.data.jobs;
        }
        observedBuilds.push(build);
        if (old && isDeepStrictEqual(build, old.data)) {
            if (options.legacyHeartbeat && activeStatuses.includes(build.status)) notifications.push({ build, eventId: null });
            continue;
        }
        build.updatedAt = observedAt.toISOString();
        writes.push({ remote_id: remoteId, id: build.id, status: build.status, data: build, observed_at: observedAt, source_at: item.at });

        let eventId: string | null = null;
        const sourceDate = build.finishedAt ?? build.startedAt;
        const baseline = project.baseline_at ? new Date(project.baseline_at) : undefined;
        const historical = !options.eventAt && !old && sourceDate && baseline && Date.parse(sourceDate) < baseline.getTime();
        const matchesFollowFilter = !followMine || (Boolean(build.author) && build.author!.toLowerCase() === ownerLogin);
        if (old?.status !== build.status && baseline && !historical && (options.eventAt ?? item.at) >= baseline) {
            eventId = randomUUID();
            events.push({ id: eventId, build_id: build.id, status: build.status, occurred_at: observedAt,
                data: { id: eventId, buildId: build.id, projectName: project.name, branch: build.branch, status: build.status, occurredAt: observedAt.toISOString() } });
        }
        if (project.baseline_at && (!old || old.status !== build.status || old.data.branch !== build.branch || old.data.projectName !== build.projectName)) {
            notifications.push({ build, eventId: matchesFollowFilter ? eventId : null });
        }
    }
    if (writes.length) await tx.query(`INSERT INTO builds(id,project_id,remote_id,status,data,observed_at,source_at)
        SELECT id,$1,remote_id,status,data,observed_at,source_at FROM jsonb_to_recordset($2::jsonb)
        AS changes(id uuid,remote_id text,status text,data jsonb,observed_at timestamptz,source_at timestamptz)
        ON CONFLICT(project_id,remote_id) DO UPDATE SET status=EXCLUDED.status,data=EXCLUDED.data,
        observed_at=EXCLUDED.observed_at,source_at=EXCLUDED.source_at`, [project.id, JSON.stringify(writes)]);
    if (events.length) await tx.query(`INSERT INTO events(id,account_id,build_id,status,occurred_at,data)
        SELECT id,$1,build_id,status,occurred_at,data FROM jsonb_to_recordset($2::jsonb) AS changes(id uuid,build_id uuid,status text,occurred_at timestamptz,data jsonb)`,
        [accountId, JSON.stringify(events)]);
    if (options.historyOnly) return { pushIds: [], changed: writes.length > 0, observedBuilds };
    const terminalIds = writes.filter(row => terminal(row.status)).map(row => row.id);
    if (terminalIds.length) {
        await tx.query('DELETE FROM auto_approvals WHERE build_id=ANY($1::uuid[])', [terminalIds]);
    }
    for (const { data } of writes) {
        if (data.status === 'canceled' || data.jobs.some(job => job.status === 'success' && job.approvalRequestId)) await reconcileActions(tx, data);
    }
    const account = options.notifyDevices && events.length
        ? await one<{ preferences: Preferences }>(tx, 'SELECT preferences FROM accounts WHERE id=$1', [accountId])
        : undefined;
    const syncWorkspace = writes.length > 0 && Boolean(project.baseline_at);
    return { pushIds: await notifyBuilds(tx, notifications, accountId, account?.preferences, options.receivedAt, syncWorkspace), changed: writes.length > 0, observedBuilds };
}
