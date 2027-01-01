import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import type { Database } from './storage.js';
import { one } from './storage.js';
import { decrypt, encrypt } from './crypto.js';
import type { ProviderAccess, ProviderClient, ProviderProject } from './providers/contracts.js';
import { projectMetadata } from './providers/circle-projects.js';
import { fallbackMonitoring } from './polling.js';
import { ApiError, ProviderError, type Connection, type FollowMode, type Project, type Provider, type StoredBuild } from './types.js';

const uuid = z.string().uuid();
const credentialContext = (accountId: string, connectionId: string) => `provider:${accountId}:${connectionId}`;
export const sealProviderCredential = (token: string, accountId: string, connectionId: string) => encrypt(token, credentialContext(accountId, connectionId));
export const reconnectProjectError = 'Reconnect the provider account.';
const connectionJSON = (connection: Connection) => ({ id: connection.id, provider: connection.provider, label: connection.label, needsReconnect: connection.needs_reconnect });
const projectJSON = (project: Project, provider: Provider) => ({
    id: project.id, connectionId: project.connection_id, provider, name: project.name, repository: project.repository,
    isWatched: project.watched, followMode: project.follow_mode ?? 'all', sortOrder: project.sort_order ?? null,
});
// For a provider call made inside a transaction, which cannot run this module's reconnect bookkeeping.
export const providerAccess = (connection: Connection): ProviderAccess => ({ provider: connection.provider,
    token: decrypt(connection.credential, credentialContext(connection.account_id, connection.id)), scopeId: connection.scope_id });
export const providerProject = (project: Project): ProviderProject => ({ id: project.id, remoteId: project.remote_id, name: project.name, metadata: projectMetadata(project) });
export const watchLimit = () => Number(process.env.MAX_WATCHED_PROJECTS ?? 10);

export interface OwnedProject { project: Project; connection: Connection }
export interface OwnedBuild extends OwnedProject { build: StoredBuild }

export class Connections {
    constructor(private db: Database, private providers: ProviderClient) {}

    async owned(accountId: string, connectionId: string) {
        const connection = await one<Connection>(this.db, 'SELECT * FROM connections WHERE id=$1 AND account_id=$2', [uuid.parse(connectionId), accountId]);
        if (!connection) throw new ApiError(404, 'not_found', 'Connection not found.');
        return connection;
    }

    async ownedProject(accountId: string, projectId: string): Promise<OwnedProject> {
        const project = await one<Project>(this.db, 'SELECT p.* FROM projects p JOIN connections c ON c.id=p.connection_id WHERE p.id=$1 AND c.account_id=$2', [uuid.parse(projectId), accountId]);
        if (!project) throw new ApiError(404, 'not_found', 'Project not found.');
        return { project, connection: await this.owned(accountId, project.connection_id) };
    }

    async ownedBuild(accountId: string, buildId: string): Promise<OwnedBuild> {
        const build = await one<StoredBuild>(this.db, 'SELECT b.* FROM builds b JOIN projects p ON p.id=b.project_id JOIN connections c ON c.id=p.connection_id WHERE b.id=$1 AND c.account_id=$2', [uuid.parse(buildId), accountId]);
        if (!build) throw new ApiError(404, 'not_found', 'Build not found.');
        return { build, ...await this.ownedProject(accountId, build.project_id) };
    }

    async list(accountId: string) {
        return (await this.db.query<Connection>('SELECT * FROM connections WHERE account_id=$1 ORDER BY created_at', [accountId])).rows.map(connectionJSON);
    }

    async add(accountId: string, provider: Provider, token: string, scope?: string) {
        const label = await this.providers.validate(provider, token, scope);
        const connectionId = randomUUID();
        const connection = await one<Connection>(this.db, 'INSERT INTO connections(id,account_id,provider,label,credential,scope_id) VALUES($1,$2,$3,$4,$5,$6) RETURNING *',
            [connectionId, accountId, provider, label, sealProviderCredential(token, accountId, connectionId), scope ?? null]);
        return connectionJSON(connection!);
    }

    async replace(accountId: string, connectionId: string, token: string) {
        const connection = await this.owned(accountId, connectionId);
        const label = await this.providers.validate(connection.provider, token, connection.scope_id);
        const replacement = await this.db.transaction(async tx => {
            const updated = await one<Connection>(tx, `UPDATE connections SET label=$3,credential=$4,needs_reconnect=false
                WHERE id=$1 AND account_id=$2 RETURNING *`,
                [connection.id, accountId, label, sealProviderCredential(token, accountId, connection.id)]);
            if (!updated) throw new ApiError(404, 'not_found', 'Connection not found.');
            await tx.query('UPDATE projects SET next_poll_at=now(),device_checked_at=NULL,failure_count=0,last_error=NULL WHERE connection_id=$1 AND watched', [connection.id]);
            return updated;
        });
        return connectionJSON(replacement);
    }

    async remove(accountId: string, connectionId: string) {
        const connection = await this.owned(accountId, connectionId);
        await this.db.query('DELETE FROM connections WHERE id=$1 AND account_id=$2', [connection.id, accountId]);
    }

    async discoverProjects(accountId: string, connectionId: string) {
        const connection = await this.owned(accountId, connectionId);
        const remote = await this.request(connection, access => this.providers.projects(access));
        // The provider may return the same project more than once across pages or scopes.
        const unique = new Map(remote.map(project => [project.remoteId, project]));
        const candidates = [...unique.values()].map(project => ({
            id: randomUUID(), remote_id: project.remoteId, name: project.name,
            repository: project.repository ?? null, metadata: project.metadata,
        }));
        return this.db.transaction(async tx => {
            const current = await one<Connection>(tx, 'SELECT * FROM connections WHERE id=$1 AND account_id=$2 FOR SHARE', [connection.id, accountId]);
            if (!current) throw new ApiError(404, 'not_found', 'Connection not found.');
            if (current.credential !== connection.credential || current.provider !== connection.provider || current.scope_id !== connection.scope_id) {
                throw new ApiError(409, 'connection_changed', 'The provider connection changed. Refresh projects again.');
            }
            for (let start = 0; start < candidates.length; start += 250) {
                await tx.query(`INSERT INTO projects(id,connection_id,remote_id,name,repository,metadata)
                    SELECT candidate.id,$1,candidate.remote_id,candidate.name,candidate.repository,candidate.metadata
                    FROM jsonb_to_recordset($2::jsonb) AS candidate(id uuid,remote_id text,name text,repository text,metadata jsonb)
                    ON CONFLICT(connection_id,remote_id) DO UPDATE
                    SET name=EXCLUDED.name,repository=EXCLUDED.repository,metadata=EXCLUDED.metadata
                    WHERE (projects.name,projects.repository,projects.metadata)
                        IS DISTINCT FROM (EXCLUDED.name,EXCLUDED.repository,EXCLUDED.metadata)`,
                    [connection.id, JSON.stringify(candidates.slice(start, start + 250))]);
            }
            const projects = await tx.query<Project>('SELECT * FROM projects WHERE connection_id=$1 ORDER BY sort_order NULLS LAST,name,id', [connection.id]);
            return { items: projects.rows.map(project => projectJSON(project, connection.provider)), watchLimit: watchLimit() };
        });
    }

    async setWatched(accountId: string, projectId: string, watched?: boolean, followMode?: FollowMode) {
        const { project, connection } = await this.ownedProject(accountId, projectId);
        const updated = await this.db.transaction(async tx => {
            await tx.query('SELECT id FROM accounts WHERE id=$1 FOR NO KEY UPDATE', [accountId]);
            const current = await one<Project>(tx, 'SELECT * FROM projects WHERE id=$1 AND connection_id=$2 FOR UPDATE', [project.id, connection.id]);
            if (!current) throw new ApiError(404, 'not_found', 'Project not found.');
            const nextWatched = watched ?? current.watched;
            const nextFollowMode = followMode ?? current.follow_mode ?? 'all';
            if (current.watched === nextWatched && (current.follow_mode ?? 'all') === nextFollowMode) return current;
            if (nextWatched !== current.watched) {
                const count = await one<{ count: string }>(tx, 'SELECT count(*)::text AS count FROM projects p JOIN connections c ON c.id=p.connection_id WHERE c.account_id=$1 AND p.watched AND p.id<>$2', [accountId, project.id]);
                if (nextWatched && Number(count?.count) >= watchLimit()) throw new ApiError(422, 'watch_limit', 'The watched project limit has been reached.');
                await tx.query(`UPDATE projects SET watched=$2,follow_mode=$4,
                    sort_order=CASE WHEN $2 THEN sort_order ELSE NULL END,
                    baseline_at=CASE WHEN $2 AND monitoring_mode='webhook' THEN now() ELSE NULL END,
                    monitoring_since=now(),next_poll_at=now(),lease_id=NULL,lease_until=NULL,
                    monitoring_mode=CASE WHEN $2 AND $3 AND monitoring_mode='legacy' THEN 'manual' ELSE monitoring_mode END
                    WHERE id=$1`, [project.id, nextWatched, fallbackMonitoring() === 'manual', nextFollowMode]);
                if (!nextWatched) {
                    await tx.query('DELETE FROM auto_approvals WHERE project_id=$1', [project.id]);
                    await tx.query('DELETE FROM live_activities WHERE build_id IN (SELECT id FROM builds WHERE project_id=$1)', [project.id]);
                    await tx.query('DELETE FROM outbox WHERE event_id IN (SELECT e.id FROM events e JOIN builds b ON b.id=e.build_id WHERE b.project_id=$1)', [project.id]);
                }
            } else {
                await tx.query('UPDATE projects SET follow_mode=$2 WHERE id=$1', [project.id, nextFollowMode]);
            }
            return { ...current, watched: nextWatched, follow_mode: nextFollowMode, sort_order: nextWatched ? current.sort_order : null };
        });
        return projectJSON(updated, connection.provider);
    }

    async reorderProjects(accountId: string, projectIds: string[]) {
        const parsed = projectIds.map(id => uuid.parse(id));
        if (!parsed.length || new Set(parsed).size !== parsed.length) {
            throw new ApiError(400, 'invalid_request', 'Provide a non-empty list of unique project IDs.');
        }
        return this.db.transaction(async tx => {
            await tx.query('SELECT id FROM accounts WHERE id=$1 FOR NO KEY UPDATE', [accountId]);
            const owned = await tx.query<{ id: string }>(
                `SELECT p.id FROM projects p JOIN connections c ON c.id=p.connection_id
                 WHERE c.account_id=$1 AND p.id=ANY($2::uuid[])`,
                [accountId, parsed],
            );
            if (owned.rows.length !== parsed.length) {
                throw new ApiError(404, 'not_found', 'Project not found.');
            }
            await tx.query(
                `UPDATE projects AS p
                 SET sort_order = ordered.position - 1
                 FROM unnest($1::uuid[]) WITH ORDINALITY AS ordered(id, position)
                 WHERE p.id = ordered.id`,
                [parsed],
            );
            await tx.query(
                `WITH remaining AS (
                     SELECT p.id, ROW_NUMBER() OVER (ORDER BY p.sort_order NULLS LAST, p.name, p.id) AS pos
                     FROM projects p JOIN connections c ON c.id=p.connection_id
                     WHERE c.account_id=$1 AND p.watched AND NOT (p.id = ANY($2::uuid[]))
                 )
                 UPDATE projects p SET sort_order = $3 + remaining.pos - 1
                 FROM remaining WHERE p.id = remaining.id`,
                [accountId, parsed, parsed.length],
            );
            return { projectIds: parsed };
        });
    }

    async detail(owned: OwnedBuild) {
        return this.request(owned.connection, async access => {
            const detail = await this.providers.detail(owned.build.remote_id, providerProject(owned.project), access);
            if (owned.connection.provider === 'circleci' && owned.connection.needs_reconnect &&
                await this.circleCIIdentity(access) === 'valid') {
                await this.resumeCircleCI(owned.connection, access.token);
            }
            return detail;
        });
    }

    private async resumeCircleCI(connection: Connection, token: string) {
        // Re-seal the proven token so failures already in flight with the old ciphertext cannot pause it again.
        const credential = sealProviderCredential(token, connection.account_id, connection.id);
        await this.db.transaction(async tx => {
            const resumed = await one(tx, `UPDATE connections SET credential=$4,needs_reconnect=false
                WHERE id=$1 AND account_id=$2 AND credential=$3 AND needs_reconnect RETURNING id`,
                [connection.id, connection.account_id, connection.credential, credential]);
            if (!resumed) return;
            await tx.query(`UPDATE projects SET next_poll_at=now(),failure_count=0,last_error=NULL
                WHERE connection_id=$1 AND watched AND last_error=$2`, [connection.id, reconnectProjectError]);
        });
    }

    // Webhook run reads can receive permission errors for an individual subscriber's project.
    async request<T>(connection: Connection, operation: (access: ProviderAccess) => Promise<T>, runRead = false): Promise<T> {
        const access = providerAccess(connection);
        try {
            return await operation(access);
        } catch (error) {
            if (!(error instanceof ProviderError)) throw error;
            const failure = await this.classifyFailure(access, error, runRead);
            if (failure.requiresReconnect) {
                await this.pauseConnection(connection, access.token, failure.status);
            }
            throw failure;
        }
    }

    private async pauseConnection(connection: Connection, token: string, status: number) {
        // A confirmed CircleCI revocation also invalidates recovery checks on an already paused credential.
        const resealed = connection.provider === 'circleci' ? sealProviderCredential(token, connection.account_id, connection.id) : null;
        const paused = await one<{ resealed: boolean }>(this.db, `UPDATE connections SET needs_reconnect=true,
                credential=CASE WHEN needs_reconnect THEN $4::text ELSE credential END
            WHERE id=$1 AND credential=$2 AND account_id=$3 AND (NOT needs_reconnect OR $4::text IS NOT NULL)
            RETURNING COALESCE(credential=$4::text,false) AS resealed`,
            [connection.id, connection.credential, connection.account_id, resealed]);
        if (paused && !paused.resealed) {
            console.warn('provider_connection_paused', { provider: connection.provider, status });
        }
    }

    private async classifyFailure(access: ProviderAccess, error: ProviderError, runRead: boolean) {
        if (error.status === 403 && (access.provider === 'circleci' || runRead)) {
            return new ProviderError(403, error.retryAfter, error.detail, false);
        }
        if (access.provider !== 'circleci' || error.status !== 401) return error;

        // Only an identity check can confirm that a denied CircleCI request used an invalid token.
        const identity = await this.circleCIIdentity(access);
        if (identity === 'invalid') return error;
        return new ProviderError(identity === 'valid' ? 403 : error.status, error.retryAfter, error.detail, false);
    }

    private async circleCIIdentity(access: ProviderAccess): Promise<'valid' | 'invalid' | 'unavailable'> {
        try {
            await this.providers.validate(access.provider, access.token, access.scopeId);
            return 'valid';
        } catch (error) {
            return error instanceof ProviderError && error.status === 401 ? 'invalid' : 'unavailable';
        }
    }
}
