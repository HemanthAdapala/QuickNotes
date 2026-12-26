// backend/test/voided_purchases_sync_test.ts
// Deterministic unit & integration tests for Google Play Voided Purchases API synchronization (Phase 2F.2D.2)

import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { sha256Hex } from '../src/crypto';
import {
  listVoidedPurchases,
  ListVoidedPurchasesParams,
  ListVoidedPurchasesResult
} from '../src/google-play';
import {
  processAckQueue,
  syncVoidedPurchases,
  VOIDED_SYNC_MAX_LOOKBACK_MS,
  VOIDED_SYNC_OVERLAP_MS,
  VOIDED_SYNC_SETTLE_BUFFER_MS
} from '../src/cron';
import worker from '../src/index';
import { Env, PurchaseRow, VoidedPurchasesSyncState } from '../src/types';

class VoidedMockD1Database {
  purchases: Map<string, PurchaseRow> = new Map();
  syncStates: Map<string, VoidedPurchasesSyncState> = new Map();

  failOnRead = false;
  failOnRevokeWrite = false;
  failOnCursorComplete = false;
  failOnCursorCheckpoint = false;
  failOnClaim = false;
  simulateConcurrentCasOnFirstRevoke = false;
  private didSimulateCas = false;

  prepare(query: string) {
    const db = this;
    return {
      _query: query,
      _bindings: [] as any[],
      bind(...args: any[]) {
        this._bindings = args;
        return this;
      },
      async first<T>(): Promise<T | null> {
        if (this._query.includes('SELECT * FROM purchases WHERE token_hash = ?')) {
          if (db.failOnRead) throw new Error('D1_READ_ERROR');
          const row = db.purchases.get(this._bindings[0]);
          return (row ? { ...row } : null) as T | null;
        }
        if (this._query.includes('SELECT * FROM voided_purchases_sync_state WHERE package_name = ?')) {
          const row = db.syncStates.get(this._bindings[0]);
          return (row ? { ...row } : null) as T | null;
        }
        if (this._query.includes('COUNT(*) as queue_depth')) {
          let depth = 0;
          for (const row of db.purchases.values()) {
            if (row.status === 'ACTIVE' && row.acknowledgement_state === 'PENDING') {
              depth++;
            }
          }
          return {
            queue_depth: depth,
            oldest_purchase_time: null,
            oldest_created_at: null,
            missing_time_count: 0
          } as unknown as T;
        }
        return null;
      },
      async all<T>(): Promise<{ results: T[] }> {
        if (this._query.includes('SELECT * FROM purchases')) {
          const nowMs = this._bindings[0];
          const limit = this._bindings[2] ?? 3;
          const out: PurchaseRow[] = [];
          for (const row of db.purchases.values()) {
            if (
              row.status === 'ACTIVE' &&
              row.acknowledgement_state === 'PENDING' &&
              row.encrypted_token !== null &&
              row.next_ack_attempt_at !== null &&
              row.next_ack_attempt_at <= nowMs &&
              (row.ack_claim_expires_at === null || row.ack_claim_expires_at <= nowMs)
            ) {
              out.push({ ...row });
            }
          }
          return { results: out.slice(0, limit) as unknown as T[] };
        }
        return { results: [] };
      },
      async run(): Promise<{ meta: { changes: number } }> {
        const q = this._query;

        // voided_purchases_sync_state: INSERT OR IGNORE
        if (q.includes('INSERT OR IGNORE INTO voided_purchases_sync_state')) {
          if (db.failOnClaim) throw new Error('D1_CLAIM_ERROR');
          const pkg = this._bindings[0];
          const nowMs = this._bindings[1];
          if (!db.syncStates.has(pkg)) {
            db.syncStates.set(pkg, {
              package_name: pkg,
              last_seen_end_ms: null,
              in_progress_window_start_ms: null,
              in_progress_window_end_ms: null,
              continuation_token: null,
              sync_claim_expires_at: null,
              last_run_at_ms: null,
              last_success_at_ms: null,
              consecutive_failures: 0,
              last_error_code: null,
              updated_at_ms: nowMs
            });
            return { meta: { changes: 1 } };
          }
          return { meta: { changes: 0 } };
        }

        // voided_purchases_sync_state: claim lease
        if (q.includes('UPDATE voided_purchases_sync_state') && q.includes('sync_claim_expires_at <= ?')) {
          if (db.failOnClaim) throw new Error('D1_CLAIM_ERROR');
          const [leaseExpires, lastRun, updatedAt, pkg, nowMs] = this._bindings;
          const row = db.syncStates.get(pkg);
          if (!row) return { meta: { changes: 0 } };
          if (row.sync_claim_expires_at !== null && row.sync_claim_expires_at > nowMs) {
            return { meta: { changes: 0 } };
          }
          row.sync_claim_expires_at = leaseExpires;
          row.last_run_at_ms = lastRun;
          row.updated_at_ms = updatedAt;
          return { meta: { changes: 1 } };
        }

        // voided_purchases_sync_state: complete window
        if (q.includes('UPDATE voided_purchases_sync_state') && q.includes('last_seen_end_ms = ?')) {
          if (db.failOnCursorComplete) throw new Error('D1_CURSOR_ERROR');
          const [windowEnd, lastSuccess, updatedAt, pkg] = this._bindings;
          const row = db.syncStates.get(pkg);
          if (!row) return { meta: { changes: 0 } };
          row.last_seen_end_ms = windowEnd;
          row.in_progress_window_start_ms = null;
          row.in_progress_window_end_ms = null;
          row.continuation_token = null;
          row.sync_claim_expires_at = null;
          row.last_success_at_ms = lastSuccess;
          row.consecutive_failures = 0;
          row.last_error_code = null;
          row.updated_at_ms = updatedAt;
          return { meta: { changes: 1 } };
        }

        // voided_purchases_sync_state: failure with clearContinuationToken
        if (q.includes('UPDATE voided_purchases_sync_state') && q.includes('continuation_token = NULL') && q.includes('consecutive_failures = consecutive_failures + 1')) {
          const [errorCode, updatedAt, pkg] = this._bindings;
          const row = db.syncStates.get(pkg);
          if (!row) return { meta: { changes: 0 } };
          row.in_progress_window_start_ms = null;
          row.in_progress_window_end_ms = null;
          row.continuation_token = null;
          row.sync_claim_expires_at = null;
          row.consecutive_failures += 1;
          row.last_error_code = errorCode;
          row.updated_at_ms = updatedAt;
          return { meta: { changes: 1 } };
        }

        // voided_purchases_sync_state: save checkpoint
        if (q.includes('UPDATE voided_purchases_sync_state') && q.includes('continuation_token = ?')) {
          if (db.failOnCursorCheckpoint) throw new Error('D1_CHECKPOINT_ERROR');
          const [winStart, winEnd, contToken, updatedAt, pkg] = this._bindings;
          const row = db.syncStates.get(pkg);
          if (!row) return { meta: { changes: 0 } };
          row.in_progress_window_start_ms = winStart;
          row.in_progress_window_end_ms = winEnd;
          row.continuation_token = contToken;
          row.sync_claim_expires_at = null;
          row.last_error_code = null;
          row.updated_at_ms = updatedAt;
          return { meta: { changes: 1 } };
        }

        // voided_purchases_sync_state: record failure (keep continuation token)
        if (q.includes('UPDATE voided_purchases_sync_state') && q.includes('consecutive_failures = consecutive_failures + 1')) {
          const [errorCode, updatedAt, pkg] = this._bindings;
          const row = db.syncStates.get(pkg);
          if (!row) return { meta: { changes: 0 } };
          row.sync_claim_expires_at = null;
          row.consecutive_failures += 1;
          row.last_error_code = errorCode;
          row.updated_at_ms = updatedAt;
          return { meta: { changes: 1 } };
        }

        // purchases: revokePurchaseFromVoided
        if (q.includes('UPDATE purchases') && q.includes('voided_time_ms = ?')) {
          if (db.failOnRevokeWrite) throw new Error('D1_WRITE_ERROR');
          const [
            revocationReason,
            orderId,
            voidedTimeMs,
            voidedSource,
            voidedReason,
            revokedAtMs,
            updatedAtMs,
            tokenHash,
            expectedStateVersion
          ] = this._bindings;

          const row = db.purchases.get(tokenHash);
          if (!row || row.state_version !== expectedStateVersion || row.status === 'REVOKED') {
            return { meta: { changes: 0 } };
          }
          if (db.simulateConcurrentCasOnFirstRevoke && !db.didSimulateCas) {
            db.didSimulateCas = true;
            row.state_version += 1; // Another writer won the race
            return { meta: { changes: 0 } };
          }
          row.status = 'REVOKED';
          row.revocation_reason = revocationReason;
          row.encrypted_token = null;
          row.next_ack_attempt_at = null;
          row.ack_claim_expires_at = null;
          row.last_check_status = 'REVOKED';
          row.order_id = row.order_id ?? orderId;
          row.voided_time_ms = voidedTimeMs;
          row.voided_source = voidedSource;
          row.voided_reason = voidedReason;
          row.revoked_at_ms = revokedAtMs;
          row.state_version += 1;
          row.updated_at_ms = updatedAtMs;
          return { meta: { changes: 1 } };
        }

        return { meta: { changes: 0 } };
      }
    };
  }
}

function makeEnv(db: VoidedMockD1Database): Env {
  return {
    DB: db as unknown as D1Database,
    PACKAGE_NAME: 'com.quicknotes.byhmnth',
    PRODUCT_ID: 'quicknotes_premium_lifetime',
    ISSUER_URL: 'https://quicknotes-entitlements-staging.hemanth1-adapala.workers.dev',
    PRIMARY_SIGNING_KEY_ID: 'v1',
    SERVER_ALLOWED_SIGNING_KEYS: 'v1',
    TOKEN_ENCRYPTION_KEYRING: '{}',
    SIGNING_KEYRING: '{}',
    GOOGLE_SERVICE_ACCOUNT_JSON: '{"client_email":"test@example.com","private_key":"unused"}'
  };
}

function makePurchase(tokenHash: string, overrides: Partial<PurchaseRow> = {}): PurchaseRow {
  return {
    token_hash: tokenHash,
    encrypted_token: null,
    key_version: 'prod-v1',
    product_id: 'quicknotes_premium_lifetime',
    package_name: 'com.quicknotes.byhmnth',
    status: 'ACTIVE',
    revocation_reason: null,
    acknowledgement_state: 'ACKNOWLEDGED',
    ack_attempt_count: 0,
    next_ack_attempt_at: null,
    ack_claim_expires_at: null,
    last_ack_failure_reason: null,
    last_check_status: 'SUCCESS',
    purchase_time_ms: 1796796565000,
    state_version: 1,
    created_at_ms: 1796796565000,
    updated_at_ms: 1796796565000,
    order_id: null,
    voided_time_ms: null,
    voided_source: null,
    voided_reason: null,
    revoked_at_ms: null,
    ...overrides
  };
}

const NOW_MS = 1798000000000;

describe('listVoidedPurchases HTTP client', () => {
  it('omits startTime and endTime when continuationToken is provided and sets type=0', async () => {
    const capturedUrls: string[] = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async (input: RequestInfo | URL) => {
      capturedUrls.push(String(input));
      return new Response(JSON.stringify({ voidedPurchases: [] }), { status: 200 });
    }) as typeof fetch;

    try {
      const res = await listVoidedPurchases({
        packageName: 'com.quicknotes.byhmnth',
        accessToken: 'tok',
        startTimeMs: NOW_MS - 100000,
        endTimeMs: NOW_MS,
        continuationToken: 'page-2-token',
        maxResults: 50,
        type: 0,
        includeQuantityBasedPartialRefund: false
      });

      assert.equal(res.status, 200);
      assert.equal(capturedUrls.length, 1);
      const url = new URL(capturedUrls[0]);
      assert.equal(url.searchParams.get('token'), 'page-2-token');
      assert.equal(url.searchParams.get('startTime'), null);
      assert.equal(url.searchParams.get('endTime'), null);
      assert.equal(url.searchParams.get('type'), '0');
      assert.equal(url.searchParams.get('maxResults'), '50');
      assert.equal(url.searchParams.get('includeQuantityBasedPartialRefund'), 'false');
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it('retries transient HTTP 429 and 503 then succeeds', async () => {
    let calls = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async () => {
      calls++;
      if (calls === 1) return new Response('rate limit', { status: 429 });
      if (calls === 2) return new Response('unavailable', { status: 503 });
      return new Response(JSON.stringify({ voidedPurchases: [] }), { status: 200 });
    }) as typeof fetch;

    try {
      const res = await listVoidedPurchases({
        packageName: 'com.quicknotes.byhmnth',
        accessToken: 'tok',
        startTimeMs: NOW_MS - 100000,
        endTimeMs: NOW_MS,
        maxRetries: 2,
        sleepFn: async () => {}
      });
      assert.equal(res.status, 200);
      assert.equal(calls, 3);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it('does not retry HTTP 401 or 403 and classifies error codes cleanly', async () => {
    let calls = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async () => {
      calls++;
      return new Response('forbidden', { status: 403 });
    }) as typeof fetch;

    try {
      const res = await listVoidedPurchases({
        packageName: 'com.quicknotes.byhmnth',
        accessToken: 'tok',
        sleepFn: async () => {}
      });
      assert.equal(res.status, 403);
      assert.equal(res.errorCode, 'HTTP_403');
      assert.equal(calls, 1);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it('retries timeout errors and returns TIMEOUT errorCode when exhausted', async () => {
    let calls = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async () => {
      calls++;
      const err = new Error('FETCH_TIMEOUT');
      err.name = 'AbortError';
      throw err;
    }) as typeof fetch;

    try {
      const res = await listVoidedPurchases({
        packageName: 'com.quicknotes.byhmnth',
        accessToken: 'tok',
        maxRetries: 1,
        sleepFn: async () => {}
      });
      assert.equal(res.status, 504);
      assert.equal(res.errorCode, 'TIMEOUT');
      assert.equal(calls, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

describe('syncVoidedPurchases — API, Pagination & Cursor Management', () => {
  it('handles empty response and advances cursor using 29-day cold-start lookback', async () => {
    const db = new VoidedMockD1Database();
    let capturedParams: ListVoidedPurchasesParams | null = null;

    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async params => {
        capturedParams = params;
        return { status: 200, data: { voidedPurchases: [] } };
      }
    });

    assert.equal(stats.pagesFetched, 1);
    assert.equal(stats.recordsSeen, 0);
    assert.equal(stats.cursorAdvanced, true);
    assert.equal(stats.errorCode, null);
    assert.equal(capturedParams!.startTimeMs, NOW_MS - VOIDED_SYNC_MAX_LOOKBACK_MS);
    assert.equal(capturedParams!.endTimeMs, NOW_MS - VOIDED_SYNC_SETTLE_BUFFER_MS);
    const state = db.syncStates.get('com.quicknotes.byhmnth')!;
    assert.equal(state.last_seen_end_ms, NOW_MS - VOIDED_SYNC_SETTLE_BUFFER_MS);
    assert.equal(state.consecutive_failures, 0);
  });

  it('handles multi-page pagination and omits start/end times on continuation requests', async () => {
    const db = new VoidedMockD1Database();
    const tok1 = 'raw-purchase-token-page-1';
    const tok2 = 'raw-purchase-token-page-2';
    const hash1 = await sha256Hex(tok1);
    const hash2 = await sha256Hex(tok2);
    db.purchases.set(hash1, makePurchase(hash1));
    db.purchases.set(hash2, makePurchase(hash2));

    const calls: ListVoidedPurchasesParams[] = [];
    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async params => {
        calls.push(params);
        if (!params.continuationToken) {
          return {
            status: 200,
            data: {
              voidedPurchases: [{ purchaseToken: tok1, orderId: 'GPA.1', voidedSource: 1, voidedReason: 1 }],
              tokenPagination: { nextPageToken: 'tok-page-2' }
            }
          };
        }
        return {
          status: 200,
          data: {
            voidedPurchases: [{ purchaseToken: tok2, orderId: 'GPA.2', voidedSource: 2, voidedReason: 7 }]
          }
        };
      }
    });

    assert.equal(stats.pagesFetched, 2);
    assert.equal(stats.revokedCount, 2);
    assert.equal(stats.cursorAdvanced, true);
    assert.equal(calls[0].continuationToken, undefined);
    assert.equal(calls[1].continuationToken, 'tok-page-2');
    assert.equal(calls[1].startTimeMs, undefined);
    assert.equal(calls[1].endTimeMs, undefined);
    assert.equal(db.purchases.get(hash1)!.status, 'REVOKED');
    assert.equal(db.purchases.get(hash2)!.revocation_reason, 'GOOGLE_PLAY_VOIDED_CHARGEBACK');
  });

  it('checkpoints when maxPages is reached and resumes cleanly on next run', async () => {
    const db = new VoidedMockD1Database();
    const tok1 = 'tok-page-a';
    const tok2 = 'tok-page-b';
    const hash1 = await sha256Hex(tok1);
    const hash2 = await sha256Hex(tok2);
    db.purchases.set(hash1, makePurchase(hash1));
    db.purchases.set(hash2, makePurchase(hash2));

    const handler = async (params: ListVoidedPurchasesParams): Promise<ListVoidedPurchasesResult> => {
      if (!params.continuationToken) {
        return {
          status: 200,
          data: {
            voidedPurchases: [{ purchaseToken: tok1 }],
            tokenPagination: { nextPageToken: 'resume-here' }
          }
        };
      }
      return {
        status: 200,
        data: {
          voidedPurchases: [{ purchaseToken: tok2 }]
        }
      };
    };

    const run1 = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      maxPages: 1,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: handler
    });
    assert.equal(run1.hasMorePages, true);
    assert.equal(run1.cursorAdvanced, false);
    assert.equal(run1.revokedCount, 1);
    assert.equal(db.syncStates.get('com.quicknotes.byhmnth')!.continuation_token, 'resume-here');

    const run2 = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS + 30 * 60 * 1000,
      maxPages: 1,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: handler
    });
    assert.equal(run2.resumed, true);
    assert.equal(run2.hasMorePages, false);
    assert.equal(run2.cursorAdvanced, true);
    assert.equal(run2.revokedCount, 1);
    assert.equal(db.syncStates.get('com.quicknotes.byhmnth')!.continuation_token, null);
    assert.equal(db.purchases.get(hash2)!.status, 'REVOKED');
  });

  it('detects repeated/cyclic pagination tokens and fails without advancing cursor', async () => {
    const db = new VoidedMockD1Database();
    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({
        status: 200,
        data: {
          voidedPurchases: [],
          tokenPagination: { nextPageToken: 'loop-token' }
        }
      })
    });

    assert.equal(stats.errorCode, 'PAGINATION_CYCLE_DETECTED');
    assert.equal(stats.cursorAdvanced, false);
    assert.equal(db.syncStates.get('com.quicknotes.byhmnth')!.continuation_token, null);
    assert.equal(db.syncStates.get('com.quicknotes.byhmnth')!.last_seen_end_ms, null);
  });

  it('clears invalid continuation token on HTTP 400 when resuming', async () => {
    const db = new VoidedMockD1Database();
    db.syncStates.set('com.quicknotes.byhmnth', {
      package_name: 'com.quicknotes.byhmnth',
      last_seen_end_ms: NOW_MS - 10_000_000,
      in_progress_window_start_ms: NOW_MS - 10_000_000,
      in_progress_window_end_ms: NOW_MS - 200_000,
      continuation_token: 'expired-token',
      sync_claim_expires_at: null,
      last_run_at_ms: null,
      last_success_at_ms: null,
      consecutive_failures: 0,
      last_error_code: null,
      updated_at_ms: NOW_MS - 500_000
    });

    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({
        status: 400,
        errorCode: 'HTTP_400',
        errorText: 'Invalid token'
      })
    });

    assert.equal(stats.errorCode, 'HTTP_400');
    assert.equal(db.syncStates.get('com.quicknotes.byhmnth')!.continuation_token, null);
  });

  it('uses 24-hour overlapping window on subsequent runs and clamps to 29 days after long downtime', async () => {
    const db = new VoidedMockD1Database();
    const recentEnd = NOW_MS - 60 * 60 * 1000;
    db.syncStates.set('com.quicknotes.byhmnth', {
      package_name: 'com.quicknotes.byhmnth',
      last_seen_end_ms: recentEnd,
      in_progress_window_start_ms: null,
      in_progress_window_end_ms: null,
      continuation_token: null,
      sync_claim_expires_at: null,
      last_run_at_ms: recentEnd,
      last_success_at_ms: recentEnd,
      consecutive_failures: 0,
      last_error_code: null,
      updated_at_ms: recentEnd
    });

    let start1: number | undefined;
    await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async p => {
        start1 = p.startTimeMs;
        return { status: 200, data: { voidedPurchases: [] } };
      }
    });
    assert.equal(start1, recentEnd - VOIDED_SYNC_OVERLAP_MS);

    // Simulate 45-day outage -> clamped to 29 days
    const oldEnd = NOW_MS - 45 * 24 * 60 * 60 * 1000;
    db.syncStates.get('com.quicknotes.byhmnth')!.last_seen_end_ms = oldEnd;
    let start2: number | undefined;
    await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async p => {
        start2 = p.startTimeMs;
        return { status: 200, data: { voidedPurchases: [] } };
      }
    });
    assert.equal(start2, NOW_MS - VOIDED_SYNC_MAX_LOOKBACK_MS);
  });
});

describe('syncVoidedPurchases — Matching, Validation & Idempotency', () => {
  it('revokes acknowledged refunded purchase and preserves ack history + audit metadata', async () => {
    const db = new VoidedMockD1Database();
    const rawToken = 'sensitive-play-token-do-not-log';
    const tokenHash = await sha256Hex(rawToken);
    db.purchases.set(tokenHash, makePurchase(tokenHash, {
      acknowledgement_state: 'ACKNOWLEDGED',
      encrypted_token: null,
      state_version: 1
    }));

    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({
        status: 200,
        data: {
          voidedPurchases: [
            {
              purchaseToken: rawToken,
              orderId: 'GPA.3397-4525-5274-36451',
              voidedTimeMillis: '1796800000000',
              voidedSource: 1,
              voidedReason: 0
            }
          ]
        }
      })
    });

    assert.equal(stats.revokedCount, 1);
    const updated = db.purchases.get(tokenHash)!;
    assert.equal(updated.status, 'REVOKED');
    assert.equal(updated.acknowledgement_state, 'ACKNOWLEDGED');
    assert.equal(updated.order_id, 'GPA.3397-4525-5274-36451');
    assert.equal(updated.voided_time_ms, 1796800000000);
    assert.equal(updated.voided_source, 1);
    assert.equal(updated.voided_reason, 0);
    assert.equal(updated.revoked_at_ms, NOW_MS);
    assert.equal(updated.revocation_reason, 'GOOGLE_PLAY_VOIDED_DEVELOPER');
    assert.equal(updated.state_version, 2);
  });

  it('revokes pending-acknowledgement purchase and clears encrypted_token + ack schedule', async () => {
    const db = new VoidedMockD1Database();
    const rawToken = 'pending-ack-token';
    const tokenHash = await sha256Hex(rawToken);
    db.purchases.set(tokenHash, makePurchase(tokenHash, {
      acknowledgement_state: 'PENDING',
      encrypted_token: 'v1:iv:ct',
      next_ack_attempt_at: NOW_MS + 60_000,
      ack_claim_expires_at: NOW_MS + 120_000
    }));

    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({
        status: 200,
        data: { voidedPurchases: [{ purchaseToken: rawToken, voidedSource: 0, voidedReason: 1 }] }
      })
    });

    assert.equal(stats.revokedCount, 1);
    const row = db.purchases.get(tokenHash)!;
    assert.equal(row.status, 'REVOKED');
    assert.equal(row.encrypted_token, null);
    assert.equal(row.next_ack_attempt_at, null);
    assert.equal(row.ack_claim_expires_at, null);
    assert.equal(row.acknowledgement_state, 'PENDING');
  });

  it('ignores unknown token, wrong package, wrong product, order ID mismatch, and partial refunds', async () => {
    const db = new VoidedMockD1Database();
    const wrongPkgHash = await sha256Hex('tok-wrong-pkg');
    const wrongProdHash = await sha256Hex('tok-wrong-prod');
    const orderMismatchHash = await sha256Hex('tok-order-mismatch');
    const partialHash = await sha256Hex('tok-partial');

    db.purchases.set(wrongPkgHash, makePurchase(wrongPkgHash, { package_name: 'com.other.app' }));
    db.purchases.set(wrongProdHash, makePurchase(wrongProdHash, { product_id: 'other_sku' }));
    db.purchases.set(orderMismatchHash, makePurchase(orderMismatchHash, { order_id: 'GPA.EXPECTED' }));
    db.purchases.set(partialHash, makePurchase(partialHash));

    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({
        status: 200,
        data: {
          voidedPurchases: [
            { purchaseToken: 'tok-unknown' },
            { purchaseToken: 'tok-wrong-pkg' },
            { purchaseToken: 'tok-wrong-prod' },
            { purchaseToken: 'tok-order-mismatch', orderId: 'GPA.DIFFERENT' },
            { purchaseToken: 'tok-partial', voidedQuantity: 1 }
          ]
        }
      })
    });

    assert.equal(stats.revokedCount, 0);
    assert.equal(stats.unknownTokenCount, 1);
    assert.equal(stats.mismatchCount, 3);
    assert.equal(stats.partialRefundSkippedCount, 1);
    assert.equal(db.purchases.get(wrongPkgHash)!.status, 'ACTIVE');
    assert.equal(db.purchases.get(wrongProdHash)!.status, 'ACTIVE');
    assert.equal(db.purchases.get(orderMismatchHash)!.status, 'ACTIVE');
    assert.equal(db.purchases.get(partialHash)!.status, 'ACTIVE');
  });

  it('handles duplicate API records and already-revoked purchases idempotently', async () => {
    const db = new VoidedMockD1Database();
    const rawToken = 'dup-token';
    const tokenHash = await sha256Hex(rawToken);
    db.purchases.set(tokenHash, makePurchase(tokenHash));

    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({
        status: 200,
        data: {
          voidedPurchases: [
            { purchaseToken: rawToken, orderId: 'GPA.DUP' },
            { purchaseToken: rawToken, orderId: 'GPA.DUP' }
          ]
        }
      })
    });

    assert.equal(stats.revokedCount, 1);
    assert.equal(stats.alreadyRevokedCount, 1);
    assert.equal(db.purchases.get(tokenHash)!.state_version, 2);
  });
});

describe('syncVoidedPurchases — Failure, Concurrency & Regression Isolation', () => {
  it('skips when another run holds an active sync lease', async () => {
    const db = new VoidedMockD1Database();
    db.syncStates.set('com.quicknotes.byhmnth', {
      package_name: 'com.quicknotes.byhmnth',
      last_seen_end_ms: null,
      in_progress_window_start_ms: null,
      in_progress_window_end_ms: null,
      continuation_token: null,
      sync_claim_expires_at: NOW_MS + 60_000,
      last_run_at_ms: NOW_MS - 10_000,
      last_success_at_ms: null,
      consecutive_failures: 0,
      last_error_code: null,
      updated_at_ms: NOW_MS - 10_000
    });

    let apiCalled = false;
    const stats = await syncVoidedPurchases(makeEnv(db), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => {
        apiCalled = true;
        return { status: 200, data: { voidedPurchases: [] } };
      }
    });

    assert.equal(stats.skippedLocked, true);
    assert.equal(apiCalled, false);
  });

  it('preserves cursor on HTTP 401, 403, D1 read/write, CAS conflict, and cursor update failures', async () => {
    for (const [mode, setup] of [
      ['read', (db: VoidedMockD1Database) => { db.failOnRead = true; }],
      ['write', (db: VoidedMockD1Database) => { db.failOnRevokeWrite = true; }],
      ['cas', (db: VoidedMockD1Database) => { db.simulateConcurrentCasOnFirstRevoke = true; }],
      ['cursor', (db: VoidedMockD1Database) => { db.failOnCursorComplete = true; }]
    ] as const) {
      const db = new VoidedMockD1Database();
      const rawToken = `tok-${mode}`;
      const tokenHash = await sha256Hex(rawToken);
      db.purchases.set(tokenHash, makePurchase(tokenHash));
      setup(db);

      const stats = await syncVoidedPurchases(makeEnv(db), {
        nowMs: NOW_MS,
        getAccessTokenFn: async () => 'access-tok',
        listVoidedPurchasesFn: async () => ({
          status: 200,
          data: { voidedPurchases: [{ purchaseToken: rawToken }] }
        })
      });

      assert.equal(stats.cursorAdvanced, false, `mode=${mode} must not advance cursor`);
      assert.ok(stats.errorCode, `mode=${mode} must report errorCode`);
      assert.equal(db.syncStates.get('com.quicknotes.byhmnth')!.last_seen_end_ms, null);
    }

    // HTTP 401
    const db401 = new VoidedMockD1Database();
    const s401 = await syncVoidedPurchases(makeEnv(db401), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({ status: 401, errorCode: 'HTTP_401' })
    });
    assert.equal(s401.errorCode, 'HTTP_401');
    assert.equal(db401.syncStates.get('com.quicknotes.byhmnth')!.consecutive_failures, 1);

    // HTTP 403
    const db403 = new VoidedMockD1Database();
    const s403 = await syncVoidedPurchases(makeEnv(db403), {
      nowMs: NOW_MS,
      getAccessTokenFn: async () => 'access-tok',
      listVoidedPurchasesFn: async () => ({ status: 403, errorCode: 'HTTP_403' })
    });
    assert.equal(s403.errorCode, 'HTTP_403');
    assert.equal(db403.syncStates.get('com.quicknotes.byhmnth')!.consecutive_failures, 1);
  });

  it('scheduled() isolates voided-sync failures so processAckQueue still completes', async () => {
    const db = new VoidedMockD1Database();
    db.failOnClaim = true; // Force voided sync failure

    const pendingPromises: Promise<unknown>[] = [];
    const ctx = {
      waitUntil(p: Promise<unknown>) {
        pendingPromises.push(p);
      },
      passThroughOnException() {}
    } as unknown as ExecutionContext;

    await worker.scheduled({} as ScheduledEvent, makeEnv(db), ctx);
    await Promise.all(pendingPromises);

    // processAckQueue ran independently without throwing
    const ackStats = await processAckQueue(makeEnv(db));
    assert.equal(ackStats.queueDepth, 0);
  });
});
