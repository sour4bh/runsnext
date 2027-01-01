import type { Job, Provider, ProviderBuild, Status, WorkflowAction } from './types.js';
import { activeStatuses, ApiError, ProviderError, terminal } from './types.js';
import type { ProviderAccess, ProviderClient, ProviderCommand, ProviderProject, RegisteredWebhook, RemoteProject, WebhookTarget } from './providers/contracts.js';
import { circleProjectMatches } from './providers/contracts.js';
import { circleProjects } from './providers/circle-projects.js';

type Json = Record<string, any>;
export function normalizeStatus(value: string): Status {
    switch (value?.toLowerCase()) {
        case 'blocked': case 'queued': case 'not_run': case 'not_running': case 'on_hold': case 'created': return 'queued';
        case 'running': case 'building': case 'initializing': case 'failing': return 'running';
        case 'success': case 'ready': case 'fixed': return 'success';
        case 'failed': case 'error': case 'errored': case 'timedout': case 'infrastructure_fail': case 'unauthorized': return 'failed';
        case 'on-hold': case 'approval': return 'approval';
        case 'canceled': case 'cancelled': case 'not_run_cancelled': return 'canceled';
        default: return 'unknown';
    }
}
export function circleJobs(data: Json[]): Job[] {
    return data.map(job => ({ id: job.id, name: job.name, status: job.type === 'approval' && job.status === 'on_hold' && !job.approved_by ? 'approval' : normalizeStatus(job.status),
        ...(job.type === 'approval' ? { approvalRequestId: job.approval_request_id ?? job.id } : {}) }));
}
const component = encodeURIComponent;
const slug = (value: string) => value.split('/').map(component).join('/');
const iso = (value: string | number | undefined): string | undefined => value == null ? undefined : new Date(value).toISOString();
const firstLine = (value: unknown): string | undefined => {
    if (typeof value !== 'string') return undefined;
    const line = value.split(/\r?\n/)[0]?.trim();
    return line && line.length <= 512 ? line : line ? line.slice(0, 512) : undefined;
};
const safeHttps = (value: unknown): string | undefined => {
    if (typeof value !== 'string' || !value.trim()) return undefined;
    const raw = /^https?:\/\//i.test(value.trim()) ? value.trim() : `https://${value.trim()}`;
    try {
        const parsed = new URL(raw);
        if (parsed.protocol === 'https:' && parsed.hostname && !parsed.username && !parsed.password) return parsed.href;
    } catch { /* ignore invalid URLs */ }
    return undefined;
};
const parsePullRequestNumber = (url?: string, rawNumber?: unknown): number | undefined => {
    if (typeof rawNumber === 'number' && Number.isInteger(rawNumber) && rawNumber > 0) return rawNumber;
    if (typeof rawNumber === 'string' && /^\d+$/.test(rawNumber.trim())) return Number(rawNumber.trim());
    const match = url?.match(/\/(?:pull|pull-requests|merge_requests)\/(\d+)\b/i);
    return match ? Number(match[1]) : undefined;
};
export function inferDeployEnvironment(workflowName?: string, explicitEnv?: string): string | undefined {
    if (explicitEnv?.trim()) return explicitEnv.trim();
    const lowered = workflowName?.toLowerCase();
    if (lowered === 'devnet-manual-deploy') return 'devnet';
    if (lowered === 'sigma-manual-deploy') return 'sigma';
    return undefined;
}
const query = (params: Record<string, string | undefined | null>) => {
    const result = new URLSearchParams();
    Object.entries(params).forEach(([key, value]) => { if (value) result.set(key, value); });
    return `?${result}`;
};
// CircleCI explains a failed request as {"message": "..."}, Vercel as {"error": {"message": "..."}}.
async function providerMessage(response: Response): Promise<string | undefined> {
    let body: Json | undefined;
    try { body = await response.json(); } catch { return undefined; }
    const message = typeof body?.message === 'string' ? body.message : body?.error?.message;
    return typeof message === 'string' && message.trim() ? message.trim() : undefined;
}
export class HTTPProviders implements ProviderClient {
    constructor(private fetcher: typeof fetch = fetch, private deadline?: number) {}
    private async request(provider: Provider, token: string, path: string, method = 'GET', body?: unknown): Promise<any> {
        if (this.deadline && Date.now() >= this.deadline) throw new ProviderError(503);
        const origin = provider === 'circleci' ? 'https://circleci.com' : 'https://api.vercel.com';
        const response = await this.fetcher(`${origin}${path}`, {
            method, headers: { Accept: 'application/json', 'Content-Type': 'application/json',
                ...(provider === 'circleci' ? { 'Circle-Token': token } : { Authorization: `Bearer ${token}` }) },
            ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(Math.max(1, Math.min(15000, this.deadline ? this.deadline - Date.now() : 15000))),
        });
        if (!response.ok) {
            const raw = response.headers.get('retry-after');
            const delay = raw ? (Number.isFinite(Number(raw)) ? Number(raw) : (Date.parse(raw) - Date.now()) / 1000) : 60;
            throw new ProviderError(response.status, Math.max(1, Math.min(3600, delay || 60)), await providerMessage(response));
        }
        if (response.status === 204) return {};
        const content = await response.text();
        return content ? JSON.parse(content) : {};
    }
    async validate(provider: Provider, token: string, scope?: string | null) {
        if (provider === 'circleci') {
            const user = await this.request(provider, token, '/api/v1.1/me');
            if (!user.login) throw new ApiError(502, 'invalid_provider_response', 'CircleCI returned incomplete account information.');
            return user.login as string;
        }
        if (scope) {
            const team = await this.request(provider, token, `/v2/teams/${component(scope)}`);
            return (team.name ?? team.slug ?? scope) as string;
        }
        const { user } = await this.request(provider, token, '/v2/user');
        if (!user?.id) throw new ApiError(502, 'invalid_provider_response', 'Vercel returned incomplete account information.');
        return (user.name ?? user.username ?? user.id) as string;
    }
    async projects({ provider, token, scopeId }: ProviderAccess): Promise<RemoteProject[]> {
        if (provider === 'circleci') {
            return circleProjects(await this.request('circleci', token, '/api/v1.1/projects'));
        }
        let scopes: (string | undefined)[] = scopeId ? [scopeId] : [undefined];
        if (!scopeId) {
            let next: string | undefined;
            for (let page = 0; page < 20; page++) {
                const result = await this.request('vercel', token, `/v2/teams${query({ limit: '100', until: next })}`);
                scopes.push(...result.teams.map((team: Json) => team.id));
                next = result.pagination?.next?.toString();
                if (!next) break;
                if (page === 19) throw new ApiError(422, 'too_many_teams', 'Use a Vercel token scoped to a team.');
            }
        }
        const projects: RemoteProject[] = [];
        for (const teamId of scopes) {
            let next: string | undefined;
            for (let page = 0; page < 20; page++) {
                const result = await this.request('vercel', token, `/v9/projects${query({ limit: '100', teamId, from: next })}`);
                projects.push(...result.projects.map((project: Json) => ({ remoteId: project.id, name: project.name,
                    repository: project.link?.repo ? `https://${project.link.type === 'gitlab' ? 'gitlab.com' : project.link.type === 'bitbucket' ? 'bitbucket.org' : 'github.com'}/${project.link.org ?? project.link.repoOwner}/${project.link.repo}` : undefined,
                    metadata: teamId ? { teamId } : {} })));
                next = result.pagination?.next?.toString();
                if (!next) break;
                if (page === 19) throw new ApiError(422, 'too_many_projects', 'Use a Vercel token with fewer projects.');
            }
        }
        return projects;
    }
    private async workflow(remoteId: string, project: ProviderProject, token: string, pipeline?: Json, summary?: Json,
        verifyProject = false): Promise<ProviderBuild> {
        const workflow = summary ?? await this.request('circleci', token, `/api/v2/workflow/${component(remoteId)}`);
        if (verifyProject && (workflow.id !== remoteId || !circleProjectMatches(workflow.project_slug, project.metadata.slug ?? project.remoteId))) {
            throw new ApiError(403, 'wrong_webhook_project', 'The workflow belongs to a different provider project.');
        }
        pipeline ??= await this.request('circleci', token, `/api/v2/pipeline/${component(workflow.pipeline_id)}`);
        const jobs = summary && terminal(normalizeStatus(workflow.status)) ? [] : circleJobs((await this.request('circleci', token, `/api/v2/workflow/${component(remoteId)}/job`)).items);
        const baseStatus = normalizeStatus(workflow.status);
        const status = !terminal(baseStatus) && jobs.some(job => job.status === 'approval') ? 'approval' : baseStatus;
        const actions: WorkflowAction[] = [];
        if (status === 'approval') actions.push('approve');
        if (activeStatuses.includes(status)) actions.push('cancel');
        if (terminal(status)) actions.push('retry');
        const workflowName = typeof workflow.name === 'string' && workflow.name.trim() ? workflow.name.trim() : undefined;
        const buildNumber = typeof (workflow.pipeline_number ?? pipeline?.number) === 'number'
            ? (workflow.pipeline_number ?? pipeline?.number) as number : undefined;
        const commitMessage = firstLine(pipeline?.vcs?.commit?.subject ?? pipeline?.vcs?.commit?.body);
        const pullRequestUrl = safeHttps(pipeline?.vcs?.pull_request_url ?? pipeline?.trigger_parameters?.git?.pull_request_url
            ?? pipeline?.trigger_parameters?.github_app?.pull_request_url);
        const pullRequestNumber = parsePullRequestNumber(pullRequestUrl, pipeline?.trigger_parameters?.github_app?.pull_request_number);
        const pullRequestTitle = firstLine(pipeline?.trigger_parameters?.github_app?.pull_request_title);
        const explicitEnv = typeof pipeline?.trigger_parameters?.env === 'string' ? pipeline.trigger_parameters.env
            : typeof pipeline?.parameters?.env === 'string' ? pipeline.parameters.env : undefined;
        const environment = inferDeployEnvironment(workflowName, explicitEnv);
        return { remoteId, projectId: project.id, provider: 'circleci', projectName: project.name,
            branch: pipeline!.vcs?.branch ?? 'unknown', status, commit: pipeline!.vcs?.revision,
            ...(commitMessage ? { commitMessage } : {}),
            author: pipeline!.trigger?.actor?.login,
            ...(workflowName ? { workflowName } : {}),
            ...(buildNumber !== undefined ? { buildNumber } : {}),
            ...(pullRequestNumber !== undefined ? { pullRequestNumber } : {}),
            ...(pullRequestTitle ? { pullRequestTitle } : {}),
            ...(pullRequestUrl ? { pullRequestUrl } : {}),
            ...(environment ? { environment } : {}),
            startedAt: iso(workflow.created_at), finishedAt: iso(workflow.stopped_at),
            updatedAt: iso(workflow.stopped_at ?? workflow.created_at)!, jobs, availableActions: actions,
            url: `https://app.circleci.com/pipelines/${slug(project.metadata.slug ?? project.remoteId)}/${workflow.pipeline_number ?? pipeline!.number}/workflows/${component(remoteId)}` };
    }
    private deployment(deployment: Json, project: ProviderProject): ProviderBuild {
        const meta = deployment.meta ?? {};
        const status = normalizeStatus(deployment.readyState ?? deployment.state);
        const environment = deployment.target ?? 'preview';
        const commitMessage = firstLine(meta.githubCommitMessage ?? meta.gitlabCommitMessage ?? meta.bitbucketCommitMessage);
        const pullRequestNumber = parsePullRequestNumber(undefined, meta.githubPrId ?? meta.gitlabMrId);
        const previewHost = environment !== 'production' ? (meta.branchAlias ?? deployment.alias?.[0]) : undefined;
        const previewUrl = safeHttps(previewHost);
        return { remoteId: deployment.uid ?? deployment.id, projectId: project.id, provider: 'vercel', projectName: project.name,
            branch: meta.githubCommitRef ?? meta.gitlabCommitRef ?? meta.bitbucketCommitRef ?? 'unknown', status,
            commit: meta.githubCommitSha ?? meta.gitlabCommitSha ?? meta.bitbucketCommitSha,
            ...(commitMessage ? { commitMessage } : {}),
            author: meta.githubCommitAuthorLogin ?? meta.gitlabCommitAuthorLogin ?? meta.bitbucketCommitAuthorName,
            ...(pullRequestNumber !== undefined ? { pullRequestNumber } : {}),
            ...(previewUrl ? { previewUrl } : {}),
            startedAt: iso(deployment.createdAt ?? deployment.created), finishedAt: terminal(status) ? iso(deployment.ready ?? deployment.buildingAt ?? deployment.createdAt ?? deployment.created) : undefined,
            updatedAt: iso(deployment.ready ?? deployment.buildingAt ?? deployment.createdAt ?? deployment.created)!,
            ...(deployment.url ? { url: `https://${deployment.url}` } : {}), environment, jobs: [], availableActions: [] };
    }
    async builds(project: ProviderProject, { provider, token }: ProviderAccess) {
        if (provider === 'vercel') {
            const result = await this.request('vercel', token, `/v6/deployments${query({ projectId: project.remoteId, teamId: project.metadata.teamId, limit: '20' })}`);
            return result.deployments.map((deployment: Json) => this.deployment(deployment, project));
        }
        const pipelines = await this.request('circleci', token, `/api/v2/project/${slug(project.metadata.slug ?? project.remoteId)}/pipeline`);
        const builds: ProviderBuild[] = [];
        // A push that no workflow filter matches still creates a pipeline, with no workflows. On a busy repository those
        // can fill the newest pipelines, so read through the first page for the five newest pipelines that ran something.
        let listed = 0;
        for (const pipeline of pipelines.items) {
            const workflows = await this.request('circleci', token, `/api/v2/pipeline/${component(pipeline.id)}/workflow`);
            if (!workflows.items.length) continue;
            for (const workflow of workflows.items.slice(0, 4)) builds.push(await this.workflow(workflow.id, project, token, pipeline, workflow));
            if (++listed === 5) break;
        }
        return builds;
    }
    async pipelineWorkflows(pipelineId: string, project: ProviderProject, { provider, token }: ProviderAccess) {
        if (provider !== 'circleci') return [];
        const [pipeline, workflows] = await Promise.all([
            this.request('circleci', token, `/api/v2/pipeline/${component(pipelineId)}`),
            this.request('circleci', token, `/api/v2/pipeline/${component(pipelineId)}/workflow`),
        ]);
        const items: Json[] = Array.isArray(workflows?.items) ? workflows.items : [];
        if (!items.length) return [];
        const builds: ProviderBuild[] = [];
        for (const workflow of items.slice(0, 4)) {
            builds.push(await this.workflow(workflow.id, project, token, pipeline, workflow));
        }
        return builds;
    }
    async detail(remoteId: string, project: ProviderProject, { provider, token }: ProviderAccess) {
        if (provider === 'circleci') return this.workflow(remoteId, project, token);
        const deployment = await this.request('vercel', token, `/v13/deployments/${component(remoteId)}${query({ teamId: project.metadata.teamId })}`);
        return this.deployment(deployment, project);
    }
    async webhookDetail(remoteId: string, project: ProviderProject, { provider, token }: ProviderAccess) {
        if (provider !== 'circleci') throw new ApiError(422, 'unsupported_signal', 'This provider does not support a workflow signal.');
        return this.workflow(remoteId, project, token, undefined, undefined, true);
    }
    // CircleCI API v2 outbound webhooks, scoped to the project's id. Vercel webhooks, scoped to the project in its team;
    // Vercel issues the signing secret.
    async registerWebhook(project: ProviderProject, { url, secret }: WebhookTarget, { provider, token, scopeId }: ProviderAccess): Promise<RegisteredWebhook> {
        if (provider === 'vercel') {
            const created = await this.request('vercel', token, `/v1/webhooks${query({ teamId: project.metadata.teamId ?? scopeId })}`, 'POST', {
                url, events: ['deployment.created', 'deployment.succeeded', 'deployment.error', 'deployment.canceled'], projectIds: [project.remoteId],
            });
            if (typeof created.id !== 'string' || typeof created.secret !== 'string') {
                throw new ApiError(502, 'invalid_provider_response', 'Vercel returned incomplete webhook information.');
            }
            return { id: created.id, secret: created.secret };
        }
        if (!secret) throw new Error('A CircleCI webhook needs a signing secret');
        const remote = await this.request('circleci', token, `/api/v2/project/${slug(project.metadata.slug ?? project.remoteId)}`).catch((error: unknown) => {
            if (error instanceof ProviderError && error.status === 404) {
                throw new ApiError(404, 'circleci_project_not_found', 'CircleCI could not find this project with the saved token. Refresh projects and check project access.');
            }
            throw error;
        });
        if (typeof remote.id !== 'string') throw new ApiError(502, 'invalid_provider_response', 'CircleCI returned incomplete project information.');
        const created = await this.request('circleci', token, '/api/v2/webhook', 'POST', {
            name: 'runsnext', events: ['workflow-completed', 'job-completed'], url, 'verify-tls': true,
            'signing-secret': secret, scope: { id: remote.id, type: 'project' },
        });
        if (typeof created.id !== 'string') throw new ApiError(502, 'invalid_provider_response', 'CircleCI returned incomplete webhook information.');
        return { id: created.id };
    }
    async updateWebhook(webhookId: string, project: ProviderProject, { url, secret }: WebhookTarget, access: ProviderAccess): Promise<RegisteredWebhook> {
        if (access.provider !== 'circleci') throw new ApiError(422, 'unsupported_webhook', 'runsnext cannot change this webhook automatically.');
        await this.request('circleci', access.token, `/api/v2/webhook/${component(webhookId)}`, 'PUT', { url, 'signing-secret': secret });
        return { id: webhookId };
    }
    async removeWebhook(webhookId: string, project: ProviderProject, { provider, token, scopeId }: ProviderAccess) {
        if (provider === 'vercel') {
            await this.request('vercel', token, `/v1/webhooks/${component(webhookId)}${query({ teamId: project.metadata.teamId ?? scopeId })}`, 'DELETE');
            return;
        }
        await this.request('circleci', token, `/api/v2/webhook/${component(webhookId)}`, 'DELETE');
    }
    async action(command: ProviderCommand, project: ProviderProject, { provider, token }: ProviderAccess) {
        if (provider !== 'circleci') throw new ApiError(422, 'unsupported_action', 'Open the Vercel dashboard to manage this deployment.');
        if (command.kind === 'deploy') {
            return this.request('circleci', token, `/api/v2/project/${slug(project.metadata.slug ?? project.remoteId)}/pipeline`, 'POST',
                { branch: command.branch, ...(command.environment ? { parameters: { env: command.environment } } : {}) });
        }
        const suffix = command.kind === 'approve' ? `approve/${component(command.approvalRequestId)}` : command.kind === 'retry' ? 'rerun' : 'cancel';
        return this.request('circleci', token, `/api/v2/workflow/${component(command.workflowId)}/${suffix}`, 'POST', {});
    }
}
