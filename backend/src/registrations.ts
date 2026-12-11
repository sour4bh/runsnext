import type { Database } from './storage.js';
import { one } from './storage.js';
import { hash, opaqueToken } from './crypto.js';
import type { Connections } from './connections.js';
import { ApiError, type DevicePlatform, type PushEnvironment } from './types.js';

export interface Registration { token: string; environment: PushEnvironment; platform?: DevicePlatform }

export class Registrations {
    constructor(private db: Database, private connections: Connections) {}

    async widgetAccount(token: string) {
        const owner = await one<{ account_id: string }>(this.db, 'SELECT account_id FROM widget_tokens WHERE token_hash=$1 AND expires_at>now()', [hash(token)]);
        if (!owner) throw new ApiError(401, 'widget_session_expired', 'Open the app to refresh this widget.');
        return owner.account_id;
    }

    async issueWidgetToken(accountId: string, deviceId: string) {
        const token = opaqueToken();
        await this.db.query(`INSERT INTO widget_tokens(account_id,device_id,token_hash) VALUES($1,$2,$3)
            ON CONFLICT(account_id,device_id) DO UPDATE SET token_hash=EXCLUDED.token_hash,expires_at=now()+interval '90 days'`, [accountId, deviceId, hash(token)]);
        return { token };
    }

    async device(accountId: string, deviceId: string, registration: Registration) {
        const platform = registration.platform ?? 'ios';
        await this.db.transaction(async tx => {
            await tx.query('DELETE FROM devices WHERE token=$1 AND environment=$2 AND account_id<>$3', [registration.token, registration.environment, accountId]);
            await tx.query(`INSERT INTO devices(id,account_id,token,environment,platform) VALUES($1,$2,$3,$4,$5)
                ON CONFLICT(account_id,id) DO UPDATE SET token=EXCLUDED.token,environment=EXCLUDED.environment,platform=EXCLUDED.platform,updated_at=now()
                WHERE (devices.token, devices.environment, devices.platform) IS DISTINCT FROM (EXCLUDED.token, EXCLUDED.environment, EXCLUDED.platform)`,
                [deviceId, accountId, registration.token, registration.environment, platform]);
        });
    }

    async removeDevice(accountId: string, deviceId: string) {
        await this.db.query('DELETE FROM widget_tokens WHERE device_id=$1 AND account_id=$2', [deviceId, accountId]);
        await this.db.query('DELETE FROM devices WHERE id=$1 AND account_id=$2', [deviceId, accountId]);
    }

    async activity(accountId: string, activityId: string, buildId: string, registration: Registration) {
        await this.connections.ownedBuild(accountId, buildId);
        await this.db.query(`INSERT INTO live_activities(id,account_id,build_id,token,environment) VALUES($1,$2,$3,$4,$5)
            ON CONFLICT(account_id,id) DO UPDATE SET token=EXCLUDED.token,environment=EXCLUDED.environment`, [activityId, accountId, buildId, registration.token, registration.environment]);
    }

    async removeActivity(accountId: string, activityId: string) {
        await this.db.query('DELETE FROM live_activities WHERE id=$1 AND account_id=$2', [activityId, accountId]);
    }
}
