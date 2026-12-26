import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../services/backup/remote_backup_metadata.dart';
import 'tactile_button.dart';

/// RestoreConfirmationDialog — Modal dialog presenting pre-restore impact details.
///
/// Principles:
/// 1. CLEAR DESTRUCTIVE WARNING: Prominently warns user that current data will be replaced.
/// 2. METRIC COMPARISON: Compares current entity counts against backup entity counts.
/// 3. SAFETY GUARANTEE: Explains that a pre-restore safety snapshot will be created.
/// 4. QUICK NOTES UI LANGUAGE: Uses Inter typography, 28px rounded corners, and tactile buttons.
class RestoreConfirmationDialog extends StatefulWidget {
  final RemoteBackupMetadata remoteBackup;
  final Map<String, int> currentCounts;

  const RestoreConfirmationDialog({
    super.key,
    required this.remoteBackup,
    required this.currentCounts,
  });

  static Future<bool?> show(
    BuildContext context, {
    required RemoteBackupMetadata remoteBackup,
    required Map<String, int> currentCounts,
  }) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (context) => RestoreConfirmationDialog(
        remoteBackup: remoteBackup,
        currentCounts: currentCounts,
      ),
    );
  }

  @override
  State<RestoreConfirmationDialog> createState() =>
      _RestoreConfirmationDialogState();
}

class _RestoreConfirmationDialogState extends State<RestoreConfirmationDialog> {
  bool _offlineOverrideConfirmed = false;

  @override
  Widget build(BuildContext context) {
    final remoteBackup = widget.remoteBackup;
    final currentCounts = widget.currentCounts;
    final requiresOfflineOverride = remoteBackup.requiresOfflineOverride;
    final canConfirmRestore =
        !requiresOfflineOverride || _offlineOverrideConfirmed;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dialogBg = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final secondaryTextColor = isDark ? const Color(0xFF8E8E93) : const Color(0xFF4B5563);
    final warningNoticeColor = isDark ? const Color(0xFF8E8E93) : const Color(0xFF374151);
    final tableCardBg = isDark ? const Color(0xFF242426) : const Color(0xFFF9FAFB);
    final tableCardBorder = isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E7EB);
    final tableDividerColor = isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);
    final backupMetricColor = isDark ? const Color(0xFF34C759) : const Color(0xFF059669);
    final cancelBtnBg = isDark ? const Color(0xFF3A3A3C) : const Color(0xFFF3F4F6);
    final cancelBtnBorder = isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E7EB);
    final cancelBtnTextColor = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF4B5563);
    final warningBadgeBg = isDark ? const Color(0x26FF9500) : const Color(0xFFFEF3C7);
    final warningBadgeIconColor = isDark ? const Color(0xFFFF9500) : const Color(0xFFD97706);
    final warningTitleColor = isDark ? const Color(0xFFFF9500) : const Color(0xFF92400E);
    final safetyCardBg = isDark ? const Color(0x2634C759) : const Color(0xFFECFDF5);
    final safetyCardBorder = isDark ? const Color(0xFF2C2C2E) : const Color(0xFFA7F3D0);
    final safetyIconColor = isDark ? const Color(0xFF34C759) : const Color(0xFF059669);
    final safetyTextColor = isDark ? const Color(0xFF34C759) : const Color(0xFF065F46);

    final currentNotes = currentCounts['notes'] ?? 0;
    final currentFolders = currentCounts['folders'] ?? 0;
    final currentTasks = currentCounts['tasks'] ?? 0;
    final currentAttachments = currentCounts['attachments'] ?? 0;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding:
          const EdgeInsets.symmetric(horizontal: 20.0, vertical: 24.0),
      elevation: 0,
      child: Container(
        width: 340,
        padding: const EdgeInsets.all(20.0),
        decoration: ShapeDecoration(
          color: dialogBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
            side: isDark ? const BorderSide(color: Color(0xFF2C2C2E), width: 1.0) : BorderSide.none,
          ),
          shadows: const [
            BoxShadow(
              color: Color(0x3F000000),
              blurRadius: 20,
              offset: Offset(0, 8),
            ),
          ],
        ),
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header Title & Warning Badge
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8.0),
                    decoration: BoxDecoration(
                      color: warningBadgeBg,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Icon(
                      Icons.warning_amber_rounded,
                      color: warningBadgeIconColor,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'RESTORE BACKUP',
                          style: GoogleFonts.inter(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: warningTitleColor,
                            letterSpacing: 0.5,
                          ),
                        ),
                        Text(
                          remoteBackup.fileName,
                          style: GoogleFonts.inter(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: secondaryTextColor,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              // Warning Notice
              Text(
                'Restoring this backup will replace the current notes, folders, and tasks on this device.',
                style: GoogleFonts.inter(
                  fontSize: 13,
                  height: 1.35,
                  color: warningNoticeColor,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 16),

              // Comparison Table Container
              Container(
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: tableCardBg,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: tableCardBorder),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Metric',
                            style: GoogleFonts.inter(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: isDark ? const Color(0xFF8E8E93) : const Color(0xFF9CA3AF),
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 70,
                          child: Text(
                            'Current',
                            textAlign: TextAlign.center,
                            style: GoogleFonts.inter(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: isDark ? const Color(0xFF8E8E93) : const Color(0xFF6B7280),
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 70,
                          child: Text(
                            'Backup',
                            textAlign: TextAlign.center,
                            style: GoogleFonts.inter(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: backupMetricColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Divider(height: 12, thickness: 1, color: tableDividerColor),
                    _buildMetricRow(
                        'Notes', currentNotes, remoteBackup.noteCount, isDark),
                    const SizedBox(height: 6),
                    _buildMetricRow(
                        'Folders', currentFolders, remoteBackup.folderCount, isDark),
                    const SizedBox(height: 6),
                    _buildMetricRow(
                        'Tasks', currentTasks, remoteBackup.taskCount, isDark),
                    const SizedBox(height: 6),
                    _buildMetricRow('Attachments', currentAttachments,
                        remoteBackup.attachmentCount, isDark),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // Safety Snapshot Notice
              Container(
                padding: const EdgeInsets.all(10.0),
                decoration: BoxDecoration(
                  color: safetyCardBg,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: safetyCardBorder),
                ),
                child: Row(
                  children: [
                    Icon(Icons.shield_outlined,
                        color: safetyIconColor, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'A safety snapshot of your current data will be created automatically before restore.',
                        style: GoogleFonts.inter(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          color: safetyTextColor,
                          height: 1.25,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (requiresOfflineOverride) ...[
                const SizedBox(height: 12),
                InkWell(
                  onTap: () {
                    setState(() {
                      _offlineOverrideConfirmed = !_offlineOverrideConfirmed;
                    });
                  },
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    padding: const EdgeInsets.all(10.0),
                    decoration: BoxDecoration(
                      color: warningBadgeBg,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                          color: warningBadgeIconColor.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 22,
                          height: 22,
                          child: Checkbox(
                            value: _offlineOverrideConfirmed,
                            onChanged: (val) {
                              setState(() {
                                _offlineOverrideConfirmed = val ?? false;
                              });
                            },
                            activeColor: warningBadgeIconColor,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'This backup was created with an offline account. Confirm restoring it into your current signed-in account (your account identity will not change).',
                            style: GoogleFonts.inter(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: warningTitleColor,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 20),

              // Action Buttons (Cancel / Restore Backup)
              Row(
                children: [
                  Expanded(
                    child: TactileButton(
                      onTap: () {
                        HapticFeedback.lightImpact();
                        Navigator.of(context).pop(false);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        decoration: BoxDecoration(
                          color: cancelBtnBg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: cancelBtnBorder),
                        ),
                        child: Center(
                          child: Text(
                            'Cancel',
                            style: GoogleFonts.inter(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: cancelBtnTextColor,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: IgnorePointer(
                      ignoring: !canConfirmRestore,
                      child: TactileButton(
                        onTap: canConfirmRestore
                            ? () {
                                HapticFeedback.mediumImpact();
                                Navigator.of(context).pop(true);
                              }
                            : () {},
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          decoration: BoxDecoration(
                            color: (isDark
                                    ? const Color(0xFFFF9500)
                                    : const Color(0xFFD97706))
                                .withValues(
                                    alpha: canConfirmRestore ? 1.0 : 0.4),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Center(
                            child: Text(
                              'Restore Backup',
                              style: GoogleFonts.inter(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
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
    );
  }

  Widget _buildMetricRow(String label, int current, int backup, bool isDark) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: GoogleFonts.inter(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: isDark ? const Color(0xFFFFFFFF) : const Color(0xFF374151),
            ),
          ),
        ),
        SizedBox(
          width: 70,
          child: Text(
            '$current',
            textAlign: TextAlign.center,
            style: GoogleFonts.inter(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: isDark ? const Color(0xFF8E8E93) : const Color(0xFF6B7280),
            ),
          ),
        ),
        SizedBox(
          width: 70,
          child: Text(
            '$backup',
            textAlign: TextAlign.center,
            style: GoogleFonts.inter(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: isDark ? const Color(0xFF34C759) : const Color(0xFF059669),
            ),
          ),
        ),
      ],
    );
  }
}
