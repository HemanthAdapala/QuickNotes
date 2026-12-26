-- Migration: 0002_voided_purchases_sync.sql
-- Description: Additive schema for Google Play Voided Purchases API synchronization (Phase 2F.2D.2)
-- Safe additive migration: preserves all existing rows, token_hash PKs, and acknowledgement history.

-- 1. Voided-purchase audit and order-ID cross-check metadata on purchases
ALTER TABLE purchases ADD COLUMN order_id TEXT NULL;
ALTER TABLE purchases ADD COLUMN voided_time_ms INTEGER NULL;
ALTER TABLE purchases ADD COLUMN voided_source INTEGER NULL;
ALTER TABLE purchases ADD COLUMN voided_reason INTEGER NULL;
ALTER TABLE purchases ADD COLUMN revoked_at_ms INTEGER NULL;

-- Partial index for operational order-ID diagnostics (nullable legacy rows excluded)
CREATE INDEX IF NOT EXISTS idx_purchases_order_id
ON purchases(order_id)
WHERE order_id IS NOT NULL;

-- 2. Durable package-specific synchronization cursor / checkpoint table
CREATE TABLE IF NOT EXISTS voided_purchases_sync_state (
    package_name TEXT PRIMARY KEY,
    last_seen_end_ms INTEGER NULL,              -- End of last fully-completed sync window (Unix ms)
    in_progress_window_start_ms INTEGER NULL,   -- Active window start when resuming pagination (Unix ms)
    in_progress_window_end_ms INTEGER NULL,     -- Active window end when resuming pagination (Unix ms)
    continuation_token TEXT NULL,               -- Google tokenPagination.nextPageToken for resume
    sync_claim_expires_at INTEGER NULL,         -- In-flight worker lease timestamp (Unix ms)
    last_run_at_ms INTEGER NULL,                -- Timestamp of last sync attempt (Unix ms)
    last_success_at_ms INTEGER NULL,            -- Timestamp of last fully successful sync (Unix ms)
    consecutive_failures INTEGER NOT NULL DEFAULT 0 CHECK(consecutive_failures >= 0),
    last_error_code TEXT NULL,                  -- Non-sensitive error classification (e.g. HTTP_403, TIMEOUT)
    updated_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_voided_sync_claim
ON voided_purchases_sync_state(package_name, sync_claim_expires_at);
