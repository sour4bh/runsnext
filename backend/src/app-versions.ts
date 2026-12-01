import released from '../app-versions.json' with { type: 'json' };

/**
 * The newest version of each app on the App Store. The apps compare it with their own version and offer an
 * update when theirs is older. Change app-versions.json after Apple releases a version, not when it is submitted:
 * a version still in review would send people to a store page with nothing new on it.
 */
export const appVersions = {
    appStoreID: released.appStoreID,
    ios: { latestVersion: released.ios },
    macos: { latestVersion: released.macos },
};
