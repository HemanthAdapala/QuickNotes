import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import '../../../controllers/account_controller.dart';
import '../../../core/animations/page_transitions.dart';
import '../../../providers/notes_provider.dart';
import '../../../providers/tasks_provider.dart';
import '../../widgets/app_header_bar.dart';
import '../../widgets/blurred_bottom_sheet.dart';
import '../../widgets/grouped_list_container.dart';
import '../../widgets/quick_notes_liquid_glass_back_button.dart';
import '../../widgets/tactile_button.dart';
import '../home_screen.dart';
import '../login_screen.dart';
import '../profile_screen.dart';
import 'account_profile_screen.dart';
import 'delete_account_screen.dart';

class AccountSettingsScreen extends StatefulWidget {
  final AccountController? controller;

  const AccountSettingsScreen({super.key, this.controller});

  @override
  State<AccountSettingsScreen> createState() => _AccountSettingsScreenState();
}

class _AccountSettingsScreenState extends State<AccountSettingsScreen> {
  late final AccountController _controller;
  bool _isLocalController = false;

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      _controller = widget.controller!;
    } else {
      _isLocalController = true;
      _controller = AccountController();
    }
    _controller.addListener(_onControllerStateChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerStateChanged);
    if (_isLocalController) {
      _controller.dispose();
    }
    super.dispose();
  }

  void _onControllerStateChanged() {
    if (!mounted) return;
    setState(() {});
  }

  NotesProvider? _readNotesProvider() {
    try {
      return Provider.of<NotesProvider>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  TasksProvider? _readTasksProvider() {
    try {
      return Provider.of<TasksProvider>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: GoogleFonts.inter(
            color: Colors.white,
            fontWeight: FontWeight.w500,
          ),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xFF333333),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  void _replaceRootWith(Widget destination) {
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      buildPageRoute(destination),
      (route) => false,
    );
  }

  void _navigateForSwitchResult(AccountSwitchResult result) {
    if (!mounted) return;
    switch (result.action) {
      case AccountSwitchAction.navigateToRecovery:
        _replaceRootWith(
          FirstRunRecoveryFlow(
            recoveryResult: result.recoveryResult!,
            navigateToProfileOnComplete: !result.hasCompletedProfile,
          ),
        );
        break;
      case AccountSwitchAction.navigateToProfile:
        _replaceRootWith(
          ProfileScreen(
            isSetupFlow: true,
            recoveryResolved: result.recoveryResolved,
          ),
        );
        break;
      case AccountSwitchAction.switchedToHome:
        _replaceRootWith(
          HomeScreen(allowEstablishSession: result.recoveryResolved),
        );
        break;
      case AccountSwitchAction.cancelledAndSignedOut:
        _replaceRootWith(const LoginScreen());
        break;
      case AccountSwitchAction.blocked:
      case AccountSwitchAction.error:
        if (result.requiresLoginRoot) {
          final messenger = ScaffoldMessenger.maybeOf(context);
          _replaceRootWith(const LoginScreen());
          if (result.errorMessage != null && messenger != null) {
            messenger.clearSnackBars();
            messenger.showSnackBar(
              SnackBar(
                content: Text(result.errorMessage!),
                duration: const Duration(seconds: 4),
              ),
            );
          }
          break;
        }
        if (result.errorMessage != null) {
          _showSnackBar(result.errorMessage!);
        }
        break;
      case AccountSwitchAction.cancelled:
        break;
    }
  }

  Future<void> _handleGoogleSignIn() async {
    HapticFeedback.lightImpact();
    if (!_controller.isLoggedIn) {
      final result = await _controller.switchGoogleAccount(
        notesProvider: _readNotesProvider(),
        tasksProvider: _readTasksProvider(),
      );
      if (!mounted) return;
      if (result.action != AccountSwitchAction.cancelledAndSignedOut) {
        _navigateForSwitchResult(result);
      }
      return;
    }

    final result = await _controller.signInWithGoogle();
    if (!mounted) return;

    switch (result.action) {
      case AccountLinkAction.navigateToRecovery:
        _replaceRootWith(
          FirstRunRecoveryFlow(
            recoveryResult: result.recoveryResult!,
            navigateToProfileOnComplete: false,
          ),
        );
        break;

      case AccountLinkAction.conflict:
        _showConflictSheet(result);
        break;

      case AccountLinkAction.error:
        if (result.errorMessage != null) {
          _showSnackBar(result.errorMessage!);
        }
        break;

      case AccountLinkAction.cancelled:
      case AccountLinkAction.success:
        break;
    }
  }

  Future<void> _handleConflictSwitch() async {
    final result = await _controller.executeConflictSwitch(
      notesProvider: _readNotesProvider(),
      tasksProvider: _readTasksProvider(),
    );
    _navigateForSwitchResult(result);
  }

  Future<void> _handleAuthenticatedSwitchAccount() async {
    final result = await _controller.switchGoogleAccount(
      notesProvider: _readNotesProvider(),
      tasksProvider: _readTasksProvider(),
    );
    _navigateForSwitchResult(result);
  }

  Future<void> _handleSignOut() async {
    final result = await _controller.signOut(
      notesProvider: _readNotesProvider(),
      tasksProvider: _readTasksProvider(),
    );
    if (!mounted) return;
    switch (result.action) {
      case AccountSignOutAction.signedOut:
        _replaceRootWith(const LoginScreen());
        break;
      case AccountSignOutAction.blocked:
      case AccountSignOutAction.error:
        if (result.errorMessage != null) {
          _showSnackBar(result.errorMessage!);
        }
        break;
    }
  }

  void _showConflictSheet(AccountLinkResult result) {
    final targetEmail = result.googleEmail?.trim();
    final emailPhrase =
        (targetEmail != null && targetEmail.isNotEmpty) ? ' ($targetEmail)' : '';

    _showActionConfirmationSheet(
      barrierDismissible: false,
      icon: Icons.swap_horiz_rounded,
      iconColor: const Color(0xFF007AFF),
      title: 'Switch account?',
      message:
          'The Google account you selected$emailPhrase belongs to another Quick Notes account.\n\nSwitching will load that account\'s notes and settings.',
      confirmLabel: 'Switch Account',
      confirmColorLight: const Color(0xFF1E1E1E),
      confirmColorDark: const Color(0xFF007AFF),
      onCancel: () {
        _controller.cancelConflict();
      },
      onConfirm: _handleConflictSwitch,
    );
  }

  void _showSwitchAccountSheet() {
    _showActionConfirmationSheet(
      barrierDismissible: true,
      icon: Icons.swap_horiz_rounded,
      iconColor: const Color(0xFF007AFF),
      title: 'Switch account?',
      message:
          'Select a different Google account to open in Quick Notes. Your current account\'s notes remain safely stored on this device.',
      confirmLabel: 'Switch Account',
      confirmColorLight: const Color(0xFF1E1E1E),
      confirmColorDark: const Color(0xFF007AFF),
      onConfirm: _handleAuthenticatedSwitchAccount,
    );
  }

  void _showSignOutSheet() {
    _showActionConfirmationSheet(
      barrierDismissible: true,
      icon: Icons.logout_rounded,
      iconColor: const Color(0xFFFF3B30),
      title: 'Sign out?',
      message:
          'Your Google Drive backup and sync will pause on this device. Notes stored in your account remain safe on this device and in your cloud backups.',
      confirmLabel: 'Sign Out',
      confirmColorLight: const Color(0xFFFF3B30),
      confirmColorDark: const Color(0xFFFF453A),
      onConfirm: _handleSignOut,
    );
  }

  void _showActionConfirmationSheet({
    required bool barrierDismissible,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String message,
    required String confirmLabel,
    required Color confirmColorLight,
    required Color confirmColorDark,
    VoidCallback? onCancel,
    required Future<void> Function() onConfirm,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sheetColor = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final primaryTextColor = isDark ? Colors.white : const Color(0xFF333333);
    final secondaryTextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF666666);
    final cancelBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFF2F2F7);
    final confirmBg = isDark ? confirmColorDark : confirmColorLight;

    showBlurredBottomSheet<void>(
      context: context,
      barrierDismissible: barrierDismissible,
      child: Container(
        width: double.infinity,
        decoration: BoxDecoration(
          color: sheetColor,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(32)),
        ),
        padding: EdgeInsets.fromLTRB(
          24,
          28,
          24,
          32 + MediaQuery.paddingOf(context).bottom,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 402.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: isDark
                        ? const Color(0xFF48484A)
                        : const Color(0xFFE5E5EA),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 20),
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: iconColor.withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, color: iconColor, size: 24),
                ),
                const SizedBox(height: 16),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(
                    color: primaryTextColor,
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.4,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(
                    color: secondaryTextColor,
                    fontSize: 14,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Expanded(
                      child: TactileButton(
                        useAppleSpring: true,
                        onTap: () {
                          HapticFeedback.lightImpact();
                          Navigator.pop(context);
                          onCancel?.call();
                        },
                        child: Container(
                          height: 50,
                          decoration: BoxDecoration(
                            color: cancelBg,
                            borderRadius: BorderRadius.circular(100),
                          ),
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              'Cancel',
                              style: GoogleFonts.inter(
                                color: primaryTextColor,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TactileButton(
                        useAppleSpring: true,
                        onTap: () async {
                          HapticFeedback.mediumImpact();
                          Navigator.pop(context);
                          await onConfirm();
                        },
                        child: Container(
                          height: 50,
                          decoration: BoxDecoration(
                            color: confirmBg,
                            borderRadius: BorderRadius.circular(100),
                          ),
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              confirmLabel,
                              style: GoogleFonts.inter(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 4.0, bottom: 8.0),
      child: Text(
        title,
        style: GoogleFonts.inter(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: const Color(0xFF8E8E93),
        ),
      ),
    );
  }

  Widget _buildOfflineCard({
    required Color cardBgColor,
    required Color cardBorderColor,
    required Color offlineIconBg,
    required Color primaryTextColor,
    required Color secondaryTextColor,
    required Color googleBtnBg,
    required bool isSigningIn,
    required bool isTransitioning,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20.0),
      decoration: BoxDecoration(
        color: cardBgColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cardBorderColor, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: offlineIconBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Center(
                  child: Icon(
                    Icons.cloud_off_rounded,
                    size: 20,
                    color: Color(0xFF8E8E93),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Offline Account',
                      style: GoogleFonts.inter(
                        color: const Color(0xFF8E8E93),
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Using Quick Notes offline',
                      style: GoogleFonts.inter(
                        color: primaryTextColor,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Your notes are stored locally on this device.\nSign in with Google to connect this account and enable cloud backup.',
            style: GoogleFonts.inter(
              color: secondaryTextColor,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: (isSigningIn || isTransitioning)
                  ? null
                  : _handleGoogleSignIn,
              style: ElevatedButton.styleFrom(
                backgroundColor: googleBtnBg,
                foregroundColor: Colors.white,
                elevation: 0,
                padding:
                    const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
              child: isSigningIn
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                      ),
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Image.asset(
                          'assets/icons/google.png',
                          width: 18,
                          height: 18,
                          fit: BoxFit.contain,
                          errorBuilder: (context, error, stackTrace) =>
                              const SizedBox(width: 18, height: 18),
                        ),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Text(
                            'Sign in with Google',
                            overflow: TextOverflow.ellipsis,
                            style: GoogleFonts.inter(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSignedOutCard({
    required Color cardBgColor,
    required Color cardBorderColor,
    required Color offlineIconBg,
    required Color primaryTextColor,
    required Color secondaryTextColor,
    required Color googleBtnBg,
    required bool isTransitioning,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20.0),
      decoration: BoxDecoration(
        color: cardBgColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cardBorderColor, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: offlineIconBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Center(
                  child: Icon(
                    Icons.person_outline_rounded,
                    size: 20,
                    color: Color(0xFF8E8E93),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Signed Out',
                  style: GoogleFonts.inter(
                    color: primaryTextColor,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Sign in with Google or return to the welcome sign-in screen to access your notes.',
            style: GoogleFonts.inter(
              color: secondaryTextColor,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: isTransitioning ? null : _handleGoogleSignIn,
              style: ElevatedButton.styleFrom(
                backgroundColor: googleBtnBg,
                foregroundColor: Colors.white,
                elevation: 0,
                padding:
                    const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Image.asset(
                    'assets/icons/google.png',
                    width: 18,
                    height: 18,
                    fit: BoxFit.contain,
                    errorBuilder: (context, error, stackTrace) =>
                        const SizedBox(width: 18, height: 18),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'Sign in with Google',
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.inter(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: TextButton(
              onPressed: isTransitioning
                  ? null
                  : () => _replaceRootWith(const LoginScreen()),
              child: Text(
                'Continue to Sign-In Options',
                style: GoogleFonts.inter(
                  color: secondaryTextColor,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAuthenticatedCard({
    required bool isDark,
    required Color cardBgColor,
    required Color cardBorderColor,
    required Color offlineIconBg,
    required Color primaryTextColor,
  }) {
    final hasPhoto =
        _controller.photoUrl != null && _controller.photoUrl!.isNotEmpty;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20.0),
      decoration: BoxDecoration(
        color: cardBgColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cardBorderColor, width: 1),
      ),
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: offlineIconBg,
              shape: BoxShape.circle,
              image: hasPhoto
                  ? DecorationImage(
                      image: NetworkImage(_controller.photoUrl!),
                      fit: BoxFit.cover,
                    )
                  : null,
            ),
            child: !hasPhoto
                ? const Center(
                    child: Icon(
                      Icons.person_rounded,
                      size: 28,
                      color: Color(0xFF8E8E93),
                    ),
                  )
                : null,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Google Account',
                  style: GoogleFonts.inter(
                    color: const Color(0xFF8E8E93),
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _controller.displayName,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.inter(
                    color: primaryTextColor,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        _controller.email,
                        style: GoogleFonts.inter(
                          color: const Color(0xFF8E8E93),
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Icon(
                      Icons.check_circle_rounded,
                      size: 14,
                      color: Color(0xFF34C759),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: isDark
                        ? const Color(0xFF34C759).withValues(alpha: 0.15)
                        : const Color(0xFFE8F5E9),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Image.asset(
                        'assets/icons/google.png',
                        width: 12,
                        height: 12,
                        fit: BoxFit.contain,
                        errorBuilder: (context, error, stackTrace) =>
                            const SizedBox(width: 12, height: 12),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          'Google Account Connected',
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.inter(
                            color: isDark
                                ? const Color(0xFF34C759)
                                : const Color(0xFF2E7D32),
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primaryTextColor = isDark ? Colors.white : const Color(0xFF333333);
    final secondaryTextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF666666);
    final backgroundColor =
        isDark ? const Color(0xFF1E1E1E) : const Color(0xFFF2F2F7);
    final sheetColor = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final cardBgColor =
        isDark ? const Color(0xFF242426) : const Color(0xFFF9F9FB);
    final cardBorderColor =
        isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);
    final offlineIconBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFE5E5EA);
    final googleBtnBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFF1E1E1E);
    final chevronColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF333333);
    final destructiveColor =
        isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);

    final isLoggedIn = _controller.isLoggedIn;
    final isOffline = _controller.isOffline;
    final isAuthenticated = _controller.isAuthenticated;
    final isSigningIn = _controller.state == AccountUiState.signingIn;
    final isSwitching = _controller.state == AccountUiState.switching;
    final isSigningOut = _controller.state == AccountUiState.signingOut;
    final isDeleting = _controller.state == AccountUiState.deleting;
    final isTransitioning = isSwitching || isSigningOut || isDeleting;

    return PopScope(
      canPop: !isTransitioning,
      child: Stack(
        children: [
          Scaffold(
            backgroundColor: backgroundColor,
            body: SafeArea(
              bottom: false,
              child: Column(
                children: [
                  // Top Navigation Bar
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24.0, 12.0, 24.0, 0.0),
                    child: AppHeaderBar(
                      leftHeroTag: 'hero_account_settings_back',
                      rightHeroTag: 'hero_account_settings_empty',
                      leftWidth: 44.0,
                      rightWidth: 44.0,
                      rightChild: null,
                      useSelfContainedLeftControl: true,
                      onLeftTap: isTransitioning
                          ? () {}
                          : () {
                              Navigator.pop(context);
                            },
                      leftChild: QuickNotesLiquidGlassBackButton(
                        onPressed: () {
                          if (!isTransitioning) {
                            Navigator.pop(context);
                          }
                        },
                      ),
                      titleWidget: Text(
                        'Account',
                        textAlign: TextAlign.center,
                        style: GoogleFonts.inter(
                          color: primaryTextColor,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.43,
                        ),
                      ),
                    ),
                  ),

                  const SizedBox(height: 20.0),

                  // Content Area (White Rounded Sheet)
                  Expanded(
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: sheetColor,
                        borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(32)),
                        border: isDark
                            ? Border.all(
                                color: const Color(0xFF2C2C2E),
                                width: 1.0,
                              )
                            : null,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 402.0),
                          child: SingleChildScrollView(
                            physics: const BouncingScrollPhysics(),
                            padding: EdgeInsets.only(
                              left: 24.0,
                              right: 24.0,
                              top: 24.0,
                              bottom: 24.0 + MediaQuery.paddingOf(context).bottom,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // ── ACCOUNT BANNER / CARD ─────────────────
                                if (!isLoggedIn)
                                  _buildSignedOutCard(
                                    cardBgColor: cardBgColor,
                                    cardBorderColor: cardBorderColor,
                                    offlineIconBg: offlineIconBg,
                                    primaryTextColor: primaryTextColor,
                                    secondaryTextColor: secondaryTextColor,
                                    googleBtnBg: googleBtnBg,
                                    isTransitioning: isTransitioning,
                                  )
                                else if (isOffline)
                                  _buildOfflineCard(
                                    cardBgColor: cardBgColor,
                                    cardBorderColor: cardBorderColor,
                                    offlineIconBg: offlineIconBg,
                                    primaryTextColor: primaryTextColor,
                                    secondaryTextColor: secondaryTextColor,
                                    googleBtnBg: googleBtnBg,
                                    isSigningIn: isSigningIn,
                                    isTransitioning: isTransitioning,
                                  )
                                else
                                  _buildAuthenticatedCard(
                                    isDark: isDark,
                                    cardBgColor: cardBgColor,
                                    cardBorderColor: cardBorderColor,
                                    offlineIconBg: offlineIconBg,
                                    primaryTextColor: primaryTextColor,
                                  ),

                                if (isAuthenticated) ...[
                                  const SizedBox(height: 24.0),
                                  _buildSectionHeader('SESSION'),
                                  GroupedListContainer(
                                    width: double.infinity,
                                    backgroundColor: isDark
                                        ? const Color(0xFF242426)
                                        : Colors.white,
                                    border: Border.all(
                                      color: cardBorderColor,
                                      width: 1.0,
                                    ),
                                    dividerColor: cardBorderColor,
                                    children: [
                                      GroupedTile.navigation(
                                        leading: Icon(
                                          Icons.swap_horiz_rounded,
                                          size: 20,
                                          color: primaryTextColor,
                                        ),
                                        title: 'Switch Account',
                                        textColor: primaryTextColor,
                                        chevronColor: chevronColor,
                                        onTap: isTransitioning
                                            ? null
                                            : () {
                                                HapticFeedback.lightImpact();
                                                _showSwitchAccountSheet();
                                              },
                                      ),
                                      GroupedTile.navigation(
                                        leading: Icon(
                                          Icons.logout_rounded,
                                          size: 19,
                                          color: destructiveColor,
                                        ),
                                        title: 'Sign Out',
                                        textColor: destructiveColor,
                                        chevronColor: destructiveColor,
                                        onTap: isTransitioning
                                            ? null
                                            : () {
                                                HapticFeedback.lightImpact();
                                                _showSignOutSheet();
                                              },
                                      ),
                                    ],
                                  ),
                                ],

                                if (isLoggedIn) ...[
                                  const SizedBox(height: 24.0),
                                  _buildSectionHeader('ACCOUNT & DATA'),
                                  GroupedListContainer(
                                    width: double.infinity,
                                    backgroundColor: isDark
                                        ? const Color(0xFF242426)
                                        : Colors.white,
                                    border: Border.all(
                                      color: cardBorderColor,
                                      width: 1.0,
                                    ),
                                    dividerColor: cardBorderColor,
                                    children: [
                                      GroupedTile.navigation(
                                        iconPath:
                                            'assets/icons/bottom_navigation/settings.svg',
                                        title: 'Profile',
                                        textColor: primaryTextColor,
                                        chevronColor: chevronColor,
                                        onTap: isTransitioning
                                            ? null
                                            : () {
                                                HapticFeedback.lightImpact();
                                                Navigator.push(
                                                  context,
                                                  buildPageRoute(
                                                      const AccountProfileScreen()),
                                                );
                                              },
                                      ),
                                      GroupedTile.navigation(
                                        iconPath: 'assets/icons/trash.svg',
                                        title: 'Delete your data and account',
                                        textColor: primaryTextColor,
                                        chevronColor: chevronColor,
                                        onTap: isTransitioning
                                            ? null
                                            : () {
                                                HapticFeedback.lightImpact();
                                                Navigator.push(
                                                  context,
                                                  buildPageRoute(
                                                      DeleteAccountScreen(
                                                          controller:
                                                              _controller)),
                                                );
                                              },
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // ── FULL-SCREEN TRANSITION LOCK OVERLAY ──────────────────────────
          if (isTransitioning)
            Positioned.fill(
              child: AbsorbPointer(
                absorbing: true,
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 3.0, sigmaY: 3.0),
                  child: Container(
                    color: (isDark ? Colors.black : Colors.white)
                        .withValues(alpha: 0.65),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 28, vertical: 24),
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF2C2C2C) : Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x1A000000),
                            blurRadius: 20,
                            offset: Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 28,
                            height: 28,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                isDark ? Colors.white : const Color(0xFF333333),
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            isSigningOut
                                ? 'Signing out...'
                                : isDeleting
                                    ? 'Deleting account...'
                                    : 'Switching account...',
                            textAlign: TextAlign.center,
                            style: GoogleFonts.inter(
                              color: primaryTextColor,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
