import { randomUUID } from 'node:crypto';
import type { Database, Query } from './storage.js';
import { one } from './storage.js';
import { terminal, type Build, type DevicePlatform, type Preferences, type Push, type PushEnvironment, type PushPayload, type PushSender, type Status } from './types.js';

type Registration = { id: string; token: string; environment: PushEnvironment };
type DeviceRegistration = Registration & { platform: DevicePlatform };

const alertPreferences: Partial<Record<Status, keyof Preferences>> = { success: 'success', failed: 'failure', approval: 'approval', running: 'started' };
export function wantsAlert(status: Status, preferences: Preferences) {
    const preference = alertPreferences[status];
    return preference ? preferences[preference] : false;
}

export function livePayload(build: Build, timestamp: number) {
    const done = terminal(build.status);
    return { aps: { timestamp, event: done ? 'end' : 'update',
        'content-state': { status: build.status, branch: build.branch, projectName: build.projectName, updatedAt: timestamp },
        ...(done ? { 'dismissal-date': timestamp + 1800 } : { 'stale-date': timestamp + 180 }),
    } };
}

export async function notifyBuilds(tx: Query, changes: { build: Build; eventId: string | null }[], accountId: string,
    preferences: Preferences | undefined, observedAt: Date, syncWorkspace = false): Promise<string[]> {
    if (!changes.length && !syncWorkspace) return [];
    const outgoing: { id: string; event_id: string | null; target_id: string; target_kind: Push['target_kind']; token: string;
        environment: PushEnvironment; payload: PushPayload }[] = [];
    function add(eventId: string | null, target: Registration, kind: Push['target_kind'], payload: PushPayload) {
        outgoing.push({ id: randomUUID(), event_id: eventId, target_id: target.id, target_kind: kind,
            token: target.token, environment: target.environment, payload });
    }
    const alerts = changes.filter(({ build, eventId }) => preferences && eventId &&
        (wantsAlert(build.status, preferences) || (build.provider === 'vercel' && build.status === 'queued' && preferences.started)));
    if (alerts.length || syncWorkspace) {
        const devices = await tx.query<DeviceRegistration>('SELECT id,token,environment,platform FROM devices WHERE account_id=$1', [accountId]);
        const alertedDevices = new Set<string>();
        for (const { build, eventId } of alerts) for (const device of devices.rows) {
            alertedDevices.add(device.id);
            add(eventId, device, 'device', {
                aps: {
                    alert: { title: `${build.projectName}: ${build.status}`, body: build.branch },
                    sound: 'default',
                    'thread-id': build.projectId,
                    ...(device.platform === 'macos' ? { 'content-available': 1 } : {}),
                },
                buildId: build.id, url: `runsnext://build?id=${encodeURIComponent(build.id)}`,
            });
        }
        if (syncWorkspace) {
            for (const device of devices.rows) {
                if (device.platform === 'macos' && !alertedDevices.has(device.id)) {
                    add(null, device, 'device', { aps: { 'content-available': 1 }, sync: true });
                }
            }
        }
    }
    const byId = new Map(changes.map(change => [change.build.id, change]));
    const activities = await tx.query<Registration & { build_id: string }>(`SELECT id,token,environment,build_id FROM live_activities
        WHERE account_id=$1 AND build_id=ANY($2::uuid[]) AND expires_at>now()`, [accountId, [...byId.keys()]]);
    for (const activity of activities.rows) {
        const { build, eventId } = byId.get(activity.build_id)!;
        add(eventId, activity, 'activity', livePayload(build, Math.floor(observedAt.getTime() / 1000)));
    }
    if (!outgoing.length) return [];
    const rows = await tx.query<{ id: string }>(`INSERT INTO outbox(id,account_id,event_id,target_id,target_kind,token,environment,payload)
        SELECT id,$1,event_id,target_id,target_kind,token,environment,payload FROM jsonb_to_recordset($2::jsonb)
        AS jobs(id uuid,event_id uuid,target_id text,target_kind text,token text,environment text,payload jsonb)
        ON CONFLICT DO NOTHING RETURNING id`, [accountId, JSON.stringify(outgoing)]);
    return rows.rows.map(row => row.id);
}

export async function readyPushes(db: Query) {
    return (await db.query<{ id: string }>('SELECT id FROM outbox WHERE delivered_at IS NULL AND attempts<10 AND next_attempt_at<=now() AND (lease_until IS NULL OR lease_until<now()) ORDER BY next_attempt_at LIMIT 500')).rows;
}

export async function deliverPush(db: Database, id: string, send: PushSender): Promise<number | undefined> {
    const push = await one<Push>(db, `UPDATE outbox SET lease_until=now()+interval '1 minute',attempts=attempts+1
        WHERE id=$1 AND delivered_at IS NULL AND attempts<10 AND next_attempt_at<=now() AND (lease_until IS NULL OR lease_until<now()) RETURNING *`, [id]);
    if (!push) {
        const pending = await one<{ next_at: Date }>(db, `SELECT GREATEST(next_attempt_at,COALESCE(lease_until,now())) AS next_at
            FROM outbox WHERE id=$1 AND delivered_at IS NULL AND attempts<10`, [id]);
        return pending ? Math.max(1, Math.ceil((new Date(pending.next_at).getTime() - Date.now()) / 1000)) : undefined;
    }
    // Registrations can be removed or rotated after this push was queued.
    const table = push.target_kind === 'activity' ? 'live_activities' : 'devices';
    const target = await one(db, `SELECT id FROM ${table} WHERE id=$1 AND account_id=$2 AND token=$3 AND environment=$4`, [push.target_id, push.account_id, push.token, push.environment]);
    if (!target) {
        await db.query('UPDATE outbox SET delivered_at=now(),lease_until=NULL WHERE id=$1', [id]);
        return;
    }
    try {
        const result = await send(push);
        const invalid = result.status === 410 || ['BadDeviceToken', 'Unregistered', 'DeviceTokenNotForTopic'].includes(result.reason ?? '');
        if (result.status === 200 || invalid) {
            await db.transaction(async tx => {
                await tx.query('UPDATE outbox SET delivered_at=now(),lease_until=NULL,last_error=$2 WHERE id=$1', [id, result.reason ?? null]);
                if (invalid || (push.target_kind === 'activity' && push.payload.aps?.event === 'end')) {
                    await tx.query(`DELETE FROM ${table} WHERE id=$1 AND account_id=$2 AND token=$3`, [push.target_id, push.account_id, push.token]);
                }
            });
            return;
        }
        throw new Error(result.reason ?? `APNs ${result.status}`);
    } catch (error) {
        const delay = Math.min(3600, 30 * 2 ** Math.min(push.attempts, 7));
        await db.query('UPDATE outbox SET lease_until=NULL,last_error=$2,next_attempt_at=$3 WHERE id=$1', [id,
            error instanceof Error ? error.message.slice(0, 120) : 'Delivery failed', new Date(Date.now() + delay * 1000)]);
        return push.attempts < 10 ? delay : undefined;
    }
}
