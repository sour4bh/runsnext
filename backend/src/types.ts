export type Provider = 'circleci' | 'vercel';
export const providerName = (provider: Provider) => provider === 'circleci' ? 'CircleCI' : 'Vercel';
export type FollowMode = 'all' | 'mine';
export type Status = 'queued' | 'running' | 'success' | 'failed' | 'approval' | 'canceled' | 'unknown';
export const activeStatuses: readonly Status[] = ['running', 'queued', 'approval'];
export const terminalStatuses: readonly Status[] = ['success', 'failed', 'canceled'];
export const terminal = (status: Status) => terminalStatuses.includes(status);
export type WorkflowAction = 'approve' | 'retry' | 'cancel';
export interface Job { id: string; name: string; status: Status; approvalRequestId?: string }
export interface Build {
    id: string; projectId: string; provider: Provider; projectName: string; branch: string;
    status: Status; commit?: string; commitMessage?: string; author?: string;
    workflowName?: string; buildNumber?: number;
    pullRequestNumber?: number; pullRequestTitle?: string; pullRequestUrl?: string;
    previewUrl?: string;
    startedAt?: string; finishedAt?: string;
    updatedAt: string; url?: string; environment?: string; jobs: Job[]; availableActions: WorkflowAction[];
    autoApproveArmed?: boolean;
}
export interface ProviderBuild extends Omit<Build, 'id'> { remoteId: string }
export interface Connection {
    id: string; account_id: string; provider: Provider; label: string;
    credential: string; scope_id: string | null; needs_reconnect: boolean;
}
export interface Project {
    id: string; connection_id: string; remote_id: string; name: string; repository: string | null;
    metadata: Record<string, string>; watched: boolean; follow_mode?: FollowMode; sort_order?: number | null;
    baseline_at: Date | null; last_polled_at: Date | null; failure_count: number;
    sync_until?: Date | null;
}
export interface StoredBuild { id: string; project_id: string; remote_id: string; status: Status; data: Build; observed_at: Date }
export interface Preferences { success: boolean; failure: boolean; approval: boolean; started: boolean }
export type PushEnvironment = 'sandbox' | 'production';
export type DevicePlatform = 'ios' | 'macos';
export interface PushPayload {
    aps?: { event?: string; alert?: unknown; 'content-available'?: number; [key: string]: unknown };
    [key: string]: unknown;
}
export interface Push {
    id: string; account_id: string; target_id: string; target_kind: 'device' | 'activity';
    token: string; environment: PushEnvironment; payload: PushPayload; attempts: number;
}
export interface PushResult { status: number; reason?: string }
export type PushSender = (push: Push) => Promise<PushResult>;
export class ApiError extends Error {
    constructor(public status: number, public code: string, message: string, public retryAfter?: number) { super(message); }
}
export class ProviderError extends Error {
    /** detail: the provider's own explanation of the failure, when its response gave one. */
    constructor(public status: number, public retryAfter = 60, public detail?: string,
        public readonly requiresReconnect = status === 401 || status === 403) { super(`Provider request failed (${status})`); }
}
