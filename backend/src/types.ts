// backend/src/types.ts
// Domain and API types for QuickNotes Premium Entitlement Backend

export interface Env {
  DB: D1Database;
  VERIFY_RATE_LIMITER?: RateLimit;
  PACKAGE_NAME: string;
  PRODUCT_ID: string;
  ISSUER_URL: string;
  PRIMARY_SIGNING_KEY_ID: string;
  SERVER_ALLOWED_SIGNING_KEYS: string; // comma-separated, e.g. "v1,v2"
  MINIMUM_SUPPORTED_APP_VERSION?: string; // integer version code, e.g. "1"
  TOKEN_ENCRYPTION_KEYRING: string; // JSON: { "v1": "<base64_32_bytes>" }
  SIGNING_KEYRING: string; // JSON: { "v1": "<base64_pkcs8_or_raw_ed25519_private_key>" }
  GOOGLE_SERVICE_ACCOUNT_JSON?: string;
}

export type PurchaseStatus = 'ACTIVE' | 'REVOKED';
export type AcknowledgementState = 'PENDING' | 'ACKNOWLEDGED' | 'UNSPECIFIED' | 'NOT_APPLICABLE';

export interface PurchaseRow {
  token_hash: string;
  encrypted_token: string | null;
  key_version: string;
  product_id: string;
  package_name: string;
  status: PurchaseStatus;
  revocation_reason: string | null;
  acknowledgement_state: AcknowledgementState;
  ack_attempt_count: number;
  next_ack_attempt_at: number | null;
  ack_claim_expires_at: number | null;
  last_ack_failure_reason: string | null;
  last_check_status: string;
  purchase_time_ms: number | null;
  state_version: number;
  created_at_ms: number;
  updated_at_ms: number;
  // Added in 0002_voided_purchases_sync.sql (nullable for legacy rows)
  order_id?: string | null;
  voided_time_ms?: number | null;
  voided_source?: number | null;
  voided_reason?: number | null;
  revoked_at_ms?: number | null;
}

export interface VerifyPurchaseRequest {
  purchase_token: string;
  package_name: string;
  product_id: string;
  client_version?: number;
  supported_key_versions?: string[];
}

export interface VerifyPurchaseResponse {
  status: 'ACTIVE' | 'REVOKED' | 'PENDING';
  lease_token?: string;
  expires_at?: number; // Unix seconds
  reason?: string;
  error?: string;
}

export type LeaseStatusValue = 'ACTIVE' | 'REVOKED' | 'UNKNOWN';

export interface CheckLeaseStatusRequest {
  lease_token: string;
  nonce: string;
}

export interface LeaseStatusClaims {
  iss: string;
  aud: string;
  sub: string;
  lease_jti: string;
  nonce: string;
  typ: 'status+jwt';
  status: LeaseStatusValue;
  reason: string | null;
  state_version: number | null;
  iat: number;
  exp: number;
}

export interface CheckLeaseStatusResponse {
  status: LeaseStatusValue;
  status_token: string;
  server_time: number; // Unix seconds
}

export interface LeaseClaims {
  iss: string;
  aud: string;
  sub: string;
  entitlement: string;
  product_id: string;
  status: string;
  iat: number;
  nbf: number;
  exp: number;
  jti: string;
}

// Google Play Developer API v3 REST models (purchases.productsv2)
export interface ProductLineItem {
  productId: string;
  quantity?: number;
  quantityRefunded?: number;
  consumptionState?: string;
  expiryTime?: string;
}

export interface PurchaseStateContext {
  purchaseState: 'PURCHASED' | 'PENDING' | 'CANCELLED' | 'PURCHASE_STATE_UNSPECIFIED' | string;
}

export interface ProductPurchaseV2 {
  kind?: string;
  packageName?: string;
  productLineItem: ProductLineItem[];
  orderId?: string;
  purchaseStateContext?: PurchaseStateContext;
  purchaseCompletionTime?: string;
  testPurchaseContext?: Record<string, unknown>;
  regionCode?: string;
  acknowledgementState?: 'ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED' | 'ACKNOWLEDGEMENT_STATE_PENDING' | 'ACKNOWLEDGEMENT_STATE_UNSPECIFIED' | string;
}

export type EvaluatedPurchaseState = 'PURCHASED' | 'PENDING' | 'CANCELLED' | 'INDETERMINATE';
export type EvaluatedAckState = 'ACKNOWLEDGED' | 'PENDING' | 'UNSPECIFIED' | 'NOT_APPLICABLE';

export interface EvaluatedValidationResult {
  purchaseState: EvaluatedPurchaseState;
  acknowledgementState: EvaluatedAckState;
  rawPurchaseState: string;
  rawAckState: string;
  purchaseCompletionTimeMs: number | null;
  orderId?: string | null;
  error?: string;
}

// Google Play Developer API v3 REST models (purchases.voidedpurchases.list)
export interface VoidedPurchase {
  kind?: string;
  purchaseToken?: string;
  purchaseTimeMillis?: string;
  voidedTimeMillis?: string;
  orderId?: string;
  voidedSource?: number;
  voidedReason?: number;
  voidedQuantity?: number;
}

export interface VoidedPurchasesTokenPagination {
  nextPageToken?: string;
  previousPageToken?: string;
}

export interface VoidedPurchasesPageInfo {
  totalResults?: number;
  startIndex?: number;
  resultPerPage?: number;
}

export interface VoidedPurchasesListResponse {
  pageInfo?: VoidedPurchasesPageInfo;
  tokenPagination?: VoidedPurchasesTokenPagination;
  voidedPurchases?: VoidedPurchase[];
}

export interface VoidedPurchasesSyncState {
  package_name: string;
  last_seen_end_ms: number | null;
  in_progress_window_start_ms: number | null;
  in_progress_window_end_ms: number | null;
  continuation_token: string | null;
  sync_claim_expires_at: number | null;
  last_run_at_ms: number | null;
  last_success_at_ms: number | null;
  consecutive_failures: number;
  last_error_code: string | null;
  updated_at_ms: number;
}

export interface VoidedPurchasesSyncStats {
  skippedLocked: boolean;
  pagesFetched: number;
  recordsSeen: number;
  revokedCount: number;
  alreadyRevokedCount: number;
  unknownTokenCount: number;
  mismatchCount: number;
  partialRefundSkippedCount: number;
  invalidRecordCount: number;
  cursorAdvanced: boolean;
  resumed: boolean;
  hasMorePages: boolean;
  errorCode: string | null;
}
