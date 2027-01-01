import { z } from 'zod';
import { ApiError, type Project } from '../types.js';
import type { RemoteProject } from './contracts.js';

const projectList = z.array(z.object({
    vcs_type: z.enum(['github', 'bitbucket', 'circleci']),
    username: z.string().min(1),
    reponame: z.string().min(1),
    vcs_url: z.string().nullish(),
}));
const circleId = z.guid();
const vcsPrefix = { github: 'gh', bitbucket: 'bb' } as const;

// The v1.1 catalog gives app projects display names, but only the repository URL contains both v2 IDs.
function appSlug(repository: string | null | undefined): string {
    const match = /^(?:https:)?\/\/circleci\.com\/([^/]+)\/([^/]+)\/?$/.exec(repository ?? '');
    if (!match || !circleId.safeParse(match[1]).success || !circleId.safeParse(match[2]).success) {
        throw new ApiError(502, 'invalid_provider_response', 'CircleCI did not return the organization and project IDs.');
    }
    return `circleci/${match[1]}/${match[2]}`;
}

export function circleProjects(response: unknown): RemoteProject[] {
    const projects = projectList.safeParse(response);
    if (!projects.success) throw new ApiError(502, 'invalid_provider_response', 'CircleCI returned an invalid project list.');
    return projects.data.map(({ vcs_type, username, reponame, vcs_url }) => {
        const path = `${username}/${reponame}`;
        const slug = vcs_type === 'circleci' ? appSlug(vcs_url) : `${vcsPrefix[vcs_type]}/${path}`;
        return { remoteId: `${vcs_type}/${path}`, name: reponame, repository: vcs_url ?? undefined, metadata: { slug } };
    });
}

export type StoredProjectRef = Pick<Project, 'remote_id' | 'metadata'> & Partial<Pick<Project, 'repository'>>;

// Older catalogs assigned bb/ to every non-GitHub project. Use the saved IDs until the next catalog refresh.
export function projectMetadata(project: StoredProjectRef): Project['metadata'] {
    if (project.remote_id.startsWith('circleci/') && project.metadata.slug?.startsWith('bb/')) {
        return { ...project.metadata, slug: appSlug(project.repository) };
    }
    return project.metadata;
}

export function storedCircleSlug(project: StoredProjectRef): string {
    return projectMetadata(project).slug ?? project.remote_id;
}
