import 'dart:io' show Directory, Platform;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/current_user.dart';
import '../models/identity_link_result.dart';
import '../models/session_type.dart';
import '../providers/notes_provider.dart';
import '../providers/tasks_provider.dart';
import '../repositories/auto_backup_settings_repository.dart';
import '../repositories/user_identity_repository.dart';
import '../repositories/user_repository.dart';
import '../services/authentication_service.dart';
import '../services/backup/auto_backup_scheduler.dart';
import '../services/backup/backup_integrity.dart';
import '../services/backup/backup_operation_lock.dart';
import '../services/backup/google_drive_backup_service.dart';
import '../services/note_notification_id_store.dart';
import '../services/note_reminder_reconciler.dart';
import '../services/notification_action_handler.dart';
import '../services/recent_searches_service.dart';
import '../services/recovery/first_run_recovery_detector.dart';
import '../services/recovery/first_run_recovery_state.dart';
import '../services/recovery/recovery_completion_store.dart';
import '../services/session_manager.dart';
import '../services/storage_service.dart';
import '../services/user_identity_service.dart';
import '../services/widget_data_adapter.dart';

/// Account UI States
enum AccountUiState {
  idle,
  signingIn,
  conflict,
  switching,
  signingOut,
  deleting,
  error,
}

/// Navigation and business action outcomes for Account linking
enum AccountLinkAction {
  success,
  navigateToRecovery,
  conflict,
  cancelled,
  error,
}

/// Navigation and lifecycle outcomes for an Account Switch (A -> B)
enum AccountSwitchAction {
  switchedToHome,
  navigateToRecovery,
  navigateToProfile,
  cancelled,
  cancelledAndSignedOut,
  blocked,
  error,
}

/// Navigation and lifecycle outcomes for Sign Out
enum AccountSignOutAction {
  signedOut,
  blocked,
  error,
}

/// Navigation and lifecycle outcomes for Account Deletion
enum AccountDeleteAction {
  deleted,
  blocked,
  error,
}

/// Result returned to the Account UI / navigation layer for linking
class AccountLinkResult {
  final AccountLinkAction action;
  final FirstRunRecoveryResult? recoveryResult;
  final String? conflictingUserId;
  final String? googleEmail;
  final String? errorMessage;

  const AccountLinkResult({
    required this.action,
    this.recoveryResult,
    this.conflictingUserId,
    this.googleEmail,
    this.errorMessage,
  });

  bool get isSuccess =>
      action == AccountLinkAction.success ||
      action == AccountLinkAction.navigateToRecovery;
  bool get isConflict => action == AccountLinkAction.conflict;
  bool get isCancelled => action == AccountLinkAction.cancelled;
  bool get isError => action == AccountLinkAction.error;

  factory AccountLinkResult.success() =>
      const AccountLinkResult(action: AccountLinkAction.success);

  factory AccountLinkResult.navigateToRecovery(
          FirstRunRecoveryResult recoveryResult) =>
      AccountLinkResult(
        action: AccountLinkAction.navigateToRecovery,
        recoveryResult: recoveryResult,
      );

  factory AccountLinkResult.conflict({
    required String conflictingUserId,
    String? googleEmail,
  }) =>
      AccountLinkResult(
        action: AccountLinkAction.conflict,
        conflictingUserId: conflictingUserId,
        googleEmail: googleEmail,
        errorMessage:
            'This Google account is already linked to another Quick Notes account.',
      );

  factory AccountLinkResult.cancelled() =>
      const AccountLinkResult(action: AccountLinkAction.cancelled);

  factory AccountLinkResult.error(String message) =>
      AccountLinkResult(action: AccountLinkAction.error, errorMessage: message);
}

/// Result returned to the Account UI / navigation layer for A -> B switching.
class AccountSwitchResult {
  final AccountSwitchAction action;
  final FirstRunRecoveryResult? recoveryResult;
  final bool recoveryResolved;
  final bool hasCompletedProfile;
  final String? errorMessage;
  final bool requiresLoginRoot;

  const AccountSwitchResult({
    required this.action,
    this.recoveryResult,
    this.recoveryResolved = false,
    this.hasCompletedProfile = true,
    this.errorMessage,
    this.requiresLoginRoot = false,
  });

  bool get isSuccess =>
      action == AccountSwitchAction.switchedToHome ||
      action == AccountSwitchAction.navigateToRecovery ||
      action == AccountSwitchAction.navigateToProfile;

  factory AccountSwitchResult.switchedToHome({
    bool recoveryResolved = false,
  }) =>
      AccountSwitchResult(
        action: AccountSwitchAction.switchedToHome,
        recoveryResolved: recoveryResolved,
        hasCompletedProfile: true,
      );

  factory AccountSwitchResult.navigateToRecovery(
    FirstRunRecoveryResult recoveryResult, {
    required bool hasCompletedProfile,
  }) =>
      AccountSwitchResult(
        action: AccountSwitchAction.navigateToRecovery,
        recoveryResult: recoveryResult,
        recoveryResolved: false,
        hasCompletedProfile: hasCompletedProfile,
      );

  factory AccountSwitchResult.navigateToProfile({
    required bool recoveryResolved,
  }) =>
      AccountSwitchResult(
        action: AccountSwitchAction.navigateToProfile,
        recoveryResolved: recoveryResolved,
        hasCompletedProfile: false,
      );

  factory AccountSwitchResult.cancelled() =>
      const AccountSwitchResult(action: AccountSwitchAction.cancelled);

  factory AccountSwitchResult.cancelledAndSignedOut() =>
      const AccountSwitchResult(
          action: AccountSwitchAction.cancelledAndSignedOut);

  factory AccountSwitchResult.blocked(String message) => AccountSwitchResult(
        action: AccountSwitchAction.blocked,
        errorMessage: message,
      );

  factory AccountSwitchResult.error(
    String message, {
    bool requiresLoginRoot = false,
  }) =>
      AccountSwitchResult(
        action: AccountSwitchAction.error,
        errorMessage: message,
        requiresLoginRoot: requiresLoginRoot,
      );
}

/// Result returned to the Account UI / navigation layer for Sign Out.
class AccountSignOutResult {
  final AccountSignOutAction action;
  final String? errorMessage;

  const AccountSignOutResult({
    required this.action,
    this.errorMessage,
  });

  bool get isSuccess => action == AccountSignOutAction.signedOut;

  factory AccountSignOutResult.signedOut() =>
      const AccountSignOutResult(action: AccountSignOutAction.signedOut);

  factory AccountSignOutResult.blocked(String message) => AccountSignOutResult(
        action: AccountSignOutAction.blocked,
        errorMessage: message,
      );

  factory AccountSignOutResult.error(String message) => AccountSignOutResult(
        action: AccountSignOutAction.error,
        errorMessage: message,
      );
}

/// Result returned to the Account UI / navigation layer for Account Deletion.
class AccountDeleteResult {
  final AccountDeleteAction action;
  final String? errorMessage;
  final bool requiresLoginRoot;

  const AccountDeleteResult({
    required this.action,
    this.errorMessage,
    this.requiresLoginRoot = false,
  });

  bool get isSuccess => action == AccountDeleteAction.deleted;

  factory AccountDeleteResult.deleted() => const AccountDeleteResult(
        action: AccountDeleteAction.deleted,
        requiresLoginRoot: true,
      );

  factory AccountDeleteResult.blocked(String message) => AccountDeleteResult(
        action: AccountDeleteAction.blocked,
        errorMessage: message,
      );

  factory AccountDeleteResult.error(
    String message, {
    bool requiresLoginRoot = false,
  }) =>
      AccountDeleteResult(
        action: AccountDeleteAction.error,
        errorMessage: message,
        requiresLoginRoot: requiresLoginRoot,
      );
}

/// AccountController — Orchestrates offline-to-Google account linking,
/// conflict account switching, authenticated account switching, sign-out,
/// and post-switch recovery eligibility checks for Quick Notes.
class AccountController extends ChangeNotifier {
  AccountUiState _state = AccountUiState.idle;
  AccountUiState get state => _state;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  String? _conflictingUserId;
  String? get conflictingUserId => _conflictingUserId;

  String? _conflictEmail;
  String? get conflictEmail => _conflictEmail;

  String? _conflictDisplayName;
  String? _conflictPhotoUrl;

  FirstRunRecoveryResult? _recoveryResult;
  FirstRunRecoveryResult? get recoveryResult => _recoveryResult;

  final AuthenticationService _authService;
  final UserIdentityService _userIdentityService;
  final UserIdentityRepository _identityRepository;
  final SessionManager _sessionManager;
  final UserRepository _userRepository;
  final FirstRunRecoveryDetector? _recoveryDetector;
  final RecoveryCompletionStore _recoveryCompletionStore;
  final AutoBackupScheduler _autoBackupScheduler;
  final AutoBackupSettingsRepository _autoBackupSettingsRepository;
  final BackupOperationLock _backupLock;
  final RecentSearchesService _recentSearchesService;
  final FlutterSecureStorage _secureStorage;
  final Directory? _customDocumentsDir;

  AccountController({
    AuthenticationService? authService,
    UserIdentityService? userIdentityService,
    UserIdentityRepository? identityRepository,
    SessionManager? sessionManager,
    UserRepository? userRepository,
    FirstRunRecoveryDetector? recoveryDetector,
    RecoveryCompletionStore? recoveryCompletionStore,
    AutoBackupScheduler? autoBackupScheduler,
    AutoBackupSettingsRepository? autoBackupSettingsRepository,
    BackupOperationLock? backupLock,
    RecentSearchesService? recentSearchesService,
    FlutterSecureStorage? secureStorage,
    Directory? customDocumentsDir,
  })  : _authService = authService ?? AuthenticationService(),
        _userIdentityService = userIdentityService ?? UserIdentityService(),
        _identityRepository =
            identityRepository ?? SqliteUserIdentityRepository(),
        _sessionManager = sessionManager ?? SessionManager(),
        _userRepository = userRepository ?? UserRepository(),
        _recoveryDetector = recoveryDetector,
        _recoveryCompletionStore =
            recoveryCompletionStore ?? RecoveryCompletionStore(),
        _autoBackupScheduler = autoBackupScheduler ?? AutoBackupScheduler(),
        _autoBackupSettingsRepository =
            autoBackupSettingsRepository ?? AutoBackupSettingsRepository(),
        _backupLock = backupLock ?? BackupOperationLock(),
        _recentSearchesService =
            recentSearchesService ?? RecentSearchesService.instance,
        _secureStorage = secureStorage ?? const FlutterSecureStorage(),
        _customDocumentsDir = customDocumentsDir;

  bool get isLoggedIn => _sessionManager.isLoggedIn;
  bool get isOffline => _sessionManager.isOffline;
  bool get isAuthenticated => _sessionManager.isAuthenticated;
  bool get isBusy =>
      _state == AccountUiState.signingIn ||
      _state == AccountUiState.switching ||
      _state == AccountUiState.signingOut ||
      _state == AccountUiState.deleting;
  String get activeUserId => _sessionManager.activeUserId ?? '';
  CurrentUser? get currentUser => _userRepository.currentUser;

  String get displayName =>
      _userRepository.currentUser?.displayName ??
      (isOffline ? 'Guest' : 'QuickNotes User');

  String get email =>
      _userRepository.currentUser?.email ?? (isOffline ? 'Not connected' : '');

  String? get photoUrl => _userRepository.currentUser?.photoUrl;

  void _setState(AccountUiState newState, {String? error}) {
    _state = newState;
    _errorMessage = error;
    notifyListeners();
  }

  void resetError() {
    if (_state == AccountUiState.error) {
      _setState(AccountUiState.idle);
    }
  }

  /// Cancels a pending conflict without modifying local/session state and
  /// signs out the conflicting Google account from the auth plugin so plugin
  /// state stays aligned with the active Offline session.
  Future<void> cancelConflict() async {
    _conflictingUserId = null;
    _conflictEmail = null;
    _conflictDisplayName = null;
    _conflictPhotoUrl = null;
    _recoveryResult = null;
    _setState(AccountUiState.idle);
    try {
      await _authService.signOut();
    } catch (_) {
      // Non-blocking cleanup for offline fallback
    }
  }

  Future<bool> _isBackupOrRestoreInProgress() async {
    if (_backupLock.isLocked) return true;
    try {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        return false;
      }
      return await _backupLock.isLockedGlobally();
    } catch (_) {
      return _backupLock.isLocked;
    }
  }

  Future<void> _clearPersistedAuthTokens() async {
    try {
      await _secureStorage.delete(key: 'auth_access_token');
      await _secureStorage.delete(key: 'auth_id_token');
    } catch (_) {
      // Ignore secure storage plugin errors in minimal widget test harnesses
    }
  }

  Future<void> _quiesceAndClearCurrentUser({
    String? previousUserId,
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
  }) async {
    if (previousUserId != null && previousUserId.isNotEmpty) {
      try {
        await _autoBackupScheduler.cancelForUser(previousUserId);
      } catch (_) {}
    }

    if (notesProvider != null) {
      await notesProvider.cancelAllScheduledReminders();
    }
    if (tasksProvider != null) {
      await tasksProvider.cancelAllScheduledReminders();
    }

    if (notesProvider != null) {
      await notesProvider.clearLocalState();
    }
    if (tasksProvider != null) {
      await tasksProvider.clearLocalState();
    }

    try {
      await WidgetDataAdapter.instance
          .clearSnapshot()
          .timeout(const Duration(milliseconds: 500), onTimeout: () => false);
    } catch (_) {}

    try {
      await _recentSearchesService.clearAll();
    } catch (_) {}

    NotificationActionHandler.consumeLastLaunchedPayload();
    await _userRepository.clearActiveUserAndUiCache();
    _recoveryResult = null;
  }

  Future<FirstRunRecoveryResult> _evaluateRecoveryForActiveUser() async {
    try {
      final detector = _recoveryDetector ??
          FirstRunRecoveryDetector(
              storageAdapter:
                  GoogleDriveBackupService(promptUserForScope: false));
      final recResult = await detector.checkEligibility();
      _recoveryResult = recResult;
      return recResult;
    } catch (_) {
      const failed = FirstRunRecoveryResult.detectionFailed(
        failureReason: 'Cloud backup detection is temporarily unavailable.',
      );
      _recoveryResult = failed;
      return failed;
    }
  }

  Future<AccountSwitchResult> _failClosedToSignedOut({
    String? previousUserId,
    String? additionalUserIdToCancel,
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
    required String errorMessage,
  }) async {
    try {
      await _authService.signOut();
    } catch (_) {}

    if (additionalUserIdToCancel != null &&
        additionalUserIdToCancel.isNotEmpty &&
        additionalUserIdToCancel != previousUserId) {
      try {
        await _autoBackupScheduler.cancelForUser(additionalUserIdToCancel);
      } catch (_) {}
    }

    try {
      await _quiesceAndClearCurrentUser(
        previousUserId: previousUserId,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
      );
    } catch (_) {
      try {
        await _userRepository.clearActiveUserAndUiCache();
      } catch (_) {}
    }

    try {
      await _clearPersistedAuthTokens();
    } catch (_) {}

    try {
      await _sessionManager.clearSession();
    } catch (_) {}

    _conflictingUserId = null;
    _conflictEmail = null;
    _conflictDisplayName = null;
    _conflictPhotoUrl = null;
    _recoveryResult = null;

    final sanitized = _sanitizeErrorMessage(errorMessage);
    _setState(AccountUiState.error, error: sanitized);
    return AccountSwitchResult.error(
      sanitized,
      requiresLoginRoot: true,
    );
  }

  Future<AccountSwitchResult> _performFullAccountTransition({
    required String targetUserId,
    required SessionType targetSessionType,
    String? emailHint,
    String? displayNameHint,
    String? photoUrlHint,
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
    bool evaluateRecovery = true,
  }) async {
    final prevUserId = _sessionManager.activeUserId;

    try {
      // Phase 1 & 2: Quiesce User A background work/alarms and clear A state
      await _quiesceAndClearCurrentUser(
        previousUserId: prevUserId,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
      );

      // Phase 3: Clear stale tokens and switch SessionManager -> B
      // (Google Sign-In 7.x handles identity auth and Drive tokens separately)
      await _clearPersistedAuthTokens();
      await _sessionManager.saveSession(
        userId: targetUserId,
        sessionType: targetSessionType,
      );

      // Phase 4: Hydrate User B from authoritative SQLite / hints and sync UI cache
      await _userRepository.hydrateActiveUser(
        userId: targetUserId,
        sessionType: targetSessionType,
        emailHint: emailHint,
        displayNameHint: displayNameHint,
        photoUrlHint: photoUrlHint,
      );

      // Phase 5: Schedule User B auto-backup if configured
      try {
        await _autoBackupScheduler.scheduleForUser(targetUserId);
      } catch (_) {}

      // Phase 6: Reload B providers before presenting B UI
      if (notesProvider != null) {
        await notesProvider.loadFolders();
        await notesProvider.loadNotes();
      }
      if (tasksProvider != null) {
        await tasksProvider.loadTasks();
      }

      // Phase 7: Evaluate profile completion & first-run recovery for User B
      bool hasProfile = false;
      try {
        hasProfile = await _userRepository.hasCompletedProfile();
      } catch (_) {
        hasProfile = false;
      }

      _conflictingUserId = null;
      _conflictEmail = null;
      _conflictDisplayName = null;
      _conflictPhotoUrl = null;

      if (!evaluateRecovery || _sessionManager.hasEstablishedSession) {
        _setState(AccountUiState.idle);
        return hasProfile
            ? AccountSwitchResult.switchedToHome(recoveryResolved: true)
            : AccountSwitchResult.navigateToProfile(recoveryResolved: true);
      }

      final recResult = await _evaluateRecoveryForActiveUser();
      _setState(AccountUiState.idle);

      if (recResult.isEligible) {
        return AccountSwitchResult.navigateToRecovery(
          recResult,
          hasCompletedProfile: hasProfile,
        );
      }

      final recoveryResolved = !recResult.hasFailed && !recResult.isEligible;
      if (!hasProfile) {
        return AccountSwitchResult.navigateToProfile(
          recoveryResolved: recoveryResolved,
        );
      }

      return AccountSwitchResult.switchedToHome(
        recoveryResolved: recoveryResolved,
      );
    } catch (e) {
      // Issue C: Failure after A teardown / saveSession(B) MUST fail closed
      // to a clean signed-out state so neither A nor a half-switched B leaks.
      return _failClosedToSignedOut(
        previousUserId: prevUserId,
        additionalUserIdToCancel: targetUserId,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
        errorMessage: 'Failed to switch account: ${e.toString()}',
      );
    }
  }

  /// Executes a full A -> B transition to the detected conflicting Google user.
  Future<AccountSwitchResult> executeConflictSwitch({
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
    bool evaluateRecovery = true,
  }) async {
    if (isBusy) {
      return AccountSwitchResult.cancelled();
    }

    final targetUserId = _conflictingUserId;
    if (targetUserId == null || targetUserId.isEmpty) {
      return AccountSwitchResult.error('No target account found to switch to.');
    }

    if (await _isBackupOrRestoreInProgress()) {
      const msg =
          'A backup or restore is currently in progress. Please wait for it to finish before switching accounts.';
      _setState(AccountUiState.error, error: msg);
      return AccountSwitchResult.blocked(msg);
    }

    _setState(AccountUiState.switching);

    try {
      return await _performFullAccountTransition(
        targetUserId: targetUserId,
        targetSessionType: SessionType.google,
        emailHint: _conflictEmail,
        displayNameHint: _conflictDisplayName,
        photoUrlHint: _conflictPhotoUrl,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
        evaluateRecovery: evaluateRecovery,
      );
    } catch (e) {
      final error = _sanitizeErrorMessage(
          'Failed to switch account: ${e.toString()}');
      _setState(AccountUiState.error, error: error);
      return AccountSwitchResult.error(error);
    }
  }

  /// Backwards-compatible wrapper for conflict switching.
  ///
  /// Token parameters are intentionally ignored because Google Sign-In 7.x
  /// maintains the authenticated account and Drive authorization independently
  /// without persisting access/ID tokens in [SessionManager].
  Future<bool> switchAccountToConflictingUser({
    String? accessToken,
    String? idToken,
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
    bool evaluateRecovery = true,
  }) async {
    final result = await executeConflictSwitch(
      notesProvider: notesProvider,
      tasksProvider: tasksProvider,
      evaluateRecovery: evaluateRecovery,
    );
    return result.isSuccess;
  }

  /// Switches from an already authenticated Google Account A to another Google
  /// account selected via Google Sign-In 7.x.
  Future<AccountSwitchResult> switchGoogleAccount({
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
    bool evaluateRecovery = true,
  }) async {
    if (isBusy) {
      return AccountSwitchResult.cancelled();
    }

    if (await _isBackupOrRestoreInProgress()) {
      const msg =
          'A backup or restore is currently in progress. Please wait for it to finish before switching accounts.';
      _setState(AccountUiState.error, error: msg);
      return AccountSwitchResult.blocked(msg);
    }

    final prevUserId = _sessionManager.activeUserId;
    final wasLoggedIn = _sessionManager.isLoggedIn;
    _setState(AccountUiState.switching);
    var didSignOutPreviousGoogle = false;

    try {
      // Google Sign-In 7.x requires signOut() before authenticate() to allow
      // selecting a different Google account when already signed in.
      if (wasLoggedIn) {
        await _authService.signOut();
        didSignOutPreviousGoogle = true;
      }
      final authResult = await _authService.signInWithGoogle();

      if (authResult.isCancelled) {
        // Because Google plugin sign-out already ran, complete a clean sign-out
        // so SessionManager never stays authenticated without a Google account.
        await _quiesceAndClearCurrentUser(
          previousUserId: prevUserId,
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        await _clearPersistedAuthTokens();
        await _sessionManager.clearSession();
        _setState(AccountUiState.idle);
        return AccountSwitchResult.cancelledAndSignedOut();
      }

      if (!authResult.isSuccess || authResult.user == null) {
        final rawError = authResult.errorMessage ?? 'Google Sign-In failed';
        if (didSignOutPreviousGoogle) {
          // Issue A: Failure after signing out Google A must fail closed to
          // signed-out state and replace navigation root with LoginScreen.
          return await _failClosedToSignedOut(
            previousUserId: prevUserId,
            notesProvider: notesProvider,
            tasksProvider: tasksProvider,
            errorMessage: rawError,
          );
        }
        final error = _sanitizeErrorMessage(rawError);
        await _quiesceAndClearCurrentUser(
          previousUserId: prevUserId,
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        await _clearPersistedAuthTokens();
        await _sessionManager.clearSession();
        _setState(AccountUiState.error, error: error);
        return AccountSwitchResult.error(error);
      }

      final authUser = authResult.user!;
      final targetUserId = await _userIdentityService.getOrCreateCanonicalUser(
        provider: 'google',
        providerUserId: authUser.id,
        email: authUser.email,
        displayName: authUser.displayName,
        photoUrl: authUser.photoUrl,
      );

      // Same canonical user re-selected: refresh profile metadata in place
      if (prevUserId != null && prevUserId == targetUserId) {
        await _sessionManager.saveSession(
          userId: targetUserId,
          sessionType: SessionType.google,
        );
        await _userRepository.hydrateActiveUser(
          userId: targetUserId,
          sessionType: SessionType.google,
          emailHint: authUser.email,
          displayNameHint: authUser.displayName,
          photoUrlHint: authUser.photoUrl,
        );
        _setState(AccountUiState.idle);
        return AccountSwitchResult.switchedToHome(
          recoveryResolved: _sessionManager.hasEstablishedSession,
        );
      }

      return await _performFullAccountTransition(
        targetUserId: targetUserId,
        targetSessionType: SessionType.google,
        emailHint: authUser.email,
        displayNameHint: authUser.displayName,
        photoUrlHint: authUser.photoUrl,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
        evaluateRecovery: evaluateRecovery,
      );
    } catch (e) {
      final rawError =
          'Unexpected error while switching accounts: ${e.toString()}';
      if (didSignOutPreviousGoogle) {
        // Issue B: Exception after Google A sign-out must tear down A and clear
        // SessionManager/providers/tokens rather than leaving stale A active.
        return await _failClosedToSignedOut(
          previousUserId: prevUserId,
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
          errorMessage: rawError,
        );
      }
      final error = _sanitizeErrorMessage(rawError);
      _setState(AccountUiState.error, error: error);
      return AccountSwitchResult.error(error);
    }
  }

  /// Signs out the authenticated user cleanly without deleting local SQLite data.
  Future<AccountSignOutResult> signOut({
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
  }) async {
    if (isBusy) {
      return AccountSignOutResult.blocked(
          'Another account operation is already in progress.');
    }

    if (await _isBackupOrRestoreInProgress()) {
      const msg =
          'A backup or restore is currently in progress. Please wait for it to finish before signing out.';
      _setState(AccountUiState.error, error: msg);
      return AccountSignOutResult.blocked(msg);
    }

    _setState(AccountUiState.signingOut);

    try {
      final prevUserId = _sessionManager.activeUserId;
      await _authService.signOut();
      await _quiesceAndClearCurrentUser(
        previousUserId: prevUserId,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
      );
      await _clearPersistedAuthTokens();
      await _sessionManager.clearSession();

      _conflictingUserId = null;
      _conflictEmail = null;
      _conflictDisplayName = null;
      _conflictPhotoUrl = null;
      _setState(AccountUiState.idle);
      return AccountSignOutResult.signedOut();
    } catch (e) {
      final error =
          _sanitizeErrorMessage('Sign out failed: ${e.toString()}');
      _setState(AccountUiState.error, error: error);
      return AccountSignOutResult.error(error);
    }
  }

  /// Permanently deletes the active local Quick Notes account and all local
  /// data scoped to that account while preserving Google Drive backups and
  /// other local users' data.
  Future<AccountDeleteResult> deleteCurrentAccount({
    NotesProvider? notesProvider,
    TasksProvider? tasksProvider,
  }) async {
    if (isBusy) {
      return AccountDeleteResult.blocked(
          'Another account operation is already in progress.');
    }

    final targetUserId =
        _sessionManager.activeUserId ?? _userRepository.currentUser?.id;
    if (targetUserId == null || targetUserId.trim().isEmpty) {
      const msg = 'No active account found to delete.';
      _setState(AccountUiState.error, error: msg);
      return AccountDeleteResult.error(msg);
    }

    if (await _isBackupOrRestoreInProgress()) {
      const msg =
          'A backup or restore is currently in progress. Please wait for it to finish before deleting your account.';
      _setState(AccountUiState.error, error: msg);
      return AccountDeleteResult.blocked(msg);
    }

    _setState(AccountUiState.deleting);

    try {
      // 1. Capture identity provider IDs BEFORE destructive DB purge so
      // RecoveryCompletionStore entries can be cleared accurately.
      final capturedProviderIds = <String>{};
      try {
        final googleIdentity = await _identityRepository.findIdentityForUser(
          targetUserId,
          'google',
        );
        if (googleIdentity != null &&
            googleIdentity.providerUserId.trim().isNotEmpty) {
          capturedProviderIds.add(googleIdentity.providerUserId);
        }
      } catch (_) {}

      // 2. Quiesce background work, reminders, providers, widget snapshot,
      // recent searches, and active UI cache before SQLite deletion.
      await _quiesceAndClearCurrentUser(
        previousUserId: targetUserId,
        notesProvider: notesProvider,
        tasksProvider: tasksProvider,
      );
      if (notesProvider == null) {
        await NoteReminderReconciler(
          noteIdStore: NoteNotificationIdStore(
            customDocumentsDir: _customDocumentsDir,
          ),
        ).cancelAllForUser(targetUserId);
      }

      // 3. Single user-scoped SQLite transaction across all owned tables.
      final purgedSnapshot =
          await _identityRepository.purgeUserAccountData(targetUserId);
      capturedProviderIds.addAll(
        purgedSnapshot.providerUserIds.where((id) => id.trim().isNotEmpty),
      );

      // 4. Reference-checked attachment cleanup under <appDocuments>/images/.
      final candidatePaths =
          await StorageService.extractManagedImagePathsFromNoteRows(
        purgedSnapshot.deletedUserNoteRows,
        customDocumentsDir: _customDocumentsDir,
      );
      if (candidatePaths.isNotEmpty) {
        final retainedPaths =
            await StorageService.extractManagedImagePathsFromNoteRows(
          purgedSnapshot.remainingOtherNoteRows,
          customDocumentsDir: _customDocumentsDir,
        );
        await StorageService.deleteUnreferencedAttachmentFiles(
          candidatePaths: candidatePaths,
          retainedPaths: retainedPaths,
        );
      }

      // 5. Clear account-scoped persisted preferences and recovery state.
      await _autoBackupSettingsRepository.clearUserConfig(targetUserId);
      await _userRepository.clearDeletedUserCache(targetUserId);
      await NoteNotificationIdStore(customDocumentsDir: _customDocumentsDir)
          .deleteStoreForUser(targetUserId);
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('sync_cursor_$targetUserId');
      for (final providerUserId in capturedProviderIds) {
        await _recoveryCompletionStore.clearStatus(
          BackupIntegrity.sha256String(providerUserId),
        );
      }
      await _recoveryCompletionStore.clearStatus(
        BackupIntegrity.sha256String(targetUserId),
      );

      // 6. Auth & session teardown (non-fatal plugin signOut failure must
      // never preserve or resurrect the deleted Quick Notes account).
      try {
        await _authService.signOut();
      } catch (_) {}
      await _clearPersistedAuthTokens();
      await _sessionManager.clearSession();

      _conflictingUserId = null;
      _conflictEmail = null;
      _conflictDisplayName = null;
      _conflictPhotoUrl = null;
      _recoveryResult = null;
      _setState(AccountUiState.idle);
      return AccountDeleteResult.deleted();
    } catch (e) {
      // Fail closed: once deletion starts, never leave the app in deleted
      // account UI or keep SessionManager/providers/tokens pointing at it.
      try {
        await NoteNotificationIdStore(customDocumentsDir: _customDocumentsDir)
            .deleteStoreForUser(targetUserId);
      } catch (_) {}
      try {
        await _authService.signOut();
      } catch (_) {}
      try {
        await _quiesceAndClearCurrentUser(
          previousUserId: targetUserId,
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
      } catch (_) {
        try {
          await _userRepository.clearActiveUserAndUiCache();
        } catch (_) {}
      }
      try {
        await _userRepository.clearDeletedUserCache(targetUserId);
      } catch (_) {}
      try {
        await _clearPersistedAuthTokens();
      } catch (_) {}
      try {
        await _sessionManager.clearSession();
      } catch (_) {}

      _conflictingUserId = null;
      _conflictEmail = null;
      _conflictDisplayName = null;
      _conflictPhotoUrl = null;
      _recoveryResult = null;

      final error = _sanitizeErrorMessage(
          'Failed to delete account: ${e.toString()}');
      _setState(AccountUiState.error, error: error);
      return AccountDeleteResult.error(
        error,
        requiresLoginRoot: true,
      );
    }
  }

  Future<AccountLinkResult> signInWithGoogle() async {
    // STEP 1: Guard against concurrent operations (double-tap + backup/restore protection)
    if (isBusy) {
      return AccountLinkResult.cancelled();
    }

    _recoveryResult = null;
    _setState(AccountUiState.signingIn);

    if (await _isBackupOrRestoreInProgress()) {
      const busyErr =
          'Cannot sign in while a backup or restore operation is in progress.';
      _setState(AccountUiState.error, error: busyErr);
      return AccountLinkResult.error(busyErr);
    }

    try {
      // STEP 2: Call AuthenticationService.signInWithGoogle()
      final authResult = await _authService.signInWithGoogle();

      // STEP 3: Handle authentication result
      if (authResult.isCancelled) {
        _setState(AccountUiState.idle);
        return AccountLinkResult.cancelled();
      }

      if (!authResult.isSuccess || authResult.user == null) {
        final error = _sanitizeErrorMessage(
            authResult.errorMessage ?? 'Google Sign-In failed');
        _setState(AccountUiState.error, error: error);
        return AccountLinkResult.error(error);
      }

      final authUser = authResult.user!;
      final activeUserId =
          _sessionManager.activeUserId ?? _userRepository.currentUser?.id;

      if (activeUserId == null || activeUserId.isEmpty) {
        const error = 'No active user session found to link Google account.';
        _setState(AccountUiState.error, error: error);
        return AccountLinkResult.error(error);
      }

      final acquired = await _backupLock.acquire(
        operation: 'account_sign_in',
        userId: activeUserId,
        allowInMemoryFallbackInTest:
            !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST'),
      );
      if (!acquired) {
        const busyErr =
            'Cannot sign in while a backup or restore operation is in progress.';
        _setState(AccountUiState.error, error: busyErr);
        return AccountLinkResult.error(busyErr);
      }

      // STEP 4: Call UserIdentityService.linkGoogleIdentityToActiveUser
      final IdentityLinkResult linkResult;
      try {
        linkResult =
            await _userIdentityService.linkGoogleIdentityToActiveUser(
          activeUserId: activeUserId,
          googleId: authUser.id,
          email: authUser.email,
          displayName: authUser.displayName,
          photoUrl: authUser.photoUrl,
        );

        switch (linkResult.status) {
          case IdentityLinkStatus.linked:
          case IdentityLinkStatus.alreadyLinked:
            // 1. Keep canonical user ID unchanged (activeUserId)
            // 2. Update authenticated session to Google (without persisting OAuth tokens)
            await _sessionManager.saveSession(
              userId: activeUserId,
              sessionType: SessionType.google,
            );

            // 3. Hydrate UserRepository & legacy UI profile cache in-place
            await _userRepository.hydrateActiveUser(
              userId: activeUserId,
              sessionType: SessionType.google,
              emailHint: linkResult.profile?.email ?? authUser.email,
              displayNameHint:
                  linkResult.profile?.displayName ?? authUser.displayName,
              photoUrlHint: linkResult.profile?.photoUrl ?? authUser.photoUrl,
              profileHint: linkResult.profile,
              querySqlite: linkResult.profile == null,
            );
            break;
          default:
            break;
        }
      } finally {
        await _backupLock.release();
      }

      switch (linkResult.status) {
        case IdentityLinkStatus.linked:
        case IdentityLinkStatus.alreadyLinked:

          try {
            await _autoBackupScheduler.scheduleForUser(activeUserId);
          } catch (_) {}

          // 4. Check First-Run Recovery eligibility
          try {
            final detector = _recoveryDetector ??
                FirstRunRecoveryDetector(
                    storageAdapter:
                        GoogleDriveBackupService(promptUserForScope: false));
            final recResult = await detector.checkEligibility();
            _recoveryResult = recResult;

            _setState(AccountUiState.idle);

            if (recResult.isEligible) {
              return AccountLinkResult.navigateToRecovery(recResult);
            }
            return AccountLinkResult.success();
          } catch (_) {
            // Fail-safe continuation: If recovery detector fails, do not trap user
            _setState(AccountUiState.idle);
            return AccountLinkResult.success();
          }

        case IdentityLinkStatus.conflict:
          _conflictingUserId = linkResult.conflictingUserId;
          _conflictEmail = authUser.email;
          _conflictDisplayName = authUser.displayName;
          _conflictPhotoUrl = authUser.photoUrl;
          _setState(AccountUiState.conflict);
          return AccountLinkResult.conflict(
            conflictingUserId: linkResult.conflictingUserId ?? '',
            googleEmail: authUser.email,
          );

        case IdentityLinkStatus.userNotFound:
          const notFoundErr =
              'Active user was not found. Please restart the app.';
          _setState(AccountUiState.error, error: notFoundErr);
          return AccountLinkResult.error(notFoundErr);

        case IdentityLinkStatus.alreadyLinkedToDifferentIdentity:
          const diffErr =
              'Account is already linked to a different Google account.';
          _setState(AccountUiState.error, error: diffErr);
          return AccountLinkResult.error(diffErr);

        case IdentityLinkStatus.failure:
          final failErr = _sanitizeErrorMessage(
              linkResult.errorMessage ?? 'Identity linking failed');
          _setState(AccountUiState.error, error: failErr);
          return AccountLinkResult.error(failErr);
      }
    } catch (e) {
      final error = _sanitizeErrorMessage('Unexpected error: ${e.toString()}');
      _setState(AccountUiState.error, error: error);
      return AccountLinkResult.error(error);
    }
  }

  static String _sanitizeErrorMessage(String rawMessage) {
    if (rawMessage.contains('Exception:')) {
      rawMessage = rawMessage.replaceFirst('Exception:', '').trim();
    }
    if (rawMessage.contains('/') ||
        rawMessage.contains('\\') ||
        rawMessage.contains('.db')) {
      return 'A storage or configuration error occurred. Please try again.';
    }
    if (rawMessage.toLowerCase().contains('token') ||
        rawMessage.toLowerCase().contains('bearer') ||
        rawMessage.toLowerCase().contains('secret') ||
        rawMessage.toLowerCase().contains('credential')) {
      return 'Authentication service encountered an error. Please try again.';
    }
    return rawMessage;
  }
}
