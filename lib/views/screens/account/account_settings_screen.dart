import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../../controllers/account_controller.dart';
import '../../../core/animations/page_transitions.dart';
import '../../widgets/grouped_list_container.dart';
import '../login_screen.dart';
import 'account_profile_screen.dart';
import 'delete_account_screen.dart';
import '../../widgets/app_header_bar.dart';
import '../../widgets/quick_notes_liquid_glass_back_button.dart';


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

  Future<void> _handleGoogleSignIn() async {
    HapticFeedback.lightImpact();
    final result = await _controller.signInWithGoogle();
    if (!mounted) return;

    switch (result.action) {
      case AccountLinkAction.navigateToRecovery:
        Navigator.of(context).pushReplacement(
          buildPageRoute(
            FirstRunRecoveryFlow(
              recoveryResult: result.recoveryResult!,
              navigateToProfileOnComplete: false,
            ),
          ),
        );
        break;

      case AccountLinkAction.conflict:
        _showConflictDialog(result);
        break;

      case AccountLinkAction.error:
        if (result.errorMessage != null) {
          ScaffoldMessenger.of(context).clearSnackBars();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                result.errorMessage!,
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
        break;

      case AccountLinkAction.cancelled:
      case AccountLinkAction.success:
        break;
    }
  }

  void _showConflictDialog(AccountLinkResult result) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF2C2C2C) : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          "Existing Account Found",
          style: GoogleFonts.inter(
            fontWeight: FontWeight.w700,
            color: isDark ? const Color(0xFFFFFFFF) : const Color(0xFF333333),
            fontSize: 18,
          ),
        ),
        content: Text(
          "This Google account is already linked to another Quick Notes account.\n\nYou can switch to that account, or stay with your current offline account.",
          style: GoogleFonts.inter(
            color: isDark
                ? const Color(0xFF8E8E93)
                : const Color(0xFF333333).withValues(alpha: 0.8),
            fontSize: 14,
            height: 1.4,
          ),
        ),
        actionsPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        actions: [
          TextButton(
            onPressed: () {
              HapticFeedback.lightImpact();
              _controller.cancelConflict();
              Navigator.pop(ctx);
            },
            child: Text(
              "Cancel",
              style: GoogleFonts.inter(
                fontWeight: FontWeight.w600,
                color: const Color(0xFF8E8E93),
              ),
            ),
          ),
          ElevatedButton(
            onPressed: () async {
              HapticFeedback.mediumImpact();
              Navigator.pop(ctx);
              final switched =
                  await _controller.switchAccountToConflictingUser();
              if (mounted && switched) {
                setState(() {});
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: isDark ? const Color(0xFF3A3A3C) : const Color(0xFF1E1E1E),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            ),
            child: Text(
              "Switch Account",
              style: GoogleFonts.inter(
                fontWeight: FontWeight.w600,
              ),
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

    final isOffline = _controller.isOffline;
    final isSigningIn = _controller.state == AccountUiState.signingIn;

    return Scaffold(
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
                onLeftTap: () {
                  Navigator.pop(context);
                },
                leftChild: QuickNotesLiquidGlassBackButton(
                  onPressed: () {
                    Navigator.pop(context);
                  },
                ),
                titleWidget: Text(
                  "Account",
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
                  borderRadius:
                      const BorderRadius.vertical(top: Radius.circular(32)),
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
                  padding: EdgeInsets.only(left: 24.0, right: 24.0, top: 24.0, bottom: 24.0 + MediaQuery.paddingOf(context).bottom),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── ACCOUNT BANNER / CARD ─────────────────────────────
                      if (isOffline) ...[
                        // State A: Offline Account
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(20.0),
                          decoration: BoxDecoration(
                            color: cardBgColor,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                                color: cardBorderColor, width: 1),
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
                                    child: Text(
                                      "Offline Account",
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
                                "Your notes are stored on this device.\nSign in with Google to connect this account and enable cloud backup.",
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
                                  onPressed:
                                      isSigningIn ? null : _handleGoogleSignIn,
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: googleBtnBg,
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 14, horizontal: 12),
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
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                    Colors.white),
                                          ),
                                        )
                                      : Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Image.asset(
                                              'assets/icons/google.png',
                                              width: 18,
                                              height: 18,
                                              fit: BoxFit.contain,
                                              errorBuilder: (context, error,
                                                      stackTrace) =>
                                                  const SizedBox(
                                                width: 18,
                                                height: 18,
                                              ),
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
                        ),
                      ] else ...[
                        // State B: Authenticated User
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(20.0),
                          decoration: BoxDecoration(
                            color: cardBgColor,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                                color: cardBorderColor, width: 1),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 52,
                                height: 52,
                                decoration: BoxDecoration(
                                  color: offlineIconBg,
                                  shape: BoxShape.circle,
                                  image: _controller.photoUrl != null &&
                                          _controller.photoUrl!.isNotEmpty
                                      ? DecorationImage(
                                          image: NetworkImage(
                                              _controller.photoUrl!),
                                          fit: BoxFit.cover,
                                        )
                                      : null,
                                ),
                                child: _controller.photoUrl == null ||
                                        _controller.photoUrl!.isEmpty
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
                                      _controller.displayName,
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
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 4),
                                      decoration: BoxDecoration(
                                        color: isDark
                                            ? const Color(0xFF34C759)
                                                .withValues(alpha: 0.15)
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
                                            errorBuilder: (context, error,
                                                    stackTrace) =>
                                                const SizedBox(
                                              width: 12,
                                              height: 12,
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          Flexible(
                                            child: Text(
                                              "Google Account Connected",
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
                        ),
                      ],

                      const SizedBox(height: 24.0),

                      // ── GROUPED TILES ─────────────────────────────────────
                      GroupedListContainer(
                        backgroundColor:
                            isDark ? const Color(0xFF242426) : Colors.white,
                        border: Border.all(
                          color: isDark
                              ? const Color(0xFF2C2C2E)
                              : const Color(0xFFE5E5EA),
                          width: 1.0,
                        ),
                        dividerColor: isDark
                            ? const Color(0xFF2C2C2E)
                            : const Color(0xFFE5E5EA),
                        children: [
                          GroupedTile.navigation(
                            iconPath:
                                'assets/icons/bottom_navigation/settings.svg',
                            title: 'Profile',
                            textColor: primaryTextColor,
                            chevronColor: chevronColor,
                            onTap: () {
                              HapticFeedback.lightImpact();
                              Navigator.push(
                                context,
                                buildPageRoute(const AccountProfileScreen()),
                              );
                            },
                          ),
                          GroupedTile.navigation(
                            iconPath: 'assets/icons/trash.svg',
                            title: 'Delete your data and account',
                            textColor: primaryTextColor,
                            chevronColor: chevronColor,
                            onTap: () {
                              HapticFeedback.lightImpact();
                              Navigator.push(
                                context,
                                buildPageRoute(const DeleteAccountScreen()),
                              );
                            },
                          ),
                        ],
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
      ),
    );
  }
}


