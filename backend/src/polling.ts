// Existing installations keep their current schedule until a device has checked every fallback watch.
export function pollingPolicy() {
    switch (process.env.RUNSNEXT_LEGACY_POLLING) {
        case undefined:
        case '1': return { server: true, device: false };
        case 'transition': return { server: true, device: true };
        case 'device': return { server: false, device: true };
        case '0': return { server: false, device: false };
        default: throw new Error('RUNSNEXT_LEGACY_POLLING must be 1, transition, device or 0');
    }
}

export function fallbackMonitoring() {
    const { server, device } = pollingPolicy();
    return server || device ? 'legacy' : 'manual';
}

// Device mode also replaces the hourly provider check and the delayed deployment checks.
export function deviceOnly() {
    const { server, device } = pollingPolicy();
    return device && !server;
}
