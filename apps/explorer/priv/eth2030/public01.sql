-- Run once on the new public-01 database before first sync. Keep the
-- upstream integer columns on unrelated deployments. Never narrow on rollback.
BEGIN;
ALTER TABLE transactions ALTER COLUMN nonce TYPE numeric(20,0);
ALTER TABLE addresses ALTER COLUMN nonce TYPE numeric(20,0);
COMMIT;
