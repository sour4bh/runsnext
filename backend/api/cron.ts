import { database } from '../src/db.js';
import { required } from '../src/environment.js';
import { safeEqual } from '../src/crypto.js';
import { dispatch } from '../src/jobs.js';
import { enqueue } from '../src/queue.js';
import { pollingPolicy } from '../src/polling.js';
import { cutoverReadiness } from '../src/webhooks.js';

export default { fetch: async (request: Request) => {
    if (!safeEqual(request.headers.get('authorization') ?? '', `Bearer ${required('CRON_SECRET')}`)) return new Response('Unauthorized', { status: 401 });
    if (new URL(request.url).searchParams.get('check') === 'cutover') return Response.json(await cutoverReadiness(database()));
    if (!pollingPolicy().server) return new Response(null, { status: 204 });
    return Response.json(await dispatch(database(), enqueue));
} };
