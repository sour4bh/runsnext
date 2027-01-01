import { watchLimit } from './connections.js';
import { pollingPolicy } from './polling.js';
import { repositoryProjectRows, repositorySnapshot, type RepositoryProjectRow } from './repositories.js';
import type { Query } from './storage.js';
import { one } from './storage.js';
import { ApiError, type Preferences, type Provider } from './types.js';

export type WorkspacePreferences = Preferences & { productionBranches: string[] };

interface WorkspaceRows {
    connections: { id: string; provider: Provider; label: string; needsReconnect: boolean }[];
    projects: {
        id: string; connectionId: string; provider: Provider; name: string; repository: string | null;
        isWatched: boolean; monitoringMode: 'legacy' | 'webhook' | 'manual'; followMode: 'all' | 'mine';
        sortOrder: number | null;
    }[];
    preferences: WorkspacePreferences;
    armedBuildIds: string[];
    repositoryProjects: RepositoryProjectRow[];
}

// A single statement takes its revision and payload from the same committed snapshot.
// Put all projection subqueries inside CASE so a matching validator skips them.
// Increment the ETag format version when changing the response projection.
const revisionTag = `format('"workspace-5-%s-%s-%s-%s"',a.id,r.revision,$3::text,$4::boolean)`;
const readWorkspace = `
    WITH owner AS MATERIALIZED (
        SELECT a.preferences || jsonb_build_object('productionBranches',to_jsonb(a.production_branches)) AS preferences,
            ${revisionTag} AS etag
        FROM accounts a JOIN workspace_revisions r ON r.account_id=a.id WHERE a.id=$1
    )
    SELECT etag,CASE WHEN NOT ('*'=ANY($2::text[]) OR etag=ANY($2::text[])) THEN
        jsonb_build_object(
            'preferences',preferences,
            'connections',COALESCE((SELECT jsonb_agg(jsonb_build_object(
                'id',id,'provider',provider,'label',label,'needsReconnect',needs_reconnect
            ) ORDER BY created_at,id) FROM connections WHERE account_id=$1),'[]'::jsonb),
            'projects',COALESCE((SELECT jsonb_agg(jsonb_build_object(
                'id',p.id,'connectionId',p.connection_id,'provider',c.provider,'name',p.name,
                'repository',p.repository,'isWatched',p.watched,'monitoringMode',p.monitoring_mode,
                'followMode',p.follow_mode,'sortOrder',p.sort_order
            ) ORDER BY p.sort_order NULLS LAST,p.name,p.id) FROM projects p JOIN connections c ON c.id=p.connection_id WHERE c.account_id=$1),'[]'::jsonb),
            'armedBuildIds',COALESCE((SELECT jsonb_agg(build_id ORDER BY armed_at,build_id)
                FROM auto_approvals WHERE account_id=$1),'[]'::jsonb),
            'repositoryProjects',COALESCE((SELECT jsonb_agg(to_jsonb(project) ORDER BY project.sort_order NULLS LAST,project.name,project.id)
                FROM (${repositoryProjectRows}) project),'[]'::jsonb)
        ) END AS data
    FROM owner`;

const normalizeTag = (value: string) => value.trim().replace(/^W\//, '');

// Compare the caller's snapshot even when another device won the lease. Skip the workspace projection.
export async function workspaceChanged(db: Query, accountId: string, tag?: string) {
    if (!tag) return true;
    const result = await one<{ changed: boolean }>(db, `SELECT ${revisionTag} <> $2 AS changed
        FROM accounts a JOIN workspace_revisions r ON r.account_id=a.id WHERE a.id=$1`,
        [accountId, normalizeTag(tag), String(watchLimit()), pollingPolicy().device]);
    if (!result) throw new ApiError(401, 'session_expired', 'Please sign in again.');
    return result.changed;
}

export async function workspace(db: Query, accountId: string, ifNoneMatch?: string) {
    const validators = (ifNoneMatch ?? '').split(',').map(normalizeTag);
    const limit = watchLimit();
    const devicePolling = pollingPolicy().device;
    const result = await one<{ etag: string; data: WorkspaceRows | null }>(db, readWorkspace, [accountId, validators, String(limit), devicePolling]);
    if (!result) throw new ApiError(401, 'session_expired', 'Please sign in again.');
    if (!result.data) return { etag: result.etag, data: null };

    const { repositoryProjects, ...catalog } = result.data;
    return {
        etag: result.etag,
        data: { ...catalog, watchLimit: limit, devicePolling, repositories: repositorySnapshot(repositoryProjects, 'build') },
    };
}
