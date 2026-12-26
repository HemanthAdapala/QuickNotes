import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import '../widgets/app_header_bar.dart';
import '../widgets/quick_notes_liquid_glass_back_button.dart';

import '../../controllers/backup_restore_controller.dart';
import '../../models/auto_backup_config.dart';
import '../../models/auto_backup_frequency.dart';
import '../../models/session_type.dart';
import '../../providers/notes_provider.dart';
import '../../providers/tasks_provider.dart';
import '../../services/backup/backup_engine.dart';
import '../../services/backup/backup_validation_result.dart';
import '../../services/backup/google_drive_backup_service.dart';
import '../../services/backup/restore_engine.dart';
import '../../services/session_manager.dart';
import '../widgets/blurred_bottom_sheet.dart';
import '../widgets/cloud_delete_confirmation_dialog.dart';
import '../widgets/grouped_list_container.dart';
import '../widgets/restore_confirmation_dialog.dart';
import '../widgets/tactile_button.dart';

/// BackupRestoreScreen — UI Foundation for Local & Cloud Backup & Restore management.
/// Designed according to QuickNotes Apple-inspired visual language (GroupedListContainer, TactileButton, AppHeaderBar).
class BackupRestoreScreen extends StatefulWidget {
  final BackupRestoreController? controller;

  const BackupRestoreScreen({
    super.key,
    this.controller,
  });

  @override
  State<BackupRestoreScreen> createState() => _BackupRestoreScreenState();
}

class _BackupRestoreScreenState extends State<BackupRestoreScreen> {
  late BackupRestoreController _controller;
  bool _isLocalController = false;

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      _controller = widget.controller!;
    } else {
      _isLocalController = true;
      NotesProvider? notesProvider;
      TasksProvider? tasksProvider;
      try {
        notesProvider = Provider.of<NotesProvider>(context, listen: false);
      } catch (_) {}
      try {
        tasksProvider = Provider.of<TasksProvider>(context, listen: false);
      } catch (_) {}
      _controller = BackupRestoreController(
        backupEngine: BackupEngine(),
        restoreEngine: RestoreEngine(),
        storageAdapter: GoogleDriveBackupService(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () async {
          await notesProvider?.loadFolders();
          await notesProvider?.loadNotes();
          await tasksProvider?.refresh();
        },
        onRollbackCompleted: () async {
          await notesProvider?.loadFolders();
          await notesProvider?.loadNotes();
          await tasksProvider?.refresh();
        },
      );
    }
    _controller.loadAutoBackupConfig();
    _controller.refreshDriveAuthorizationStatus();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final activeId = SessionManager().activeUserId;
    if (_controller.autoBackupConfig == null ||
        _controller.autoBackupConfig?.userId != activeId) {
      _controller.loadAutoBackupConfig();
    }
    _controller.refreshDriveAuthorizationStatus();
  }

  @override
  void dispose() {
    if (_isLocalController) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primaryTextColor =
        isDark ? const Color(0xFFFFFFFF) : const Color(0xFF333333);
    final secondaryTextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF666666);
    final scaffoldBg =
        isDark ? const Color(0xFF1E1E1E) : const Color(0xFFF2F2F7);
    final sheetBg = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final groupedCardBg = isDark ? const Color(0xFF242426) : Colors.white;
    final groupedBorder =
        isDark ? Border.all(color: const Color(0xFF2C2C2E), width: 1.0) : null;
    final groupedDivider =
        isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);
    final backupInfoCardBg =
        isDark ? const Color(0xFF242426) : const Color(0xFFF2F2F7);
    final greenInfoSurfaceBg =
        isDark ? const Color(0x2634C759) : const Color(0xFFE8F5E9);
    final greenInfoTextColor =
        isDark ? const Color(0xFF34C759) : const Color(0xFF1B5E20);
    final greenInfoSubtextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF2E7D32);
    final disabledControlBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFE5E5EA);
    final viewCloudBackupsBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFF2F2F7);
    final remoteBackupRowBg =
        isDark ? const Color(0xFF242426) : const Color(0xFFF2F2F7);
    final trashBg = isDark ? const Color(0x33FF453A) : const Color(0xFFFFE5E5);
    final trashIconColor =
        isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);
    final chevronColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF333333);

    final sessionManager = SessionManager();
    final isGoogleAuthenticated =
        sessionManager.activeSessionType == SessionType.google;

    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final isBusy = _controller.isBusy;
        final opState = _controller.operationState;
        final isCreatingLocal =
            opState == BackupOperationState.creatingLocalBackup;
        final lastLocalBackup = _controller.lastLocalBackupResult;

        return Scaffold(
          backgroundColor: scaffoldBg,
          body: SafeArea(
            bottom: false,
            child: Column(
              children: [
                // Top Navigation Bar (Matching Account Section)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24.0, 12.0, 24.0, 0.0),
                  child: AppHeaderBar(
                    leftHeroTag: 'hero_backup_restore_back',
                    rightHeroTag: 'hero_backup_restore_empty',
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
                      "Backup & Sync",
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
                const SizedBox(height: 8.0),

                // Content Area (White Rounded Sheet)
                Expanded(
                  child: Container(
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: sheetBg,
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
                          padding: EdgeInsets.only(
                              left: 24.0,
                              right: 24.0,
                              top: 24.0,
                              bottom:
                                  40.0 + MediaQuery.paddingOf(context).bottom),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // Restoration Progress Stage Banner
                              if (_controller.operationState ==
                                      BackupOperationState.restoring &&
                                  _controller.currentRestoreStage != null) ...[
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.all(14.0),
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? const Color(0x26FF9500)
                                        : const Color(0xFFFFFBEB),
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                        color: isDark
                                            ? const Color(0xFF2C2C2E)
                                            : const Color(0xFFFDE68A)),
                                  ),
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          valueColor: AlwaysStoppedAnimation<
                                                  Color>(
                                              isDark
                                                  ? const Color(0xFFFF9500)
                                                  : const Color(0xFFD97706)),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Text(
                                          _controller.currentRestoreStage!,
                                          style: GoogleFonts.inter(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: isDark
                                                ? const Color(0xFFFF9500)
                                                : const Color(0xFF92400E),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 16.0),
                              ],

                              // Error, Warning & Info Banners
                              if (_controller.errorMessage != null) ...[
                                _buildStatusBanner(
                                  message: _controller.errorMessage!,
                                  isError: true,
                                ),
                                const SizedBox(height: 16.0),
                              ],
                              if (_controller.warningMessage != null) ...[
                                _buildStatusBanner(
                                  message: _controller.warningMessage!,
                                  isError: false,
                                  isWarning: true,
                                ),
                                const SizedBox(height: 16.0),
                              ],
                              if (_controller.infoMessage != null) ...[
                                _buildStatusBanner(
                                  message: _controller.infoMessage!,
                                  isError: false,
                                ),
                                const SizedBox(height: 16.0),
                              ],

                              // SECTION: Google Drive Status
                              _buildSectionHeader('GOOGLE DRIVE'),
                              const SizedBox(height: 8.0),
                              GroupedListContainer(
                                backgroundColor: groupedCardBg,
                                border: groupedBorder,
                                dividerColor: groupedDivider,
                                children: [
                                  Builder(
                                    builder: (context) {
                                      final isDriveConnected =
                                          isGoogleAuthenticated &&
                                              _controller.isDriveAuthorized;
                                      final needsDrivePermission =
                                          isGoogleAuthenticated &&
                                              !_controller.isDriveAuthorized;

                                      final badgeBg = isDriveConnected
                                          ? (isDark
                                              ? const Color(0x2634C759)
                                              : const Color(0xFFE8F5E9))
                                          : needsDrivePermission
                                              ? (isDark
                                                  ? const Color(0x26FF9500)
                                                  : const Color(0xFFFFFBEB))
                                              : (isDark
                                                  ? const Color(0xFF3A3A3C)
                                                  : const Color(0xFFF2F2F7));
                                      final badgeText = isDriveConnected
                                          ? 'Connected'
                                          : needsDrivePermission
                                              ? 'Permission Required'
                                              : 'Not Connected';
                                      final badgeColor = isDriveConnected
                                          ? const Color(0xFF34C759)
                                          : needsDrivePermission
                                              ? (isDark
                                                  ? const Color(0xFFFF9500)
                                                  : const Color(0xFFD97706))
                                              : const Color(0xFF8E8E93);

                                      return GroupedTile.navigation(
                                        iconPath:
                                            'assets/icons/settings-sliders.svg',
                                        title: 'Google Drive',
                                        textColor: primaryTextColor,
                                        onTap: needsDrivePermission && !isBusy
                                            ? () async {
                                                HapticFeedback.lightImpact();
                                                await _controller
                                                    .connectGoogleDrive();
                                              }
                                            : null,
                                        trailing: Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 8, vertical: 4),
                                          decoration: BoxDecoration(
                                            color: badgeBg,
                                            borderRadius:
                                                BorderRadius.circular(20),
                                          ),
                                          child: Text(
                                            badgeText,
                                            style: GoogleFonts.inter(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: badgeColor,
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ),

                              const SizedBox(height: 20.0),

                              // SECTION: Automatic Backup
                              _buildSectionHeader('AUTOMATIC BACKUP'),
                              const SizedBox(height: 8.0),
                              GroupedListContainer(
                                backgroundColor: groupedCardBg,
                                border: groupedBorder,
                                dividerColor: groupedDivider,
                                children: [
                                  GroupedTile.toggle(
                                    iconPath: 'assets/icons/refresh.svg',
                                    title: 'Automatic Backup',
                                    textColor: primaryTextColor,
                                    trailingSwitch: _BackupToggleSwitch(
                                      value: _controller.isAutoBackupEnabled,
                                      isDark: isDark,
                                      onChanged: (val) async {
                                        HapticFeedback.lightImpact();
                                        await _controller.setAutoBackupEnabled(val);
                                      },
                                    ),
                                  ),
                                  if (_controller.isAutoBackupEnabled)
                                    GroupedTile.navigation(
                                      iconPath: 'assets/icons/calendar_icon.svg',
                                      title: 'Frequency',
                                      textColor: primaryTextColor,
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Flexible(
                                            child: Text(
                                              _controller.autoBackupFrequency.label,
                                              overflow: TextOverflow.ellipsis,
                                              style: GoogleFonts.inter(
                                                fontSize: 14,
                                                fontWeight: FontWeight.w500,
                                                color: const Color(0xFF007AFF),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          SvgPicture.asset(
                                            'assets/icons/angle-right.svg',
                                            width: 14,
                                            height: 14,
                                            colorFilter: ColorFilter.mode(
                                              chevronColor,
                                              BlendMode.srcIn,
                                            ),
                                          ),
                                        ],
                                      ),
                                      onTap: () {
                                        _showFrequencyPicker(context, isDark);
                                      },
                                    ),
                                ],
                              ),
                              if (_controller.isAutoBackupEnabled) ...[
                                const SizedBox(height: 8.0),
                                _buildAutoBackupInfoCard(
                                  isDark: isDark,
                                  isGoogle: isGoogleAuthenticated,
                                  primaryTextColor: primaryTextColor,
                                  secondaryTextColor: secondaryTextColor,
                                  cardBg: backupInfoCardBg,
                                ),
                              ] else ...[
                                const SizedBox(height: 6.0),
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4.0),
                                  child: Text(
                                    'Automatic backup is turned off. Your notes are only backed up when you manually create a backup.',
                                    style: GoogleFonts.inter(
                                      fontSize: 12,
                                      color: secondaryTextColor,
                                      height: 1.3,
                                    ),
                                  ),
                                ),
                              ],

                              const SizedBox(height: 20.0),

                              // SECTION: Local Backup
                              _buildSectionHeader('CREATE LOCAL BACKUP'),
                              const SizedBox(height: 8.0),
                              GroupedListContainer(
                                backgroundColor: groupedCardBg,
                                border: groupedBorder,
                                dividerColor: groupedDivider,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.all(16.0),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Generates a portable .qnb backup archive stored locally on your device.',
                                          style: GoogleFonts.inter(
                                            fontSize: 13,
                                            color: secondaryTextColor,
                                            height: 1.3,
                                          ),
                                        ),
                                        if (lastLocalBackup != null &&
                                            lastLocalBackup.success &&
                                            lastLocalBackup.filePath !=
                                                null) ...[
                                          const SizedBox(height: 12),
                                          Container(
                                            width: double.infinity,
                                            padding: const EdgeInsets.all(12.0),
                                            decoration: BoxDecoration(
                                              color: backupInfoCardBg,
                                              borderRadius:
                                                  BorderRadius.circular(20),
                                              border: isDark
                                                  ? Border.all(
                                                      color: const Color(
                                                          0xFF2C2C2E),
                                                      width: 1.0,
                                                    )
                                                  : null,
                                            ),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    const Icon(
                                                        Icons.check_circle,
                                                        color:
                                                            Color(0xFF34C759),
                                                        size: 16),
                                                    const SizedBox(width: 6),
                                                    Expanded(
                                                      child: Text(
                                                        p.basename(
                                                            lastLocalBackup
                                                                .filePath!),
                                                        style:
                                                            GoogleFonts.inter(
                                                          fontSize: 12,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color:
                                                              primaryTextColor,
                                                        ),
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                const SizedBox(height: 4),
                                                Text(
                                                  '${lastLocalBackup.noteCount} Notes · ${lastLocalBackup.folderCount} Folders · ${lastLocalBackup.taskCount} Tasks · ${lastLocalBackup.attachmentCount} Attachments',
                                                  style: GoogleFonts.inter(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w500,
                                                    color: secondaryTextColor,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  'Size: ${_formatBytes(lastLocalBackup.fileSize ?? 0)}',
                                                  style: GoogleFonts.inter(
                                                    fontSize: 11,
                                                    color:
                                                        const Color(0xFF8E8E93),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                        const SizedBox(height: 14),
                                        TactileButton(
                                          useAppleSpring: true,
                                          onTap: isBusy
                                              ? () {}
                                              : () async {
                                                  HapticFeedback.lightImpact();
                                                  await _controller
                                                      .createLocalBackup();
                                                },
                                          child: Container(
                                            width: double.infinity,
                                            height: 46,
                                            decoration: BoxDecoration(
                                              color: isBusy
                                                  ? disabledControlBg
                                                  : const Color(0xFF007AFF),
                                              borderRadius:
                                                  BorderRadius.circular(20),
                                            ),
                                            child: Center(
                                              child: isCreatingLocal
                                                  ? const SizedBox(
                                                      width: 18,
                                                      height: 18,
                                                      child:
                                                          CircularProgressIndicator(
                                                        strokeWidth: 2,
                                                        valueColor:
                                                            AlwaysStoppedAnimation<
                                                                    Color>(
                                                                Colors.white),
                                                      ),
                                                    )
                                                  : Text(
                                                      'Create Local Backup',
                                                      style: GoogleFonts.inter(
                                                        fontSize: 14,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color: isBusy
                                                            ? const Color(
                                                                0xFF8E8E93)
                                                            : Colors.white,
                                                      ),
                                                    ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),

                              const SizedBox(height: 20.0),

                              // SECTION: Cloud Backup
                              _buildSectionHeader('CLOUD BACKUP'),
                              const SizedBox(height: 8.0),
                              GroupedListContainer(
                                backgroundColor: groupedCardBg,
                                border: groupedBorder,
                                dividerColor: groupedDivider,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.all(16.0),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Back up notes, folders, and image assets directly to Google Drive.',
                                          style: GoogleFonts.inter(
                                            fontSize: 13,
                                            color: secondaryTextColor,
                                            height: 1.3,
                                          ),
                                        ),
                                        if (_controller
                                                .lastUploadedCloudBackup !=
                                            null) ...[
                                          const SizedBox(height: 12),
                                          Container(
                                            width: double.infinity,
                                            padding: const EdgeInsets.all(12.0),
                                            decoration: BoxDecoration(
                                              color: greenInfoSurfaceBg,
                                              borderRadius:
                                                  BorderRadius.circular(20),
                                            ),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    const Icon(Icons.cloud_done,
                                                        color:
                                                            Color(0xFF34C759),
                                                        size: 16),
                                                    const SizedBox(width: 6),
                                                    Expanded(
                                                      child: Text(
                                                        _controller
                                                            .lastUploadedCloudBackup!
                                                            .fileName,
                                                        style:
                                                            GoogleFonts.inter(
                                                          fontSize: 12,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color:
                                                              greenInfoTextColor,
                                                        ),
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                const SizedBox(height: 4),
                                                Text(
                                                  'Size: ${_formatBytes(_controller.lastUploadedCloudBackup!.fileSizeBytes)} · Uploaded to Google Drive',
                                                  style: GoogleFonts.inter(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w500,
                                                    color:
                                                        greenInfoSubtextColor,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                        const SizedBox(height: 14),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: TactileButton(
                                                useAppleSpring: true,
                                                onTap: (isBusy ||
                                                        !isGoogleAuthenticated)
                                                    ? () {}
                                                    : () async {
                                                        HapticFeedback
                                                            .lightImpact();
                                                        await _controller
                                                            .uploadCloudBackup();
                                                      },
                                                child: Container(
                                                  height: 44,
                                                  decoration: BoxDecoration(
                                                    color: (isBusy ||
                                                            !isGoogleAuthenticated)
                                                        ? disabledControlBg
                                                        : const Color(
                                                            0xFF34C759),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            20),
                                                  ),
                                                  child: Center(
                                                    child: opState ==
                                                            BackupOperationState
                                                                .uploadingCloudBackup
                                                        ? const SizedBox(
                                                            width: 18,
                                                            height: 18,
                                                            child:
                                                                CircularProgressIndicator(
                                                              strokeWidth: 2,
                                                              valueColor:
                                                                  AlwaysStoppedAnimation<
                                                                          Color>(
                                                                      Colors
                                                                          .white),
                                                            ),
                                                          )
                                                        : Padding(
                                                            padding:
                                                                const EdgeInsets
                                                                    .symmetric(
                                                                    horizontal:
                                                                        6.0),
                                                            child: FittedBox(
                                                              fit: BoxFit
                                                                  .scaleDown,
                                                              alignment:
                                                                  Alignment
                                                                      .center,
                                                              child: Text(
                                                                'Back Up to Drive',
                                                                maxLines: 1,
                                                                softWrap: false,
                                                                overflow:
                                                                    TextOverflow
                                                                        .clip,
                                                                style:
                                                                    GoogleFonts
                                                                        .inter(
                                                                  fontSize: 13,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w600,
                                                                  color: (isBusy ||
                                                                          !isGoogleAuthenticated)
                                                                      ? const Color(
                                                                          0xFF8E8E93)
                                                                      : Colors
                                                                          .white,
                                                                ),
                                                              ),
                                                            ),
                                                          ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: TactileButton(
                                                useAppleSpring: true,
                                                onTap: (isBusy ||
                                                        !isGoogleAuthenticated)
                                                    ? () {}
                                                    : () async {
                                                        HapticFeedback
                                                            .lightImpact();
                                                        await _controller
                                                            .fetchCloudBackups();
                                                      },
                                                child: Container(
                                                  height: 44,
                                                  decoration: BoxDecoration(
                                                    color: viewCloudBackupsBg,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            20),
                                                  ),
                                                  child: Center(
                                                    child: Padding(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 6.0),
                                                      child: FittedBox(
                                                        fit: BoxFit.scaleDown,
                                                        alignment:
                                                            Alignment.center,
                                                        child: Text(
                                                          'View Cloud Backups',
                                                          maxLines: 1,
                                                          softWrap: false,
                                                          overflow: TextOverflow
                                                              .clip,
                                                          style:
                                                              GoogleFonts.inter(
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                            color:
                                                                primaryTextColor,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),

                                        // Cloud Backup List
                                        if (_controller.operationState ==
                                            BackupOperationState
                                                .loadingCloudBackups) ...[
                                          const SizedBox(height: 16),
                                          Center(
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.all(12.0),
                                              child: Row(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.center,
                                                children: [
                                                  const SizedBox(
                                                    width: 16,
                                                    height: 16,
                                                    child:
                                                        CircularProgressIndicator(
                                                            strokeWidth: 2),
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Flexible(
                                                    child: Text(
                                                      'Fetching backups from Google Drive...',
                                                      style: GoogleFonts.inter(
                                                        fontSize: 12,
                                                        color:
                                                            secondaryTextColor,
                                                        fontWeight:
                                                            FontWeight.w500,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ] else if (_controller
                                            .remoteBackups.isNotEmpty) ...[
                                          const SizedBox(height: 16),
                                          Text(
                                            'AVAILABLE CLOUD BACKUPS (${_controller.remoteBackups.length})',
                                            style: GoogleFonts.inter(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                              letterSpacing: 0.8,
                                              color: const Color(0xFF8E8E93),
                                            ),
                                          ),
                                          const SizedBox(height: 8),
                                          ListView.separated(
                                            shrinkWrap: true,
                                            physics:
                                                const NeverScrollableScrollPhysics(),
                                            itemCount: _controller
                                                .remoteBackups.length,
                                            separatorBuilder:
                                                (context, index) =>
                                                    const SizedBox(height: 8),
                                            itemBuilder: (context, index) {
                                              final backup = _controller
                                                  .remoteBackups[index];
                                              return Container(
                                                padding:
                                                    const EdgeInsets.all(12.0),
                                                decoration: BoxDecoration(
                                                  color: remoteBackupRowBg,
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                  border: isDark
                                                      ? Border.all(
                                                          color: const Color(
                                                              0xFF2C2C2E),
                                                          width: 1.0,
                                                        )
                                                      : null,
                                                ),
                                                child: Row(
                                                  children: [
                                                    Expanded(
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .start,
                                                        children: [
                                                          Text(
                                                            backup.fileName,
                                                            style: GoogleFonts
                                                                .inter(
                                                              fontSize: 13,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w600,
                                                              color:
                                                                  primaryTextColor,
                                                            ),
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                          ),
                                                          const SizedBox(
                                                              height: 4),
                                                          Text(
                                                            '${backup.noteCount} Notes · ${backup.folderCount} Folders · ${backup.taskCount} Tasks · ${_formatBytes(backup.fileSizeBytes)}',
                                                            style: GoogleFonts
                                                                .inter(
                                                              fontSize: 11,
                                                              color:
                                                                  secondaryTextColor,
                                                            ),
                                                          ),
                                                          const SizedBox(
                                                              height: 2),
                                                          Text(
                                                            'Created: ${_formatDate(backup.createdAt)}',
                                                            style: GoogleFonts
                                                                .inter(
                                                              fontSize: 11,
                                                              color: const Color(
                                                                  0xFF8E8E93),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    GestureDetector(
                                                      onTap: isBusy
                                                          ? () {}
                                                          : () async {
                                                              HapticFeedback
                                                                  .lightImpact();
                                                              final confirmed =
                                                                  await CloudDeleteConfirmationDialog
                                                                      .show(
                                                                context,
                                                                remoteBackup:
                                                                    backup,
                                                              );
                                                              if (confirmed ==
                                                                      true &&
                                                                  mounted) {
                                                                await _controller
                                                                    .deleteCloudBackup(
                                                                        backup);
                                                              }
                                                            },
                                                      behavior: HitTestBehavior
                                                          .opaque,
                                                      child: Container(
                                                        padding:
                                                            const EdgeInsets
                                                                .all(8),
                                                        decoration:
                                                            BoxDecoration(
                                                          color: trashBg,
                                                          borderRadius:
                                                              BorderRadius
                                                                  .circular(8),
                                                        ),
                                                        child: Icon(
                                                          Icons
                                                              .delete_outline_rounded,
                                                          color: trashIconColor,
                                                          size: 18,
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              );
                                            },
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),

                              const SizedBox(height: 20.0),

                              // SECTION: Restore Data
                              _buildSectionHeader('RESTORE DATA',
                                  isWarning: true),
                              const SizedBox(height: 8.0),
                              GroupedListContainer(
                                backgroundColor: groupedCardBg,
                                border: groupedBorder,
                                dividerColor: groupedDivider,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.all(16.0),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            const Icon(
                                                Icons.warning_amber_rounded,
                                                color: Color(0xFFFF9500),
                                                size: 18),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: Text(
                                                'Restoring replaces active data',
                                                style: GoogleFonts.inter(
                                                  fontSize: 13,
                                                  fontWeight: FontWeight.w600,
                                                  color: isDark
                                                      ? const Color(0xFFFF9500)
                                                      : const Color(0xFFD97706),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          'Restoring a backup replaces your active notes, folders, and tasks. A pre-restore safety snapshot will be created automatically.',
                                          style: GoogleFonts.inter(
                                            fontSize: 13,
                                            color: secondaryTextColor,
                                            height: 1.3,
                                          ),
                                        ),
                                        const SizedBox(height: 14),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: TactileButton(
                                                useAppleSpring: true,
                                                onTap: isBusy
                                                    ? () {}
                                                    : () async {
                                                        HapticFeedback
                                                            .lightImpact();

                                                        File? candidateFile;
                                                        final lastLocalPath =
                                                            _controller
                                                                .lastLocalBackupResult
                                                                ?.filePath;
                                                        if (lastLocalPath !=
                                                                null &&
                                                            File(lastLocalPath)
                                                                .existsSync()) {
                                                          candidateFile = File(
                                                              lastLocalPath);
                                                        } else {
                                                          try {
                                                            final docsDir =
                                                                await getApplicationDocumentsDirectory();
                                                            final backupsDir =
                                                                Directory(p.join(
                                                                    docsDir
                                                                        .path,
                                                                    'backups'));
                                                            if (backupsDir
                                                                .existsSync()) {
                                                              final files = backupsDir
                                                                  .listSync()
                                                                  .whereType<
                                                                      File>()
                                                                  .where((f) => f
                                                                      .path
                                                                      .toLowerCase()
                                                                      .endsWith(
                                                                          '.qnb'))
                                                                  .toList();
                                                              if (files
                                                                  .isNotEmpty) {
                                                                files.sort((a, b) => b
                                                                    .lastModifiedSync()
                                                                    .compareTo(a
                                                                        .lastModifiedSync()));
                                                                candidateFile =
                                                                    files.first;
                                                              }
                                                            }
                                                          } catch (_) {}
                                                        }

                                                        if (candidateFile ==
                                                                null ||
                                                            !candidateFile
                                                                .existsSync()) {
                                                          return;
                                                        }

                                                        final metadata =
                                                            await _controller
                                                                .inspectLocalBackup(
                                                                    candidateFile);
                                                        if (metadata == null)
                                                          return;

                                                        final currentCounts =
                                                            await _controller
                                                                .fetchCurrentDataCounts();

                                                        if (!mounted) return;
                                                        final confirmed =
                                                            await RestoreConfirmationDialog
                                                                .show(
                                                          context,
                                                          remoteBackup:
                                                              metadata,
                                                          currentCounts:
                                                              currentCounts,
                                                        );

                                                        if (confirmed == true &&
                                                            mounted) {
                                                          await _controller
                                                              .restoreLocalBackup(
                                                            localFile:
                                                                candidateFile,
                                                            forceOfflineOverride:
                                                                metadata
                                                                    .requiresOfflineOverride,
                                                          );
                                                        }
                                                      },
                                                child: Container(
                                                  height: 44,
                                                  decoration: BoxDecoration(
                                                    color: isBusy
                                                        ? disabledControlBg
                                                        : const Color(
                                                            0xFFFF9500),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            20),
                                                  ),
                                                  child: Center(
                                                    child: Padding(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 6.0),
                                                      child: FittedBox(
                                                        fit: BoxFit.scaleDown,
                                                        alignment:
                                                            Alignment.center,
                                                        child: Text(
                                                          'Restore Local File',
                                                          maxLines: 1,
                                                          softWrap: false,
                                                          overflow:
                                                              TextOverflow.clip,
                                                          style:
                                                              GoogleFonts.inter(
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                            color: isBusy
                                                                ? const Color(
                                                                    0xFF8E8E93)
                                                                : Colors.white,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: TactileButton(
                                                useAppleSpring: true,
                                                onTap: isBusy
                                                    ? () {}
                                                    : () async {
                                                        HapticFeedback
                                                            .lightImpact();
                                                        if (_controller
                                                            .remoteBackups
                                                            .isEmpty) {
                                                          await _controller
                                                              .fetchCloudBackups();
                                                        }
                                                        if (_controller
                                                            .remoteBackups
                                                            .isEmpty) {
                                                          return;
                                                        }

                                                        final selectedBackup =
                                                            _controller
                                                                .remoteBackups
                                                                .first;
                                                        final currentCounts =
                                                            await _controller
                                                                .fetchCurrentDataCounts();

                                                        if (!mounted) return;
                                                        final confirmed =
                                                            await RestoreConfirmationDialog
                                                                .show(
                                                          context,
                                                          remoteBackup:
                                                              selectedBackup,
                                                          currentCounts:
                                                              currentCounts,
                                                        );

                                                        if (confirmed == true &&
                                                            mounted) {
                                                          final tempDir = Directory
                                                              .systemTemp
                                                              .createTempSync(
                                                                  'drive_restore_');
                                                          try {
                                                            var result =
                                                                await _controller
                                                                    .downloadAndRestoreCloudBackup(
                                                              remoteFileId:
                                                                  selectedBackup
                                                                      .remoteFileId,
                                                              tempDownloadDir:
                                                                  tempDir,
                                                            );
                                                            if (result != null &&
                                                                !result.success &&
                                                                result.validationResult
                                                                        ?.identityStatus ==
                                                                    BackupIdentityStatus
                                                                        .offlineOverrideNeeded &&
                                                                mounted) {
                                                              final overrideConfirmed =
                                                                  await RestoreConfirmationDialog
                                                                      .show(
                                                                context,
                                                                remoteBackup:
                                                                    selectedBackup
                                                                        .copyWith(
                                                                  requiresOfflineOverride:
                                                                      true,
                                                                ),
                                                                currentCounts:
                                                                    currentCounts,
                                                              );
                                                              if (overrideConfirmed ==
                                                                      true &&
                                                                  mounted) {
                                                                await _controller
                                                                    .downloadAndRestoreCloudBackup(
                                                                  remoteFileId:
                                                                      selectedBackup
                                                                          .remoteFileId,
                                                                  tempDownloadDir:
                                                                      tempDir,
                                                                  forceOfflineOverride:
                                                                      true,
                                                                );
                                                              }
                                                            }
                                                          } finally {
                                                            if (tempDir
                                                                .existsSync()) {
                                                              try {
                                                                tempDir.deleteSync(
                                                                    recursive:
                                                                        true);
                                                              } catch (_) {}
                                                            }
                                                          }
                                                        }
                                                      },
                                                child: Container(
                                                  height: 44,
                                                  decoration: BoxDecoration(
                                                    color: isBusy
                                                        ? disabledControlBg
                                                        : (isDark
                                                            ? const Color(
                                                                0xFFFF9500)
                                                            : const Color(
                                                                0xFFD97706)),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            20),
                                                  ),
                                                  child: Center(
                                                    child: Padding(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 6.0),
                                                      child: FittedBox(
                                                        fit: BoxFit.scaleDown,
                                                        alignment:
                                                            Alignment.center,
                                                        child: Text(
                                                          'Restore From Drive',
                                                          maxLines: 1,
                                                          softWrap: false,
                                                          overflow: TextOverflow
                                                              .clip,
                                                          style:
                                                              GoogleFonts.inter(
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                            color: isBusy
                                                                ? const Color(
                                                                    0xFF8E8E93)
                                                                : Colors.white,
                                                          ),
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
      },
    );
  }

  // ── Helper UI Builders ───────────────────────────────────────────────────
  Widget _buildSectionHeader(String title, {bool isWarning = false}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(left: 4.0),
      child: Text(
        title,
        style: GoogleFonts.inter(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: isWarning
              ? (isDark ? const Color(0xFFFF9500) : const Color(0xFFD97706))
              : const Color(0xFF8E8E93),
        ),
      ),
    );
  }

  Widget _buildStatusBanner({
    required String message,
    required bool isError,
    bool isWarning = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isError
        ? (isDark ? const Color(0x33FF453A) : const Color(0xFFFFE5E5))
        : isWarning
            ? (isDark ? const Color(0x26FF9500) : const Color(0xFFFFFBEB))
            : (isDark ? const Color(0x2634C759) : const Color(0xFFE8F5E9));
    final borderColor = isDark
        ? const Color(0xFF2C2C2E)
        : (isError
            ? const Color(0xFFFF8080)
            : isWarning
                ? const Color(0xFFFDE68A)
                : const Color(0xFFA5D6A7));
    final iconColor = isError
        ? (isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30))
        : isWarning
            ? (isDark ? const Color(0xFFFF9500) : const Color(0xFFD97706))
            : const Color(0xFF34C759);
    final textColor = isError
        ? (isDark ? const Color(0xFFFF453A) : const Color(0xFFD32F2F))
        : isWarning
            ? (isDark ? const Color(0xFFFF9500) : const Color(0xFF92400E))
            : (isDark ? const Color(0xFF34C759) : const Color(0xFF2E7D32));

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12.0),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          Icon(
            isError
                ? Icons.error_outline
                : (isWarning
                    ? Icons.warning_amber_rounded
                    : Icons.check_circle_outline),
            color: iconColor,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: GoogleFonts.inter(
                fontSize: 13,
                color: textColor,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          IconButton(
            icon: Icon(Icons.close,
                size: 16, color: isDark ? const Color(0xFF8E8E93) : null),
            onPressed: () => _controller.clearMessages(),
          ),
        ],
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  static String _formatDate(DateTime dt) {
    final utc = dt.toUtc();
    return '${utc.year}-${utc.month.toString().padLeft(2, '0')}-${utc.day.toString().padLeft(2, '0')} ${utc.hour.toString().padLeft(2, '0')}:${utc.minute.toString().padLeft(2, '0')} UTC';
  }

  void _showFrequencyPicker(BuildContext context, bool isDark) {
    showBlurredBottomSheet(
      context: context,
      child: _AutoBackupFrequencySheet(
        currentFrequency: _controller.autoBackupFrequency,
        isDark: isDark,
        onSelect: (newFrequency) async {
          await _controller.updateAutoBackupFrequency(newFrequency);
        },
      ),
    );
  }

  Widget _buildAutoBackupInfoCard({
    required bool isDark,
    required bool isGoogle,
    required Color primaryTextColor,
    required Color secondaryTextColor,
    required Color cardBg,
  }) {
    final config = _controller.autoBackupConfig;
    if (config == null) return const SizedBox.shrink();

    final status = config.status;
    final isReauth = status == AutoBackupStatus.reauthRequired;
    final isFailed = status == AutoBackupStatus.failed;
    final nextSchedule = _controller.nextScheduledBackupTime;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12.0),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(20),
        border: isDark
            ? Border.all(
                color: const Color(0xFF2C2C2E),
                width: 1.0,
              )
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isReauth) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10.0),
              margin: const EdgeInsets.only(bottom: 10.0),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0x33FF9500)
                    : const Color(0xFFFFFBEB),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isDark
                      ? const Color(0xFFFF9500)
                      : const Color(0xFFFDE68A),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    color: Color(0xFFFF9500),
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Google account session expired. Please visit Account Settings to reconnect your Google account.',
                      style: GoogleFonts.inter(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: isDark
                            ? const Color(0xFFFF9500)
                            : const Color(0xFF92400E),
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (isFailed && config.lastFailureReason != null) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10.0),
              margin: const EdgeInsets.only(bottom: 10.0),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0x33FF453A)
                    : const Color(0xFFFFE5E5),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isDark
                      ? const Color(0xFF2C2C2E)
                      : const Color(0xFFFF8080),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.error_outline,
                    color: Color(0xFFFF3B30),
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Last backup failed: ${config.lastFailureReason!}',
                      style: GoogleFonts.inter(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: isDark
                            ? const Color(0xFFFF453A)
                            : const Color(0xFFD32F2F),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          Row(
            children: [
              Icon(
                isGoogle
                    ? Icons.cloud_outlined
                    : Icons.phone_android_rounded,
                size: 15,
                color: isGoogle
                    ? const Color(0xFF34C759)
                    : const Color(0xFF007AFF),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  isGoogle
                      ? 'Destination: Google Drive (Quick Notes/Backups)'
                      : 'Destination: Device Storage (backups/auto)',
                  style: GoogleFonts.inter(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: primaryTextColor,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            isGoogle
                ? 'Retention: Keeps up to 5 automated cloud backups'
                : 'Retention: Keeps up to 3 automated local backups',
            style: GoogleFonts.inter(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: secondaryTextColor,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            config.lastSuccessfulAt != null
                ? 'Last successful: ${_formatDate(config.lastSuccessfulAt!)}${config.lastSuccessfulBackupFilename != null ? ' (${config.lastSuccessfulBackupFilename})' : ''}'
                : 'Last successful: Never',
            style: GoogleFonts.inter(
              fontSize: 11,
              color: const Color(0xFF8E8E93),
            ),
          ),
          if (nextSchedule != null) ...[
            const SizedBox(height: 2),
            Text(
              'Next scheduled: ${_formatDate(nextSchedule)}',
              style: GoogleFonts.inter(
                fontSize: 11,
                color: const Color(0xFF8E8E93),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AutoBackupFrequencySheet extends StatelessWidget {
  final AutoBackupFrequency currentFrequency;
  final ValueChanged<AutoBackupFrequency> onSelect;
  final bool isDark;

  const _AutoBackupFrequencySheet({
    required this.currentFrequency,
    required this.onSelect,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final sheetColor = isDark ? const Color(0xFF2C2C2C) : Colors.white;
    final primaryTextColor = isDark ? Colors.white : const Color(0xFF333333);
    final secondaryTextColor =
        isDark ? const Color(0xFF8E8E93) : const Color(0xFF666666);
    final dividerColor =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFE5E5EA);
    final cardBg = isDark ? const Color(0xFF242426) : const Color(0xFFF2F2F7);

    final frequencies = [
      AutoBackupFrequency.daily,
      AutoBackupFrequency.weekly,
      AutoBackupFrequency.monthly,
    ];

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: sheetColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(32)),
      ),
      padding: EdgeInsets.fromLTRB(
        24,
        16,
        24,
        32 + MediaQuery.paddingOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color:
                    isDark ? const Color(0xFF48484A) : const Color(0xFFD1D1D6),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 20),
          Text(
            'Backup Frequency',
            style: GoogleFonts.inter(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: primaryTextColor,
              letterSpacing: -0.4,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Select how often Quick Notes creates an automatic backup.',
            style: GoogleFonts.inter(
              fontSize: 13,
              color: secondaryTextColor,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 20),
          Container(
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: BorderRadius.circular(20),
              border: isDark
                  ? Border.all(color: const Color(0xFF2C2C2E), width: 1.0)
                  : null,
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (int i = 0; i < frequencies.length; i++) ...[
                  _buildFrequencyRow(
                    context,
                    frequency: frequencies[i],
                    isSelected: frequencies[i] == currentFrequency,
                    primaryTextColor: primaryTextColor,
                    secondaryTextColor: secondaryTextColor,
                  ),
                  if (i < frequencies.length - 1)
                    Divider(
                      height: 1,
                      thickness: 1,
                      indent: 16,
                      endIndent: 16,
                      color: dividerColor,
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFrequencyRow(
    BuildContext context, {
    required AutoBackupFrequency frequency,
    required bool isSelected,
    required Color primaryTextColor,
    required Color secondaryTextColor,
  }) {
    return TactileButton(
      useAppleSpring: true,
      onTap: () {
        HapticFeedback.lightImpact();
        Navigator.pop(context);
        onSelect(frequency);
      },
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 14.0),
        color: Colors.transparent,
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    frequency.label,
                    style: GoogleFonts.inter(
                      fontSize: 15,
                      fontWeight:
                          isSelected ? FontWeight.w600 : FontWeight.w500,
                      color: isSelected
                          ? const Color(0xFF007AFF)
                          : primaryTextColor,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    frequency.description,
                    style: GoogleFonts.inter(
                      fontSize: 12,
                      color: secondaryTextColor,
                    ),
                  ),
                ],
              ),
            ),
            if (isSelected)
              const Icon(
                Icons.check_circle_rounded,
                color: Color(0xFF007AFF),
                size: 20,
              ),
          ],
        ),
      ),
    );
  }
}

class _BackupToggleSwitch extends StatelessWidget {
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool isDark;

  const _BackupToggleSwitch({
    required this.value,
    required this.onChanged,
    this.isDark = false,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => onChanged(!value),
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        width: 53,
        height: 28,
        decoration: ShapeDecoration(
          color: value
              ? const Color(0xFF34C759)
              : (isDark ? const Color(0xFF3A3A3C) : const Color(0xFFE5E5EA)),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(100),
          ),
        ),
        child: Stack(
          children: [
            AnimatedPositioned(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeInOut,
              left: value ? 24 : 2,
              top: 2,
              child: Container(
                width: 27,
                height: 24,
                decoration: ShapeDecoration(
                  color: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(100),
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
