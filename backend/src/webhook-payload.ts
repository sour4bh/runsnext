import { createHmac } from 'node:crypto';
import { z } from 'zod';
import { safeEqual } from './crypto.js';
import { circleProjectMatches, normalizeCircleSlug } from './providers/contracts.js';
import { storedCircleSlug, type StoredProjectRef } from './providers/circle-projects.js';
import { ApiError, type Connection, type Project, type Provider, type ProviderBuild, type Status } from './types.js';

export type HookKind = 'provider' | 'circleci-signal';
// What a shared webhook source knows about the remote project: no account and no project row.
export interface SourceScope { provider: Provider; kind: HookKind; remote_key: string }

// One source per remote project: the normalized slug for CircleCI, the globally unique project id for Vercel.
export function webhookSourceKey(provider: Provider, project: StoredProjectRef) {
    return provider === 'circleci' ? normalizeCircleSlug(storedCircleSlug(project)) : project.remote_id;
}
export type HookEvent = {
    id: string;
    occurredAt: string;
    projectScope: string | null;
    verifiesHook: boolean;
} & ({ build: ProviderBuild } | { detailId: string; expectedStatus?: 'approval' | 'running' });
const text = z.string().min(1).max(512);
const timestamp = z.iso.datetime({ offset: true });
const circleStatus = z.enum(['success', 'failed', 'error', 'errored', 'canceled', 'cancelled', 'unauthorized']);
const circlePing = z.object({ type: z.literal('ping') });
const circleEvent = z.object({
    id: text, type: z.enum(['job-completed', 'workflow-completed']), happened_at: timestamp,
    project: z.object({ slug: text }),
    workflow: z.object({ id: z.string().uuid(), name: text.optional(), status: text.optional(), created_at: timestamp.optional(), stopped_at: timestamp.nullish() }),
    pipeline: z.object({ number: z.number().int().nonnegative().optional(),
        vcs: z.object({ branch: text.optional(), tag: text.optional(), revision: text.optional(),
            commit: z.object({ subject: text.optional(), body: z.string().optional() }).optional() }).optional() }).optional(),
});
const signal = z.object({ id: text, type: z.enum(['workflow-start', 'approval-ready']), happenedAt: timestamp, workflowId: z.string().uuid() });
const deploymentTypes = ['deployment.created', 'deployment.succeeded', 'deployment.error', 'deployment.canceled'] as const;
const deploymentStatus: Record<(typeof deploymentTypes)[number], Status> = {
    'deployment.created': 'queued', 'deployment.succeeded': 'success', 'deployment.error': 'failed', 'deployment.canceled': 'canceled',
};
const vercelEvent = z.object({
    id: text, type: z.enum(deploymentTypes), createdAt: z.union([timestamp, z.number().int().positive().max(8640000000000000)]),
    payload: z.object({
        project: z.object({ id: text }).optional(), projectId: text.optional(),
        team: z.object({ id: text.nullish() }).nullish(), teamId: text.nullish(),
        target: text.nullish(), links: z.object({ deployment: text.optional() }).optional(),
        deployment: z.object({ id: text, target: text.nullish(), meta: z.record(z.string(), z.unknown()).optional(),
            createdAt: z.union([timestamp, z.number().int().positive().max(8640000000000000)]).optional() }),
    }),
});

export function isCirclePing(raw: Uint8Array) {
    try { return circlePing.safeParse(JSON.parse(Buffer.from(raw).toString('utf8'))).success; } catch { return false; }
}

export function validSignature(headers: Headers, raw: Uint8Array, secret: string, provider: Connection['provider'], kind: HookKind) {
    if (kind === 'circleci-signal') {
        const digest = createHmac('sha256', secret).update(raw).digest('hex');
        return safeEqual(headers.get('x-runsnext-signature') ?? '', `v1=${digest}`);
    }
    if (provider === 'vercel') {
        return safeEqual(headers.get('x-vercel-signature') ?? '', createHmac('sha1', secret).update(raw).digest('hex'));
    }
    const value = (headers.get('circleci-signature') ?? '').split(',').map(part => part.trim()).find(part => part.startsWith('v1='));
    return value !== undefined && safeEqual(value, `v1=${createHmac('sha256', secret).update(raw).digest('hex')}`);
}

function projectMismatch(): never { throw new ApiError(403, 'wrong_webhook_project', 'The event belongs to a different provider project.'); }
type ScopedProject = StoredProjectRef & Pick<Project, 'id' | 'name'>;
const circleWorkflowUrl = (projectSlug: string, pipelineNumber: number, workflowId: string) =>
    `https://app.circleci.com/pipelines/${projectSlug.split('/').map(encodeURIComponent).join('/')}/${pipelineNumber}/workflows/${workflowId}`;
export function hookProjectMatches(provider: Connection['provider'], project: ScopedProject, scope: string | null) {
    return provider === 'circleci' ? circleProjectMatches(scope, storedCircleSlug(project)) : scope === (project.metadata.teamId ?? null);
}
function asText(value: unknown) { return typeof value === 'string' && value.length > 0 && value.length <= 512 ? value : undefined; }
function providerLink(value: string | undefined) {
    if (!value) return;
    try {
        const url = new URL(value);
        if (url.protocol === 'https:' && url.hostname === 'vercel.com' && !url.username && !url.password) return url.href;
    } catch { /* An optional link can be absent. */ }
}

// A payload build names no runsnext project. Bind it to each subscribing project before applying it.
export function bindBuild(build: ProviderBuild, project: ScopedProject): ProviderBuild {
    const url = build.provider === 'circleci' && build.buildNumber !== undefined
        ? circleWorkflowUrl(storedCircleSlug(project), build.buildNumber, build.remoteId) : build.url;
    return { ...build, projectId: project.id, projectName: project.name, url };
}

export function parseHookEvent(raw: Uint8Array, source: SourceScope): HookEvent | undefined {
    const { provider, kind } = source;
    let value: unknown;
    try { value = JSON.parse(Buffer.from(raw).toString('utf8')); }
    catch { throw new ApiError(400, 'invalid_webhook', 'Expected a JSON event.'); }
    if (kind === 'circleci-signal') {
        const result = signal.parse(value);
        return { id: result.id, occurredAt: result.happenedAt, projectScope: source.remote_key, detailId: result.workflowId,
            expectedStatus: result.type === 'approval-ready' ? 'approval' : 'running', verifiesHook: true };
    }
    if (provider === 'vercel') {
        const result = vercelEvent.parse(value), { payload } = result;
        const projectScope = payload.team?.id ?? payload.teamId ?? null;
        // The team scope is checked per delivery, against each subscribing project's team.
        if ((payload.project?.id ?? payload.projectId) !== source.remote_key) projectMismatch();
        const { deployment } = payload, meta = deployment.meta ?? {};
        const occurredAt = new Date(result.createdAt).toISOString(), status = deploymentStatus[result.type];
        const startedAt = deployment.createdAt ?? (status === 'queued' ? occurredAt : undefined);
        const environment = payload.target ?? deployment.target ?? 'preview';
        const rawCommitMessage = asText(meta.githubCommitMessage ?? meta.gitlabCommitMessage ?? meta.bitbucketCommitMessage);
        const commitMessage = rawCommitMessage?.split(/\r?\n/)[0]?.trim();
        const rawPreview = environment !== 'production' ? asText(meta.branchAlias) : undefined;
        let previewUrl: string | undefined;
        if (rawPreview) {
            try {
                const parsed = new URL(/^https?:\/\//i.test(rawPreview) ? rawPreview : `https://${rawPreview}`);
                if (parsed.protocol === 'https:' && !parsed.username && !parsed.password) previewUrl = parsed.href;
            } catch { /* ignore invalid alias */ }
        }
        const prRaw = meta.githubPrId ?? meta.gitlabMrId;
        const pullRequestNumber = typeof prRaw === 'number' && Number.isInteger(prRaw) && prRaw > 0 ? prRaw
            : typeof prRaw === 'string' && /^\d+$/.test(prRaw.trim()) ? Number(prRaw.trim()) : undefined;
        return { id: result.id, occurredAt, projectScope, verifiesHook: status !== 'queued', build: {
            remoteId: deployment.id, projectId: '', provider, projectName: '',
            branch: asText(meta.githubCommitRef ?? meta.gitlabCommitRef ?? meta.bitbucketCommitRef) ?? 'unknown',
            commit: asText(meta.githubCommitSha ?? meta.gitlabCommitSha ?? meta.bitbucketCommitSha),
            ...(commitMessage ? { commitMessage } : {}),
            author: asText(meta.githubCommitAuthorLogin ?? meta.gitlabCommitAuthorLogin ?? meta.bitbucketCommitAuthorName),
            ...(pullRequestNumber !== undefined ? { pullRequestNumber } : {}),
            ...(previewUrl ? { previewUrl } : {}),
            environment, status, updatedAt: occurredAt,
            ...(startedAt ? { startedAt: new Date(startedAt).toISOString() } : {}),
            ...(status === 'queued' ? {} : { finishedAt: occurredAt }),
            url: providerLink(payload.links?.deployment), jobs: [], availableActions: [],
        } };
    }
    if (circlePing.safeParse(value).success) return undefined;
    const result = circleEvent.parse(value);
    const projectScope = result.project.slug;
    if (!circleProjectMatches(projectScope, source.remote_key)) projectMismatch();
    const { workflow, pipeline } = result;
    if (result.type === 'job-completed') {
        return { id: result.id, occurredAt: result.happened_at, projectScope, detailId: workflow.id, verifiesHook: false };
    }
    const outcome = circleStatus.safeParse(workflow.status);
    if (!outcome.success) throw new ApiError(400, 'invalid_webhook', 'The workflow outcome is missing or invalid.');
    const status: Status = outcome.data === 'success' ? 'success' : outcome.data === 'canceled' || outcome.data === 'cancelled' ? 'canceled' : 'failed';
    const commitMessage = (pipeline?.vcs?.commit?.subject ?? pipeline?.vcs?.commit?.body?.split(/\r?\n/)[0])?.trim();
    const environment = workflow.name?.toLowerCase() === 'devnet-manual-deploy' ? 'devnet'
        : workflow.name?.toLowerCase() === 'sigma-manual-deploy' ? 'sigma' : undefined;
    return { id: result.id, occurredAt: result.happened_at, projectScope, verifiesHook: true, build: {
        remoteId: workflow.id, projectId: '', provider, projectName: '', status,
        branch: pipeline?.vcs?.branch ?? pipeline?.vcs?.tag ?? 'unknown', commit: pipeline?.vcs?.revision,
        ...(commitMessage ? { commitMessage: commitMessage.slice(0, 512) } : {}),
        ...(workflow.name ? { workflowName: workflow.name } : {}),
        ...(pipeline?.number !== undefined ? { buildNumber: pipeline.number } : {}),
        ...(environment ? { environment } : {}),
        startedAt: workflow.created_at, finishedAt: workflow.stopped_at ?? result.happened_at, updatedAt: result.happened_at,
        url: pipeline?.number === undefined ? undefined : circleWorkflowUrl(source.remote_key, pipeline.number, workflow.id),
        jobs: [], availableActions: ['retry'],
    } };
}
