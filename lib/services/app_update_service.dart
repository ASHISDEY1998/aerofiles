import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import '../theme/apple_theme.dart';
import 'settings_service.dart';

class AppUpdateInfo {
  final String currentVersion;
  final String latestVersion;
  final String releaseTitle;
  final String releaseNotes;
  final String apkUrl;
  final int apkSize;
  final bool hasUpdate;
  final DateTime? publishedAt;
  final bool isPrerelease;
  final int? remoteBuildNumber;
  final int? currentBuildNumber;

  AppUpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.releaseTitle,
    required this.releaseNotes,
    required this.apkUrl,
    required this.apkSize,
    required this.hasUpdate,
    this.publishedAt,
    this.isPrerelease = false,
    this.remoteBuildNumber,
    this.currentBuildNumber,
  });

  /// Android blocks in-place PackageManager installs to an equal or lower `versionCode`.
  bool get canInstallInPlace {
    if (remoteBuildNumber != null && currentBuildNumber != null) {
      return remoteBuildNumber! > currentBuildNumber!;
    }
    return hasUpdate;
  }
}

class AppUpdateService {
  static final AppUpdateService instance = AppUpdateService._();
  AppUpdateService._();

  static const String _latestStableApiUrl =
      'https://api.github.com/repos/ASHISDEY1998/aerofiles/releases/latest';
  static const String _allReleasesApiUrl =
      'https://api.github.com/repos/ASHISDEY1998/aerofiles/releases?per_page=15';

  /// Release compilation timestamp (UTC) for legacy testing.
  static final DateTime localReleaseDate = DateTime.utc(2026, 11, 24, 23, 56, 0);

  bool _isChecking = false;
  bool _isDialogShowing = false;

  /// Extracts numeric build code from tag `+NN` suffix or `Build NN` in release title.
  static int? extractBuildNumber(String tag, [String? releaseTitle]) {
    if (tag.contains('+')) {
      final parsed = int.tryParse(tag.split('+').last.trim());
      if (parsed != null) return normalizeBuildNumber(parsed);
    }
    if (releaseTitle != null) {
      final match = RegExp(r'Build\s+(\d+)', caseSensitive: false).firstMatch(releaseTitle);
      if (match != null) {
        final parsed = int.tryParse(match.group(1)!);
        if (parsed != null) return normalizeBuildNumber(parsed);
      }
    }
    return null;
  }

  /// Normalizes Flutter's `--split-per-abi` versionCode offset (e.g. `1057` armv7,
  /// `2057` arm64-v8a, `4057` x86_64) back to the base `pubspec.yaml` build number (`57`).
  static int normalizeBuildNumber(int rawBuild) {
    if (rawBuild >= 1000 && rawBuild < 10000) {
      return rawBuild % 1000;
    }
    return rawBuild;
  }

  /// Channel-aware comparison:
  /// - When [betaEnrolled] is `true`, Beta builds are ranked normally (`2.9.0-beta.1` > `2.8.8`).
  /// - When [betaEnrolled] is `false` (e.g. after opting out / on Rollback), any local Beta
  ///   (`-beta` / `-dev`) build is always treated as lower than any Stable release so Stable
  ///   installs like a newer update.
  static int compareVersionsForChannel(
    String remote,
    String local, {
    required bool betaEnrolled,
  }) {
    final cleanRemote = remote.replaceAll(RegExp(r'^[vV]'), '').split('+').first.trim();
    final cleanLocal = local.replaceAll(RegExp(r'^[vV]'), '').split('+').first.trim();
    final remoteIsPre = cleanRemote.contains('-');
    final localIsPre = cleanLocal.contains('-');

    if (!betaEnrolled && localIsPre && !remoteIsPre) {
      return 1;
    }
    if (!betaEnrolled && remoteIsPre && !localIsPre) {
      return -1;
    }
    return compareVersions(remote, local);
  }

  /// Compares [remote] version against [local] version using SemVer pre-release ordering:
  /// `2.9.0` (stable) > `2.9.0-beta.2` > `2.9.0-beta.1` > `2.8.8`.
  /// If core and pre-release match and both inputs include `+build`, compares build numbers.
  static int compareVersions(String remote, String local) {
    final remoteTrim = remote.replaceAll(RegExp(r'^[vV]'), '').trim();
    final localTrim = local.replaceAll(RegExp(r'^[vV]'), '').trim();

    final remoteBuild = remoteTrim.contains('+') ? int.tryParse(remoteTrim.split('+').last.trim()) : null;
    final localBuild = localTrim.contains('+') ? int.tryParse(localTrim.split('+').last.trim()) : null;

    final cleanRemote = remoteTrim.split('+').first.trim();
    final cleanLocal = localTrim.split('+').first.trim();

    final rHyphen = cleanRemote.indexOf('-');
    final lHyphen = cleanLocal.indexOf('-');

    final rCoreStr = rHyphen >= 0 ? cleanRemote.substring(0, rHyphen) : cleanRemote;
    final lCoreStr = lHyphen >= 0 ? cleanLocal.substring(0, lHyphen) : cleanLocal;
    final rPreStr = rHyphen >= 0 ? cleanRemote.substring(rHyphen + 1) : '';
    final lPreStr = lHyphen >= 0 ? cleanLocal.substring(lHyphen + 1) : '';

    final rCore = rCoreStr.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final lCore = lCoreStr.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    final maxCoreLen = rCore.length > lCore.length ? rCore.length : lCore.length;
    for (int i = 0; i < maxCoreLen; i++) {
      final rVal = i < rCore.length ? rCore[i] : 0;
      final lVal = i < lCore.length ? lCore[i] : 0;
      if (rVal > lVal) return 1;
      if (rVal < lVal) return -1;
    }

    if (rPreStr.isNotEmpty || lPreStr.isNotEmpty) {
      if (rPreStr.isEmpty && lPreStr.isNotEmpty) return 1;
      if (rPreStr.isNotEmpty && lPreStr.isEmpty) return -1;

      final rPreParts = rPreStr.split(RegExp(r'[._-]'));
      final lPreParts = lPreStr.split(RegExp(r'[._-]'));
      final maxPreLen = rPreParts.length > lPreParts.length ? rPreParts.length : lPreParts.length;
      for (int i = 0; i < maxPreLen; i++) {
        if (i >= rPreParts.length) return -1;
        if (i >= lPreParts.length) return 1;
        final rNum = int.tryParse(rPreParts[i]);
        final lNum = int.tryParse(lPreParts[i]);
        if (rNum != null && lNum != null) {
          if (rNum > lNum) return 1;
          if (rNum < lNum) return -1;
        } else {
          final cmp = rPreParts[i].compareTo(lPreParts[i]);
          if (cmp != 0) return cmp > 0 ? 1 : -1;
        }
      }
    }

    if (remoteBuild != null && localBuild != null) {
      if (remoteBuild > localBuild) return 1;
      if (remoteBuild < localBuild) return -1;
    }
    return 0;
  }

  /// Picks the highest-version non-draft GitHub release matching channel policy.
  /// Pre-releases are skipped unless [betaEnrolled] is true.
  static Map<String, dynamic>? selectTargetRelease(
    List<dynamic> releases, {
    required bool betaEnrolled,
  }) {
    Map<String, dynamic>? best;
    for (final item in releases) {
      if (item is! Map<String, dynamic>) continue;
      if (item['draft'] == true) continue;
      final isPre = item['prerelease'] == true;
      if (isPre && !betaEnrolled) continue;

      if (best == null) {
        best = item;
        continue;
      }

      final tagA = (item['tag_name'] as String?) ?? '';
      final tagB = (best['tag_name'] as String?) ?? '';
      final verCmp = compareVersions(tagA, tagB);
      if (verCmp > 0) {
        best = item;
      } else if (verCmp == 0) {
        final buildA = extractBuildNumber(tagA, item['name'] as String?) ?? 0;
        final buildB = extractBuildNumber(tagB, best['name'] as String?) ?? 0;
        if (buildA > buildB) {
          best = item;
        }
      }
    }
    return best;
  }

  /// Determines whether an update is available by evaluating Semantic Versioning,
  /// build numbers, and channel enrollment.
  /// Beta pre-releases never trigger an update unless [betaEnrolled] is true.
  static bool isUpdateAvailable({
    required String remoteTag,
    required String localVersion,
    required String localBuildNumber,
    required DateTime? remotePublishedAt,
    DateTime? localBuildDate,
    String? releaseTitle,
    bool isPrerelease = false,
    bool betaEnrolled = false,
  }) {
    if (isPrerelease && !betaEnrolled) {
      return false;
    }

    // 1. Semantic Version comparison (when opted out of Beta, any Stable outranks local Beta)
    final semVerComparison = compareVersionsForChannel(
      remoteTag,
      localVersion,
      betaEnrolled: betaEnrolled,
    );
    if (semVerComparison > 0) return true;
    if (semVerComparison < 0) return false;

    // 2. If SemVer versions are identical, compare normalized build numbers
    final remoteBuild = extractBuildNumber(remoteTag, releaseTitle);
    final rawLocalBuild = int.tryParse(localBuildNumber);
    final localBuild = rawLocalBuild != null ? normalizeBuildNumber(rawLocalBuild) : null;
    if (remoteBuild != null && localBuild != null) {
      if (remoteBuild > localBuild) return true;
      if (remoteBuild <= localBuild) return false;
    }

    // 3. If an explicit localBuildDate is passed (e.g. unit tests or custom CI),
    // check if remote was published after local build date (+10 min buffer)
    if (localBuildDate != null && remotePublishedAt != null) {
      if (remotePublishedAt.isAfter(localBuildDate.add(const Duration(minutes: 10)))) {
        return true;
      }
    }

    // 4. Default: identical versions with no newer build are already up-to-date
    return false;
  }

  /// Legacy helper for backwards compatibility
  static bool isNewerVersion(String remote, String local) {
    return compareVersions(remote, local) > 0;
  }

  static String _detectDeviceAbi() {
    try {
      final abi = Abi.current();
      if (abi == Abi.androidArm64) return 'arm64';
      if (abi == Abi.androidArm) return 'armv7';
      if (abi == Abi.androidX64) return 'x86_64';
    } catch (_) {}
    return 'arm64'; // Default to arm64-v8a for modern Android
  }

  Future<AppUpdateInfo?> checkForUpdate({bool? betaEnrolled}) async {
    if (_isChecking) return null;
    _isChecking = true;

    final isBeta = betaEnrolled ?? SettingsService.instance.betaEnrolled;
    try {
      return await _fetchReleaseInfo(useBetaFeed: isBeta, betaEnrolled: isBeta);
    } catch (e) {
      debugPrint('Check for update error: $e');
      return null;
    } finally {
      _isChecking = false;
    }
  }

  /// Fetches the latest Stable (`/releases/latest`) release for Rollback to Stable.
  Future<AppUpdateInfo?> fetchLatestStableRelease() async {
    try {
      return await _fetchReleaseInfo(useBetaFeed: false, betaEnrolled: false);
    } catch (e) {
      debugPrint('Fetch stable release error: $e');
      return null;
    }
  }

  Future<AppUpdateInfo?> _fetchReleaseInfo({
    required bool useBetaFeed,
    required bool betaEnrolled,
  }) async {
    final packageInfo = await PackageInfo.fromPlatform();
    final currentVersion = packageInfo.version;
    final currentBuildNumber = packageInfo.buildNumber;

    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 8);
    final uri = Uri.parse(useBetaFeed ? _allReleasesApiUrl : _latestStableApiUrl);
    final request = await client.getUrl(uri);
    request.headers.set('User-Agent', 'AeroFiles-Android-App');
    request.headers.set('Accept', 'application/vnd.github.v3+json');

    final response = await request.close();
    if (response.statusCode != 200) {
      client.close();
      return null;
    }

    final body = await response.transform(utf8.decoder).join();
    client.close();

    final decoded = jsonDecode(body);
    final Map<String, dynamic>? json;
    if (useBetaFeed && decoded is List<dynamic>) {
      json = selectTargetRelease(decoded, betaEnrolled: betaEnrolled);
    } else if (decoded is Map<String, dynamic>) {
      json = decoded;
    } else {
      json = null;
    }
    if (json == null) return null;

    final rawTag = (json['tag_name'] as String?) ?? '';
    final releaseTitle = (json['name'] as String?) ?? 'AeroFiles Update';
    final releaseNotes = (json['body'] as String?) ?? '';
    final isPrerelease = json['prerelease'] == true;
    final assets = (json['assets'] as List<dynamic>?) ?? [];
    final publishedAtStr = json['published_at'] as String?;
    final publishedAt = publishedAtStr != null ? DateTime.tryParse(publishedAtStr) : null;

    // Select best APK asset matching device architecture
    final targetAbi = _detectDeviceAbi();
    String apkUrl = '';
    int apkSize = 0;

    // 1. Try matching target ABI (e.g. AeroFiles-arm64-v8a.apk)
    for (final asset in assets) {
      final name = (asset['name'] as String?) ?? '';
      if (name.toLowerCase().endsWith('.apk') && name.toLowerCase().contains(targetAbi)) {
        apkUrl = (asset['browser_download_url'] as String?) ?? '';
        apkSize = (asset['size'] as int?) ?? 0;
        break;
      }
    }

    // 2. Try universal AeroFiles.apk
    if (apkUrl.isEmpty) {
      for (final asset in assets) {
        final name = (asset['name'] as String?) ?? '';
        final lower = name.toLowerCase();
        if (lower.endsWith('.apk') && !lower.contains('armv7') && !lower.contains('x86')) {
          apkUrl = (asset['browser_download_url'] as String?) ?? '';
          apkSize = (asset['size'] as int?) ?? 0;
          break;
        }
      }
    }

    // 3. Fallback to any APK
    if (apkUrl.isEmpty) {
      for (final asset in assets) {
        final name = (asset['name'] as String?) ?? '';
        if (name.toLowerCase().endsWith('.apk')) {
          apkUrl = (asset['browser_download_url'] as String?) ?? '';
          apkSize = (asset['size'] as int?) ?? 0;
          break;
        }
      }
    }

    final hasUpdate = isUpdateAvailable(
          remoteTag: rawTag,
          localVersion: currentVersion,
          localBuildNumber: currentBuildNumber,
          remotePublishedAt: publishedAt,
          releaseTitle: releaseTitle,
          isPrerelease: isPrerelease,
          betaEnrolled: betaEnrolled,
        ) &&
        apkUrl.isNotEmpty;

    final rawCurrentBuild = int.tryParse(currentBuildNumber);
    final normalizedCurrentBuild =
        rawCurrentBuild != null ? normalizeBuildNumber(rawCurrentBuild) : null;
    final remoteBuild = extractBuildNumber(rawTag, releaseTitle);

    return AppUpdateInfo(
      currentVersion: currentVersion,
      latestVersion: rawTag.replaceAll(RegExp(r'^[vV]'), ''),
      releaseTitle: releaseTitle,
      releaseNotes: releaseNotes,
      apkUrl: apkUrl,
      apkSize: apkSize,
      hasUpdate: hasUpdate,
      publishedAt: publishedAt,
      isPrerelease: isPrerelease,
      remoteBuildNumber: remoteBuild,
      currentBuildNumber: normalizedCurrentBuild,
    );
  }

  Future<void> installApk(File apkFile) async {
    try {
      if (Platform.isAndroid) {
        final status = await Permission.requestInstallPackages.status;
        if (!status.isGranted) {
          await Permission.requestInstallPackages.request();
        }
      }
      await OpenFilex.open(
        apkFile.path,
        type: 'application/vnd.android.package-archive',
      );
    } catch (e) {
      debugPrint('Error installing APK: $e');
    }
  }

  void promptUpdate(BuildContext context, AppUpdateInfo info) {
    if (_isDialogShowing) return;
    if (!info.hasUpdate) return;
    if (info.isPrerelease && !SettingsService.instance.betaEnrolled) return;
    _isDialogShowing = true;

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isBeta = info.isPrerelease;
    final accentColor = isBeta ? AppleColors.systemOrange : AppleColors.systemBlue;

    showCupertinoDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => CupertinoAlertDialog(
        title: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              isBeta ? CupertinoIcons.exclamationmark_triangle_fill : CupertinoIcons.arrow_down_circle_fill,
              color: accentColor,
              size: 22,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                isBeta ? 'Beta Update Available' : 'Update Available',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: isDark ? AppleColors.darkElevated : AppleColors.lightElevated,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        info.currentVersion != info.latestVersion
                            ? 'v${info.currentVersion}  ➔  v${info.latestVersion}'
                            : 'v${info.latestVersion}  (New Build)',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: accentColor,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                  if (isBeta) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                      decoration: BoxDecoration(
                        color: AppleColors.systemOrange.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppleColors.systemOrange, width: 0.8),
                      ),
                      child: const Text(
                        'BETA',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: AppleColors.systemOrange,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (isBeta) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: AppleColors.systemOrange.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppleColors.systemOrange.withValues(alpha: 0.45), width: 0.7),
                  ),
                  child: Text(
                    'Pre-release Beta build from dev testing. May include experimental changes or extra diagnostics. You can rollback to Stable anytime in Settings.',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: isDark ? const Color(0xFFFFD180) : const Color(0xFF9C5700),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              if (info.apkSize > 0)
                Text(
                  'Download size: ${(info.apkSize / (1024 * 1024)).toStringAsFixed(1)} MB',
                  style: TextStyle(
                    color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                    fontSize: 12,
                  ),
                ),
              const SizedBox(height: 12),
              if (info.releaseNotes.isNotEmpty)
                Container(
                  constraints: const BoxConstraints(maxHeight: 140),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: isDark ? AppleColors.pureBlack : AppleColors.lightCard,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
                      width: 0.5,
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: Text(
                      info.releaseNotes,
                      style: TextStyle(
                        fontSize: 12,
                        color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('Later'),
            onPressed: () => Navigator.pop(ctx),
          ),
          if (isBeta)
            CupertinoDialogAction(
              isDestructiveAction: true,
              child: const Text('Rollback to Stable'),
              onPressed: () {
                Navigator.pop(ctx);
                promptRollbackToStable(context);
              },
            ),
          CupertinoDialogAction(
            isDefaultAction: true,
            child: Text(isBeta ? 'Install Beta' : 'Update Now'),
            onPressed: () {
              Navigator.pop(ctx);
              _startDownloadAndInstall(context, info);
            },
          ),
        ],
      ),
    ).whenComplete(() {
      _isDialogShowing = false;
    });
  }

  /// Confirmation alert shown before enrolling the device in Beta (`dev`) updates.
  Future<bool> showBetaEnrollmentDialog(BuildContext context) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.exclamationmark_triangle_fill, color: AppleColors.systemOrange, size: 20),
            SizedBox(width: 6),
            Flexible(child: Text('Join Beta Program?')),
          ],
        ),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppleColors.systemOrange.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppleColors.systemOrange.withValues(alpha: 0.45), width: 0.7),
                ),
                child: Text(
                  'Beta builds come from the dev branch before public release and may contain experimental features or extra diagnostic logging.',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark ? const Color(0xFFFFD180) : const Color(0xFF9C5700),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                '• Only enrolled devices see Beta updates.\n'
                '• Production users remain on Stable.\n'
                '• You can use Rollback to Stable anytime in Settings.',
                style: TextStyle(fontSize: 12.5, height: 1.4),
              ),
            ],
          ),
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            child: const Text('Enroll in Beta'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  /// Unenrolls from Beta, compares with `betaEnrolled = false` (treating any installed Beta as
  /// lower than Stable), and automatically downloads & launches the Stable APK installer.
  Future<void> promptRollbackToStable(BuildContext context) async {
    final confirm = await showCupertinoDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.arrow_uturn_left_circle_fill, color: AppleColors.systemOrange, size: 20),
            SizedBox(width: 6),
            Flexible(child: Text('Rollback to Stable?')),
          ],
        ),
        content: const Padding(
          padding: EdgeInsets.only(top: 10),
          child: Text(
            'This will opt out of Beta updates and download & install the latest Stable release automatically.',
            style: TextStyle(fontSize: 13),
          ),
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            child: const Text('Rollback'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    // 1. Disable Beta first so channel-aware comparison ranks Stable above any installed Beta.
    await SettingsService.instance.setBetaEnrolled(false);
    if (!context.mounted) return;

    showCupertinoDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const CupertinoAlertDialog(
        title: Text('Checking Stable Release'),
        content: Padding(
          padding: EdgeInsets.only(top: 14),
          child: CupertinoActivityIndicator(radius: 12),
        ),
      ),
    );

    final stable = await fetchLatestStableRelease();
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();

    if (stable == null || stable.apkUrl.isEmpty) {
      await showCupertinoDialog(
        context: context,
        builder: (ctx) => CupertinoAlertDialog(
          title: const Text('Beta Disabled'),
          content: const Padding(
            padding: EdgeInsets.only(top: 10),
            child: Text(
              'You are opted out of Beta builds, but the Stable release could not be fetched right now. Check your network and try again.',
              style: TextStyle(fontSize: 13),
            ),
          ),
          actions: [
            CupertinoDialogAction(
              child: const Text('OK'),
              onPressed: () => Navigator.pop(ctx),
            ),
          ],
        ),
      );
      return;
    }

    // Re-evaluate against Stable with betaEnrolled = false:
    // if running a Beta build OR Stable is newer, auto-download and install immediately.
    final isRunningBeta = stable.currentVersion.contains('-');
    final needsStableInstall = isRunningBeta ||
        compareVersionsForChannel(
              stable.latestVersion,
              stable.currentVersion,
              betaEnrolled: false,
            ) >
            0 ||
        (stable.remoteBuildNumber != null &&
            stable.currentBuildNumber != null &&
            stable.remoteBuildNumber! > stable.currentBuildNumber!);

    if (!needsStableInstall) {
      await showCupertinoDialog(
        context: context,
        builder: (ctx) => CupertinoAlertDialog(
          title: const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(CupertinoIcons.checkmark_circle_fill, color: AppleColors.systemGreen, size: 22),
              SizedBox(width: 8),
              Flexible(child: Text('Already on Stable')),
            ],
          ),
          content: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              'Beta enrollment is now OFF. You are already running Stable v${stable.currentVersion} (Build ${stable.currentBuildNumber ?? ''}).',
              style: const TextStyle(fontSize: 13),
            ),
          ),
          actions: [
            CupertinoDialogAction(
              child: const Text('OK'),
              onPressed: () => Navigator.pop(ctx),
            ),
          ],
        ),
      );
      return;
    }

    // Auto-download Stable APK to Downloads (so uninstall fallback is preserved if OS blocks downgrade)
    // and immediately launch the Android package installer.
    _startDownloadAndInstall(context, stable, saveToDownloads: true);
  }

  void _startDownloadAndInstall(
    BuildContext context,
    AppUpdateInfo info, {
    bool saveOnly = false,
    bool saveToDownloads = false,
  }) {
    showCupertinoDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _DownloadProgressDialog(
        info: info,
        saveOnly: saveOnly,
        saveToDownloads: saveToDownloads,
      ),
    );
  }

  void showUpToDateDialog(BuildContext context, String version, {bool? betaEnrolled}) {
    final isBeta = betaEnrolled ?? SettingsService.instance.betaEnrolled;
    showCupertinoDialog(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(CupertinoIcons.checkmark_circle_fill, color: AppleColors.systemGreen, size: 22),
            SizedBox(width: 8),
            Flexible(child: Text('Up to Date')),
          ],
        ),
        content: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            'AeroFiles v$version is currently the newest version available on the ${isBeta ? 'Beta' : 'Stable'} channel.',
            style: const TextStyle(fontSize: 13),
          ),
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('OK'),
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
      ),
    );
  }
}

class _DownloadProgressDialog extends StatefulWidget {
  final AppUpdateInfo info;
  final bool saveOnly;
  final bool saveToDownloads;

  const _DownloadProgressDialog({
    required this.info,
    this.saveOnly = false,
    this.saveToDownloads = false,
  });

  @override
  State<_DownloadProgressDialog> createState() => _DownloadProgressDialogState();
}

class _DownloadProgressDialogState extends State<_DownloadProgressDialog> {
  double _progress = 0.0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  bool _isInstalling = false;
  String? _errorMessage;
  HttpClient? _client;
  IOSink? _fileSink;
  File? _targetFile;
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    _startDownload();
  }

  Future<File> _resolveTargetFile() async {
    if ((widget.saveOnly || widget.saveToDownloads) && Platform.isAndroid) {
      const candidates = ['/storage/emulated/0/Download', '/storage/emulated/0/Downloads'];
      for (final dirPath in candidates) {
        final dir = Directory(dirPath);
        if (await dir.exists()) {
          final prefix = widget.saveToDownloads || widget.saveOnly ? 'AeroFiles_Stable' : 'AeroFiles';
          return File('$dirPath/${prefix}_v${widget.info.latestVersion}.apk');
        }
      }
    }
    final tempDir = await getTemporaryDirectory();
    return File('${tempDir.path}/AeroFiles_v${widget.info.latestVersion}.apk');
  }

  Future<void> _startDownload() async {
    try {
      final file = await _resolveTargetFile();
      _targetFile = file;

      if (await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }

      _client = HttpClient();
      _client!.autoUncompress = true;
      final request = await _client!.getUrl(Uri.parse(widget.info.apkUrl));
      request.headers.set('User-Agent', 'AeroFiles-Android-App');
      final response = await request.close();

      if (response.statusCode != 200 && response.statusCode != 206) {
        if (mounted) {
          setState(() => _errorMessage = 'Failed to download (HTTP ${response.statusCode})');
        }
        return;
      }

      _totalBytes = response.contentLength > 0 ? response.contentLength : widget.info.apkSize;
      _fileSink = file.openWrite();

      await for (final chunk in response) {
        if (_cancelled) break;
        _fileSink!.add(chunk);
        _downloadedBytes += chunk.length;
        if (mounted) {
          setState(() {
            _progress = _totalBytes > 0 ? (_downloadedBytes / _totalBytes).clamp(0.0, 1.0) : 0.0;
          });
        }
      }

      await _fileSink?.flush();
      await _fileSink?.close();
      _fileSink = null;

      if (_cancelled) {
        if (await file.exists()) await file.delete();
        return;
      }

      if (widget.saveOnly) {
        if (!mounted) return;
        Navigator.pop(context);
        showCupertinoDialog(
          context: context,
          builder: (ctx) => CupertinoAlertDialog(
            title: const Text('Stable APK Saved'),
            content: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'Saved to:\n${file.path}\n\nUninstall AeroFiles Beta, then tap this file in your Files/Downloads app to install Stable.',
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
            actions: [
              CupertinoDialogAction(
                child: const Text('OK'),
                onPressed: () => Navigator.pop(ctx),
              ),
            ],
          ),
        );
        return;
      }

      if (mounted) {
        setState(() => _isInstalling = true);
      }

      await AppUpdateService.instance.installApk(file);

      if (mounted) {
        Navigator.pop(context);
      }
    } catch (e) {
      if (!_cancelled && mounted) {
        setState(() => _errorMessage = 'Download error: $e');
      }
    }
  }

  void _cancel() {
    _cancelled = true;
    _client?.close(force: true);
    _fileSink?.close();
    if (_targetFile != null && _targetFile!.existsSync()) {
      try {
        _targetFile!.deleteSync();
      } catch (_) {}
    }
    Navigator.pop(context);
  }

  @override
  void dispose() {
    _client?.close(force: true);
    _fileSink?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (_errorMessage != null) {
      return CupertinoAlertDialog(
        title: const Text('Download Failed'),
        content: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(_errorMessage!, style: const TextStyle(fontSize: 12)),
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('Close'),
            onPressed: () => Navigator.pop(context),
          ),
        ],
      );
    }

    return CupertinoAlertDialog(
      title: Text(_isInstalling
          ? 'Launching Installer'
          : (widget.saveOnly ? 'Saving Stable APK' : 'Downloading Update')),
      content: Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: _isInstalling ? null : _progress,
                backgroundColor: isDark ? AppleColors.darkElevated : AppleColors.lightElevated,
                valueColor: const AlwaysStoppedAnimation<Color>(AppleColors.systemBlue),
                minHeight: 6,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _isInstalling
                  ? 'Please confirm the install prompt...'
                  : '${(_downloadedBytes / (1024 * 1024)).toStringAsFixed(1)} MB / ${(_totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB (${(_progress * 100).toInt()}%)',
              style: TextStyle(
                color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (!_isInstalling)
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: _cancel,
            child: const Text('Cancel'),
          ),
      ],
    );
  }
}
