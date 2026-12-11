-- Tracks device platform so macOS menu-bar clients receive silent workspace-sync pushes
-- on build changes without waking iPhones for non-alert transitions.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS platform text NOT NULL DEFAULT 'ios'
    CHECK (platform IN ('ios', 'macos'));
