-- What the provider said when it rejected an action, phrased for the person who asked. Safe to run more than once.
ALTER TABLE actions ADD COLUMN IF NOT EXISTS message text;
