import 'dart:convert';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:encrypt/encrypt.dart' as enc;

/// Explicit failure categories for [VaultService] cryptographic and
/// secure-storage operations.
enum VaultFailureReason {
  keyUnavailable,
  secureStorageReadFailed,
  secureStorageWriteFailed,
  invalidCiphertext,
  decryptionFailed,
  encryptionFailed,
}

/// Explicit, distinguishable exception thrown by [VaultService] whenever
/// secure storage, Android Keystore, or cryptographic operations fail.
class VaultException implements Exception {
  final VaultFailureReason reason;
  final String message;
  final Object? cause;

  const VaultException(this.reason, this.message, [this.cause]);

  @override
  String toString() => 'VaultException(${reason.name}): $message';
}

class VaultService {
  VaultService._privateConstructor({
    FlutterSecureStorage? secureStorage,
    LocalAuthentication? localAuth,
  })  : _secureStorage = secureStorage ?? const FlutterSecureStorage(),
        _localAuth = localAuth ?? LocalAuthentication();

  static final VaultService instance = VaultService._privateConstructor();

  /// Creates an isolated [VaultService] instance with injected dependencies
  /// for deterministic unit testing.
  @visibleForTesting
  factory VaultService.withDependencies({
    FlutterSecureStorage? secureStorage,
    LocalAuthentication? localAuth,
  }) {
    return VaultService._privateConstructor(
      secureStorage: secureStorage,
      localAuth: localAuth,
    );
  }

  final LocalAuthentication _localAuth;
  final FlutterSecureStorage _secureStorage;

  VaultFailureReason? _lastFailureReason;

  /// Most recent failure reason recorded by this [VaultService] instance, or
  /// `null` if the last operation succeeded.
  VaultFailureReason? get lastFailureReason => _lastFailureReason;

  Future<String?> _readSecureKey(String key) async {
    try {
      final value = await _secureStorage.read(key: key);
      _lastFailureReason = null;
      return value;
    } catch (e) {
      _lastFailureReason = VaultFailureReason.secureStorageReadFailed;
      throw VaultException(
        VaultFailureReason.secureStorageReadFailed,
        'Failed to read "$key" from secure storage.',
        e,
      );
    }
  }

  Future<void> _writeSecureKey(String key, String value) async {
    try {
      await _secureStorage.write(key: key, value: value);
      _lastFailureReason = null;
    } catch (e) {
      _lastFailureReason = VaultFailureReason.secureStorageWriteFailed;
      throw VaultException(
        VaultFailureReason.secureStorageWriteFailed,
        'Failed to write "$key" to secure storage.',
        e,
      );
    }
  }

  // Checks if biometric authentication is available on the device
  Future<bool> get isBiometricAvailable async {
    try {
      final bool canAuthenticateWithBiometrics =
          await _localAuth.canCheckBiometrics;
      final bool canAuthenticate =
          canAuthenticateWithBiometrics || await _localAuth.isDeviceSupported();
      return canAuthenticate;
    } catch (e) {
      return false;
    }
  }

  // Authenticate using biometrics (Fingerprint / Face ID)
  Future<bool> authenticateBiometrically() async {
    try {
      return await _localAuth.authenticate(
        localizedReason: 'Scan fingerprint or face to access Secure Vault',
        biometricOnly: true,
        persistAcrossBackgrounding: true,
      );
    } on PlatformException {
      return false;
    } catch (e) {
      return false;
    }
  }

  // Initialize or fetch the Master Encryption Key (for write/encrypt paths only)
  Future<String> _getOrCreateMasterKey() async {
    String? masterKey = await _readSecureKey('vault_master_key');
    if (masterKey == null || masterKey.isEmpty) {
      // Generate random 256-bit (32-byte) key
      final key = enc.Key.fromSecureRandom(32);
      masterKey = key.base64;
      await _writeSecureKey('vault_master_key', masterKey);
    }
    return masterKey;
  }

  // Set or change vault PIN passcode
  Future<void> setVaultPin(String pin) async {
    await _writeSecureKey('vault_pin', pin);
    // Ensure master key is initialized
    await _getOrCreateMasterKey();
  }

  // Verify entered PIN passcode.
  // Throws [VaultException] if secure storage cannot be read so callers never
  // mistake a Keystore failure for an invalid PIN or fall back to '1234'.
  Future<bool> verifyPin(String pin) async {
    final storedPin = await _readSecureKey('vault_pin');
    // If no pin is set, default PIN is '1234'
    if (storedPin == null) {
      return pin == '1234';
    }
    return storedPin == pin;
  }

  // Check if a custom PIN is already set.
  // Throws [VaultException] if secure storage cannot be read.
  Future<bool> hasPinConfigured() async {
    final pin = await _readSecureKey('vault_pin');
    return pin != null;
  }

  // Get/Set Biometric setting
  Future<bool> isBiometricsEnabled() async {
    try {
      final enabled = await _readSecureKey('vault_biometrics_enabled');
      return enabled == 'true';
    } on VaultException {
      return false;
    }
  }

  Future<void> setBiometricsEnabled(bool enabled) async {
    await _writeSecureKey(
        'vault_biometrics_enabled', enabled ? 'true' : 'false');
  }

  // AES-256-CBC encryption of plain text notes content.
  // Throws [VaultException] if the master key cannot be read/created or
  // encryption fails.
  Future<String> encryptText(String plaintext) async {
    if (plaintext.isEmpty) return plaintext;
    final keyBase64 = await _getOrCreateMasterKey();
    try {
      final key = enc.Key.fromBase64(keyBase64);
      final iv =
          enc.IV.fromSecureRandom(16); // 16-byte random initialization vector
      final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));

      final encrypted = encrypter.encrypt(plaintext, iv: iv);
      _lastFailureReason = null;
      // Prepend IV so that every encryption of the same text looks unique
      return "${base64Encode(iv.bytes)}:${encrypted.base64}";
    } catch (e) {
      _lastFailureReason = VaultFailureReason.encryptionFailed;
      throw VaultException(
        VaultFailureReason.encryptionFailed,
        'Failed to encrypt vault content.',
        e,
      );
    }
  }

  // Check whether a persistent master key exists without creating one as a side effect.
  Future<bool> hasMasterKey() async {
    try {
      final masterKey = await _readSecureKey('vault_master_key');
      return masterKey != null && masterKey.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  // Non-mutating check whether ciphertext can be decrypted with the current device Vault key.
  Future<bool> canDecryptText(String ciphertextWithIv) async {
    if (ciphertextWithIv.isEmpty) return true;
    final parts = ciphertextWithIv.split(':');
    if (parts.length != 2) {
      return true;
    }
    try {
      final masterKey = await _readSecureKey('vault_master_key');
      if (masterKey == null || masterKey.isEmpty) {
        return false;
      }
      final ivBytes = base64Decode(parts[0]);
      if (ivBytes.length != 16) return false;
      final key = enc.Key.fromBase64(masterKey);
      final iv = enc.IV(ivBytes);
      final encrypted = enc.Encrypted.fromBase64(parts[1]);
      final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));
      encrypter.decrypt(encrypted, iv: iv);
      return true;
    } catch (_) {
      return false;
    }
  }

  // AES-256-CBC decryption.
  // Never returns raw ciphertext on failure; throws [VaultException] with an
  // explicit [VaultFailureReason] when the key is missing, secure storage fails,
  // or the payload is invalid/corrupted.
  Future<String> decryptText(String ciphertextWithIv) async {
    if (ciphertextWithIv.isEmpty) return ciphertextWithIv;
    final parts = ciphertextWithIv.split(':');
    if (parts.length != 2) {
      // Plaintext fallback if note was previously unencrypted without IV:ciphertext framing
      return ciphertextWithIv;
    }

    final Uint8List ivBytes;
    final enc.Encrypted encrypted;
    try {
      ivBytes = base64Decode(parts[0]);
      if (ivBytes.length != 16 || parts[1].isEmpty) {
        throw const FormatException('Invalid AES-256-CBC IV or empty payload');
      }
      encrypted = enc.Encrypted.fromBase64(parts[1]);
    } catch (e) {
      _lastFailureReason = VaultFailureReason.invalidCiphertext;
      throw VaultException(
        VaultFailureReason.invalidCiphertext,
        'Encrypted vault payload is malformed or corrupted.',
        e,
      );
    }

    final masterKey = await _readSecureKey('vault_master_key');
    if (masterKey == null || masterKey.isEmpty) {
      _lastFailureReason = VaultFailureReason.keyUnavailable;
      throw const VaultException(
        VaultFailureReason.keyUnavailable,
        'Vault master key is unavailable on this device.',
      );
    }

    try {
      final key = enc.Key.fromBase64(masterKey);
      final iv = enc.IV(ivBytes);
      final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));
      final decrypted = encrypter.decrypt(encrypted, iv: iv);
      _lastFailureReason = null;
      return decrypted;
    } catch (e) {
      _lastFailureReason = VaultFailureReason.decryptionFailed;
      throw VaultException(
        VaultFailureReason.decryptionFailed,
        'Failed to decrypt vault content with the current device key.',
        e,
      );
    }
  }
}
