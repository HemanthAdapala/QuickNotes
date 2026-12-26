// backend/src/google-play.ts
// Google Play Developer API v3 REST Client and Evaluation Logic

import {
  EvaluatedValidationResult,
  ProductPurchaseV2,
  VoidedPurchasesListResponse
} from './types';
import { bytesToBase64Url, stringToBytes } from './crypto';

const DEFAULT_FETCH_TIMEOUT_MS = 10_000;
const VOIDED_PURCHASES_MAX_RETRIES = 2;
const VOIDED_PURCHASES_RETRY_BASE_MS = 250;

export async function fetchWithTimeout(
  url: string,
  init: RequestInit,
  timeoutMs: number = DEFAULT_FETCH_TIMEOUT_MS
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new Error('FETCH_TIMEOUT')), timeoutMs);
  try {
    return await fetch(url, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

// In-memory token cache within the isolate
let cachedAccessToken: { token: string; expiresAtMs: number } | null = null;

function indeterminateResult(
  rawPurchaseState: string,
  rawAckState: string,
  error: string
): EvaluatedValidationResult {
  return {
    purchaseState: 'INDETERMINATE',
    acknowledgementState: 'UNSPECIFIED',
    rawPurchaseState,
    rawAckState,
    purchaseCompletionTimeMs: null,
    error
  };
}

export function evaluateGooglePlayResponse(
  data: ProductPurchaseV2,
  expectedPackage: string,
  expectedSku: string
): EvaluatedValidationResult {
  // 0. Object structure and resource kind validation (Fail-Closed)
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    return indeterminateResult('MALFORMED_RESPONSE', 'MALFORMED_RESPONSE', 'MALFORMED_RESPONSE');
  }

  if (data.kind !== undefined && data.kind !== 'androidpublisher#productPurchaseV2') {
    return indeterminateResult('UNEXPECTED_KIND', 'UNEXPECTED_KIND', 'UNEXPECTED_RESOURCE_KIND');
  }

  // 1. Optional Package Name Defense-in-Depth
  // Real Google Play ProductPurchaseV2 responses omit packageName because package binding
  // is enforced by the API request path parameter; reject only explicit mismatches.
  if (data.packageName !== undefined && data.packageName !== expectedPackage) {
    return indeterminateResult('INVALID_PACKAGE', 'INVALID_PACKAGE', 'PACKAGE_NAME_MISMATCH');
  }

  // 2. Line Item & SKU Validation
  const hasValidSku =
    Array.isArray(data.productLineItem) &&
    data.productLineItem.some(
      item => item !== null && typeof item === 'object' && item.productId === expectedSku
    );
  if (!hasValidSku) {
    return indeterminateResult('SKU_MISMATCH', 'SKU_MISMATCH', 'PRODUCT_ID_NOT_FOUND');
  }

  // 3. Purchase State Evaluation (Fail-Closed)
  const rawPurchase = data.purchaseStateContext?.purchaseState ?? 'MISSING';
  let evaluatedPurchase: EvaluatedValidationResult['purchaseState'];
  let error: string | undefined;
  switch (rawPurchase) {
    case 'PURCHASED':
      evaluatedPurchase = 'PURCHASED';
      break;
    case 'PENDING':
      evaluatedPurchase = 'PENDING';
      break;
    case 'CANCELLED':
      evaluatedPurchase = 'CANCELLED';
      break;
    default:
      // Unknown enum or PURCHASE_STATE_UNSPECIFIED: Indeterminate; never assume cancellation
      evaluatedPurchase = 'INDETERMINATE';
      error = rawPurchase === 'MISSING' ? 'PURCHASE_STATE_MISSING' : 'UNRECOGNIZED_PURCHASE_STATE';
      break;
  }

  // 4. Acknowledgement State Evaluation (Fail-Closed; Do NOT coerce to PENDING)
  const rawAck = data.acknowledgementState ?? 'MISSING';
  let evaluatedAck: EvaluatedValidationResult['acknowledgementState'];
  switch (rawAck) {
    case 'ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED':
      evaluatedAck = 'ACKNOWLEDGED';
      break;
    case 'ACKNOWLEDGEMENT_STATE_PENDING':
      evaluatedAck = 'PENDING';
      break;
    default:
      // Unknown enum, ACKNOWLEDGEMENT_STATE_UNSPECIFIED, or missing: Strictly indeterminate
      evaluatedAck = 'UNSPECIFIED';
      break;
  }

  // 5. Parse top-level purchaseCompletionTime (RFC 3339 string to Unix ms)
  let completionTimeMs: number | null = null;
  const rawTime =
    typeof data.purchaseCompletionTime === 'string' ? data.purchaseCompletionTime : undefined;
  if (rawTime) {
    const parsed = Date.parse(rawTime);
    if (!isNaN(parsed)) {
      completionTimeMs = parsed;
    }
  }

  const orderId = typeof data.orderId === 'string' && data.orderId.trim().length > 0
    ? data.orderId.trim()
    : null;

  return {
    purchaseState: evaluatedPurchase,
    acknowledgementState: evaluatedAck,
    rawPurchaseState: String(rawPurchase),
    rawAckState: String(rawAck),
    purchaseCompletionTimeMs: completionTimeMs,
    orderId,
    ...(error !== undefined ? { error } : {})
  };
}

export async function getGoogleAccessToken(serviceAccountJson: string): Promise<string> {
  const now = Date.now();
  if (cachedAccessToken && cachedAccessToken.expiresAtMs > now + 60000) {
    return cachedAccessToken.token;
  }

  const sa = JSON.parse(serviceAccountJson);
  const nowSec = Math.floor(now / 1000);
  const expSec = nowSec + 3600;

  const header = { alg: 'RS256', typ: 'JWT' };
  const claimSet = {
    iss: sa.client_email,
    scope: 'https://www.googleapis.com/auth/androidpublisher',
    aud: 'https://oauth2.googleapis.com/token',
    exp: expSec,
    iat: nowSec
  };

  const encodedHeader = bytesToBase64Url(stringToBytes(JSON.stringify(header)));
  const encodedClaims = bytesToBase64Url(stringToBytes(JSON.stringify(claimSet)));
  const signingInput = `${encodedHeader}.${encodedClaims}`;

  // Clean and import RSA private key
  const pem = sa.private_key
    .replace(/-----BEGIN PRIVATE KEY-----/, '')
    .replace(/-----END PRIVATE KEY-----/, '')
    .replace(/\s+/g, '');
  const binaryDer = atob(pem);
  const keyBytes = new Uint8Array(binaryDer.length);
  for (let i = 0; i < binaryDer.length; i++) {
    keyBytes[i] = binaryDer.charCodeAt(i);
  }

  const rsaKey = await crypto.subtle.importKey(
    'pkcs8',
    keyBytes,
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
    false,
    ['sign']
  );

  const sigBuffer = await crypto.subtle.sign(
    'RSASSA-PKCS1-v1_5',
    rsaKey,
    stringToBytes(signingInput)
  );

  const assertion = `${signingInput}.${bytesToBase64Url(new Uint8Array(sigBuffer))}`;

  const tokenResp = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion
    })
  });

  if (!tokenResp.ok) {
    const errText = await tokenResp.text();
    throw new Error(`Google OAuth2 token exchange failed (${tokenResp.status}): ${errText}`);
  }

  const tokenData = (await tokenResp.json()) as { access_token: string; expires_in: number };
  cachedAccessToken = {
    token: tokenData.access_token,
    expiresAtMs: now + (tokenData.expires_in * 1000)
  };

  return cachedAccessToken.token;
}

export async function fetchProductPurchaseV2(
  packageName: string,
  token: string,
  accessToken: string
): Promise<{ status: number; data?: ProductPurchaseV2; errorText?: string }> {
  const url = `https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${encodeURIComponent(
    packageName
  )}/purchases/productsv2/tokens/${encodeURIComponent(token)}`;

  try {
    const resp = await fetch(url, {
      method: 'GET',
      headers: {
        Authorization: `Bearer ${accessToken}`,
        Accept: 'application/json'
      }
    });

    if (resp.status === 200) {
      const data = (await resp.json()) as ProductPurchaseV2;
      return { status: 200, data };
    } else {
      const errorText = await resp.text();
      return { status: resp.status, errorText };
    }
  } catch (err: any) {
    return { status: 502, errorText: String(err?.message ?? err) };
  }
}

export interface ListVoidedPurchasesParams {
  packageName: string;
  accessToken: string;
  startTimeMs?: number;
  endTimeMs?: number;
  maxResults?: number;
  continuationToken?: string;
  type?: number; // 0 = in-app one-time products only (default)
  includeQuantityBasedPartialRefund?: boolean;
  timeoutMs?: number;
  maxRetries?: number;
  sleepFn?: (ms: number) => Promise<void>;
}

export interface ListVoidedPurchasesResult {
  status: number;
  data?: VoidedPurchasesListResponse;
  errorCode?: string;
  errorText?: string;
}

function classifyHttpError(status: number): string {
  if (status === 401) return 'HTTP_401';
  if (status === 403) return 'HTTP_403';
  if (status === 429) return 'HTTP_429';
  if (status === 400) return 'HTTP_400';
  if (status >= 500 && status <= 599) return `HTTP_${status}`;
  return `HTTP_${status}`;
}

export async function listVoidedPurchases(
  params: ListVoidedPurchasesParams
): Promise<ListVoidedPurchasesResult> {
  const {
    packageName,
    accessToken,
    startTimeMs,
    endTimeMs,
    maxResults = 100,
    continuationToken,
    type = 0,
    includeQuantityBasedPartialRefund = false,
    timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
    maxRetries = VOIDED_PURCHASES_MAX_RETRIES,
    sleepFn = (ms: number) => new Promise(resolve => setTimeout(resolve, ms))
  } = params;

  const query = new URLSearchParams();
  query.set('maxResults', String(Math.max(1, Math.min(1000, Math.floor(maxResults)))));
  query.set('type', String(type));
  query.set('includeQuantityBasedPartialRefund', includeQuantityBasedPartialRefund ? 'true' : 'false');

  // Google Play API rule: when a continuation token is provided, startTime and endTime
  // are ignored by the API and must not be reused.
  if (continuationToken) {
    query.set('token', continuationToken);
  } else {
    if (startTimeMs !== undefined) {
      query.set('startTime', String(Math.floor(startTimeMs)));
    }
    if (endTimeMs !== undefined) {
      query.set('endTime', String(Math.floor(endTimeMs)));
    }
  }

  const url = `https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${encodeURIComponent(
    packageName
  )}/purchases/voidedpurchases?${query.toString()}`;

  let lastResult: ListVoidedPurchasesResult = {
    status: 502,
    errorCode: 'NETWORK_ERROR',
    errorText: 'No attempts executed'
  };

  for (let attempt = 0; attempt <= maxRetries; attempt++) {
    try {
      const resp = await fetchWithTimeout(
        url,
        {
          method: 'GET',
          headers: {
            Authorization: `Bearer ${accessToken}`,
            Accept: 'application/json'
          }
        },
        timeoutMs
      );

      if (resp.status === 200) {
        const parsed: unknown = await resp.json();
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          return {
            status: 502,
            errorCode: 'MALFORMED_RESPONSE',
            errorText: 'Voided purchases response is not a JSON object'
          };
        }
        const data = parsed as VoidedPurchasesListResponse;
        if (data.voidedPurchases !== undefined && !Array.isArray(data.voidedPurchases)) {
          return {
            status: 502,
            errorCode: 'MALFORMED_RESPONSE',
            errorText: 'voidedPurchases field is not an array'
          };
        }
        return { status: 200, data };
      }

      const errorText = await resp.text();
      const errorCode = classifyHttpError(resp.status);
      lastResult = { status: resp.status, errorCode, errorText: errorText.slice(0, 200) };

      // Retry only transient failures: 429 or 5xx
      const isTransient = resp.status === 429 || (resp.status >= 500 && resp.status <= 599);
      if (!isTransient || attempt === maxRetries) {
        return lastResult;
      }

      const delayMs = VOIDED_PURCHASES_RETRY_BASE_MS * Math.pow(2, attempt);
      await sleepFn(delayMs);
    } catch (err: any) {
      const msg = String(err?.message ?? err);
      const isTimeout =
        err?.name === 'AbortError' || msg.includes('FETCH_TIMEOUT') || msg.toLowerCase().includes('timeout');
      lastResult = {
        status: isTimeout ? 504 : 502,
        errorCode: isTimeout ? 'TIMEOUT' : 'NETWORK_ERROR',
        errorText: msg.slice(0, 200)
      };

      if (attempt === maxRetries) {
        return lastResult;
      }

      const delayMs = VOIDED_PURCHASES_RETRY_BASE_MS * Math.pow(2, attempt);
      await sleepFn(delayMs);
    }
  }

  return lastResult;
}

export async function acknowledgePurchase(
  packageName: string,
  productId: string,
  token: string,
  accessToken: string
): Promise<{ status: number; errorText?: string }> {
  const url = `https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${encodeURIComponent(
    packageName
  )}/purchases/products/${encodeURIComponent(productId)}/tokens/${encodeURIComponent(token)}:acknowledge`;

  try {
    const resp = await fetch(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${accessToken}`,
        'Content-Type': 'application/json'
      },
      body: JSON.stringify({})
    });

    if (resp.status === 200 || resp.status === 204) {
      return { status: resp.status };
    } else {
      const errorText = await resp.text();
      return { status: resp.status, errorText };
    }
  } catch (err: any) {
    return { status: 502, errorText: String(err?.message ?? err) };
  }
}
