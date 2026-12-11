ALTER TABLE projects
    ADD COLUMN IF NOT EXISTS sync_until timestamptz;
