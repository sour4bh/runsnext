import http2 from 'node:http2';
import { createHash } from 'node:crypto';
import { importPKCS8, SignJWT } from 'jose';
import { required } from './environment.js';
import type { Push, PushEnvironment, PushResult } from './types.js';

const tokens: Partial<Record<PushEnvironment, { value: string; created: number; credential: string }>> = {};
async function token(environment: PushEnvironment) {
    const productionOverride = environment === 'production' &&
        (process.env.APNS_PRODUCTION_KEY_ID !== undefined || process.env.APNS_PRODUCTION_PRIVATE_KEY !== undefined);
    const prefix = productionOverride ? 'APNS_PRODUCTION' : 'APNS';
    const keyId = required(`${prefix}_KEY_ID`);
    const privateKey = required(`${prefix}_PRIVATE_KEY`);
    const teamId = required('APPLE_TEAM_ID');
    const credential = createHash('sha256').update(JSON.stringify([keyId, privateKey, teamId])).digest('hex');
    const cached = tokens[environment];
    if (cached?.credential === credential && Date.now() - cached.created < 45 * 60000) return cached.value;
    const key = await importPKCS8(privateKey, 'ES256');
    const value = await new SignJWT({}).setProtectedHeader({ alg: 'ES256', kid: keyId })
        .setIssuer(teamId).setIssuedAt().sign(key);
    tokens[environment] = { value, created: Date.now(), credential };
    return value;
}
export async function sendAPNs(push: Push): Promise<PushResult> {
    const authorization = `bearer ${await token(push.environment)}`;
    const bundle = required('APNS_BUNDLE_ID');
    const host = push.environment === 'sandbox' ? 'api.sandbox.push.apple.com' : 'api.push.apple.com';
    return new Promise((resolve, reject) => {
        const client = http2.connect(`https://${host}`);
        let settled = false;
        const finish = (error?: Error, result?: PushResult) => {
            if (settled) return;
            settled = true;
            client.destroy();
            if (error) reject(error); else resolve(result!);
        };
        client.on('error', error => finish(error));
        client.setTimeout(15000, () => finish(new Error('APNs timeout')));
        const isBackground = push.target_kind === 'device' && !push.payload.aps?.alert && push.payload.aps?.['content-available'] === 1;
        const request = client.request({ ':method': 'POST', ':path': `/3/device/${push.token}`, authorization,
            'apns-topic': push.target_kind === 'activity' ? `${bundle}.push-type.liveactivity` : bundle,
            'apns-push-type': isBackground ? 'background' : (push.target_kind === 'activity' ? 'liveactivity' : 'alert'),
            'apns-priority': isBackground || (push.target_kind === 'activity' && push.payload.aps?.event !== 'end') ? '5' : '10',
            'apns-id': push.id,
            'apns-collapse-id': isBackground ? 'workspace-sync' : (push.target_kind === 'activity' ? push.target_id : push.id),
            'apns-expiration': String(Math.floor(Date.now() / 1000) + 3600),
        });
        let status = 500, body = '';
        request.on('response', headers => { status = Number(headers[':status']); });
        request.on('data', data => { body += data.toString(); });
        request.on('error', error => finish(error));
        request.on('end', () => {
            let reason: string | undefined;
            try { reason = body ? JSON.parse(body).reason : undefined; } catch { reason = 'InvalidAPNsResponse'; }
            finish(undefined, { status, reason });
        });
        request.end(JSON.stringify(push.payload));
    });
}
