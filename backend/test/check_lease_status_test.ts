// backend/test/check_lease_status_test.ts
// Comprehensive security & functional tests for POST /check-lease-status (Phase 2F.2E.3)

import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  base64UrlToBytes,
  bytesToBase64,
  bytesToBase64Url,
  bytesToString,
  sha256Hex,
  signJwsLease,
  signStatusToken,
  stringToBytes
} from '../src/crypto';
import worker from '../src/index';
import { Env, LeaseClaims, LeaseStatusClaims, PurchaseStatus } from '../src/types';

interface MockStatusRow {
  token_hash: string;
  status: PurchaseStatus;
  revocation_reason: string | null;
  state_version: number;
  encrypted_token: string | null;
}

class StatusMockD1 {
  rows: Map<string, MockStatusRow> = new Map();
  writeCount = 0;
  shouldThrowOnRead = false;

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
        if (db.shouldThrowOnRead) throw new Error('D1_CONNECTION_LOST');
        if (this._query.includes('FROM purchases WHERE token_hash = ?')) {
          const row = db.rows.get(this._bindings[0]);
          if (!row) return null;
          return {
            token_hash: row.token_hash,
            status: row.status,
            revocation_reason: row.revocation_reason,
            state_version: row.state_version
          } as unknown as T;
        }
        return null;
      },
      async run(): Promise<{ meta: { changes: number } }> {
        db.writeCount++;
        throw new Error('UNEXPECTED_WRITE_ON_READ_ONLY_ENDPOINT');
      }
    };
  }
}

async function generateEd25519KeypairBase64() {
  const pair = (await crypto.subtle.generateKey({ name: 'Ed25519' }, true, ['sign', 'verify'])) as CryptoKeyPair;
  const pkcs8 = new Uint8Array((await crypto.subtle.exportKey('pkcs8', pair.privateKey)) as ArrayBuffer);
  return {
    privateKeyB64: bytesToBase64(pkcs8),
    publicKey: pair.publicKey
  };
}

async function verifyStatusJws(token: string, publicKey: CryptoKey) {
  const parts = token.split('.');
  assert.equal(parts.length, 3, 'status_token must be compact 3-part JWS');
  const header = JSON.parse(bytesToString(base64UrlToBytes(parts[0])));
  const payload = JSON.parse(bytesToString(base64UrlToBytes(parts[1])));
  const sig = base64UrlToBytes(parts[2]);
  const ok = await crypto.subtle.verify('Ed25519', publicKey, sig, stringToBytes(`${parts[0]}.${parts[1]}`));
  assert.equal(ok, true, 'status_token Ed25519 signature must verify');
  return { header, payload: payload as LeaseStatusClaims };
}

const ISSUER = 'https://quicknotes-entitlements-staging.hemanth1-adapala.workers.dev';
const PKG = 'com.quicknotes.byhmnth';
const SKU = 'quicknotes_premium_lifetime';
const VALID_NONCE = '550e8400-e29b-41d4-a716-446655440000';
const VALID_JTI = '11111111-2222-4333-8444-555555555555';

function makeRequest(body: unknown, ip: string = '203.0.113.10', rawString?: string): Request {
  return new Request(`${ISSUER}/check-lease-status`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'CF-Connecting-IP': ip
    },
    body: rawString ?? JSON.stringify(body)
  });
}

function makeBaseClaims(sub: string, overrides: Partial<LeaseClaims> = {}): LeaseClaims {
  const nowSec = Math.floor(Date.now() / 1000);
  return {
    iss: ISSUER,
    aud: PKG,
    sub,
    entitlement: 'premium',
    product_id: SKU,
    status: 'ACTIVE',
    iat: nowSec - 60,
    nbf: nowSec - 60,
    exp: nowSec - 60 + 604800,
    jti: VALID_JTI,
    ...overrides
  };
}

describe('POST /check-lease-status (Phase 2F.2E.3)', async () => {
  const primary = await generateEd25519KeypairBase64();
  const other = await generateEd25519KeypairBase64();
  const keyring = JSON.stringify({ v1: primary.privateKeyB64 });

  function makeEnv(db: StatusMockD1, overrides: Partial<Env> = {}): Env {
    return {
      DB: db as unknown as D1Database,
      PACKAGE_NAME: PKG,
      PRODUCT_ID: SKU,
      ISSUER_URL: ISSUER,
      PRIMARY_SIGNING_KEY_ID: 'v1',
      SERVER_ALLOWED_SIGNING_KEYS: 'v1',
      TOKEN_ENCRYPTION_KEYRING: '{}',
      SIGNING_KEYRING: keyring,
      VERIFY_RATE_LIMITER: {
        limit: async () => ({ success: true })
      },
      ...overrides
    };
  }

  it('1. returns signed ACTIVE status token for valid active lease without D1 writes', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('active-tok');
    db.rows.set(sub, {
      token_hash: sub,
      status: 'ACTIVE',
      revocation_reason: null,
      state_version: 3,
      encrypted_token: null
    });

    const lease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);
    const resp = await worker.fetch(makeRequest({ lease_token: lease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(resp.status, 200);
    const body = (await resp.json()) as any;
    assert.equal(body.status, 'ACTIVE');
    assert.equal(typeof body.server_time, 'number');

    const { header, payload } = await verifyStatusJws(body.status_token, primary.publicKey);
    assert.equal(header.alg, 'EdDSA');
    assert.equal(header.typ, 'status+jwt');
    assert.equal(header.kid, 'v1');
    assert.equal(payload.typ, 'status+jwt');
    assert.equal(payload.sub, sub);
    assert.equal(payload.lease_jti, VALID_JTI);
    assert.equal(payload.nonce, VALID_NONCE);
    assert.equal(payload.status, 'ACTIVE');
    assert.equal(payload.reason, null);
    assert.equal(payload.state_version, 3);
    assert.equal(payload.exp - payload.iat, 300);
    assert.equal(db.writeCount, 0);
  });

  it('2. returns signed REVOKED status token for revoked row with encrypted_token = NULL', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('revoked-tok');
    db.rows.set(sub, {
      token_hash: sub,
      status: 'REVOKED',
      revocation_reason: 'GOOGLE_PLAY_VOIDED_DEVELOPER',
      state_version: 2,
      encrypted_token: null
    });

    const lease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);
    const resp = await worker.fetch(makeRequest({ lease_token: lease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(resp.status, 200);
    const body = (await resp.json()) as any;
    assert.equal(body.status, 'REVOKED');

    const { payload } = await verifyStatusJws(body.status_token, primary.publicKey);
    assert.equal(payload.status, 'REVOKED');
    assert.equal(payload.reason, 'GOOGLE_PLAY_VOIDED_DEVELOPER');
    assert.equal(payload.state_version, 2);
    assert.equal(db.writeCount, 0);
  });

  it('3. returns signed UNKNOWN (never REVOKED) when purchase row is missing', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('missing-tok');
    const lease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);

    const resp = await worker.fetch(makeRequest({ lease_token: lease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(resp.status, 200);
    const body = (await resp.json()) as any;
    assert.equal(body.status, 'UNKNOWN');

    const { payload } = await verifyStatusJws(body.status_token, primary.publicKey);
    assert.equal(payload.status, 'UNKNOWN');
    assert.equal(payload.state_version, null);
    assert.equal(payload.reason, null);
  });

  it('4. allows recently expired validly-signed lease for status lookup without renewing', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('expired-tok');
    db.rows.set(sub, {
      token_hash: sub,
      status: 'REVOKED',
      revocation_reason: 'GOOGLE_PLAY_VOIDED_DEVELOPER',
      state_version: 2,
      encrypted_token: null
    });

    const nowSec = Math.floor(Date.now() / 1000);
    const expiredLease = await signJwsLease(
      makeBaseClaims(sub, { iat: nowSec - 700000, nbf: nowSec - 700000, exp: nowSec - 95200 }),
      'v1',
      keyring
    );

    const resp = await worker.fetch(makeRequest({ lease_token: expiredLease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(resp.status, 200);
    const body = (await resp.json()) as any;
    assert.equal(body.status, 'REVOKED');
    assert.equal(body.lease_token, undefined, 'must never issue a replacement entitlement lease');
  });

  it('5. rejects invalid signature, tampered payload, and wrong signing key with 401', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('tamper-tok');
    const validLease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);
    const parts = validLease.split('.');

    // Tampered payload
    const fakePayload = bytesToBase64Url(stringToBytes(JSON.stringify(makeBaseClaims(await sha256Hex('other-tok')))));
    const tampered = `${parts[0]}.${fakePayload}.${parts[2]}`;
    const r1 = await worker.fetch(makeRequest({ lease_token: tampered, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(r1.status, 401);

    // Wrong key signature claiming kid 'v1'
    const wrongKeyLease = await signJwsLease(makeBaseClaims(sub), 'v1', JSON.stringify({ v1: other.privateKeyB64 }));
    const r2 = await worker.fetch(makeRequest({ lease_token: wrongKeyLease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(r2.status, 401);
  });

  it('6. rejects wrong iss, aud, product_id, entitlement, alg, kid, and malformed jti with 401', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('claims-tok');
    const badClaims: Array<Partial<LeaseClaims>> = [
      { iss: 'https://evil.example.com' },
      { aud: 'com.other.app' },
      { product_id: 'other_sku' },
      { entitlement: 'free' },
      { status: 'REVOKED' },
      { jti: '' },
      { jti: 'short' }
    ];

    for (const override of badClaims) {
      const lease = await signJwsLease(makeBaseClaims(sub, override), 'v1', keyring);
      const r = await worker.fetch(makeRequest({ lease_token: lease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
      assert.equal(r.status, 401, `expected 401 for override ${JSON.stringify(override)}`);
    }

    // Unknown kid
    const unknownKidKeyring = JSON.stringify({ v1: primary.privateKeyB64, v9: other.privateKeyB64 });
    const unknownKidLease = await signJwsLease(makeBaseClaims(sub), 'v9', unknownKidKeyring);
    const rKid = await worker.fetch(makeRequest({ lease_token: unknownKidLease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(rKid.status, 401);

    // Wrong alg
    const h = bytesToBase64Url(stringToBytes(JSON.stringify({ alg: 'none', typ: 'JWT', kid: 'v1' })));
    const p = bytesToBase64Url(stringToBytes(JSON.stringify(makeBaseClaims(sub))));
    const rAlg = await worker.fetch(makeRequest({ lease_token: `${h}.${p}.sig`, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(rAlg.status, 401);
  });

  it('7. rejects status_token submitted as lease_token (type confusion)', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('confusion-tok');
    const nowSec = Math.floor(Date.now() / 1000);
    const statusJwt = await signStatusToken(
      {
        iss: ISSUER,
        aud: PKG,
        sub,
        lease_jti: VALID_JTI,
        nonce: VALID_NONCE,
        typ: 'status+jwt',
        status: 'ACTIVE',
        reason: null,
        state_version: 1,
        iat: nowSec,
        exp: nowSec + 300
      },
      'v1',
      keyring
    );

    const r = await worker.fetch(makeRequest({ lease_token: statusJwt, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(r.status, 401);
  });

  it('8. rejects invalid UUIDv4 nonce, malformed JSON, and oversized body with 400', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('bad-input-tok');
    const lease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);

    // Non-UUIDv4 nonce (version 1)
    const r1 = await worker.fetch(makeRequest({ lease_token: lease, nonce: '550e8400-e29b-11d4-a716-446655440000' }), makeEnv(db), {} as ExecutionContext);
    assert.equal(r1.status, 400);

    // Malformed JSON
    const r2 = await worker.fetch(makeRequest(null, '203.0.113.10', '{bad json'), makeEnv(db), {} as ExecutionContext);
    assert.equal(r2.status, 400);

    // Oversized body (>4096 bytes)
    const huge = JSON.stringify({ lease_token: 'x'.repeat(5000), nonce: VALID_NONCE });
    const r3 = await worker.fetch(makeRequest(null, '203.0.113.10', huge), makeEnv(db), {} as ExecutionContext);
    assert.equal(r3.status, 400);
  });

  it('9. returns 500 on D1 error (never UNKNOWN) and 500 on signing failure', async () => {
    const db = new StatusMockD1();
    db.shouldThrowOnRead = true;
    const sub = await sha256Hex('err-tok');
    const lease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);

    const rDb = await worker.fetch(makeRequest({ lease_token: lease, nonce: VALID_NONCE }), makeEnv(db), {} as ExecutionContext);
    assert.equal(rDb.status, 500);

    // Signing failure (primary key missing during sign while v1 still verifies)
    const db2 = new StatusMockD1();
    const rSign = await worker.fetch(
      makeRequest({ lease_token: lease, nonce: VALID_NONCE }),
      makeEnv(db2, { PRIMARY_SIGNING_KEY_ID: 'missing-key' }),
      {} as ExecutionContext
    );
    assert.equal(rSign.status, 500);
  });

  it('10. enforces rate limiter and returns 429 when exceeded', async () => {
    const db = new StatusMockD1();
    const sub = await sha256Hex('rl-tok');
    const lease = await signJwsLease(makeBaseClaims(sub), 'v1', keyring);

    const r = await worker.fetch(
      makeRequest({ lease_token: lease, nonce: VALID_NONCE }),
      makeEnv(db, { VERIFY_RATE_LIMITER: { limit: async () => ({ success: false }) } }),
      {} as ExecutionContext
    );
    assert.equal(r.status, 429);
  });
});
