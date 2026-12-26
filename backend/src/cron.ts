// backend/src/cron.ts
// Scheduled acknowledgement queue retry processor and operational telemetry

import { Env, PurchaseRow, VoidedPurchase, VoidedPurchasesSyncStats } from './types';
import { decryptToken, sha256Hex } from './crypto';
import {
  acknowledgePurchase,
  evaluateGooglePlayResponse,
  fetchProductPurchaseV2,
  getGoogleAccessToken,
  listVoidedPurchases,
  ListVoidedPurchasesParams,
  ListVoidedPurchasesResult
} from './google-play';
import {
  claimCandidateRows,
  claimVoidedSyncState,
  completeVoidedSyncWindow,
  recordVoidedSyncFailure,
  rereadPurchase,
  revokePurchaseFromVoided,
  saveVoidedSyncCheckpoint,
  updatePurchaseCas
} from './db';

export interface AckQueueStats {
  claimedCount: number;
  successCount: number;
  failureCount: number;
  revokedCount: number;
  queueDepth: number;
  maxAuthoritativeAgeMs: number | null;
  maxServerObservationAgeMs: number | null;
  missingPurchaseTimeCount: number;
}

export function calculateBackoffMs(
  attemptCount: number,
  purchaseTimeMs: number | null,
  nowMs: number
): number {
  // If purchase time is missing, apply conservative escalation immediately (max 15 minutes)
  if (purchaseTimeMs === null) {
    const base = Math.min(15 * 60 * 1000, 5 * 60 * 1000 * Math.pow(2, attemptCount));
    const jitter = Math.floor(Math.random() * 30000);
    return base + jitter;
  }

  const ageMs = nowMs - purchaseTimeMs;
  let maxCapMs = 12 * 60 * 60 * 1000; // 12 hours

  if (ageMs > 48 * 60 * 60 * 1000) {
    // Critical urgency (48h - 72h): clamp backoff to 15 minutes
    maxCapMs = 15 * 60 * 1000;
  } else if (ageMs > 36 * 60 * 60 * 1000) {
    // Elevated urgency (36h - 48h): clamp backoff to 30 minutes
    maxCapMs = 30 * 60 * 1000;
  }

  const base = Math.min(maxCapMs, 5 * 60 * 1000 * Math.pow(2, attemptCount));
  const jitter = Math.floor(Math.random() * 30000);
  return base + jitter;
}

export async function processAckQueue(env: Env): Promise<AckQueueStats> {
  const nowMs = Date.now();
  let successCount = 0;
  let failureCount = 0;
  let revokedCount = 0;

  // 1. Claim up to 3 candidate rows atomically
  const claimedRows = await claimCandidateRows(env.DB, nowMs, 3);

  let accessToken: string | null = null;
  if (claimedRows.length > 0 && env.GOOGLE_SERVICE_ACCOUNT_JSON) {
    try {
      accessToken = await getGoogleAccessToken(env.GOOGLE_SERVICE_ACCOUNT_JSON);
    } catch (err) {
      console.error('[CRON_AUTH_ERROR] Failed to obtain Google OAuth2 token:', err);
    }
  }

  // 2. Process each claimed row
  for (const row of claimedRows) {
    if (!accessToken || !row.encrypted_token) {
      // Release claim with backoff if token or auth is unavailable
      const backoffMs = calculateBackoffMs(row.ack_attempt_count, row.purchase_time_ms, nowMs);
      await updatePurchaseCas(env.DB, {
        token_hash: row.token_hash,
        expected_state_version: row.state_version,
        status: 'ACTIVE',
        revocation_reason: null,
        acknowledgement_state: 'PENDING',
        encrypted_token: row.encrypted_token,
        ack_attempt_count: row.ack_attempt_count + 1,
        next_ack_attempt_at: nowMs + backoffMs,
        ack_claim_expires_at: null, // Release claim
        last_ack_failure_reason: accessToken ? 'ENCRYPTED_TOKEN_MISSING' : 'AUTH_TOKEN_FAILED',
        last_check_status: 'UPSTREAM_ERROR',
        purchase_time_ms: row.purchase_time_ms,
        now_ms: nowMs
      });
      failureCount++;
      continue;
    }

    // Decrypt the purchase token
    let rawToken: string;
    try {
      rawToken = await decryptToken(row.encrypted_token, env.TOKEN_ENCRYPTION_KEYRING);
    } catch (decryptErr) {
      console.error(`[CRYPTO_DECRYPT_FAIL] Failed to decrypt token for ${row.token_hash}:`, decryptErr);
      const backoffMs = calculateBackoffMs(row.ack_attempt_count, row.purchase_time_ms, nowMs);
      await updatePurchaseCas(env.DB, {
        token_hash: row.token_hash,
        expected_state_version: row.state_version,
        status: 'ACTIVE',
        revocation_reason: null,
        acknowledgement_state: 'PENDING',
        encrypted_token: row.encrypted_token, // Retain token despite decrypt error
        ack_attempt_count: row.ack_attempt_count + 1,
        next_ack_attempt_at: nowMs + backoffMs,
        ack_claim_expires_at: null,
        last_ack_failure_reason: 'DECRYPT_FAILED',
        last_check_status: 'CRYPTO_ERROR',
        purchase_time_ms: row.purchase_time_ms,
        now_ms: nowMs
      });
      failureCount++;
      continue;
    }

    // 3. Pre-check authoritative status via productsv2 before issuing acknowledge
    const lookupRes = await fetchProductPurchaseV2(row.package_name, rawToken, accessToken);
    if (lookupRes.status === 200 && lookupRes.data) {
      const evalResult = evaluateGooglePlayResponse(lookupRes.data, row.package_name, row.product_id);

      // Branch A: Authoritative Cancellation
      if (evalResult.purchaseState === 'CANCELLED') {
        const updated = await updatePurchaseCas(env.DB, {
          token_hash: row.token_hash,
          expected_state_version: row.state_version,
          status: 'REVOKED',
          revocation_reason: 'GOOGLE_PLAY_CANCELLED',
          acknowledgement_state: 'NOT_APPLICABLE',
          encrypted_token: null, // Purged: Confirmed CANCELLED
          ack_attempt_count: row.ack_attempt_count,
          next_ack_attempt_at: null,
          ack_claim_expires_at: null,
          last_ack_failure_reason: 'PURCHASE_CANCELLED_UPSTREAM',
          last_check_status: 'REVOKED',
          purchase_time_ms: evalResult.purchaseCompletionTimeMs ?? row.purchase_time_ms,
          now_ms: nowMs
        });
        if (updated) revokedCount++;
        continue;
      }

      // Branch B: Already Acknowledged
      if (evalResult.acknowledgementState === 'ACKNOWLEDGED') {
        const updated = await updatePurchaseCas(env.DB, {
          token_hash: row.token_hash,
          expected_state_version: row.state_version,
          status: 'ACTIVE',
          revocation_reason: null,
          acknowledgement_state: 'ACKNOWLEDGED',
          encrypted_token: null, // Purged: Confirmed ACKNOWLEDGED
          ack_attempt_count: row.ack_attempt_count,
          next_ack_attempt_at: null,
          ack_claim_expires_at: null,
          last_ack_failure_reason: null,
          last_check_status: 'SUCCESS',
          purchase_time_ms: evalResult.purchaseCompletionTimeMs ?? row.purchase_time_ms,
          now_ms: nowMs
        });
        if (updated) successCount++;
        continue;
      }
    }

    // 4. Attempt Acknowledgement
    const ackRes = await acknowledgePurchase(row.package_name, row.product_id, rawToken, accessToken);
    if (ackRes.status === 200 || ackRes.status === 204) {
      // Acknowledgement Succeeded!
      const updated = await updatePurchaseCas(env.DB, {
        token_hash: row.token_hash,
        expected_state_version: row.state_version,
        status: 'ACTIVE',
        revocation_reason: null,
        acknowledgement_state: 'ACKNOWLEDGED',
        encrypted_token: null, // Purged: Confirmed ACKNOWLEDGED
        ack_attempt_count: row.ack_attempt_count,
        next_ack_attempt_at: null,
        ack_claim_expires_at: null,
        last_ack_failure_reason: null,
        last_check_status: 'SUCCESS',
        purchase_time_ms: row.purchase_time_ms,
        now_ms: nowMs
      });
      if (updated) successCount++;
    } else {
      // Acknowledgement call failed or returned error (e.g. 400 or timeout)
      const backoffMs = calculateBackoffMs(row.ack_attempt_count + 1, row.purchase_time_ms, nowMs);
      await updatePurchaseCas(env.DB, {
        token_hash: row.token_hash,
        expected_state_version: row.state_version,
        status: 'ACTIVE',
        revocation_reason: null,
        acknowledgement_state: 'PENDING',
        encrypted_token: row.encrypted_token, // Retained: Never purge on ambiguous failure
        ack_attempt_count: row.ack_attempt_count + 1,
        next_ack_attempt_at: nowMs + backoffMs,
        ack_claim_expires_at: null,
        last_ack_failure_reason: `ACK_HTTP_${ackRes.status}: ${ackRes.errorText?.slice(0, 100) ?? 'unknown'}`,
        last_check_status: 'UPSTREAM_ERROR',
        purchase_time_ms: row.purchase_time_ms,
        now_ms: nowMs
      });
      failureCount++;
    }
  }

  // 5. Gather queue depth and age metrics for operational logging
  const depthRes = await env.DB.prepare(
    `SELECT 
      COUNT(*) as queue_depth,
      MIN(purchase_time_ms) as oldest_purchase_time,
      MIN(created_at_ms) as oldest_created_at,
      SUM(CASE WHEN purchase_time_ms IS NULL THEN 1 ELSE 0 END) as missing_time_count
    FROM purchases 
    WHERE status = 'ACTIVE' AND acknowledgement_state = 'PENDING'`
  ).first<{
    queue_depth: number;
    oldest_purchase_time: number | null;
    oldest_created_at: number | null;
    missing_time_count: number;
  }>();

  const queueDepth = depthRes?.queue_depth ?? 0;
  const maxAuthoritativeAgeMs = depthRes?.oldest_purchase_time ? nowMs - depthRes.oldest_purchase_time : null;
  const maxServerObservationAgeMs = depthRes?.oldest_created_at ? nowMs - depthRes.oldest_created_at : null;
  const missingPurchaseTimeCount = depthRes?.missing_time_count ?? 0;

  // Emit structured metrics
  console.log(
    JSON.stringify({
      level: 'INFO',
      event: 'CRON_ACK_QUEUE_PROCESSED',
      claimed: claimedRows.length,
      successes: successCount,
      failures: failureCount,
      revoked: revokedCount,
      queue_depth: queueDepth,
      max_authoritative_age_ms: maxAuthoritativeAgeMs,
      max_server_observation_age_ms: maxServerObservationAgeMs,
      missing_purchase_time_count: missingPurchaseTimeCount
    })
  );

  if (maxAuthoritativeAgeMs !== null && maxAuthoritativeAgeMs > 48 * 60 * 60 * 1000) {
    console.error(
      JSON.stringify({
        level: 'ERROR',
        event: 'CRITICAL_ACK_DEADLINE',
        max_authoritative_age_ms: maxAuthoritativeAgeMs,
        queue_depth: queueDepth
      })
    );
  }

  return {
    claimedCount: claimedRows.length,
    successCount,
    failureCount,
    revokedCount,
    queueDepth,
    maxAuthoritativeAgeMs,
    maxServerObservationAgeMs,
    missingPurchaseTimeCount
  };
}

// ── Voided Purchases Synchronization (Phase 2F.2D.2) ─────────────────────────

export const VOIDED_SYNC_MAX_LOOKBACK_MS = 29 * 24 * 60 * 60 * 1000; // 29 days (safe margin inside Google's 30-day cap)
export const VOIDED_SYNC_OVERLAP_MS = 24 * 60 * 60 * 1000; // 24-hour overlap catches delayed Google indexing
export const VOIDED_SYNC_SETTLE_BUFFER_MS = 2 * 60 * 1000; // 2-minute settle buffer
export const VOIDED_SYNC_DEFAULT_MAX_PAGES = 10;
export const VOIDED_SYNC_DEFAULT_MAX_RESULTS = 100;

export interface VoidedSyncOptions {
  nowMs?: number;
  maxPages?: number;
  maxResults?: number;
  getAccessTokenFn?: (serviceAccountJson: string) => Promise<string>;
  listVoidedPurchasesFn?: (params: ListVoidedPurchasesParams) => Promise<ListVoidedPurchasesResult>;
  sleepFn?: (ms: number) => Promise<void>;
}

function parseOptionalEpochMs(raw: string | undefined): number | null {
  if (typeof raw !== 'string' || raw.trim().length === 0) return null;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 ? Math.floor(n) : null;
}

function buildRevocationReason(item: VoidedPurchase): string {
  const reasonCode = typeof item.voidedReason === 'number' ? item.voidedReason : null;
  const sourceCode = typeof item.voidedSource === 'number' ? item.voidedSource : null;
  if (reasonCode === 7) return 'GOOGLE_PLAY_VOIDED_CHARGEBACK';
  if (reasonCode === 8) return 'GOOGLE_PLAY_VOIDED_UNACKNOWLEDGED';
  if (reasonCode === 5 || reasonCode === 6) return 'GOOGLE_PLAY_VOIDED_FRAUD';
  if (sourceCode === 1) return 'GOOGLE_PLAY_VOIDED_DEVELOPER';
  if (sourceCode === 2) return 'GOOGLE_PLAY_VOIDED_GOOGLE';
  return 'GOOGLE_PLAY_VOIDED';
}

export async function syncVoidedPurchases(
  env: Env,
  options: VoidedSyncOptions = {}
): Promise<VoidedPurchasesSyncStats> {
  const nowMs = options.nowMs ?? Date.now();
  const maxPages = Math.max(1, options.maxPages ?? VOIDED_SYNC_DEFAULT_MAX_PAGES);
  const maxResults = options.maxResults ?? VOIDED_SYNC_DEFAULT_MAX_RESULTS;
  const getAccessTokenFn = options.getAccessTokenFn ?? getGoogleAccessToken;
  const listFn = options.listVoidedPurchasesFn ?? listVoidedPurchases;

  const stats: VoidedPurchasesSyncStats = {
    skippedLocked: false,
    pagesFetched: 0,
    recordsSeen: 0,
    revokedCount: 0,
    alreadyRevokedCount: 0,
    unknownTokenCount: 0,
    mismatchCount: 0,
    partialRefundSkippedCount: 0,
    invalidRecordCount: 0,
    cursorAdvanced: false,
    resumed: false,
    hasMorePages: false,
    errorCode: null
  };

  if (!env.GOOGLE_SERVICE_ACCOUNT_JSON) {
    stats.errorCode = 'MISSING_SERVICE_ACCOUNT';
    console.error(
      JSON.stringify({
        level: 'ERROR',
        event: 'CRON_VOIDED_SYNC_SKIPPED',
        error_code: stats.errorCode,
        package_name: env.PACKAGE_NAME
      })
    );
    return stats;
  }

  // 1. Acquire atomic sync lease to prevent overlapping cron runs from corrupting cursor state
  let syncState;
  try {
    syncState = await claimVoidedSyncState(env.DB, env.PACKAGE_NAME, nowMs);
  } catch (_) {
    stats.errorCode = 'D1_CLAIM_FAILED';
    console.error(
      JSON.stringify({
        level: 'ERROR',
        event: 'CRON_VOIDED_SYNC_FAILED',
        error_code: stats.errorCode,
        package_name: env.PACKAGE_NAME
      })
    );
    return stats;
  }

  if (!syncState) {
    stats.skippedLocked = true;
    console.log(
      JSON.stringify({
        level: 'INFO',
        event: 'CRON_VOIDED_SYNC_SKIPPED_LOCKED',
        package_name: env.PACKAGE_NAME
      })
    );
    return stats;
  }

  const safeRecordFailure = async (errorCode: string, clearContinuationToken = false) => {
    stats.errorCode = errorCode;
    try {
      await recordVoidedSyncFailure(env.DB, env.PACKAGE_NAME, {
        errorCode,
        clearContinuationToken,
        nowMs
      });
    } catch (_) {
      // Preserve original errorCode; lease expires naturally after 5 minutes
    }
    console.error(
      JSON.stringify({
        level: 'ERROR',
        event: 'CRON_VOIDED_SYNC_FAILED',
        error_code: errorCode,
        package_name: env.PACKAGE_NAME,
        pages_fetched: stats.pagesFetched,
        records_seen: stats.recordsSeen,
        revoked: stats.revokedCount
      })
    );
  };

  // 2. Obtain Google OAuth2 access token
  let accessToken: string;
  try {
    accessToken = await getAccessTokenFn(env.GOOGLE_SERVICE_ACCOUNT_JSON);
  } catch (_) {
    await safeRecordFailure('AUTH_TOKEN_FAILED', false);
    return stats;
  }

  // 3. Determine bounded window or resume from persisted continuation token
  const minAllowedStartMs = nowMs - VOIDED_SYNC_MAX_LOOKBACK_MS;
  const maxAllowedEndMs = Math.max(minAllowedStartMs, nowMs - VOIDED_SYNC_SETTLE_BUFFER_MS);

  let windowStartMs: number;
  let windowEndMs: number;
  let continuationToken: string | undefined;

  if (
    syncState.continuation_token &&
    syncState.in_progress_window_start_ms !== null &&
    syncState.in_progress_window_end_ms !== null &&
    syncState.in_progress_window_end_ms >= minAllowedStartMs
  ) {
    stats.resumed = true;
    windowStartMs = Math.max(syncState.in_progress_window_start_ms, minAllowedStartMs);
    windowEndMs = syncState.in_progress_window_end_ms;
    continuationToken = syncState.continuation_token;
  } else {
    const overlapStart =
      syncState.last_seen_end_ms !== null
        ? syncState.last_seen_end_ms - VOIDED_SYNC_OVERLAP_MS
        : minAllowedStartMs;
    windowStartMs = Math.max(minAllowedStartMs, Math.min(overlapStart, maxAllowedEndMs));
    windowEndMs = maxAllowedEndMs;
    continuationToken = undefined;
  }

  const seenTokens = new Set<string>();
  if (continuationToken) {
    seenTokens.add(continuationToken);
  }

  // 4. Bounded pagination loop with cycle detection
  for (let page = 0; page < maxPages; page++) {
    const apiRes = await listFn({
      packageName: env.PACKAGE_NAME,
      accessToken,
      startTimeMs: continuationToken ? undefined : windowStartMs,
      endTimeMs: continuationToken ? undefined : windowEndMs,
      maxResults,
      continuationToken,
      type: 0, // One-time in-app products only
      includeQuantityBasedPartialRefund: false,
      sleepFn: options.sleepFn
    });

    if (apiRes.status !== 200 || !apiRes.data) {
      const errorCode = apiRes.errorCode ?? `HTTP_${apiRes.status}`;
      // Clear continuation token only if it was rejected as invalid/expired (HTTP 400)
      const clearToken = Boolean(continuationToken && apiRes.status === 400);
      await safeRecordFailure(errorCode, clearToken);
      return stats;
    }

    stats.pagesFetched++;
    const items = apiRes.data.voidedPurchases ?? [];

    // 5. Match and idempotently revoke each voided record (never log raw tokens or hashes)
    for (const item of items) {
      stats.recordsSeen++;

      if (!item || typeof item !== 'object' || typeof item.purchaseToken !== 'string' || item.purchaseToken.length === 0) {
        stats.invalidRecordCount++;
        continue;
      }

      // Guard: skip quantity-based partial refunds unless explicit policy is approved
      if (typeof item.voidedQuantity === 'number' && item.voidedQuantity > 0) {
        stats.partialRefundSkippedCount++;
        continue;
      }

      const tokenHash = await sha256Hex(item.purchaseToken);
      let existing: PurchaseRow | null;
      try {
        existing = await rereadPurchase(env.DB, tokenHash);
      } catch (_) {
        await safeRecordFailure('D1_READ_FAILED', false);
        return stats;
      }

      if (!existing) {
        stats.unknownTokenCount++;
        continue;
      }

      // Strict package and product validation
      if (existing.package_name !== env.PACKAGE_NAME || existing.product_id !== env.PRODUCT_ID) {
        stats.mismatchCount++;
        continue;
      }

      // Optional order ID cross-check when both sides provide an order ID
      const apiOrderId =
        typeof item.orderId === 'string' && item.orderId.trim().length > 0
          ? item.orderId.trim()
          : null;
      if (existing.order_id && apiOrderId && existing.order_id !== apiOrderId) {
        stats.mismatchCount++;
        console.warn(
          JSON.stringify({
            level: 'WARN',
            event: 'VOIDED_PURCHASE_ORDER_ID_MISMATCH',
            package_name: env.PACKAGE_NAME,
            product_id: env.PRODUCT_ID
          })
        );
        continue;
      }

      // Idempotent terminal state check
      if (existing.status === 'REVOKED') {
        stats.alreadyRevokedCount++;
        continue;
      }

      try {
        const updated = await revokePurchaseFromVoided(env.DB, {
          token_hash: tokenHash,
          expected_state_version: existing.state_version,
          revocation_reason: buildRevocationReason(item),
          order_id: apiOrderId,
          voided_time_ms: parseOptionalEpochMs(item.voidedTimeMillis),
          voided_source: typeof item.voidedSource === 'number' ? item.voidedSource : null,
          voided_reason: typeof item.voidedReason === 'number' ? item.voidedReason : null,
          now_ms: nowMs
        });

        if (updated) {
          stats.revokedCount++;
        } else {
          // Concurrent update changed state_version or status; re-read to distinguish race vs revocation
          const latest = await rereadPurchase(env.DB, tokenHash);
          if (latest && latest.status === 'REVOKED') {
            stats.alreadyRevokedCount++;
          } else {
            // Transient CAS contention; do not advance cursor so next tick retries safely
            await safeRecordFailure('D1_CAS_CONFLICT', false);
            return stats;
          }
        }
      } catch (_) {
        await safeRecordFailure('D1_WRITE_FAILED', false);
        return stats;
      }
    }

    // 6. Inspect pagination token
    const nextToken = apiRes.data.tokenPagination?.nextPageToken;
    if (!nextToken) {
      continuationToken = undefined;
      break;
    }

    if (seenTokens.has(nextToken)) {
      await safeRecordFailure('PAGINATION_CYCLE_DETECTED', true);
      return stats;
    }

    seenTokens.add(nextToken);
    continuationToken = nextToken;

    // If we hit the per-run page cap with more pages remaining, checkpoint and resume next tick
    if (page === maxPages - 1) {
      stats.hasMorePages = true;
      try {
        await saveVoidedSyncCheckpoint(env.DB, env.PACKAGE_NAME, {
          windowStartMs,
          windowEndMs,
          continuationToken,
          nowMs
        });
      } catch (_) {
        await safeRecordFailure('CURSOR_SAVE_FAILED', false);
        return stats;
      }
      console.log(
        JSON.stringify({
          level: 'INFO',
          event: 'CRON_VOIDED_SYNC_CHECKPOINTED',
          package_name: env.PACKAGE_NAME,
          pages_fetched: stats.pagesFetched,
          records_seen: stats.recordsSeen,
          revoked: stats.revokedCount,
          already_revoked: stats.alreadyRevokedCount,
          unknown_tokens: stats.unknownTokenCount,
          mismatches: stats.mismatchCount,
          partial_skipped: stats.partialRefundSkippedCount
        })
      );
      return stats;
    }
  }

  // 7. All pages in window succeeded: advance cursor atomically
  try {
    const advanced = await completeVoidedSyncWindow(env.DB, env.PACKAGE_NAME, windowEndMs, nowMs);
    stats.cursorAdvanced = advanced;
    if (!advanced) {
      stats.errorCode = 'CURSOR_UPDATE_FAILED';
      return stats;
    }
  } catch (_) {
    await safeRecordFailure('CURSOR_UPDATE_FAILED', false);
    return stats;
  }

  console.log(
    JSON.stringify({
      level: 'INFO',
      event: 'CRON_VOIDED_SYNC_COMPLETED',
      package_name: env.PACKAGE_NAME,
      pages_fetched: stats.pagesFetched,
      records_seen: stats.recordsSeen,
      revoked: stats.revokedCount,
      already_revoked: stats.alreadyRevokedCount,
      unknown_tokens: stats.unknownTokenCount,
      mismatches: stats.mismatchCount,
      partial_skipped: stats.partialRefundSkippedCount,
      invalid_records: stats.invalidRecordCount,
      cursor_advanced: stats.cursorAdvanced,
      resumed: stats.resumed
    })
  );

  return stats;
}
