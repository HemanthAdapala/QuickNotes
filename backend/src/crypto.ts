// backend/src/crypto.ts
// Cryptographic utilities using WebCrypto SubtleCrypto APIs

import { LeaseClaims, LeaseStatusClaims } from './types';

export function bytesToBase64Url(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary)
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
}

export function base64UrlToBytes(str: string): Uint8Array {
  let base64 = str.replace(/-/g, '+').replace(/_/g, '/');
  while (base64.length % 4 !== 0) {
    base64 += '=';
  }
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export function base64ToBytes(base64: string): Uint8Array {
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

export function stringToBytes(str: string): Uint8Array {
  return new TextEncoder().encode(str);
}

export function bytesToString(bytes: Uint8Array): string {
  return new TextDecoder().decode(bytes);
}

export async function sha256Hex(message: string): Promise<string> {
  const data = stringToBytes(message);
  const hashBuffer = await crypto.subtle.digest('SHA-256', data);
  const hashArray = Array.from(new Uint8Array(hashBuffer));
  return hashArray.map(b => b.toString(16).padStart(2, '0')).join('');
}

// ── Keyring Parsing Helper ───────────────────────────────────────────────────

export function parseKeyringJson(raw: string): Record<string, string> {
  // Remove at most one leading UTF-8 BOM (U+FEFF) without modifying any other characters
  const normalized = raw.startsWith('\uFEFF') ? raw.slice(1) : raw;
  const parsed: unknown = JSON.parse(normalized);

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error('Keyring must be a JSON object mapping key IDs to key material');
  }

  const record = parsed as Record<string, unknown>;
  for (const [key, value] of Object.entries(record)) {
    if (typeof value !== 'string' || value.length === 0) {
      throw new Error(`Invalid key material for keyring entry "${key}"`);
    }
  }

  return record as Record<string, string>;
}

// ── AES-256-GCM Token Encryption at Rest ──────────────────────────────────────
// Format: "{key_version}:{iv_base64}:{ciphertext_and_tag_base64}"

export async function encryptToken(
  rawToken: string,
  keyVersion: string,
  keyringJson: string
): Promise<string> {
  const keyring = parseKeyringJson(keyringJson);
  const keyBase64 = keyring[keyVersion];
  if (!keyBase64) {
    throw new Error(`Encryption key version "${keyVersion}" not found in keyring`);
  }

  const rawKeyBytes = base64ToBytes(keyBase64);
  const cryptoKey = await crypto.subtle.importKey(
    'raw',
    rawKeyBytes,
    { name: 'AES-GCM' },
    false,
    ['encrypt']
  );

  // 12-byte IV for AES-GCM
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const plaintextBytes = stringToBytes(rawToken);

  const encryptedBuffer = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv },
    cryptoKey,
    plaintextBytes
  );

  const ciphertextBase64 = bytesToBase64(new Uint8Array(encryptedBuffer));
  const ivBase64 = bytesToBase64(iv);

  return `${keyVersion}:${ivBase64}:${ciphertextBase64}`;
}

export async function decryptToken(
  encryptedPayload: string,
  keyringJson: string
): Promise<string> {
  const parts = encryptedPayload.split(':');
  if (parts.length !== 3) {
    throw new Error('Invalid encrypted token payload format');
  }

  const [keyVersion, ivBase64, ciphertextBase64] = parts;
  const keyring = parseKeyringJson(keyringJson);
  const keyBase64 = keyring[keyVersion];
  if (!keyBase64) {
    throw new Error(`Decryption key version "${keyVersion}" not found in keyring`);
  }

  const rawKeyBytes = base64ToBytes(keyBase64);
  const cryptoKey = await crypto.subtle.importKey(
    'raw',
    rawKeyBytes,
    { name: 'AES-GCM' },
    false,
    ['decrypt']
  );

  const iv = base64ToBytes(ivBase64);
  const ciphertextBytes = base64ToBytes(ciphertextBase64);

  const decryptedBuffer = await crypto.subtle.decrypt(
    { name: 'AES-GCM', iv },
    cryptoKey,
    ciphertextBytes
  );

  return bytesToString(new Uint8Array(decryptedBuffer));
}

// ── Ed25519 Compact JWS Lease Signing ─────────────────────────────────────────

export async function signJwsLease(
  claims: LeaseClaims,
  keyId: string,
  signingKeyringJson: string
): Promise<string> {
  const keyring = parseKeyringJson(signingKeyringJson);
  const privateKeyB64 = keyring[keyId];
  if (!privateKeyB64) {
    throw new Error(`Signing key "${keyId}" not found in signing keyring`);
  }

  const privateKeyBytes = base64ToBytes(privateKeyB64);

  // Import Ed25519 private key (supports PKCS#8 or raw 32-byte seed depending on format)
  let cryptoKey: CryptoKey;
  try {
    cryptoKey = await crypto.subtle.importKey(
      'pkcs8',
      privateKeyBytes,
      { name: 'Ed25519' },
      false,
      ['sign']
    );
  } catch (_) {
    // Fallback: If 32-byte raw seed is provided, wrap in standard PKCS#8 prefix for Ed25519:
    // 302e020100300506032b657004220420 + 32-byte-seed
    if (privateKeyBytes.length === 32) {
      const pkcs8Prefix = new Uint8Array([
        0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
        0x04, 0x22, 0x04, 0x20
      ]);
      const fullPkcs8 = new Uint8Array(pkcs8Prefix.length + privateKeyBytes.length);
      fullPkcs8.set(pkcs8Prefix, 0);
      fullPkcs8.set(privateKeyBytes, pkcs8Prefix.length);
      cryptoKey = await crypto.subtle.importKey(
        'pkcs8',
        fullPkcs8,
        { name: 'Ed25519' },
        false,
        ['sign']
      );
    } else {
      throw new Error(`Unable to import Ed25519 private key for keyId ${keyId}`);
    }
  }

  const header = {
    alg: 'EdDSA',
    typ: 'JWT',
    kid: keyId
  };

  const encodedHeader = bytesToBase64Url(stringToBytes(JSON.stringify(header)));
  const encodedPayload = bytesToBase64Url(stringToBytes(JSON.stringify(claims)));
  const signingInput = `${encodedHeader}.${encodedPayload}`;

  const signatureBuffer = await crypto.subtle.sign(
    'Ed25519',
    cryptoKey,
    stringToBytes(signingInput)
  );

  const encodedSignature = bytesToBase64Url(new Uint8Array(signatureBuffer));
  return `${signingInput}.${encodedSignature}`;
}

// ── Ed25519 Key Helpers (Shared Private → Public Derivation) ─────────────────

function buildEd25519Pkcs8(privateKeyBytes: Uint8Array): Uint8Array {
  if (privateKeyBytes.length === 32) {
    const pkcs8Prefix = new Uint8Array([
      0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
      0x04, 0x22, 0x04, 0x20
    ]);
    const fullPkcs8 = new Uint8Array(pkcs8Prefix.length + privateKeyBytes.length);
    fullPkcs8.set(pkcs8Prefix, 0);
    fullPkcs8.set(privateKeyBytes, pkcs8Prefix.length);
    return fullPkcs8;
  }
  return privateKeyBytes;
}

async function importEd25519PrivateKey(
  keyId: string,
  signingKeyringJson: string,
  extractable: boolean = false
): Promise<CryptoKey> {
  const keyring = parseKeyringJson(signingKeyringJson);
  const privateKeyB64 = keyring[keyId];
  if (!privateKeyB64) {
    throw new Error(`Signing key "${keyId}" not found in signing keyring`);
  }

  const privateKeyBytes = base64ToBytes(privateKeyB64);
  try {
    return await crypto.subtle.importKey(
      'pkcs8',
      privateKeyBytes,
      { name: 'Ed25519' },
      extractable,
      ['sign']
    );
  } catch (_) {
    if (privateKeyBytes.length === 32) {
      const fullPkcs8 = buildEd25519Pkcs8(privateKeyBytes);
      return await crypto.subtle.importKey(
        'pkcs8',
        fullPkcs8,
        { name: 'Ed25519' },
        extractable,
        ['sign']
      );
    }
    throw new Error(`Unable to import Ed25519 private key for keyId ${keyId}`);
  }
}

async function deriveEd25519VerifyKey(
  keyId: string,
  signingKeyringJson: string
): Promise<CryptoKey> {
  const privateKey = await importEd25519PrivateKey(keyId, signingKeyringJson, true);
  const jwk = (await crypto.subtle.exportKey('jwk', privateKey)) as JsonWebKey;
  if (!jwk.x) {
    throw new Error(`Failed to derive public key component for keyId "${keyId}"`);
  }
  const publicJwk: JsonWebKey = {
    kty: 'OKP',
    crv: 'Ed25519',
    x: jwk.x
  };
  return await crypto.subtle.importKey(
    'jwk',
    publicJwk,
    { name: 'Ed25519' },
    false,
    ['verify']
  );
}

// ── Ed25519 Lease Verification for Status Lookup (Permits Expired Leases) ────

export interface VerifiedLeaseForStatus {
  kid: string;
  sub: string;
  jti: string;
  iss: string;
  aud: string;
  iat: number;
  exp: number;
}

const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
const MAX_LEASE_LIFETIME_SEC = 604800; // 7 days

export async function verifyLeaseTokenForStatusLookup(
  compactJws: string,
  options: {
    signingKeyringJson: string;
    allowedKeyIds: string[];
    expectedIssuer: string;
    expectedAudience: string;
    expectedProductId: string;
  }
): Promise<{ valid: true; lease: VerifiedLeaseForStatus } | { valid: false; reason: string }> {
  const parts = compactJws.trim().split('.');
  if (parts.length !== 3 || parts.some(p => p.length === 0)) {
    return { valid: false, reason: 'INVALID_JWS_STRUCTURE' };
  }

  let header: Record<string, unknown>;
  let payload: Record<string, unknown>;
  let signatureBytes: Uint8Array;
  try {
    const parsedHeader = JSON.parse(bytesToString(base64UrlToBytes(parts[0])));
    const parsedPayload = JSON.parse(bytesToString(base64UrlToBytes(parts[1])));
    if (!parsedHeader || typeof parsedHeader !== 'object' || Array.isArray(parsedHeader)) {
      return { valid: false, reason: 'INVALID_HEADER' };
    }
    if (!parsedPayload || typeof parsedPayload !== 'object' || Array.isArray(parsedPayload)) {
      return { valid: false, reason: 'INVALID_PAYLOAD' };
    }
    header = parsedHeader as Record<string, unknown>;
    payload = parsedPayload as Record<string, unknown>;
    signatureBytes = base64UrlToBytes(parts[2]);
  } catch (_) {
    return { valid: false, reason: 'MALFORMED_JWS_ENCODING' };
  }

  // Strict algorithm & type check: rejects 'status+jwt' and any non-lease token
  if (header.alg !== 'EdDSA') {
    return { valid: false, reason: 'UNSUPPORTED_ALG' };
  }
  if (header.typ !== 'JWT') {
    return { valid: false, reason: 'UNSUPPORTED_TYP' };
  }
  if (typeof header.kid !== 'string' || header.kid.length === 0) {
    return { valid: false, reason: 'MISSING_KID' };
  }
  if (!options.allowedKeyIds.includes(header.kid)) {
    return { valid: false, reason: 'DISALLOWED_KID' };
  }

  // Verify Ed25519 signature over ASCII(header).ASCII(payload)
  let verifyKey: CryptoKey;
  try {
    verifyKey = await deriveEd25519VerifyKey(header.kid, options.signingKeyringJson);
  } catch (_) {
    return { valid: false, reason: 'KEY_UNAVAILABLE' };
  }

  let isSigValid = false;
  try {
    isSigValid = await crypto.subtle.verify(
      'Ed25519',
      verifyKey,
      signatureBytes,
      stringToBytes(`${parts[0]}.${parts[1]}`)
    );
  } catch (_) {
    return { valid: false, reason: 'SIGNATURE_VERIFY_ERROR' };
  }
  if (!isSigValid) {
    return { valid: false, reason: 'INVALID_SIGNATURE' };
  }

  // Validate structural & identity claims (NOTE: exp is intentionally NOT required to be in the future)
  if (payload.iss !== options.expectedIssuer) {
    return { valid: false, reason: 'ISSUER_MISMATCH' };
  }
  if (payload.aud !== options.expectedAudience) {
    return { valid: false, reason: 'AUDIENCE_MISMATCH' };
  }
  if (payload.product_id !== options.expectedProductId) {
    return { valid: false, reason: 'PRODUCT_MISMATCH' };
  }
  if (payload.entitlement !== 'premium') {
    return { valid: false, reason: 'ENTITLEMENT_MISMATCH' };
  }
  if (payload.status !== 'ACTIVE') {
    return { valid: false, reason: 'STATUS_CLAIM_INVALID' };
  }
  if (typeof payload.sub !== 'string' || !SHA256_HEX_RE.test(payload.sub)) {
    return { valid: false, reason: 'INVALID_SUB' };
  }
  if (typeof payload.jti !== 'string' || payload.jti.trim().length < 8 || payload.jti.length > 128) {
    return { valid: false, reason: 'INVALID_JTI' };
  }

  const iat = typeof payload.iat === 'number' ? payload.iat : 0;
  const nbf = typeof payload.nbf === 'number' ? payload.nbf : 0;
  const exp = typeof payload.exp === 'number' ? payload.exp : 0;
  if (iat <= 0 || nbf <= 0 || exp <= iat || nbf > exp || exp - iat > MAX_LEASE_LIFETIME_SEC) {
    return { valid: false, reason: 'INVALID_TEMPORAL_CLAIMS' };
  }

  return {
    valid: true,
    lease: {
      kid: header.kid,
      sub: payload.sub,
      jti: payload.jti,
      iss: payload.iss,
      aud: payload.aud,
      iat,
      exp
    }
  };
}

// ── Ed25519 Signed Status Token (typ: 'status+jwt', TTL: 300s) ───────────────

export async function signStatusToken(
  claims: LeaseStatusClaims,
  keyId: string,
  signingKeyringJson: string
): Promise<string> {
  const cryptoKey = await importEd25519PrivateKey(keyId, signingKeyringJson, false);

  const header = {
    alg: 'EdDSA',
    typ: 'status+jwt',
    kid: keyId
  };

  const encodedHeader = bytesToBase64Url(stringToBytes(JSON.stringify(header)));
  const encodedPayload = bytesToBase64Url(stringToBytes(JSON.stringify(claims)));
  const signingInput = `${encodedHeader}.${encodedPayload}`;

  const signatureBuffer = await crypto.subtle.sign(
    'Ed25519',
    cryptoKey,
    stringToBytes(signingInput)
  );

  const encodedSignature = bytesToBase64Url(new Uint8Array(signatureBuffer));
  return `${signingInput}.${encodedSignature}`;
}
