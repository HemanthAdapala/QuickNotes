import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/services/vault_service.dart';

class _FakeSecureStorage extends FlutterSecureStorage {
  final Map<String, String> store = {};
  Object? readError;
  Object? writeError;

  _FakeSecureStorage();

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readError != null) throw readError!;
    return store[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (writeError != null) throw writeError!;
    if (value == null) {
      store.remove(key);
    } else {
      store[key] = value;
    }
  }
}

void main() {
  group('VaultService Secure-Storage Resilience', () {
    late _FakeSecureStorage storage;
    late VaultService vault;

    setUp(() {
      storage = _FakeSecureStorage();
      vault = VaultService.withDependencies(secureStorage: storage);
    });

    test('normal encryption and decryption round-trip', () async {
      const secret = 'Top secret vault note 123!';
      final encrypted = await vault.encryptText(secret);
      expect(encrypted, isNot(equals(secret)));
      expect(await vault.decryptText(encrypted), equals(secret));
      expect(vault.lastFailureReason, isNull);
    });

    test('missing Keystore key throws keyUnavailable and does not create a new key',
        () async {
      const secret = 'Preserved secret';
      final encrypted = await vault.encryptText(secret);
      final originalKey = storage.store['vault_master_key'];
      expect(originalKey, isNotNull);

      // Simulate missing Keystore / master key on new device
      storage.store.remove('vault_master_key');

      await expectLater(
        vault.decryptText(encrypted),
        throwsA(
          isA<VaultException>().having(
            (e) => e.reason,
            'reason',
            VaultFailureReason.keyUnavailable,
          ),
        ),
      );
      expect(vault.lastFailureReason, VaultFailureReason.keyUnavailable);
      expect(storage.store.containsKey('vault_master_key'), isFalse);
    });

    test('Keystore PlatformException during read propagates secureStorageReadFailed without exposing ciphertext',
        () async {
      const secret = 'Sensitive content';
      final encrypted = await vault.encryptText(secret);
      final savedKey = storage.store['vault_master_key'];

      storage.readError = PlatformException(
        code: 'DecryptionError',
        message: 'javax.crypto.AEADBadTagException: Keystore key invalidated',
      );

      VaultException? caught;
      try {
        await vault.decryptText(encrypted);
      } on VaultException catch (e) {
        caught = e;
      }

      expect(caught, isNotNull);
      expect(caught!.reason, VaultFailureReason.secureStorageReadFailed);
      expect(caught.toString(), isNot(contains(secret)));
      expect(caught.toString(), isNot(contains(encrypted)));
      expect(storage.store['vault_master_key'], equals(savedKey));
    });

    test('secure-storage read failure on verifyPin does not fall back to default PIN',
        () async {
      storage.readError = PlatformException(
        code: 'KeyStoreException',
        message: 'Android Keystore unavailable',
      );

      await expectLater(
        vault.verifyPin('1234'),
        throwsA(
          isA<VaultException>().having(
            (e) => e.reason,
            'reason',
            VaultFailureReason.secureStorageReadFailed,
          ),
        ),
      );
    });

    test('corrupted encrypted payload throws invalidCiphertext or decryptionFailed and never returns raw ciphertext',
        () async {
      await vault.encryptText('seed key');

      const malformed = 'not_16_bytes:AAAA';
      await expectLater(
        vault.decryptText(malformed),
        throwsA(
          isA<VaultException>().having(
            (e) => e.reason,
            'reason',
            VaultFailureReason.invalidCiphertext,
          ),
        ),
      );

      // Valid 16-byte IV base64, invalid ciphertext bytes
      const tampered = 'AAAAAAAAAAAAAAAAAAAAAA==:AAAAAAAAAAAAAAAAAAAAAA==';
      await expectLater(
        vault.decryptText(tampered),
        throwsA(
          isA<VaultException>().having(
            (e) => e.reason,
            'reason',
            VaultFailureReason.decryptionFailed,
          ),
        ),
      );
    });

    test('existing encrypted data remains unchanged after decryption failure',
        () async {
      const secret = 'Immutable vault record';
      final encrypted = await vault.encryptText(secret);
      final originalEncryptedCopy = encrypted;
      final savedKey = storage.store['vault_master_key'];

      // Wrong key simulation
      storage.store['vault_master_key'] =
          'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

      await expectLater(
        vault.decryptText(encrypted),
        throwsA(isA<VaultException>()),
      );

      // Restore original key -> data still decrypts cleanly
      storage.store['vault_master_key'] = savedKey!;
      expect(encrypted, equals(originalEncryptedCopy));
      expect(await vault.decryptText(encrypted), equals(secret));
    });
  });
}
