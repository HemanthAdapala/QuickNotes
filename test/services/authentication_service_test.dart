import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:quick_notes/services/authentication_service.dart';

void main() {
  group('AuthenticationService — Scope Decoupling & Diagnostics', () {
    test('identityScopes only requests basic email and profile identity', () {
      expect(AuthenticationService.identityScopes, equals(['email', 'profile']));
      expect(
        AuthenticationService.identityScopes,
        isNot(contains('https://www.googleapis.com/auth/drive.file')),
      );
      expect(
        identical(AuthenticationService().googleSignIn, GoogleSignIn.instance),
        isTrue,
      );

      final authSource = File('lib/services/authentication_service.dart')
          .readAsStringSync();
      expect(
        authSource,
        isNot(contains('https://www.googleapis.com/auth/drive.file')),
        reason: 'AuthenticationService must stay strictly identity-only (bbb11c9 + v7 Option C)',
      );
    });

    test('AuthResult.failure preserves backward-compatible defaults', () {
      final result = AuthResult.failure('Custom failure');
      expect(result.isSuccess, isFalse);
      expect(result.isCancelled, isFalse);
      expect(result.errorMessage, equals('Custom failure'));
      expect(result.errorType, equals(AuthErrorType.unknown));
      expect(result.errorCode, isNull);
    });

    test('maps cancellation PlatformExceptions cleanly without error state', () {
      for (final ex in [
        PlatformException(code: 'sign_in_canceled', message: 'Canceled by user'),
        PlatformException(code: 'sign_in_failed', message: 'ApiException: 12501: '),
        PlatformException(code: 'sign_in_failed', message: '16: SIGN_IN_CANCELLED'),
        PlatformException(code: 'sign_in_failed', message: 'status 16:'),
      ]) {
        final result = AuthenticationService.mapPlatformExceptionToAuthResult(ex);
        expect(result.isSuccess, isFalse);
        expect(result.isCancelled, isTrue);
        expect(result.errorType, equals(AuthErrorType.cancelled));
      }
    });

    test('maps network error PlatformExceptions (code 7) accurately', () {
      for (final ex in [
        PlatformException(code: 'network_error', message: 'Unable to resolve host'),
        PlatformException(code: 'sign_in_failed', message: 'ApiException: 7: NETWORK_ERROR'),
        PlatformException(code: 'sign_in_failed', message: '7: connection timed out'),
      ]) {
        final result = AuthenticationService.mapPlatformExceptionToAuthResult(ex);
        expect(result.isSuccess, isFalse);
        expect(result.isCancelled, isFalse);
        expect(result.errorType, equals(AuthErrorType.networkUnavailable));
        expect(result.errorCode, equals('7'));
      }
    });

    test('maps DEVELOPER_ERROR (code 10) to configurationError with code badge', () {
      for (final ex in [
        PlatformException(code: 'sign_in_failed', message: 'ApiException: 10: '),
        PlatformException(code: 'sign_in_failed', message: '10: DEVELOPER_ERROR'),
        PlatformException(code: 'developer_error', message: 'Misconfigured'),
      ]) {
        final result = AuthenticationService.mapPlatformExceptionToAuthResult(ex);
        expect(result.isSuccess, isFalse);
        expect(result.isCancelled, isFalse);
        expect(result.errorType, equals(AuthErrorType.configurationError));
        expect(result.errorCode, equals('10'));
        expect(result.errorMessage, contains('[code 10]'));
        expect(result.diagnosticDetails, contains('DEVELOPER_ERROR'));
      }
    });

    test('maps SIGN_IN_FAILED (code 12500) and access_denied cleanly', () {
      for (final ex in [
        PlatformException(code: 'sign_in_failed', message: 'ApiException: 12500: '),
        PlatformException(code: 'sign_in_failed', message: 'SIGN_IN_FAILED: access_denied'),
      ]) {
        final result = AuthenticationService.mapPlatformExceptionToAuthResult(ex);
        expect(result.isSuccess, isFalse);
        expect(result.isCancelled, isFalse);
        expect(result.errorType, equals(AuthErrorType.accessDenied));
        expect(result.errorCode, equals('12500'));
        expect(result.errorMessage, contains('[code 12500]'));
      }
    });

    test('maps Play Services availability failures cleanly', () {
      for (final flag in [
        'SERVICE_MISSING',
        'SERVICE_VERSION_UPDATE_REQUIRED',
        'SERVICE_DISABLED',
      ]) {
        final result = AuthenticationService.mapPlatformExceptionToAuthResult(
          PlatformException(code: 'play_services', message: flag),
        );
        expect(result.isSuccess, isFalse);
        expect(result.errorType, equals(AuthErrorType.playServicesError));
        expect(result.errorCode, equals('play_services_error'));
      }
    });

    test('extracts unknown numeric status code safely without crashing', () {
      final res = AuthenticationService.mapPlatformExceptionToAuthResult(
        PlatformException(code: 'unexpected', message: 'ApiException: 8: INTERNAL_ERROR'),
      );
      expect(res.errorType, equals(AuthErrorType.unknown));
      expect(res.errorCode, equals('8'));
      expect(res.errorMessage, contains('[8]'));
    });

    test('maps v7 GoogleSignInException outcomes accurately', () {
      final canceled = AuthenticationService.mapGoogleSignInExceptionToAuthResult(
        const GoogleSignInException(
          code: GoogleSignInExceptionCode.canceled,
          description: 'User canceled Credential Manager prompt',
        ),
      );
      expect(canceled.isCancelled, isTrue);
      expect(canceled.errorType, equals(AuthErrorType.cancelled));

      final interrupted = AuthenticationService.mapGoogleSignInExceptionToAuthResult(
        const GoogleSignInException(
          code: GoogleSignInExceptionCode.interrupted,
          description: 'NETWORK_ERROR while contacting Google',
        ),
      );
      expect(interrupted.isCancelled, isFalse);
      expect(interrupted.errorType, equals(AuthErrorType.networkUnavailable));

      final configErr = AuthenticationService.mapGoogleSignInExceptionToAuthResult(
        const GoogleSignInException(
          code: GoogleSignInExceptionCode.clientConfigurationError,
          description: 'ApiException: 10: DEVELOPER_ERROR',
        ),
      );
      expect(configErr.errorType, equals(AuthErrorType.configurationError));
      expect(configErr.errorCode, equals('10'));

      final denied = AuthenticationService.mapGoogleSignInExceptionToAuthResult(
        const GoogleSignInException(
          code: GoogleSignInExceptionCode.unknownError,
          description: '12500: SIGN_IN_FAILED',
        ),
      );
      expect(denied.errorType, equals(AuthErrorType.accessDenied));
      expect(denied.errorCode, equals('12500'));
    });
  });

  group('Google Sign-In Release Configuration Regression Guards', () {
    test('build.gradle.kts preserves com.quicknotes.byhmnth, google-services plugin, and release signing', () {
      final gradleFile = File('android/app/build.gradle.kts');
      expect(gradleFile.existsSync(), isTrue);
      final gradleContent = gradleFile.readAsStringSync();

      expect(gradleContent, contains('id("com.google.gms.google-services")'));
      expect(gradleContent, contains('namespace = "com.quicknotes.byhmnth"'));
      expect(gradleContent, contains('applicationId = "com.quicknotes.byhmnth"'));
      expect(gradleContent, contains('signingConfigs.getByName("release")'));
    });

    test('google-services.json preserves com.quicknotes.byhmnth client, web client, and Play + Upload SHA-1 hashes', () {
      final gsFile = File('android/app/google-services.json');
      expect(gsFile.existsSync(), isTrue);
      final jsonMap = jsonDecode(gsFile.readAsStringSync()) as Map<String, dynamic>;
      final clients = (jsonMap['client'] as List).cast<Map<String, dynamic>>();

      final prodClient = clients.firstWhere(
        (c) =>
            (c['client_info']?['android_client_info']?['package_name'] as String?) ==
            'com.quicknotes.byhmnth',
      );
      final oauthClients = (prodClient['oauth_client'] as List).cast<Map<String, dynamic>>();

      final certHashes = oauthClients
          .where((o) => o['client_type'] == 1)
          .map((o) => (o['android_info']?['certificate_hash'] as String?)?.toLowerCase())
          .whereType<String>()
          .toSet();

      // Google Play App Signing key + Quick Notes Upload key must both remain registered
      expect(certHashes, contains('3e6fdb833ad4bd1ae2b7e78319957a9ff87c2851'));
      expect(certHashes, contains('f45806ca0278c8b2c08df15f9b277cc2d56f30c6'));

      final hasWebClient = oauthClients.any((o) => o['client_type'] == 3);
      expect(hasWebClient, isTrue, reason: 'Web OAuth client (client_type 3) is required for default_web_client_id');
    });

    test('recovery detector call sites disable interactive Drive scope prompting', () {
      for (final path in [
        'lib/controllers/login_controller.dart',
        'lib/controllers/account_controller.dart',
        'lib/controllers/splash_controller.dart',
      ]) {
        final content = File(path).readAsStringSync();
        expect(
          content,
          contains('GoogleDriveBackupService(promptUserForScope: false)'),
          reason: '$path must not trigger interactive Drive scope consent immediately after login or launch',
        );
      }
    });
  });
}
