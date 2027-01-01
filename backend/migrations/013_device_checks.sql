-- A successful check by a signed-in app is evidence for the switch from scheduled checks.
ALTER TABLE projects ADD COLUMN IF NOT EXISTS device_checked_at timestamptz;
