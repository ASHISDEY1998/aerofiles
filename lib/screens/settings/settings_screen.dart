import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import '../../services/app_update_service.dart';
import '../../services/background_transfer_service.dart';
import '../../services/feedback_service.dart';
import '../../services/file_operation_service.dart';
import '../../services/log_service.dart';
import '../../services/offline_service.dart';
import '../../services/media/thumbnail_service.dart';
import '../../services/security/biometric_service.dart';
import '../../services/security/safe_vault_service.dart';
import '../../services/settings_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../security/safe_vault_screen.dart';
import '../security/vault_pin_dialog.dart';
import '../security/vault_recovery_dialogs.dart';
import '../../widgets/aero_dialog.dart';
import '../local/offline_sync.dart';
import 'encrypted_folders_screen.dart';
import 'legal_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> with WidgetsBindingObserver {
  final _settings = SettingsService.instance;
  final _logService = LogService.instance;
  bool _isCheckingUpdate = false;
  bool _isUploadingLog = false;
  bool _batteryUnrestricted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshBatteryStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The user may be coming back from the phone's own battery settings
    if (state == AppLifecycleState.resumed) _refreshBatteryStatus();
  }

  Future<void> _refreshBatteryStatus() async {
    final value = await BackgroundTransferService.isBatteryUnrestricted();
    if (mounted) setState(() => _batteryUnrestricted = value);
  }

  Future<void> _handleBatteryTap() async {
    if (_batteryUnrestricted) {
      // Already allowed: some phones have a second limit of their own on the app info page
      await openAppSettings();
      return;
    }
    await BackgroundTransferService.requestBatteryUnrestricted();
    await _refreshBatteryStatus();
  }

  Future<void> _handleCheckUpdate() async {
    setState(() => _isCheckingUpdate = true);
    final info = await AppUpdateService.instance.checkForUpdate();
    if (!mounted) return;
    setState(() => _isCheckingUpdate = false);

    if (info != null && info.hasUpdate) {
      AppUpdateService.instance.promptUpdate(context, info);
    } else if (info != null) {
      AppUpdateService.instance.showUpToDateDialog(context, info.currentVersion);
    } else {
      AeroToast.show(
        context,
        message: 'Could not reach update server. Check your network.',
        tone: AeroToastTone.warning,
      );
    }
  }

  Future<void> _handleToggleBeta(bool enable) async {
    if (enable) {
      final confirmed = await AppUpdateService.instance.showBetaEnrollmentDialog(context);
      if (!confirmed || !mounted) return;
      await _settings.setBetaEnrolled(true);
      if (!mounted) return;
      AeroToast.show(
        context,
        message: 'Enrolled in Beta Program (dev updates enabled)',
        tone: AeroToastTone.info,
      );
      await _handleCheckUpdate();
    } else {
      await _settings.setBetaEnrolled(false);
      if (!mounted) return;
      AeroToast.show(
        context,
        message: 'Beta disabled — next Stable release will update automatically',
        tone: AeroToastTone.success,
      );
    }
  }

  Widget _buildSquircleIcon(IconData icon, Color bgColor, {Color iconColor = Colors.white, double size = 18}) {
    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(7),
      ),
      alignment: Alignment.center,
      child: Icon(icon, color: iconColor, size: size),
    );
  }

  Widget _buildGroupCard({required List<Widget> children, required bool isDark}) {
    return Container(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1C1C1E) : Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA),
          width: 0.8,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }

  Widget _buildRowItem({
    required Widget icon,
    required String title,
    String? subtitle,
    Widget? trailing,
    VoidCallback? onTap,
    bool showDivider = true,
    bool isDark = true,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              child: Row(
                children: [
                  icon,
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w400,
                            color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                          ),
                        ),
                        if (subtitle != null) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            style: TextStyle(
                              fontSize: 12,
                              color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (trailing != null) ...[
                    const SizedBox(width: 8),
                    trailing,
                  ],
                ],
              ),
            ),
          ),
        ),
        if (showDivider)
          Divider(
            height: 0.5,
            thickness: 0.5,
            indent: 58,
            color: isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : const Color(0xFFF2F2F7),
      appBar: AppBar(
        title: const Text('Settings'),
        backgroundColor: isDark ? AppleColors.pureBlack : const Color(0xFFF2F2F7),
        elevation: 0,
      ),
      body: AnimatedBuilder(
        animation: _settings,
        builder: (context, _) {
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  // Hero Header Card (Apple Inset Profile Style)
                  Container(
                    margin: const EdgeInsets.only(bottom: 24),
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF1C1C1E) : Colors.white,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA),
                        width: 0.6,
                      ),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(
                            color: AppleColors.systemBlue,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          alignment: Alignment.center,
                          child: const Icon(CupertinoIcons.folder_fill, color: Colors.white, size: 26),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Text(
                                    'AeroFiles',
                                    style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.bold,
                                      letterSpacing: -0.3,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: AppleColors.systemBlue.withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text(
                                      'PRO',
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                        color: AppleColors.systemBlue,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'High-Speed Local & Network Storage',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                ),
                              ),
                            ],
                          ),
                        ),
                        CupertinoButton(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          minimumSize: Size.zero,
                          color: AppleColors.systemBlue.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(10),
                          onPressed: _handleCheckUpdate,
                          child: _isCheckingUpdate
                              ? const CupertinoActivityIndicator(radius: 7)
                              : const Text(
                                  'Update',
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppleColors.systemBlue),
                                ),
                        ),
                      ],
                    ),
                  ),

                  // Section 1: Appearance
                  _buildSectionHeader('APPEARANCE', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                _buildSquircleIcon(CupertinoIcons.sun_max_fill, AppleColors.systemBlue),
                                const SizedBox(width: 14),
                                Text(
                                  'Interface Theme',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w400,
                                    color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            SizedBox(
                              width: double.infinity,
                              child: CupertinoSegmentedControl<ThemeMode>(
                                groupValue: _settings.themeMode,
                                selectedColor: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                                unselectedColor: isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA),
                                borderColor: Colors.transparent,
                                children: const {
                                  ThemeMode.dark: Padding(
                                    padding: EdgeInsets.symmetric(vertical: 8),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Icon(CupertinoIcons.moon_fill, size: 14),
                                        SizedBox(width: 6),
                                        Text('Dark', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                                      ],
                                    ),
                                  ),
                                  ThemeMode.light: Padding(
                                    padding: EdgeInsets.symmetric(vertical: 8),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Icon(CupertinoIcons.sun_max_fill, size: 14),
                                        SizedBox(width: 6),
                                        Text('Light', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                                      ],
                                    ),
                                  ),
                                  ThemeMode.system: Padding(
                                    padding: EdgeInsets.symmetric(vertical: 8),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Icon(CupertinoIcons.device_phone_portrait, size: 14),
                                        SizedBox(width: 6),
                                        Text('System', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                                      ],
                                    ),
                                  ),
                                },
                                onValueChanged: (mode) => _settings.setThemeMode(mode),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  _buildSectionHeader('FEEDBACK', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.hand_draw_fill, AppleColors.systemPink),
                        title: 'Vibration',
                        subtitle: 'Haptic feedback on taps, selection and confirmations',
                        trailing: CupertinoSwitch(
                          value: _settings.hapticsEnabled,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) {
                            _settings.setHapticsEnabled(val);
                            if (val) AppFeedback.select();
                          },
                        ),
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.speaker_2_fill, AppleColors.systemTeal),
                        title: 'Sound',
                        subtitle: 'Soft system click on taps and confirmations',
                        trailing: CupertinoSwitch(
                          value: _settings.soundEnabled,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) {
                            _settings.setSoundEnabled(val);
                            if (val) AppFeedback.tap();
                          },
                        ),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  // Software Updates
                  _buildSectionHeader('SOFTWARE UPDATES', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.arrow_clockwise_circle_fill, AppleColors.systemBlue),
                        title: 'Check for Updates',
                        subtitle: _settings.betaEnrolled
                            ? 'Beta Program enabled — checks Beta & Stable builds'
                            : 'Check for latest Stable release',
                        trailing: _isCheckingUpdate
                            ? const CupertinoActivityIndicator(radius: 8)
                            : const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: _isCheckingUpdate ? null : _handleCheckUpdate,
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.lab_flask_solid, AppleColors.systemOrange),
                        title: 'Beta Program (Dev Builds)',
                        subtitle: _settings.betaEnrolled
                            ? 'Enrolled — receives dev beta updates'
                            : 'Off — Stable releases only',
                        trailing: CupertinoSwitch(
                          value: _settings.betaEnrolled,
                          activeTrackColor: AppleColors.systemOrange,
                          onChanged: _handleToggleBeta,
                        ),
                        onTap: () => _handleToggleBeta(!_settings.betaEnrolled),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  // Section: Files & Trash
                  _buildSectionHeader('FILES & TRASH', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.trash_fill, AppleColors.systemRed),
                        title: 'Default Delete Action',
                        subtitle: _getDeleteBehaviorLabel(_settings.deleteBehavior),
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: _showDeleteBehaviorPicker,
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.clock_fill, AppleColors.systemOrange),
                        title: 'Auto-empty Recycle Bin',
                        subtitle: 'Automatically purge files older than 30 days',
                        trailing: CupertinoSwitch(
                          value: _settings.autoEmptyTrash,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setAutoEmptyTrash(val),
                        ),
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.eye_fill, AppleColors.systemPurple),
                        title: 'Show Hidden Files',
                        subtitle: 'Display files and folders starting with a dot (.)',
                        trailing: CupertinoSwitch(
                          value: _settings.showHiddenFiles,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setShowHiddenFiles(val),
                        ),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  _buildSectionHeader('VIDEO PLAYER', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(Icons.picture_in_picture_alt_rounded, AppleColors.systemBlue),
                        title: 'Auto Picture-in-Picture',
                        subtitle: 'Leaving the app while a video plays keeps it playing in a small window',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('auto_pip_switch'),
                          value: _settings.autoPip,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setAutoPip(val),
                        ),
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.headphones, AppleColors.systemOrange),
                        title: 'Background Play',
                        subtitle: 'A video\'s sound keeps playing with the screen off or in another app',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('background_play_switch'),
                          value: _settings.backgroundPlay,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setBackgroundPlay(val),
                        ),
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.rectangle_dock, AppleColors.systemIndigo),
                        title: 'Mini Player on Back',
                        subtitle: 'Back keeps a playing video going in a small player. Swipe it sideways to close',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('mini_player_switch'),
                          value: _settings.miniPlayer,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setMiniPlayer(val),
                        ),
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(Icons.playlist_play_rounded, AppleColors.systemRed),
                        title: 'Autoplay Next Video',
                        subtitle: 'When a video ends, the next one in the folder plays after 5 seconds',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('autoplay_switch'),
                          value: _settings.autoPlayNext,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setAutoPlayNext(val),
                        ),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  _buildSectionHeader('NETWORK', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.shield_lefthalf_fill, AppleColors.systemIndigo),
                        title: 'Turn Off Tailscale',
                        subtitle: _tailscaleOffLabel(_settings.tailscaleOffMinutes),
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: _showTailscaleOffPicker,
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.checkmark_shield_fill, AppleColors.systemGreen),
                        title: 'Verify Copies',
                        subtitle: 'Check a file copied to or from a server is complete before finishing',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('verify_copies_switch'),
                          value: _settings.verifyCopies,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setVerifyCopies(val),
                        ),
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.battery_full, AppleColors.systemGreen),
                        title: 'Background Transfers',
                        subtitle: _batteryUnrestricted
                            ? 'Allowed. If transfers still stop, tap and set Battery to No restrictions'
                            : 'Tap to allow, so the phone does not stop transfers',
                        trailing: Icon(
                          _batteryUnrestricted
                              ? CupertinoIcons.checkmark_circle_fill
                              : CupertinoIcons.exclamationmark_circle_fill,
                          size: 20,
                          color: _batteryUnrestricted ? AppleColors.systemGreen : AppleColors.systemOrange,
                        ),
                        onTap: _handleBatteryTap,
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.arrow_down_circle_fill, AppleColors.systemTeal),
                        title: 'Offline Copies',
                        subtitle: 'Keep server files on this phone with "Make Available Offline"',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('offline_copies_switch'),
                          value: _settings.offlineCopies,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setOfflineCopies(val),
                        ),
                        showDivider: _settings.offlineCopies,
                        isDark: isDark,
                      ),
                      if (_settings.offlineCopies) ...[
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.arrow_2_circlepath, AppleColors.systemTeal),
                          title: 'Sync Automatically',
                          subtitle: 'Update offline copies when the app opens and the server is in reach',
                          trailing: CupertinoSwitch(
                            key: const ValueKey('offline_auto_sync_switch'),
                            value: _settings.offlineAutoSync,
                            activeTrackColor: AppleColors.systemBlue,
                            onChanged: (val) => _settings.setOfflineAutoSync(val),
                          ),
                          isDark: isDark,
                        ),
                        ValueListenableBuilder<bool>(
                          valueListenable: OfflineService.syncing,
                          builder: (context, busy, _) => ValueListenableBuilder<DateTime?>(
                            valueListenable: OfflineService.lastSync,
                            builder: (context, last, _) => _buildRowItem(
                              icon: _buildSquircleIcon(CupertinoIcons.arrow_clockwise, AppleColors.systemTeal),
                              title: 'Sync Offline Copies Now',
                              subtitle: busy
                                  ? 'Syncing…'
                                  : last == null
                                      ? 'Download new files and remove deleted ones'
                                      : 'Last synced ${DateFormat('d MMM, HH:mm').format(last)}',
                              trailing: busy ? const CupertinoActivityIndicator() : null,
                              onTap: busy ? null : () => syncOfflineCopies(context),
                              showDivider: false,
                              isDark: isDark,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),

                  const SizedBox(height: 22),

                  _buildSectionHeader('BROWSER', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.compass_fill, AppleColors.systemBlue),
                        title: 'Web Browser',
                        subtitle: 'Adds a Browser tab that can save videos and files',
                        trailing: CupertinoSwitch(
                          value: _settings.browserEnabled,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setBrowserEnabled(val),
                        ),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  // Section 3: Security & Privacy
                  _buildSectionHeader('SECURITY & PRIVACY', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.lock_shield_fill, AppleColors.systemGreen),
                        title: 'App Lock (Biometrics & PIN)',
                        subtitle: 'Require Fingerprint, Face ID, or PIN to open app',
                        trailing: CupertinoSwitch(
                          value: BiometricService.instance.isAppLockEnabled,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) async {
                            final canAuth = await BiometricService.instance.canAuthenticate();
                            if (!canAuth && val) {
                              if (context.mounted) {
                                AeroToast.show(
                                  context,
                                  message: 'No biometrics or device PIN configured on this device',
                                  tone: AeroToastTone.warning,
                                );
                              }
                              return;
                            }

                            final authenticated = await BiometricService.instance.authenticate(
                              reason: val
                                  ? 'Verify identity to enable App Lock'
                                  : 'Verify identity to disable App Lock',
                            );

                            if (authenticated) {
                              await BiometricService.instance.setAppLockEnabled(val);
                              setState(() {});
                              if (context.mounted) {
                                AeroToast.show(
                                  context,
                                  message: val ? 'App Lock enabled' : 'App Lock disabled',
                                  tone: AeroToastTone.success,
                                  duration: const Duration(seconds: 2),
                                );
                              }
                            }
                          },
                        ),
                        isDark: isDark,
                      ),
                      if (BiometricService.instance.isAppLockEnabled)
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.timer, AppleColors.systemOrange),
                          title: 'Lock Timeout',
                          subtitle: _getAppLockTimeoutSubtitle(BiometricService.instance.lockTimeout),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                _getAppLockTimeoutLabel(BiometricService.instance.lockTimeout),
                                style: TextStyle(
                                  fontSize: 14,
                                  color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                CupertinoIcons.chevron_right,
                                size: 14,
                                color: isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight,
                              ),
                            ],
                          ),
                          onTap: _showAppLockTimeoutPicker,
                          isDark: isDark,
                        ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.shield_lefthalf_fill, AppleColors.systemIndigo),
                        title: 'Safe Vault (AES-256)',
                        subtitle: SafeVaultService.instance.hasEarlierVault
                            ? 'A vault from before was found. Turn on to open it'
                            : 'Encrypted folder hidden from gallery and files',
                        trailing: CupertinoSwitch(
                          value: SafeVaultService.instance.isVaultEnabled,
                          activeTrackColor: AppleColors.systemIndigo,
                          onChanged: (val) async {
                            if (val) {
                              if (!SafeVaultService.instance.hasPin) {
                                final created = await VaultPinDialog.show(
                                  context,
                                  mode: VaultPinMode.setup,
                                );
                                if (created && context.mounted) {
                                  setState(() {});
                                  AeroToast.show(
                                    context,
                                    message: 'Safe Vault enabled. Entry is now visible in Local Storage.',
                                    tone: AeroToastTone.success,
                                    duration: const Duration(seconds: 3),
                                  );
                                }
                              } else {
                                final unlocked = await VaultPinDialog.show(
                                  context,
                                  mode: VaultPinMode.unlock,
                                );
                                if (unlocked) {
                                  await SafeVaultService.instance.setVaultEnabled(true);
                                  if (context.mounted) {
                                    setState(() {});
                                    AeroToast.show(
                                      context,
                                      message: 'Safe Vault enabled and visible in app',
                                      tone: AeroToastTone.success,
                                      duration: const Duration(seconds: 3),
                                    );
                                  }
                                }
                              }
                            } else {
                              final unlocked = await VaultPinDialog.show(
                                context,
                                mode: VaultPinMode.unlock,
                              );
                              if (unlocked) {
                                await SafeVaultService.instance.setVaultEnabled(false);
                                if (context.mounted) {
                                  setState(() {});
                                  AeroToast.show(
                                    context,
                                    message: 'Safe Vault is now completely hidden from app',
                                    tone: AeroToastTone.info,
                                    duration: const Duration(seconds: 3),
                                  );
                                }
                              }
                            }
                          },
                        ),
                        showDivider: SafeVaultService.instance.isVaultEnabled,
                        isDark: isDark,
                      ),
                      if (SafeVaultService.instance.isVaultEnabled) ...[
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.viewfinder, AppleColors.systemTeal),
                          title: 'Vault Fingerprint Unlock',
                          subtitle: 'Allow biometric fingerprint to unlock Safe Vault',
                          trailing: CupertinoSwitch(
                            value: SafeVaultService.instance.isBiometricsEnabled,
                            activeTrackColor: AppleColors.systemBlue,
                            onChanged: (val) async {
                              await SafeVaultService.instance.setBiometricsEnabled(val);
                              setState(() {});
                            },
                          ),
                          isDark: isDark,
                        ),
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.pencil_circle_fill, AppleColors.systemOrange),
                          title: 'Change Vault PIN',
                          subtitle: 'Your files stay readable',
                          trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                          onTap: () async {
                            final changed = await VaultPinDialog.show(
                              context,
                              mode: VaultPinMode.change,
                            );
                            if (changed && context.mounted) {
                              AeroToast.show(
                                context,
                                message: 'Safe Vault PIN updated successfully',
                                tone: AeroToastTone.success,
                                duration: const Duration(seconds: 3),
                              );
                            }
                          },
                          isDark: isDark,
                        ),
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.person_crop_circle_badge_xmark, AppleColors.systemPurple),
                          title: 'Decoy PIN',
                          // The same words whether one is set or not: anyone may look here
                          subtitle: 'A second PIN that opens a separate vault',
                          trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                          onTap: _handleDecoyPin,
                          isDark: isDark,
                        ),
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.lock_rotation, AppleColors.systemBlue),
                          title: 'Recovery Code',
                          subtitle: SafeVaultService.instance.hasRecoveryCode
                              ? 'Set up. Tap to replace it with a new one'
                              : 'Not set up. Vault files are lost if you uninstall',
                          trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                          onTap: _handleRecoveryCode,
                          isDark: isDark,
                        ),
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.folder_badge_person_crop, AppleColors.systemGreen),
                          title: 'Open Safe Vault',
                          subtitle: '${SafeVaultService.instance.items.length} encrypted items',
                          trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                          onTap: () {
                            Navigator.push(
                              context,
                              CupertinoPageRoute(
                                builder: (_) => const SafeVaultScreen(),
                              ),
                            ).then((_) {
                              if (mounted) setState(() {});
                            });
                          },
                          showDivider: false,
                          isDark: isDark,
                        ),
                      ],
                    ],
                  ),

                  const SizedBox(height: 22),

                  _buildSectionHeader('ENCRYPTED FOLDERS', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.lock_shield, AppleColors.systemBlue),
                        title: 'Encrypted Folders',
                        subtitle: 'Folders you locked on your drives, and fingerprint unlock',
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: () {
                          Navigator.push(
                            context,
                            CupertinoPageRoute(builder: (_) => const EncryptedFoldersScreen()),
                          ).then((_) {
                            if (mounted) setState(() {});
                          });
                        },
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.lock_rotation, AppleColors.systemIndigo),
                        title: 'Lock on Leaving',
                        subtitle: 'Re-lock an encrypted folder when you leave it, so it asks again next time',
                        trailing: CupertinoSwitch(
                          key: const ValueKey('lock_on_exit_switch'),
                          value: _settings.lockEncryptedOnExit,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) => _settings.setLockEncryptedOnExit(val),
                        ),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  // Section 4: Diagnostics & Cache
                  _buildSectionHeader('DIAGNOSTICS & SYSTEM', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.waveform_path_ecg, AppleColors.systemOrange),
                        title: 'Diagnostic Logging',
                        subtitle: 'Record system events for support',
                        trailing: CupertinoSwitch(
                          value: _logService.isLoggingEnabled,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) async {
                            await _logService.setLoggingEnabled(val);
                            setState(() {});
                          },
                        ),
                        showDivider: true,
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.arrow_down_doc_fill, AppleColors.systemTeal),
                        title: 'Save Log to Download Folder',
                        subtitle: 'AeroFiles-log.txt, readable even if the app stops opening',
                        trailing: CupertinoSwitch(
                          value: _logService.copiesToDownloads && _logService.isLoggingEnabled,
                          activeTrackColor: AppleColors.systemBlue,
                          onChanged: (val) async {
                            await _logService.setCopyToDownloads(val);
                            setState(() {});
                          },
                        ),
                        showDivider: true,
                        isDark: isDark,
                      ),
                      if (_logService.isLoggingEnabled || _logService.entryCount > 0) ...[
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.doc_text_fill, AppleColors.systemBlue),
                          title: 'Log File (${_logService.logSizeText})',
                          subtitle: _logService.isLoggingEnabled
                              ? 'Logging active • ${_logService.entryCount} entries'
                              : 'Logging paused • ${_logService.entryCount} entries',
                          trailing: CupertinoButton(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            minimumSize: Size.zero,
                            color: AppleColors.systemBlue.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(8),
                            onPressed: _showLogViewerModal,
                            child: const Text('View', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppleColors.systemBlue)),
                          ),
                          isDark: isDark,
                        ),
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.paperplane_fill, AppleColors.systemGreen),
                          title: 'Send Diagnostic Logs',
                          subtitle: 'Share or export diagnostics',
                          trailing: _isUploadingLog
                              ? const CupertinoActivityIndicator(radius: 8)
                              : const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                          onTap: _isUploadingLog ? null : _showSendLogSheet,
                          isDark: isDark,
                        ),
                        _buildRowItem(
                          icon: _buildSquircleIcon(CupertinoIcons.trash_fill, AppleColors.systemRed),
                          title: 'Clear Log Buffer',
                          trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                          onTap: () async {
                            await _logService.clearLogs();
                            setState(() {});
                            if (context.mounted) {
                              AeroToast.show(
                                context,
                                message: 'Log buffer cleared',
                                tone: AeroToastTone.success,
                              );
                            }
                          },
                          isDark: isDark,
                        ),
                      ],
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.photo_fill, AppleColors.systemPink),
                        title: 'Clear Thumbnail Cache',
                        subtitle: 'Free storage used by image & video caches',
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: () async {
                          await ThumbnailService.instance.clearAll();
                          if (context.mounted) {
                            AeroToast.show(
                              context,
                              message: 'Thumbnail cache cleared',
                              tone: AeroToastTone.success,
                            );
                          }
                        },
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 22),

                  // Section 5: About & Legal
                  _buildSectionHeader('ABOUT & LEGAL', isDark),
                  _buildGroupCard(
                    isDark: isDark,
                    children: [
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.doc_plaintext, AppleColors.catSystem),
                        title: 'License Agreement (EULA)',
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: () {
                          Navigator.push(
                            context,
                            CupertinoPageRoute(
                              builder: (_) => const LegalScreen(type: LegalDocType.eula),
                            ),
                          );
                        },
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.shield_fill, AppleColors.systemIndigo),
                        title: 'Privacy Policy',
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: () {
                          Navigator.push(
                            context,
                            CupertinoPageRoute(
                              builder: (_) => const LegalScreen(type: LegalDocType.privacyPolicy),
                            ),
                          );
                        },
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.checkmark_seal_fill, AppleColors.systemTeal),
                        title: 'Open Source Licenses',
                        trailing: const Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary),
                        onTap: () async {
                          final info = await PackageInfo.fromPlatform();
                          if (!context.mounted) return;
                          showLicensePage(
                            context: context,
                            applicationName: 'AeroFiles',
                            applicationVersion: info.version,
                          );
                        },
                        isDark: isDark,
                      ),
                      _buildRowItem(
                        icon: _buildSquircleIcon(CupertinoIcons.info_circle_fill, AppleColors.catSystem),
                        title: 'Version',
                        trailing: FutureBuilder<PackageInfo>(
                          future: PackageInfo.fromPlatform(),
                          builder: (context, snapshot) {
                            final version = snapshot.hasData ? snapshot.data!.version : '2.9.0';
                            final rawBuild = int.tryParse(snapshot.hasData ? snapshot.data!.buildNumber : '60') ?? 60;
                            final build = AppUpdateService.normalizeBuildNumber(rawBuild);
                            return Text(
                              '$version (Build $build)',
                              style: TextStyle(
                                fontSize: 14,
                                color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                              ),
                            );
                          },
                        ),
                        showDivider: false,
                        isDark: isDark,
                      ),
                    ],
                  ),

                  const SizedBox(height: 32),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildSectionHeader(String title, bool isDark) {
    return Padding(
      padding: const EdgeInsets.only(left: 6, bottom: 8),
      child: Text(
        title.toUpperCase(),
        style: TextStyle(
          color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.6,
        ),
      ),
    );
  }

  String _getDeleteBehaviorLabel(DeleteBehavior behavior) {
    switch (behavior) {
      case DeleteBehavior.ask:
        return 'Always ask each time';
      case DeleteBehavior.recycleBin:
        return 'Move to Recycle Bin by default';
      case DeleteBehavior.permanent:
        return 'Delete permanently by default';
    }
  }

  static String _tailscaleOffLabel(int minutes) => switch (minutes) {
        < 0 => 'Never: keep it on after AeroFiles switched it on',
        0 => 'As soon as you leave AeroFiles',
        60 => '1 hour after you leave AeroFiles',
        _ => '$minutes min after you leave AeroFiles',
      };

  void _showTailscaleOffPicker() {
    AeroSheetAction option(int minutes, String label) => AeroSheetAction(
          label: label,
          selected: _settings.tailscaleOffMinutes == minutes,
          onPressed: () {
            _settings.setTailscaleOffMinutes(minutes);
            Navigator.pop(context);
          },
        );
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Turn Off Tailscale'),
        message: const Text(
          'When AeroFiles switches Tailscale on to reach a server away from home, it stays on while '
          'AeroFiles is open. Choose when it goes off after you leave the app. A running copy or move '
          'always finishes first.',
        ),
        actions: [
          option(0, 'As soon as I leave AeroFiles'),
          option(5, 'After 5 minutes'),
          option(15, 'After 15 minutes'),
          option(60, 'After 1 hour'),
          option(-1, 'Never'),
        ],
      ),
    );
  }

  void _showDeleteBehaviorPicker() {
    AeroSheetAction option(DeleteBehavior behavior, String label, IconData icon) => AeroSheetAction(
          icon: icon,
          label: label,
          selected: _settings.deleteBehavior == behavior,
          onPressed: () {
            _settings.setDeleteBehavior(behavior);
            Navigator.pop(context);
          },
        );
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Default Delete Action'),
        message: const Text('Choose what happens when you delete files or folders'),
        actions: [
          option(DeleteBehavior.ask, 'Always ask each time', CupertinoIcons.question_circle),
          option(DeleteBehavior.recycleBin, 'Move to Recycle Bin', CupertinoIcons.trash),
          option(DeleteBehavior.permanent, 'Delete permanently', CupertinoIcons.trash_slash),
        ],
      ),
    );
  }

  String _getAppLockTimeoutLabel(AppLockTimeout timeout) {
    switch (timeout) {
      case AppLockTimeout.immediately:
        return 'Immediately';
      case AppLockTimeout.thirtySeconds:
        return 'After 30s';
      case AppLockTimeout.oneMinute:
        return 'After 1 min';
      case AppLockTimeout.fiveMinutes:
        return 'After 5 min';
    }
  }

  String _getAppLockTimeoutSubtitle(AppLockTimeout timeout) {
    switch (timeout) {
      case AppLockTimeout.immediately:
        return 'Require Fingerprint/PIN immediately on focus change';
      case AppLockTimeout.thirtySeconds:
        return 'Require Fingerprint/PIN after 30 seconds in background';
      case AppLockTimeout.oneMinute:
        return 'Require Fingerprint/PIN after 1 minute in background';
      case AppLockTimeout.fiveMinutes:
        return 'Require Fingerprint/PIN after 5 minutes or screen lock';
    }
  }

  void _showAppLockTimeoutPicker() {
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Require Authentication'),
        message: const Text('Choose when AeroFiles requires fingerprint or PIN:'),
        actions: [
          for (final timeout in AppLockTimeout.values)
            AeroSheetAction(
              label: _getTimeoutPickerTitle(timeout),
              selected: BiometricService.instance.lockTimeout == timeout,
              onPressed: () async {
                await BiometricService.instance.setLockTimeout(timeout);
                if (ctx.mounted) Navigator.pop(ctx);
                if (mounted) setState(() {});
              },
            ),
        ],
      ),
    );
  }

  String _getTimeoutPickerTitle(AppLockTimeout timeout) {
    switch (timeout) {
      case AppLockTimeout.immediately:
        return 'Immediately (Focus Change)';
      case AppLockTimeout.thirtySeconds:
        return 'After 30 seconds';
      case AppLockTimeout.oneMinute:
        return 'After 1 minute';
      case AppLockTimeout.fiveMinutes:
        return 'After 5 minutes / Manual Lock';
    }
  }

  void _showSendLogSheet() {
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Send Diagnostic Logs'),
        message: const Text('Choose how to send or export your diagnostic logs to developers:'),
        actions: [
          AeroSheetAction(
            icon: CupertinoIcons.cloud_upload_fill,
            label: 'Upload & Get Cloud Link',
            onPressed: () async {
              Navigator.pop(ctx);
              await _handleUploadLogCloud();
            },
          ),
          AeroSheetAction(
            icon: CupertinoIcons.share,
            label: 'Share via Other Apps',
            onPressed: () async {
              Navigator.pop(ctx);
              await _handleShareLogFile();
            },
          ),
          AeroSheetAction(
            icon: CupertinoIcons.arrow_down_doc_fill,
            label: 'Save to Downloads',
            onPressed: () async {
              Navigator.pop(ctx);
              await _handleSaveToDownloads();
            },
          ),
          AeroSheetAction(
            icon: CupertinoIcons.doc_on_clipboard_fill,
            label: 'Copy to Clipboard',
            onPressed: () async {
              Navigator.pop(ctx);
              final content = await _logService.getLogContent();
              await Clipboard.setData(ClipboardData(text: content));
              if (mounted) {
                AeroToast.show(
                  context,
                  message: 'All logs copied to clipboard',
                  tone: AeroToastTone.success,
                );
              }
            },
          ),
        ],
      ),
    );
  }

  Future<void> _handleUploadLogCloud() async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: const Text('Upload Log to a Public Page?'),
        content: const Text(
          'The log contains names of your files and folders. Network addresses are shortened, and '
          'passwords are left out. It goes to dpaste.org for 30 days, where anyone with the link can read it.',
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          AeroDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Upload'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _isUploadingLog = true);
    final url = await _logService.uploadLogCloud();
    if (!mounted) return;
    setState(() => _isUploadingLog = false);

    if (url != null) {
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;

      showCupertinoDialog(
        context: context,
        builder: (dialogCtx) => AeroDialog(
          title: const Text('Logs Uploaded Successfully!'),
          content: Padding(
            padding: const EdgeInsets.only(top: 8.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Public link has been copied to your clipboard:'),
                const SizedBox(height: 8),
                SelectableText(
                  url,
                  style: const TextStyle(fontWeight: FontWeight.bold, color: AppleColors.systemBlue),
                ),
                const SizedBox(height: 12),
                const Text(
                  'You can share this link in the chat or create a GitHub issue directly.',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            AeroDialogAction(
              child: const Text('Submit to GitHub Issues'),
              onPressed: () {
                Navigator.pop(dialogCtx);
                final ghUrl =
                    'https://github.com/ASHISDEY1998/aerofiles/issues/new?title=Diagnostic+Log&body=View+full+diagnostic+log+here:+${Uri.encodeComponent(url)}';
                FileOperationService.instance.openUrl(context, ghUrl);
              },
            ),
            AeroDialogAction(
              child: const Text('Open Link'),
              onPressed: () {
                Navigator.pop(dialogCtx);
                FileOperationService.instance.openUrl(context, url);
              },
            ),
            AeroDialogAction(
              isDefaultAction: true,
              child: const Text('Done'),
              onPressed: () => Navigator.pop(dialogCtx),
            ),
          ],
        ),
      );
    } else {
      AeroToast.show(
        context,
        message: 'Failed to upload logs. Check your network or try "Share File".',
        tone: AeroToastTone.error,
      );
    }
  }

  Future<void> _handleDecoyPin() async {
    final vault = SafeVaultService.instance;
    if (!await VaultPinDialog.show(context, mode: VaultPinMode.unlock) || !mounted) return;
    if (vault.isDecoy) {
      AeroToast.show(context, message: 'Could not open these settings. Try again.', tone: AeroToastTone.warning);
      return;
    }
    Future<void> create() async {
      if (!await VaultPinDialog.show(context, mode: VaultPinMode.decoy) || !mounted) return;
      AeroToast.show(
        context,
        message: 'Decoy PIN set. It opens a separate, empty vault',
        tone: AeroToastTone.success,
      );
    }

    if (!vault.hasDecoyPin) return create();
    await showCupertinoModalPopup<void>(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Decoy PIN'),
        message: const Text(
          'Opens a separate vault with its own files. Your real vault and its files stay hidden.',
        ),
        actions: [
          AeroSheetAction(
            icon: CupertinoIcons.pencil,
            label: 'Change Decoy PIN',
            onPressed: () {
              Navigator.pop(ctx);
              create();
            },
          ),
          AeroSheetAction(
            icon: CupertinoIcons.trash,
            label: 'Remove Decoy PIN',
            isDestructiveAction: true,
            onPressed: () async {
              Navigator.pop(ctx);
              await vault.removeDecoyPin();
              if (mounted) {
                AeroToast.show(context, message: 'Decoy PIN removed', tone: AeroToastTone.success);
              }
            },
          ),
        ],
      ),
    );
  }

  Future<void> _handleRecoveryCode() async {
    final hadCode = SafeVaultService.instance.hasRecoveryCode;
    if (!await VaultPinDialog.show(context, mode: VaultPinMode.unlock) || !mounted) return;
    final saved = await showNewRecoveryCode(context);
    if (!mounted) return;
    setState(() {});
    if (saved) {
      AeroToast.show(
        context,
        message: hadCode ? 'New recovery code set. The old one no longer works.' : 'Recovery code set up',
        tone: AeroToastTone.success,
      );
    }
  }

  Future<void> _handleShareLogFile() async {
    try {
      final content = await _logService.getLogContent();
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/aerofiles_diagnostic_log.txt');
      await tempFile.writeAsString(content, flush: true);

      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(tempFile.path)],
          subject: 'AeroFiles Diagnostic Log',
          text: 'AeroFiles Diagnostic Log export',
        ),
      );
    } catch (e) {
      if (mounted) {
        AeroToast.show(
          context,
          message: 'Share failed: $e',
          tone: AeroToastTone.error,
        );
      }
    }
  }

  Future<void> _handleSaveToDownloads() async {
    final savedPath = await _logService.saveLogToDownloads();
    if (mounted) {
      if (savedPath != null) {
        AeroToast.show(
          context,
          message: 'Log saved to: $savedPath',
          tone: AeroToastTone.success,
        );
      } else {
        AeroToast.show(
          context,
          message: 'Failed to save to Downloads',
          tone: AeroToastTone.error,
        );
      }
    }
  }

  void _showLogViewerModal() async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final content = await _logService.getLogContent();
    if (!mounted) return;

    showCupertinoModalPopup(
      context: context,
      builder: (modalCtx) => Material(
        color: Colors.transparent,
        child: DefaultTextStyle(
          style: TextStyle(
            color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
            decoration: TextDecoration.none,
            fontFamily: '.SF Pro Text',
          ),
          child: Container(
            height: MediaQuery.of(context).size.height * 0.85,
            decoration: BoxDecoration(
              color: isDark ? AppleColors.darkElevated : AppleColors.lightCard,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(kAeroPopupRadius)),
            ),
            child: Column(
              children: [
                const SizedBox(height: 8),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: isDark ? Colors.white24 : Colors.black26,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        onPressed: () => Navigator.pop(modalCtx),
                        child: const Text(
                          'Close',
                          style: TextStyle(decoration: TextDecoration.none),
                        ),
                      ),
                      Text(
                        'Live Diagnostics Log',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 16,
                          color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                          decoration: TextDecoration.none,
                        ),
                      ),
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: content));
                          if (modalCtx.mounted) {
                            Navigator.pop(modalCtx);
                          }
                          if (mounted) {
                            AeroToast.show(
                              context,
                              message: 'Log copied to clipboard',
                              tone: AeroToastTone.success,
                            );
                          }
                        },
                        child: const Text(
                          'Copy All',
                          style: TextStyle(decoration: TextDecoration.none),
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: SelectableText(
                      content.isEmpty ? 'No log entries recorded yet.' : content,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        height: 1.45,
                        color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
