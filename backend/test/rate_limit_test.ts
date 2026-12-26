// backend/test/rate_limit_test.ts
// Focused tests for POST /verify-purchase rate limiting (Phase 2E.3D)

import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index';
import type { Env } from '../src/types';

function createMockDb(): D1Database {
  let called = false;
  const mock = {
    prepare() {
      called = true;
      throw new Error('D1 must not be called for rate-limited or invalid-IP requests');
    },
  } as unknown as D1Database;
  (mock as unknown as { __wasCalled: () => boolean }).__wasCalled = () => called;
  return mock;
}

function createEnv(limiter?: RateLimit): Env {
  return {
    DB: createMockDb(),
    VERIFY_RATE_LIMITER: limiter,
    PACKAGE_NAME: 'com.quicknotes.byhmnth',
    PRODUCT_ID: 'quicknotes_premium_lifetime',
    ISSUER_URL: 'https://quicknotes-entitlements.hemanth1-adapala.workers.dev',
    PRIMARY_SIGNING_KEY_ID: 'prod-v1',
    SERVER_ALLOWED_SIGNING_KEYS: 'prod-v1',
    TOKEN_ENCRYPTION_KEYRING: '{}',
    SIGNING_KEYRING: '{}',
  };
}

const dummyCtx = {
  waitUntil() {},
  passThroughOnException() {},
} as unknown as ExecutionContext;

test('GET /health does not invoke rate limiter', async () => {
  let calls = 0;
  const env = createEnv({
    async limit() {
      calls++;
      return { success: true };
    },
  });
  const res = await worker.fetch(new Request('https://example.workers.dev/health'), env, dummyCtx);
  assert.equal(res.status, 200);
  assert.equal(calls, 0);
});

test('other paths and methods do not invoke rate limiter', async () => {
  let calls = 0;
  const env = createEnv({
    async limit() {
      calls++;
      return { success: true };
    },
  });
  const getRes = await worker.fetch(
    new Request('https://example.workers.dev/verify-purchase', { method: 'GET' }),
    env,
    dummyCtx
  );
  assert.equal(getRes.status, 404);

  const otherRes = await worker.fetch(
    new Request('https://example.workers.dev/other', { method: 'POST' }),
    env,
    dummyCtx
  );
  assert.equal(otherRes.status, 404);
  assert.equal(calls, 0);
});

test('POST /verify-purchase returns 429 and skips D1/Play when rate limited', async () => {
  const seenKeys: string[] = [];
  const env = createEnv({
    async limit({ key }: { key: string }) {
      seenKeys.push(key);
      return { success: false };
    },
  });
  const req = new Request('https://example.workers.dev/verify-purchase', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'CF-Connecting-IP': '203.0.113.10',
    },
    body: JSON.stringify({
      purchase_token: 'tok',
      package_name: 'com.quicknotes.byhmnth',
      product_id: 'quicknotes_premium_lifetime',
    }),
  });
  const res = await worker.fetch(req, env, dummyCtx);
  assert.equal(res.status, 429);
  assert.deepEqual(await res.json(), { error: 'Too Many Requests' });
  assert.deepEqual(seenKeys, ['203.0.113.10']);
});

test('POST /verify-purchase uses distinct keys for different IPs and allows valid IPv6', async () => {
  const seenKeys: string[] = [];
  const env = createEnv({
    async limit({ key }: { key: string }) {
      seenKeys.push(key);
      return { success: true };
    },
  });

  for (const ip of ['198.51.100.1', '2001:db8::1']) {
    const req = new Request('https://example.workers.dev/verify-purchase', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': ip },
      body: 'not-json',
    });
    const res = await worker.fetch(req, env, dummyCtx);
    // Passes rate limiter and reaches existing JSON validation (400)
    assert.equal(res.status, 400);
  }
  assert.deepEqual(seenKeys, ['198.51.100.1', '2001:db8::1']);
});

test('POST /verify-purchase rejects missing or malformed CF-Connecting-IP safely', async () => {
  let limiterCalls = 0;
  const env = createEnv({
    async limit() {
      limiterCalls++;
      return { success: true };
    },
  });

  for (const ip of [null, '', 'not-an-ip', '999.999.999.999']) {
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (ip !== null) headers['CF-Connecting-IP'] = ip;
    const req = new Request('https://example.workers.dev/verify-purchase', {
      method: 'POST',
      headers,
      body: JSON.stringify({}),
    });
    const res = await worker.fetch(req, env, dummyCtx);
    assert.equal(res.status, 400);
    assert.deepEqual(await res.json(), { error: 'Unable to determine client IP' });
  }
  assert.equal(limiterCalls, 0);
});
