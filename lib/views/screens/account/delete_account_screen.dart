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
import '../../widgets/quick_notes_liquid_glass_back_button.dart';
import '../../widgets/tactile_button.dart';
import '../login_screen.dart';

class DeleteAccountScreen extends StatefulWidget {
  final AccountController? controller;

  const DeleteAccountScreen({super.key, this.controller});

  @override
  State<DeleteAccountScreen> createState() => _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends State<DeleteAccountScreen> {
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
    _controller.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    if (_isLocalController) {
      _controller.dispose();
    }
    super.dispose();
  }

  void _onControllerChanged() {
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

  void _showSnackBar(String message, {ScaffoldMessengerState? messenger}) {
    final targetMessenger = messenger ?? ScaffoldMessenger.maybeOf(context);
    if (targetMessenger == null) return;
    targetMessenger.clearSnackBars();
    targetMessenger.showSnackBar(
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

  void _replaceRootWithLogin({
    required String message,
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      buildPageRoute(const LoginScreen()),
      (route) => false,
    );
    if (messenger != null && message.isNotEmpty) {
      _showSnackBar(message, messenger: messenger);
    }
  }

  Future<void> _executeAccountDeletion() async {
    final result = await _controller.deleteCurrentAccount(
      notesProvider: _readNotesProvider(),
      tasksProvider: _readTasksProvider(),
    );
    if (!mounted) return;

    if (result.action == AccountDeleteAction.deleted ||
        result.requiresLoginRoot) {
      _replaceRootWithLogin(
        message: result.isSuccess
            ? 'Your Quick Notes account has been deleted.'
            : (result.errorMessage ??
                'Failed to delete account. You have been signed out.'),
      );
      return;
    }

    if (result.errorMessage != null) {
      _showSnackBar(result.errorMessage!);
    }
  }

  void _showDeleteConfirmationSheet() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sheetColor = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final primaryTextColor = isDark ? Colors.white : const Color(0xFF333333);
    final secondaryTextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF666666);
    final cancelBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFF2F2F7);
    final confirmBg =
        isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);

    showBlurredBottomSheet<void>(
      context: context,
      barrierDismissible: true,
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
                    color: confirmBg.withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.delete_forever_rounded,
                    color: confirmBg,
                    size: 24,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Delete account?',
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
                  'This will permanently remove your Quick Notes account and all notes, folders, tasks, and settings stored locally on this device.\n\nYour Google Drive backups are not deleted.',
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
                          await _executeAccountDeletion();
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
                              'Delete Account',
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

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primaryTextColor =
        isDark ? const Color(0xFFFFFFFF) : const Color(0xFF333333);
    final secondaryTextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF666666);
    final backgroundColor =
        isDark ? const Color(0xFF1E1E1E) : const Color(0xFFF2F2F7);
    final sheetColor = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final cardBgColor =
        isDark ? const Color(0xFF242426) : const Color(0xFFF9F9FB);
    final cardBorderColor =
        isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);
    final destructiveColor =
        isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);

    final isDeleting = _controller.state == AccountUiState.deleting;
    final accountName = _controller.displayName;
    final accountSubtitle =
        _controller.isOffline ? 'Offline Account' : _controller.email;

    return PopScope(
      canPop: !isDeleting,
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
                      leftHeroTag: 'hero_delete_account_back',
                      rightHeroTag: 'hero_delete_account_empty',
                      leftWidth: 44.0,
                      rightWidth: 44.0,
                      rightChild: null,
                      useSelfContainedLeftControl: true,
                      onLeftTap: isDeleting
                          ? null
                          : () {
                              Navigator.pop(context);
                            },
                      leftChild: QuickNotesLiquidGlassBackButton(
                        onPressed: () {
                          if (!isDeleting) {
                            Navigator.pop(context);
                          }
                        },
                      ),
                      titleWidget: Text(
                        'Delete your account',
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
                              left: 32.0,
                              right: 32.0,
                              top: 36.0,
                              bottom: 36.0 + MediaQuery.paddingOf(context).bottom,
                            ),
                            child: Column(
                              children: [
                                Container(
                                  width: 56,
                                  height: 56,
                                  decoration: BoxDecoration(
                                    color:
                                        destructiveColor.withValues(alpha: 0.12),
                                    shape: BoxShape.circle,
                                  ),
                                  child: Icon(
                                    Icons.delete_forever_rounded,
                                    color: destructiveColor,
                                    size: 28,
                                  ),
                                ),

                                const SizedBox(height: 20.0),

                                Text(
                                  'This permanently removes your Quick Notes account and the data stored locally on this device.\n\nYour Google Drive backups are not deleted.\n\nThis action cannot be undone.',
                                  textAlign: TextAlign.center,
                                  style: GoogleFonts.inter(
                                    color: secondaryTextColor,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w400,
                                    height: 1.45,
                                  ),
                                ),

                                const SizedBox(height: 24.0),

                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 20.0,
                                    vertical: 16.0,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cardBgColor,
                                    borderRadius: BorderRadius.circular(18),
                                    border: Border.all(
                                      color: cardBorderColor,
                                      width: 1.0,
                                    ),
                                  ),
                                  child: Column(
                                    children: [
                                      Text(
                                        accountName,
                                        textAlign: TextAlign.center,
                                        style: GoogleFonts.inter(
                                          color: primaryTextColor,
                                          fontSize: 16,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      if (accountSubtitle.trim().isNotEmpty) ...[
                                        const SizedBox(height: 4.0),
                                        Text(
                                          accountSubtitle,
                                          textAlign: TextAlign.center,
                                          style: GoogleFonts.inter(
                                            color: secondaryTextColor,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w400,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),

                                const SizedBox(height: 36.0),

                                // Primary Destructive Button
                                TactileButton(
                                  useAppleSpring: true,
                                  onTap: () {
                                    if (isDeleting) return;
                                    HapticFeedback.mediumImpact();
                                    _showDeleteConfirmationSheet();
                                  },
                                  child: Container(
                                    width: double.infinity,
                                    height: 50,
                                    decoration: BoxDecoration(
                                      color: destructiveColor,
                                      borderRadius: BorderRadius.circular(100),
                                      boxShadow: [
                                        BoxShadow(
                                          color: destructiveColor.withValues(
                                              alpha: 0.25),
                                          blurRadius: 12,
                                          offset: const Offset(0, 4),
                                        ),
                                      ],
                                    ),
                                    child: Center(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 16.0),
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          alignment: Alignment.center,
                                          child: Text(
                                            'Delete Account',
                                            maxLines: 1,
                                            softWrap: false,
                                            overflow: TextOverflow.clip,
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
          ),
          if (isDeleting)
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
                            'Deleting account...',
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
