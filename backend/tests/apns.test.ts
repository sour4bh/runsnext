import { randomUUID } from 'node:crypto';
import { decodeProtectedHeader, exportPKCS8, generateKeyPair, jwtVerify } from 'jose';
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { sendAPNs } from '../src/apns.js';
import type { Push, PushEnvironment } from '../src/types.js';

const transport = vi.hoisted(() => ({ requests: [] as { origin: string; headers: Record<string, string> }[] }));
vi.mock('node:http2', async () => {
    const { EventEmitter } = await import('node:events');
    return { default: { connect: (origin: string) => Object.assign(new EventEmitter(), {
        setTimeout: vi.fn(),
        destroy: vi.fn(),
        request: (headers: Record<string, string>) => {
            transport.requests.push({ origin, headers });
            const request = Object.assign(new EventEmitter(), {
                end: () => queueMicrotask(() => {
                    request.emit('response', { ':status': 200 });
                    request.emit('end');
                }),
            });
            return request;
        },
    }) } };
});

type KeyPair = Awaited<ReturnType<typeof generateKeyPair>>;
let sandbox: KeyPair, production: KeyPair, rotated: KeyPair;
let sandboxPEM: string, productionPEM: string, rotatedPEM: string;

beforeAll(async () => {
    const createKey = () => generateKeyPair('ES256', { extractable: true });
    [sandbox, production, rotated] = await Promise.all([createKey(), createKey(), createKey()]);
    [sandboxPEM, productionPEM, rotatedPEM] = await Promise.all([
        exportPKCS8(sandbox.privateKey), exportPKCS8(production.privateKey), exportPKCS8(rotated.privateKey),
    ]);
});
beforeEach(() => {
    transport.requests.length = 0;
    vi.stubEnv('APPLE_TEAM_ID', 'TESTTEAM01');
    vi.stubEnv('APNS_BUNDLE_ID', 'com.example.runsnext');
    vi.stubEnv('APNS_KEY_ID', 'SANDBOX001');
    vi.stubEnv('APNS_PRIVATE_KEY', sandboxPEM);
    vi.stubEnv('APNS_PRODUCTION_KEY_ID', undefined);
    vi.stubEnv('APNS_PRODUCTION_PRIVATE_KEY', undefined);
});
afterEach(() => vi.unstubAllEnvs());

function push(environment: PushEnvironment): Push {
    return { id: randomUUID(), account_id: 'account', target_id: 'phone', target_kind: 'device',
        token: 'a'.repeat(64), environment, attempts: 1, payload: { aps: { alert: 'Test' } } };
}

async function verifyRequest(index: number, keyId: string, pair: KeyPair, environment: PushEnvironment) {
    const request = transport.requests[index]!;
    expect(request.origin).toBe(environment === 'sandbox' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com');
    const jwt = request.headers.authorization!.slice('bearer '.length);
    expect(decodeProtectedHeader(jwt)).toMatchObject({ alg: 'ES256', kid: keyId });
    const result = await jwtVerify(jwt, pair.publicKey, { algorithms: ['ES256'], issuer: 'TESTTEAM01' });
    expect(result.payload.iat).toBeTypeOf('number');
}

describe('APNs signing environments', () => {
    it('uses the existing credential for either environment when no override is configured', async () => {
        expect(await sendAPNs(push('sandbox'))).toEqual({ status: 200, reason: undefined });
        expect(await sendAPNs(push('production'))).toEqual({ status: 200, reason: undefined });
        await verifyRequest(0, 'SANDBOX001', sandbox, 'sandbox');
        await verifyRequest(1, 'SANDBOX001', sandbox, 'production');
    });

    it('keeps Sandbox and Production signatures separate when sends are interleaved', async () => {
        vi.stubEnv('APNS_PRODUCTION_KEY_ID', 'PRODKEY001');
        vi.stubEnv('APNS_PRODUCTION_PRIVATE_KEY', productionPEM);
        for (const environment of ['sandbox', 'production', 'sandbox', 'production'] as const) await sendAPNs(push(environment));
        await verifyRequest(0, 'SANDBOX001', sandbox, 'sandbox');
        await verifyRequest(1, 'PRODKEY001', production, 'production');
        await verifyRequest(2, 'SANDBOX001', sandbox, 'sandbox');
        await verifyRequest(3, 'PRODKEY001', production, 'production');
    });

    it.each(['APNS_PRODUCTION_KEY_ID', 'APNS_PRODUCTION_PRIVATE_KEY'])('rejects an incomplete override when %s is missing', async missing => {
        vi.stubEnv('APNS_PRODUCTION_KEY_ID', 'PRODKEY001');
        vi.stubEnv('APNS_PRODUCTION_PRIVATE_KEY', productionPEM);
        vi.stubEnv(missing, undefined);
        await expect(sendAPNs(push('production'))).rejects.toThrow(`${missing} is required`);
        expect(transport.requests).toHaveLength(0);
        await sendAPNs(push('sandbox'));
        await verifyRequest(0, 'SANDBOX001', sandbox, 'sandbox');
    });

    it('does not reuse a cached token after the selected signing material changes', async () => {
        vi.stubEnv('APNS_PRODUCTION_KEY_ID', 'PRODKEY001');
        vi.stubEnv('APNS_PRODUCTION_PRIVATE_KEY', productionPEM);
        await sendAPNs(push('production'));
        vi.stubEnv('APNS_PRODUCTION_PRIVATE_KEY', rotatedPEM);
        await sendAPNs(push('production'));
        await verifyRequest(0, 'PRODKEY001', production, 'production');
        await verifyRequest(1, 'PRODKEY001', rotated, 'production');
    });

    it('uses background push-type, priority 5, and workspace-sync collapse id for silent pushes', async () => {
        const silent: Push = {
            ...push('production'),
            payload: { aps: { 'content-available': 1 }, sync: true },
        };
        expect(await sendAPNs(silent)).toEqual({ status: 200, reason: undefined });
        expect(transport.requests[0]!.headers).toMatchObject({
            'apns-push-type': 'background',
            'apns-priority': '5',
            'apns-collapse-id': 'workspace-sync',
        });

        const macAlert: Push = {
            ...push('production'),
            payload: { aps: { alert: { title: 'api: failed', body: 'main' }, sound: 'default', 'content-available': 1 } },
        };
        expect(await sendAPNs(macAlert)).toEqual({ status: 200, reason: undefined });
        expect(transport.requests[1]!.headers).toMatchObject({
            'apns-push-type': 'alert',
            'apns-priority': '10',
            'apns-collapse-id': macAlert.id,
        });
    });
});
