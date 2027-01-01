import { historyRetentionDays, type Database } from './storage.js';
import type { ProviderClient } from './providers/contracts.js';
import { pollProject } from './monitor.js';
import { deviceOnly, pollingPolicy } from './polling.js';
import { deliverPush, readyPushes } from './notifications.js';
import { expireInterruptedActions } from './actions.js';
import { resolveAppVersions } from './app-versions.js';
import { ProviderError, terminalStatuses, type PushSender } from './types.js';
import { publishPushIds, Webhooks } from './webhooks.js';

export type WorkKind = 'poll' | 'push' | 'event';
export type Enqueue = (kind: WorkKind, id: string, key: string, delaySeconds?: number) => Promise<void>;
export class RetryWork extends Error {
    constructor(public seconds: number) { super('Work should be retried after its backoff.'); }
}

export async function dispatchPushes(db: Database, enqueue: Enqueue) {
    const pushes = await readyPushes(db);
    await publishPushIds(pushes.map(push => push.id), enqueue);
    return pushes.length;
}

export async function runPollJob(db: Database, providers: ProviderClient, projectId: string, enqueue: Enqueue) {
    await publishPushIds(await pollProject(db, providers, projectId), enqueue);
}

// The event job processes one delivery: one event for one subscribed project. A retry delays only that delivery.
export async function runEventJob(db: Database, providers: ProviderClient, deliveryId: string, enqueue: Enqueue) {
    try {
        await publishPushIds(await new Webhooks(db, providers).process(deliveryId), enqueue);
    } catch (error) {
        if (error instanceof ProviderError) {
            await db.query(`UPDATE webhook_deliveries SET next_attempt_at=now()+$2*interval '1 second'
                WHERE id=$1 AND processed_at IS NULL AND next_attempt_at<=now()`, [deliveryId, error.retryAfter]);
            throw new RetryWork(error.retryAfter);
        }
        throw error;
    }
}

export async function runPushJob(db: Database, pushId: string, send: PushSender) {
    const retry = await deliverPush(db, pushId, send);
    if (retry !== undefined) throw new RetryWork(retry);
}

export async function dispatch(db: Database, enqueue: Enqueue) {
    if (!pollingPolicy().server) return { projects: 0, notifications: 0 };
    const minute = Math.floor(Date.now() / 60000);
    const projects = await db.query<{ id: string }>(`SELECT p.id FROM projects p JOIN connections c ON c.id=p.connection_id
        WHERE p.watched AND p.monitoring_mode='legacy' AND NOT c.needs_reconnect AND p.next_poll_at<=now()
        AND (p.lease_until IS NULL OR p.lease_until<now()) ORDER BY p.next_poll_at LIMIT 200`);
    for (const project of projects.rows) await enqueue('poll', project.id, `poll:${project.id}:${minute}`);
    return { projects: projects.rows.length, notifications: 0 };
}

export async function recover(db: Database, enqueue: Enqueue) {
    const bucket = Math.floor(Date.now() / 3600000);
    const events = await db.query<{ id: string }>(`SELECT d.id FROM webhook_deliveries d JOIN webhook_events e ON e.id=d.event_id
        JOIN webhook_sources s ON s.id=e.source_id AND s.generation=e.generation
        WHERE d.processed_at IS NULL AND d.next_attempt_at<=now() AND e.created_at>now()-interval '24 hours'
        ORDER BY d.next_attempt_at LIMIT 500`);
    for (const event of events.rows) await enqueue('event', event.id, `recover:event:${event.id}:${bucket}`);
    // A webhook project hears about a run only through its events. One that was lost, or that switched the
    // project to webhooks and so was not applied, would leave the run active for good. Read those projects again.
    const projects = deviceOnly() ? { rows: [] } : await db.query<{ id: string }>(`UPDATE projects p SET sync_until=GREATEST(COALESCE(p.sync_until,now()),now()+interval '10 minutes')
        FROM connections c WHERE c.id=p.connection_id AND p.watched AND p.monitoring_mode='webhook' AND NOT c.needs_reconnect
        AND EXISTS(SELECT 1 FROM builds b WHERE b.project_id=p.id AND b.status IN ('queued','running') AND b.observed_at<now()-interval '1 hour')
        RETURNING p.id`);
    for (const project of projects.rows) await enqueue('poll', project.id, `recover:poll:${project.id}:${bucket}`);
    const notifications = await dispatchPushes(db, enqueue);
    await expireInterruptedActions(db);
    await resolveAppVersions(db, { forceRefresh: true });
    return { events: events.rows.length, projects: projects.rows.length, notifications };
}

export async function retainRecentHistory(db: Database) {
    // One bounded batch per table; another scheduled run handles any backlog.
    const expiry = `now()-interval '${historyRetentionDays} days'`;
    const tables = [
        ['outbox', 'created_at', `created_at<${expiry}`],
        ['events', 'occurred_at', `occurred_at<${expiry}`],
        ['actions', 'created_at', `created_at<${expiry}`],
        ['builds', 'observed_at', `status=ANY($1::text[]) AND observed_at<${expiry}`],
        // Deleting an event deletes its deliveries.
        ['webhook_events', 'created_at', `created_at<${expiry}`],
        ['live_activities', 'expires_at', 'expires_at<now()'],
        ['oauth_states', 'expires_at', 'expires_at<now()'],
        ['consumed_apple_tokens', 'expires_at', 'expires_at<now()'],
        ['sessions', 'expires_at', 'expires_at<now()'],
        ['widget_tokens', 'expires_at', 'expires_at<now()'],
    ];
    for (const [table, order, where] of tables) {
        await db.query(`DELETE FROM ${table} WHERE ctid IN (SELECT ctid FROM ${table} WHERE ${where} ORDER BY ${order} LIMIT 1000)`,
            table === 'builds' ? [terminalStatuses] : []);
    }
    // Rate-limit counters are small, one per policy and subject, so every expired one goes in one statement.
    await db.query('DELETE FROM rate_limits WHERE expires_at<now()');
}
