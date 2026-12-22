ALTER TABLE notify_devices ADD COLUMN token_invalid_at INTEGER;
ALTER TABLE notify_devices ADD COLUMN last_failure_code TEXT;
