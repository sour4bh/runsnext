// Restores CircleCI workflows that completed while webhook deliveries were lost. Dry run unless --apply is given.
// tsx --env-file-if-exists=.env.local scripts/recover-history.ts --account <uuid> --project <uuid> --workflow <uuid>[,<uuid>...] [--apply]
import { z } from 'zod';
import { database } from '../src/db.js';
import { recoverHistory, recoveryArguments } from '../src/history.js';
import { HTTPProviders } from '../src/providers.js';
import { ApiError, ProviderError } from '../src/types.js';

try {
    const request = recoveryArguments(process.argv.slice(2));
    const report = await recoverHistory(database(), new HTTPProviders(), request);
    // Workflow IDs, outcomes and times only: no credential or provider payload.
    console.info(JSON.stringify(report, null, 2));
    if (!report.apply) console.info('Dry run: nothing was written. Run again with --apply to restore the workflows marked would_restore.');
    process.exit(0);
} catch (error) {
    const code = error instanceof ApiError ? error.code : error instanceof ProviderError ? `provider_${error.status}`
        : error instanceof z.ZodError ? 'invalid_arguments' : 'failed';
    const message = error instanceof z.ZodError ? z.prettifyError(error)
        : error instanceof ApiError || error instanceof ProviderError ? error.message : 'Check the command arguments and database configuration.';
    console.error('recover_history_failed', { code, message });
    process.exit(1);
}
