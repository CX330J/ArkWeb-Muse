-- One-time additive migration for databases created before local push presence.
-- New databases receive both columns from schema.sql; do not rerun after success.
ALTER TABLE notify_devices ADD COLUMN foreground_until INTEGER NOT NULL DEFAULT 0;
ALTER TABLE notify_devices ADD COLUMN local_ready_until INTEGER NOT NULL DEFAULT 0;
