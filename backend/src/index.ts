// backend/src/index.ts
// Cloudflare Workers Entrypoint for QuickNotes Premium Entitlement Service (BUG-001)

import {
  CheckLeaseStatusRequest,
  CheckLeaseStatusResponse,
  Env,
  LeaseClaims,
  LeaseStatusClaims,
  LeaseStatusValue,
  VerifyPurchaseRequest,
  VerifyPurchaseResponse
} from './types';
import {
  encryptToken,
  sha256Hex,
  signJwsLease,
  signStatusToken,
  verifyLeaseTokenForStatusLookup
} from './crypto';
import {
  acknowledgePurchase,
  evaluateGooglePlayResponse,
  fetchProductPurchaseV2,
  getGoogleAccessToken
} from './google-play';
import {
  getPurchaseStatusByHash,
  insertCancellationTombstone,
  insertPurchase,
  rereadPurchase,
  updatePurchaseCas
} from './db';
import { processAckQueue, syncVoidedPurchases } from './cron';

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);

    // Health check endpoint
    if (request.method === 'GET' && url.pathname === '/health') {
      return new Response(JSON.stringify({ status: 'ok' }), {
        headers: { 'Content-Type': 'application/json' }
      });
    }

    // Purchase verification endpoint
    if (request.method === 'POST' && url.pathname === '/verify-purchase') {
      return handleVerifyPurchase(request, env);
    }

    // Signed lease status check endpoint (Phase 2F.2E.3)
    if (request.method === 'POST' && url.pathname === '/check-lease-status') {
      return handleCheckLeaseStatus(request, env);
    }

    return new Response(JSON.stringify({ error: 'Not Found' }), {
      status: 404,
      headers: { 'Content-Type': 'application/json' }
    });
  },

  async scheduled(event: ScheduledEvent, env: Env, ctx: ExecutionContext): Promise<void> {
    // Run acknowledgement retry queue and voided-purchase synchronization independently
    // so a failure in one never blocks the other.
    ctx.waitUntil(
      Promise.allSettled([
        processAckQueue(env).catch(() => {
          console.error(JSON.stringify({ level: 'ERROR', event: 'CRON_ACK_UNHANDLED_ERROR' }));
        }),
        syncVoidedPurchases(env).catch(() => {
          console.error(JSON.stringify({ level: 'ERROR', event: 'CRON_VOIDED_UNHANDLED_ERROR' }));
        })
      ])
    );
  }
};

function isValidClientIp(ip: string): boolean {
  if (!ip || ip.length > 64) return false;
  // IPv4: four 0-255 octets
  const ipv4Match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(ip);
  if (ipv4Match) {
    return ipv4Match.slice(1).every(octet => {
      const n = Number(octet);
      return n >= 0 && n <= 255 && String(n) === octet;
    });
  }
  // IPv6: hex groups with colons (basic structural check)
  return /^[0-9a-fA-F:]+$/.test(ip) && ip.includes(':');
}

export async function handleVerifyPurchase(request: Request, env: Env): Promise<Response> {
  if (env.VERIFY_RATE_LIMITER) {
    const clientIp = request.headers.get('CF-Connecting-IP')?.trim() ?? '';
    if (!isValidClientIp(clientIp)) {
      return new Response(JSON.stringify({ error: 'Unable to determine client IP' }), {
        status: 400,
        headers: { 'Content-Type': 'application/json' }
      });
    }
    const { success } = await env.VERIFY_RATE_LIMITER.limit({ key: clientIp });
    if (!success) {
      return new Response(JSON.stringify({ error: 'Too Many Requests' }), {
        status: 429,
        headers: { 'Content-Type': 'application/json' }
      });
    }
  }

  const nowMs = Date.now();
  let body: VerifyPurchaseRequest;

  try {
    body = await request.json();
  } catch (_) {
    return new Response(JSON.stringify({ error: 'Invalid JSON payload' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  const {
    purchase_token,
    package_name,
    product_id,
    client_version,
    supported_key_versions
  } = body;

  if (!purchase_token || !package_name || !product_id) {
    return new Response(JSON.stringify({ error: 'Missing required fields' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  // 1. Strict Server-Side Validation of Package Name and Product ID
  if (package_name !== env.PACKAGE_NAME || product_id !== env.PRODUCT_ID) {
    return new Response(
      JSON.stringify({ error: 'Package name or Product ID mismatch' }),
      { status: 400, headers: { 'Content-Type': 'application/json' } }
    );
  }

  // 2. Minimum Supported App Version Check
  if (env.MINIMUM_SUPPORTED_APP_VERSION) {
    const minVersion = parseInt(env.MINIMUM_SUPPORTED_APP_VERSION, 10);
    if (client_version !== undefined && client_version < minVersion) {
      return new Response(
        JSON.stringify({
          error: 'UPGRADE_REQUIRED',
          message: 'Please update Quick Notes to restore your Premium purchase.'
        }),
        { status: 426, headers: { 'Content-Type': 'application/json' } }
      );
    }
  }

  // 3. Server-Controlled Signing Key Selection (Downgrade-Resistant)
  const allowedServerKeys = env.SERVER_ALLOWED_SIGNING_KEYS.split(',').map(k => k.trim());
  let selectedSigningKeyId = env.PRIMARY_SIGNING_KEY_ID;

  if (supported_key_versions && Array.isArray(supported_key_versions)) {
    // Intersect client-supported keys with server-allowed keys
    const validKeys = supported_key_versions.filter(k => allowedServerKeys.includes(k));
    if (validKeys.length > 0) {
      // Pick highest version in intersection (or default primary if present)
      selectedSigningKeyId = validKeys.includes(env.PRIMARY_SIGNING_KEY_ID)
        ? env.PRIMARY_SIGNING_KEY_ID
        : validKeys[validKeys.length - 1];
    }
  }

  const tokenHash = await sha256Hex(purchase_token);

  // 4. Query Google Play Developer API
  if (!env.GOOGLE_SERVICE_ACCOUNT_JSON) {
    return new Response(
      JSON.stringify({ error: 'Google Service Account credentials not configured' }),
      { status: 500, headers: { 'Content-Type': 'application/json' } }
    );
  }

  let accessToken: string;
  try {
    accessToken = await getGoogleAccessToken(env.GOOGLE_SERVICE_ACCOUNT_JSON);
  } catch (_) {
    console.error(JSON.stringify({ level: 'ERROR', event: 'PLAY_AUTH_TOKEN_FAILED' }));
    return new Response(
      JSON.stringify({ error: 'Upstream authentication failed' }),
      { status: 502, headers: { 'Content-Type': 'application/json' } }
    );
  }

  const googleResp = await fetchProductPurchaseV2(env.PACKAGE_NAME, purchase_token, accessToken);
  if (googleResp.status !== 200 || !googleResp.data) {
    console.error(
      JSON.stringify({
        level: 'ERROR',
        event: 'PLAY_UPSTREAM_LOOKUP_FAILED',
        upstream_status: googleResp.status,
        package_name: env.PACKAGE_NAME,
        product_id: env.PRODUCT_ID
      })
    );
    return new Response(
      JSON.stringify({
        error: 'UPSTREAM_LOOKUP_FAILED',
        status: googleResp.status
      }),
      { status: 502, headers: { 'Content-Type': 'application/json' } }
    );
  }

  const evalResult = evaluateGooglePlayResponse(googleResp.data, env.PACKAGE_NAME, env.PRODUCT_ID);

  // ── BRANCH 1: AUTHORITATIVE CANCELLATION ────────────────────────────────────
  if (evalResult.purchaseState === 'CANCELLED') {
    // Persist terminal tombstone / revocation state
    const existing = await rereadPurchase(env.DB, tokenHash);
    let commitSuccess = false;

    if (!existing) {
      const tombstoneRes = await insertCancellationTombstone(env.DB, {
        token_hash: tokenHash,
        key_version: selectedSigningKeyId,
        product_id: env.PRODUCT_ID,
        package_name: env.PACKAGE_NAME,
        acknowledgement_state: evalResult.acknowledgementState === 'ACKNOWLEDGED'
          ? 'ACKNOWLEDGED'
          : 'NOT_APPLICABLE',
        purchase_time_ms: evalResult.purchaseCompletionTimeMs,
        now_ms: nowMs
      });
      commitSuccess = tombstoneRes.success;
    } else if (existing.status !== 'REVOKED') {
      commitSuccess = await updatePurchaseCas(env.DB, {
        token_hash: tokenHash,
        expected_state_version: existing.state_version,
        status: 'REVOKED',
        revocation_reason: 'GOOGLE_PLAY_CANCELLED',
        acknowledgement_state: evalResult.acknowledgementState === 'ACKNOWLEDGED'
          ? 'ACKNOWLEDGED'
          : 'NOT_APPLICABLE',
        encrypted_token: null, // Purged: Authoritatively CANCELLED
        ack_attempt_count: existing.ack_attempt_count,
        next_ack_attempt_at: null,
        ack_claim_expires_at: null,
        last_ack_failure_reason: 'PURCHASE_CANCELLED_UPSTREAM',
        last_check_status: 'REVOKED',
        purchase_time_ms: evalResult.purchaseCompletionTimeMs ?? existing.purchase_time_ms,
        now_ms: nowMs
      });
    } else {
      commitSuccess = true; // Already terminally revoked
    }

    if (!commitSuccess) {
      // Fail closed on persistence failure
      return new Response(
        JSON.stringify({ error: 'Failed to persist cancellation state' }),
        { status: 500, headers: { 'Content-Type': 'application/json' } }
      );
    }

    const respPayload: VerifyPurchaseResponse = {
      status: 'REVOKED',
      reason: 'GOOGLE_PLAY_CANCELLED'
    };
    return new Response(JSON.stringify(respPayload), {
      status: 403,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  // ── BRANCH 2: PAYMENT PENDING ──────────────────────────────────────────────
  if (evalResult.purchaseState === 'PENDING') {
    // Payment deferred/pending; entitlement cannot be granted yet
    const respPayload: VerifyPurchaseResponse = {
      status: 'PENDING',
      reason: 'PAYMENT_PENDING'
    };
    return new Response(JSON.stringify(respPayload), {
      status: 200,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  // ── BRANCH 3: INDETERMINATE OR UNRECOGNIZED STATE ──────────────────────────
  if (evalResult.purchaseState !== 'PURCHASED') {
    console.error(
      JSON.stringify({
        level: 'ERROR',
        event: 'PLAY_EVALUATION_INDETERMINATE',
        reason: evalResult.error ?? 'INDETERMINATE_PURCHASE_STATE',
        raw_purchase_state: evalResult.rawPurchaseState,
        raw_ack_state: evalResult.rawAckState
      })
    );
    return new Response(
      JSON.stringify({ error: 'Indeterminate purchase state' }),
      { status: 502, headers: { 'Content-Type': 'application/json' } }
    );
  }

  // ── BRANCH 4: PURCHASED (ACTIVE) ───────────────────────────────────────────
  let ackState = evalResult.acknowledgementState;

  // Attempt inline acknowledgement if pending
  if (ackState === 'PENDING') {
    const inlineAck = await acknowledgePurchase(env.PACKAGE_NAME, env.PRODUCT_ID, purchase_token, accessToken);
    if (inlineAck.status === 200 || inlineAck.status === 204) {
      ackState = 'ACKNOWLEDGED';
    }
  }

  // Encrypt token only if still pending acknowledgement
  let encryptedToken: string | null = null;
  let nextAckAttemptAt: number | null = null;
  if (ackState === 'PENDING') {
    encryptedToken = await encryptToken(purchase_token, selectedSigningKeyId, env.TOKEN_ENCRYPTION_KEYRING);
    nextAckAttemptAt = nowMs + 5 * 60 * 1000; // First retry in 5 minutes
  }

  // Persist or update D1
  const existing = await rereadPurchase(env.DB, tokenHash);
  let commitSuccess = false;

  if (!existing) {
    const insertRes = await insertPurchase(env.DB, {
      token_hash: tokenHash,
      encrypted_token: encryptedToken,
      key_version: selectedSigningKeyId,
      product_id: env.PRODUCT_ID,
      package_name: env.PACKAGE_NAME,
      status: 'ACTIVE',
      acknowledgement_state: ackState,
      next_ack_attempt_at: nextAckAttemptAt,
      purchase_time_ms: evalResult.purchaseCompletionTimeMs,
      now_ms: nowMs
    });

    if (insertRes.conflict) {
      // Primary-key collision: reread and reconcile
      const re = await rereadPurchase(env.DB, tokenHash);
      if (re && re.status === 'REVOKED') {
        // Terminal revocation protection
        return new Response(
          JSON.stringify({ status: 'REVOKED', reason: 'GOOGLE_PLAY_CANCELLED' }),
          { status: 403, headers: { 'Content-Type': 'application/json' } }
        );
      }
      commitSuccess = true;
    } else {
      commitSuccess = insertRes.success;
    }
  } else {
    if (existing.status === 'REVOKED') {
      // Terminal revocation protection: A revoked record cannot be resurrected
      return new Response(
        JSON.stringify({ status: 'REVOKED', reason: 'GOOGLE_PLAY_CANCELLED' }),
        { status: 403, headers: { 'Content-Type': 'application/json' } }
      );
    }

    commitSuccess = await updatePurchaseCas(env.DB, {
      token_hash: tokenHash,
      expected_state_version: existing.state_version,
      status: 'ACTIVE',
      revocation_reason: null,
      acknowledgement_state: ackState,
      encrypted_token: ackState === 'ACKNOWLEDGED' ? null : (encryptedToken ?? existing.encrypted_token),
      ack_attempt_count: existing.ack_attempt_count,
      next_ack_attempt_at: ackState === 'ACKNOWLEDGED' ? null : existing.next_ack_attempt_at,
      ack_claim_expires_at: null,
      last_ack_failure_reason: null,
      last_check_status: 'SUCCESS',
      purchase_time_ms: evalResult.purchaseCompletionTimeMs ?? existing.purchase_time_ms,
      now_ms: nowMs
    });
  }

  if (!commitSuccess) {
    return new Response(
      JSON.stringify({ error: 'Failed to commit purchase entitlement state' }),
      { status: 500, headers: { 'Content-Type': 'application/json' } }
    );
  }

  // 5. Pre-Issuance Re-Check (Defense-in-Depth against rapid cancellation)
  const preCheckResp = await fetchProductPurchaseV2(env.PACKAGE_NAME, purchase_token, accessToken);
  if (preCheckResp.status === 200 && preCheckResp.data) {
    const preEval = evaluateGooglePlayResponse(preCheckResp.data, env.PACKAGE_NAME, env.PRODUCT_ID);
    if (preEval.purchaseState === 'CANCELLED') {
      const current = await rereadPurchase(env.DB, tokenHash);
      let commitSuccess = false;

      if (current && current.status !== 'REVOKED') {
        commitSuccess = await updatePurchaseCas(env.DB, {
          token_hash: tokenHash,
          expected_state_version: current.state_version,
          status: 'REVOKED',
          revocation_reason: 'GOOGLE_PLAY_CANCELLED',
          acknowledgement_state: 'NOT_APPLICABLE',
          encrypted_token: null,
          ack_attempt_count: current.ack_attempt_count,
          next_ack_attempt_at: null,
          ack_claim_expires_at: null,
          last_ack_failure_reason: 'PURCHASE_CANCELLED_UPSTREAM',
          last_check_status: 'REVOKED',
          purchase_time_ms: preEval.purchaseCompletionTimeMs ?? current.purchase_time_ms,
          now_ms: nowMs
        });
      } else if (current && current.status === 'REVOKED') {
        commitSuccess = true;
      }

      if (!commitSuccess) {
        return new Response(
          JSON.stringify({ error: 'Failed to persist cancellation state' }),
          { status: 500, headers: { 'Content-Type': 'application/json' } }
        );
      }

      return new Response(
        JSON.stringify({ status: 'REVOKED', reason: 'GOOGLE_PLAY_CANCELLED' }),
        { status: 403, headers: { 'Content-Type': 'application/json' } }
      );
    }
  }

  // 6. Sign 7-Day Ed25519 JWS Lease
  const iatSec = Math.floor(nowMs / 1000);
  const expSec = iatSec + 604800; // Exactly 7 days (604,800 seconds)

  const claims: LeaseClaims = {
    iss: env.ISSUER_URL,
    aud: env.PACKAGE_NAME,
    sub: tokenHash,
    entitlement: 'premium',
    product_id: env.PRODUCT_ID,
    status: 'ACTIVE',
    iat: iatSec,
    nbf: iatSec,
    exp: expSec,
    jti: crypto.randomUUID()
  };

  let leaseToken: string;
  try {
    leaseToken = await signJwsLease(claims, selectedSigningKeyId, env.SIGNING_KEYRING);
  } catch (err: any) {
    console.error('[CRYPTO_SIGN_ERROR] Failed to sign JWS lease:', err);
    return new Response(
      JSON.stringify({ error: 'Failed to generate cryptographic entitlement lease' }),
      { status: 500, headers: { 'Content-Type': 'application/json' } }
    );
  }

  const responsePayload: VerifyPurchaseResponse = {
    status: 'ACTIVE',
    lease_token: leaseToken,
    expires_at: expSec
  };

  return new Response(JSON.stringify(responsePayload), {
    status: 200,
    headers: { 'Content-Type': 'application/json' }
  });
}

// ── POST /check-lease-status (Phase 2F.2E.3) ─────────────────────────────────

const CHECK_LEASE_STATUS_MAX_BYTES = 4096;
const STATUS_TOKEN_TTL_SEC = 300; // 5 minutes
const UUID_V4_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export async function handleCheckLeaseStatus(request: Request, env: Env): Promise<Response> {
  // Reuse VERIFY_RATE_LIMITER on this POST route (same per-IP contract as /verify-purchase)
  if (env.VERIFY_RATE_LIMITER) {
    const clientIp = request.headers.get('CF-Connecting-IP')?.trim() ?? '';
    if (!isValidClientIp(clientIp)) {
      return new Response(JSON.stringify({ error: 'Unable to determine client IP' }), {
        status: 400,
        headers: { 'Content-Type': 'application/json' }
      });
    }
    const { success } = await env.VERIFY_RATE_LIMITER.limit({ key: clientIp });
    if (!success) {
      return new Response(JSON.stringify({ error: 'Too Many Requests' }), {
        status: 429,
        headers: { 'Content-Type': 'application/json' }
      });
    }
  }

  // Enforce strict request body size limit before parsing JSON
  const contentLengthHeader = request.headers.get('Content-Length');
  if (contentLengthHeader !== null) {
    const declaredLen = Number(contentLengthHeader);
    if (Number.isFinite(declaredLen) && declaredLen > CHECK_LEASE_STATUS_MAX_BYTES) {
      return new Response(JSON.stringify({ error: 'Payload too large' }), {
        status: 400,
        headers: { 'Content-Type': 'application/json' }
      });
    }
  }

  let rawBody: string;
  try {
    rawBody = await request.text();
  } catch (_) {
    return new Response(JSON.stringify({ error: 'Unable to read request body' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  if (new TextEncoder().encode(rawBody).byteLength > CHECK_LEASE_STATUS_MAX_BYTES) {
    return new Response(JSON.stringify({ error: 'Payload too large' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  let body: Partial<CheckLeaseStatusRequest>;
  try {
    const parsed: unknown = JSON.parse(rawBody);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return new Response(JSON.stringify({ error: 'Invalid JSON payload' }), {
        status: 400,
        headers: { 'Content-Type': 'application/json' }
      });
    }
    body = parsed as Partial<CheckLeaseStatusRequest>;
  } catch (_) {
    return new Response(JSON.stringify({ error: 'Invalid JSON payload' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  const { lease_token, nonce } = body;
  if (
    typeof lease_token !== 'string' ||
    lease_token.trim().length === 0 ||
    typeof nonce !== 'string' ||
    !UUID_V4_RE.test(nonce)
  ) {
    return new Response(JSON.stringify({ error: 'Missing or invalid lease_token or UUIDv4 nonce' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  // Verify submitted compact Ed25519 lease (permits expired leases solely for status lookup)
  const allowedServerKeys = env.SERVER_ALLOWED_SIGNING_KEYS.split(',').map(k => k.trim()).filter(Boolean);
  const verification = await verifyLeaseTokenForStatusLookup(lease_token, {
    signingKeyringJson: env.SIGNING_KEYRING,
    allowedKeyIds: allowedServerKeys,
    expectedIssuer: env.ISSUER_URL,
    expectedAudience: env.PACKAGE_NAME,
    expectedProductId: env.PRODUCT_ID
  });

  if (!verification.valid) {
    console.warn(
      JSON.stringify({
        level: 'WARN',
        event: 'LEASE_STATUS_REJECTED',
        reason: verification.reason
      })
    );
    return new Response(JSON.stringify({ error: 'Invalid lease token' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  // Read-only D1 lookup (works identically when encrypted_token is NULL)
  let record;
  try {
    record = await getPurchaseStatusByHash(env.DB, verification.lease.sub);
  } catch (_) {
    console.error(JSON.stringify({ level: 'ERROR', event: 'LEASE_STATUS_DB_ERROR' }));
    return new Response(JSON.stringify({ error: 'Internal server error' }), {
      status: 500,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  let status: LeaseStatusValue;
  let reason: string | null = null;
  let stateVersion: number | null = null;

  if (!record) {
    status = 'UNKNOWN';
  } else if (record.status === 'REVOKED') {
    status = 'REVOKED';
    reason = record.revocation_reason ?? null;
    stateVersion = record.state_version;
  } else {
    status = 'ACTIVE';
    reason = null;
    stateVersion = record.state_version;
  }

  // Sign short-lived Ed25519 status token (typ: 'status+jwt', TTL: 300s)
  const iatSec = Math.floor(Date.now() / 1000);
  const claims: LeaseStatusClaims = {
    iss: env.ISSUER_URL,
    aud: env.PACKAGE_NAME,
    sub: verification.lease.sub,
    lease_jti: verification.lease.jti,
    nonce,
    typ: 'status+jwt',
    status,
    reason,
    state_version: stateVersion,
    iat: iatSec,
    exp: iatSec + STATUS_TOKEN_TTL_SEC
  };

  let statusToken: string;
  try {
    statusToken = await signStatusToken(claims, env.PRIMARY_SIGNING_KEY_ID, env.SIGNING_KEYRING);
  } catch (_) {
    console.error(JSON.stringify({ level: 'ERROR', event: 'LEASE_STATUS_SIGN_ERROR' }));
    return new Response(JSON.stringify({ error: 'Internal server error' }), {
      status: 500,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  const responsePayload: CheckLeaseStatusResponse = {
    status,
    status_token: statusToken,
    server_time: iatSec
  };

  return new Response(JSON.stringify(responsePayload), {
    status: 200,
    headers: { 'Content-Type': 'application/json' }
  });
}
