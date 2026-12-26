// backend/src/db.ts
// Database operations for Cloudflare D1 with CAS concurrency and tombstone protection

import {
  AcknowledgementState,
  PurchaseRow,
  PurchaseStatus,
  VoidedPurchasesSyncState
} from './types';

export async function rereadPurchase(
  db: D1Database,
  tokenHash: string
): Promise<PurchaseRow | null> {
  const row = await db
    .prepare('SELECT * FROM purchases WHERE token_hash = ?')
    .bind(tokenHash)
    .first<PurchaseRow>();
  return row ?? null;
}

export interface PurchaseStatusProjection {
  token_hash: string;
  status: PurchaseStatus;
  revocation_reason: string | null;
  state_version: number;
}

export async function getPurchaseStatusByHash(
  db: D1Database,
  tokenHash: string
): Promise<PurchaseStatusProjection | null> {
  const row = await db
    .prepare('SELECT token_hash, status, revocation_reason, state_version FROM purchases WHERE token_hash = ?')
    .bind(tokenHash)
    .first<PurchaseStatusProjection>();
  return row ?? null;
}

export async function insertPurchase(
  db: D1Database,
  data: {
    token_hash: string;
    encrypted_token: string | null;
    key_version: string;
    product_id: string;
    package_name: string;
    status: PurchaseStatus;
    acknowledgement_state: AcknowledgementState;
    next_ack_attempt_at: number | null;
    purchase_time_ms: number | null;
    now_ms: number;
  }
): Promise<{ success: boolean; conflict: boolean }> {
  try {
    const res = await db
      .prepare(
        `INSERT INTO purchases (
          token_hash, encrypted_token, key_version, product_id, package_name,
          status, revocation_reason, acknowledgement_state, ack_attempt_count,
          next_ack_attempt_at, ack_claim_expires_at, last_ack_failure_reason,
          last_check_status, purchase_time_ms, state_version, created_at_ms, updated_at_ms
        ) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, 0, ?, NULL, NULL, 'SUCCESS', ?, 1, ?, ?)`
      )
      .bind(
        data.token_hash,
        data.encrypted_token,
        data.key_version,
        data.product_id,
        data.package_name,
        data.status,
        data.acknowledgement_state,
        data.next_ack_attempt_at,
        data.purchase_time_ms,
        data.now_ms,
        data.now_ms
      )
      .run();

    return { success: (res.meta.changes ?? 0) > 0, conflict: false };
  } catch (err: any) {
    const msg = String(err?.message ?? err);
    if (msg.includes('UNIQUE constraint failed') || msg.includes('PRIMARY KEY')) {
      return { success: false, conflict: true };
    }
    throw err;
  }
}

export async function insertCancellationTombstone(
  db: D1Database,
  data: {
    token_hash: string;
    key_version: string;
    product_id: string;
    package_name: string;
    acknowledgement_state: AcknowledgementState;
    purchase_time_ms: number | null;
    now_ms: number;
  }
): Promise<{ success: boolean; conflict: boolean }> {
  try {
    const res = await db
      .prepare(
        `INSERT INTO purchases (
          token_hash, encrypted_token, key_version, product_id, package_name,
          status, revocation_reason, acknowledgement_state, ack_attempt_count,
          next_ack_attempt_at, ack_claim_expires_at, last_ack_failure_reason,
          last_check_status, purchase_time_ms, state_version, created_at_ms, updated_at_ms
        ) VALUES (?, NULL, ?, ?, ?, 'REVOKED', 'GOOGLE_PLAY_CANCELLED', ?, 0, NULL, NULL, 'PURCHASE_CANCELLED_UPSTREAM', 'REVOKED', ?, 1, ?, ?)`
      )
      .bind(
        data.token_hash,
        data.key_version,
        data.product_id,
        data.package_name,
        data.acknowledgement_state,
        data.purchase_time_ms,
        data.now_ms,
        data.now_ms
      )
      .run();

    return { success: (res.meta.changes ?? 0) > 0, conflict: false };
  } catch (err: any) {
    const msg = String(err?.message ?? err);
    if (msg.includes('UNIQUE constraint failed') || msg.includes('PRIMARY KEY')) {
      return { success: false, conflict: true };
    }
    throw err;
  }
}

export async function updatePurchaseCas(
  db: D1Database,
  params: {
    token_hash: string;
    expected_state_version: number;
    status: PurchaseStatus;
    revocation_reason: string | null;
    acknowledgement_state: AcknowledgementState;
    encrypted_token: string | null;
    ack_attempt_count: number;
    next_ack_attempt_at: number | null;
    ack_claim_expires_at: number | null;
    last_ack_failure_reason: string | null;
    last_check_status: string;
    purchase_time_ms?: number | null;
    now_ms: number;
  }
): Promise<boolean> {
  const res = await db
    .prepare(
      `UPDATE purchases 
      SET status = ?,
          revocation_reason = ?,
          acknowledgement_state = ?,
          encrypted_token = ?,
          ack_attempt_count = ?,
          next_ack_attempt_at = ?,
          ack_claim_expires_at = ?,
          last_ack_failure_reason = ?,
          last_check_status = ?,
          purchase_time_ms = COALESCE(?, purchase_time_ms),
          state_version = state_version + 1,
          updated_at_ms = ?
      WHERE token_hash = ?
        AND state_version = ?
        AND status != 'REVOKED'`
    )
    .bind(
      params.status,
      params.revocation_reason,
      params.acknowledgement_state,
      params.encrypted_token,
      params.ack_attempt_count,
      params.next_ack_attempt_at,
      params.ack_claim_expires_at,
      params.last_ack_failure_reason,
      params.last_check_status,
      params.purchase_time_ms ?? null,
      params.now_ms,
      params.token_hash,
      params.expected_state_version
    )
    .run();

  return (res.meta.changes ?? 0) > 0;
}

export async function claimCandidateRows(
  db: D1Database,
  nowMs: number,
  limit: number = 3
): Promise<PurchaseRow[]> {
  // 1. Query eligible rows using the partial index
  const candidatesResult = await db
    .prepare(
      `SELECT * FROM purchases
      WHERE status = 'ACTIVE'
        AND acknowledgement_state = 'PENDING'
        AND encrypted_token IS NOT NULL
        AND next_ack_attempt_at IS NOT NULL
        AND next_ack_attempt_at <= ?
        AND (ack_claim_expires_at IS NULL OR ack_claim_expires_at <= ?)
      ORDER BY next_ack_attempt_at ASC, created_at_ms ASC, token_hash ASC
      LIMIT ?`
    )
    .bind(nowMs, nowMs, limit)
    .all<PurchaseRow>();

  const candidates = candidatesResult.results ?? [];
  const claimedRows: PurchaseRow[] = [];

  // 2. Atomically claim each candidate row with a 5-minute lease (300,000 ms)
  const leaseDurationMs = 300000;
  for (const candidate of candidates) {
    const claimRes = await db
      .prepare(
        `UPDATE purchases
        SET ack_claim_expires_at = ?,
            state_version = state_version + 1,
            updated_at_ms = ?
        WHERE token_hash = ?
          AND state_version = ?
          AND status = 'ACTIVE'
          AND acknowledgement_state = 'PENDING'
          AND next_ack_attempt_at IS NOT NULL
          AND next_ack_attempt_at <= ?
          AND (ack_claim_expires_at IS NULL OR ack_claim_expires_at <= ?)`
      )
      .bind(
        nowMs + leaseDurationMs,
        nowMs,
        candidate.token_hash,
        candidate.state_version,
        nowMs,
        nowMs
      )
      .run();

    if ((claimRes.meta.changes ?? 0) > 0) {
      // Row claimed successfully; increment held state_version
      claimedRows.push({
        ...candidate,
        ack_claim_expires_at: nowMs + leaseDurationMs,
        state_version: candidate.state_version + 1
      });
    }
  }

  return claimedRows;
}

// ── Voided Purchases Sync State & Atomic Revocation Helpers ──────────────────

const DEFAULT_VOIDED_SYNC_LEASE_MS = 5 * 60 * 1000; // 5 minutes

export async function claimVoidedSyncState(
  db: D1Database,
  packageName: string,
  nowMs: number,
  leaseDurationMs: number = DEFAULT_VOIDED_SYNC_LEASE_MS
): Promise<VoidedPurchasesSyncState | null> {
  // Ensure row exists without overwriting existing cursor state
  await db
    .prepare(
      `INSERT OR IGNORE INTO voided_purchases_sync_state (
        package_name, last_seen_end_ms, in_progress_window_start_ms,
        in_progress_window_end_ms, continuation_token, sync_claim_expires_at,
        last_run_at_ms, last_success_at_ms, consecutive_failures, last_error_code, updated_at_ms
      ) VALUES (?, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, NULL, ?)`
    )
    .bind(packageName, nowMs)
    .run();

  // Atomically claim the sync lease only if unclaimed or expired
  const claimRes = await db
    .prepare(
      `UPDATE voided_purchases_sync_state
      SET sync_claim_expires_at = ?,
          last_run_at_ms = ?,
          updated_at_ms = ?
      WHERE package_name = ?
        AND (sync_claim_expires_at IS NULL OR sync_claim_expires_at <= ?)`
    )
    .bind(nowMs + leaseDurationMs, nowMs, nowMs, packageName, nowMs)
    .run();

  if ((claimRes.meta.changes ?? 0) === 0) {
    return null;
  }

  const row = await db
    .prepare('SELECT * FROM voided_purchases_sync_state WHERE package_name = ?')
    .bind(packageName)
    .first<VoidedPurchasesSyncState>();

  return row ?? null;
}

export async function completeVoidedSyncWindow(
  db: D1Database,
  packageName: string,
  windowEndMs: number,
  nowMs: number
): Promise<boolean> {
  const res = await db
    .prepare(
      `UPDATE voided_purchases_sync_state
      SET last_seen_end_ms = ?,
          in_progress_window_start_ms = NULL,
          in_progress_window_end_ms = NULL,
          continuation_token = NULL,
          sync_claim_expires_at = NULL,
          last_success_at_ms = ?,
          consecutive_failures = 0,
          last_error_code = NULL,
          updated_at_ms = ?
      WHERE package_name = ?`
    )
    .bind(windowEndMs, nowMs, nowMs, packageName)
    .run();

  return (res.meta.changes ?? 0) > 0;
}

export async function saveVoidedSyncCheckpoint(
  db: D1Database,
  packageName: string,
  params: {
    windowStartMs: number;
    windowEndMs: number;
    continuationToken: string;
    nowMs: number;
  }
): Promise<boolean> {
  const res = await db
    .prepare(
      `UPDATE voided_purchases_sync_state
      SET in_progress_window_start_ms = ?,
          in_progress_window_end_ms = ?,
          continuation_token = ?,
          sync_claim_expires_at = NULL,
          last_error_code = NULL,
          updated_at_ms = ?
      WHERE package_name = ?`
    )
    .bind(
      params.windowStartMs,
      params.windowEndMs,
      params.continuationToken,
      params.nowMs,
      packageName
    )
    .run();

  return (res.meta.changes ?? 0) > 0;
}

export async function recordVoidedSyncFailure(
  db: D1Database,
  packageName: string,
  params: {
    errorCode: string;
    clearContinuationToken?: boolean;
    nowMs: number;
  }
): Promise<boolean> {
  if (params.clearContinuationToken) {
    const res = await db
      .prepare(
        `UPDATE voided_purchases_sync_state
        SET in_progress_window_start_ms = NULL,
            in_progress_window_end_ms = NULL,
            continuation_token = NULL,
            sync_claim_expires_at = NULL,
            consecutive_failures = consecutive_failures + 1,
            last_error_code = ?,
            updated_at_ms = ?
        WHERE package_name = ?`
      )
      .bind(params.errorCode, params.nowMs, packageName)
      .run();
    return (res.meta.changes ?? 0) > 0;
  }

  const res = await db
    .prepare(
      `UPDATE voided_purchases_sync_state
      SET sync_claim_expires_at = NULL,
          consecutive_failures = consecutive_failures + 1,
          last_error_code = ?,
          updated_at_ms = ?
      WHERE package_name = ?`
    )
    .bind(params.errorCode, params.nowMs, packageName)
    .run();

  return (res.meta.changes ?? 0) > 0;
}

export async function revokePurchaseFromVoided(
  db: D1Database,
  params: {
    token_hash: string;
    expected_state_version: number;
    revocation_reason: string;
    order_id: string | null;
    voided_time_ms: number | null;
    voided_source: number | null;
    voided_reason: number | null;
    now_ms: number;
  }
): Promise<boolean> {
  const res = await db
    .prepare(
      `UPDATE purchases
      SET status = 'REVOKED',
          revocation_reason = ?,
          encrypted_token = NULL,
          next_ack_attempt_at = NULL,
          ack_claim_expires_at = NULL,
          last_check_status = 'REVOKED',
          order_id = COALESCE(order_id, ?),
          voided_time_ms = ?,
          voided_source = ?,
          voided_reason = ?,
          revoked_at_ms = ?,
          state_version = state_version + 1,
          updated_at_ms = ?
      WHERE token_hash = ?
        AND state_version = ?
        AND status != 'REVOKED'`
    )
    .bind(
      params.revocation_reason,
      params.order_id,
      params.voided_time_ms,
      params.voided_source,
      params.voided_reason,
      params.now_ms,
      params.now_ms,
      params.token_hash,
      params.expected_state_version
    )
    .run();

  return (res.meta.changes ?? 0) > 0;
}
