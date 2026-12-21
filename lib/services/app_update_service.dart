import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import '../theme/apple_theme.dart';
import '../widgets/aero_dialog.dart';
import 'file_operation_service.dart';
import 'recycle_bin_service.dart';
import 'settings_service.dart';
import 'vfs/local_vfs.dart';

class AppUpdateInfo {
  final String currentVersion;
  final String latestVersion;
  final String releaseTitle;
  final String releaseNotes;
  final String apkUrl;
  final int apkSize;

  /// SHA-256 GitHub reports for the APK, in hex. Empty if it reports none.
  final String apkSha256;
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
    this.apkSha256 = '',
    required this.hasUpdate,
    this.publishedAt,
    this.isPrerelease = false,
    this.remoteBuildNumber,
    this.currentBuildNumber,
  });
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
  /// Forward Stable builds (`remoteBuild > localBuild`) override any installed Beta builds.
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

    final remoteBuild = extractBuildNumber(remoteTag, releaseTitle);
    final rawLocalBuild = int.tryParse(localBuildNumber);
    final localBuild = rawLocalBuild != null ? normalizeBuildNumber(rawLocalBuild) : null;

    // 1. If opted out while running a `-beta` build, only promote once a forward Stable
    //    build (`remoteBuild > localBuild`) is released so Android never hits a downgrade failure.
    final localIsBeta = localVersion.contains('-');
    if (!betaEnrolled && localIsBeta && !isPrerelease) {
      if (remoteBuild != null && localBuild != null) {
        return remoteBuild > localBuild;
      }
    }

    // 2. Semantic Version comparison
    final semVerComparison = compareVersions(remoteTag, localVersion);
    if (semVerComparison > 0) return true;
    if (semVerComparison < 0) return false;

    // 3. If SemVer versions are identical, compare normalized build numbers
    if (remoteBuild != null && localBuild != null) {
      if (remoteBuild > localBuild) return true;
      if (remoteBuild <= localBuild) return false;
    }

    // 4. If an explicit localBuildDate is passed (e.g. unit tests or custom CI),
    // check if remote was published after local build date (+10 min buffer)
    if (localBuildDate != null && remotePublishedAt != null) {
      if (remotePublishedAt.isAfter(localBuildDate.add(const Duration(minutes: 10)))) {
        return true;
      }
    }

    // 5. Default: identical versions with no newer build are already up-to-date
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
    String apkSha256 = '';

    // 1. Try matching target ABI (e.g. AeroFiles-arm64-v8a.apk)
    for (final asset in assets) {
      final name = (asset['name'] as String?) ?? '';
      if (name.toLowerCase().endsWith('.apk') && name.toLowerCase().contains(targetAbi)) {
        apkUrl = (asset['browser_download_url'] as String?) ?? '';
        apkSize = (asset['size'] as int?) ?? 0;
        apkSha256 = sha256Of(asset);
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
          apkSha256 = sha256Of(asset);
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
          apkSha256 = sha256Of(asset);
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
      apkSha256: apkSha256,
      hasUpdate: hasUpdate,
      publishedAt: publishedAt,
      isPrerelease: isPrerelease,
      remoteBuildNumber: remoteBuild,
      currentBuildNumber: normalizedCurrentBuild,
    );
  }

  /// The SHA-256 in a release asset's `digest` ("sha256:..."), or empty.
  @visibleForTesting
  static String sha256Of(dynamic asset) {
    final digest = (asset is Map ? asset['digest'] as String? : null) ?? '';
    return digest.startsWith('sha256:') ? digest.substring(7).toLowerCase() : '';
  }

  /// Null if [file] is the APK the release lists, otherwise what is wrong with it.
  static Future<String?> checkDownload(File file, AppUpdateInfo info) async {
    final size = await file.length();
    if (info.apkSize > 0 && size != info.apkSize) {
      return 'The download is incomplete (${(size / 1048576).toStringAsFixed(1)} of '
          '${(info.apkSize / 1048576).toStringAsFixed(1)} MB). Try again.';
    }
    if (info.apkSha256.isNotEmpty) {
      final actual = (await sha256.bind(file.openRead()).first).toString();
      if (actual != info.apkSha256) return 'The download is damaged. Try again.';
    }
    return null;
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
      builder: (ctx) => AeroDialog(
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
                    'Pre-release Beta build from dev testing. May include experimental changes or extra diagnostics. Turning Beta off in Settings moves back to Stable on the next Stable release (older builds require manual uninstall first).',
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
          AeroDialogAction(
            child: const Text('Later'),
            onPressed: () => Navigator.pop(ctx),
          ),
          AeroDialogAction(
            isDefaultAction: true,
            child: Text(isBeta ? 'Download Beta' : 'Download'),
            onPressed: () {
              Navigator.pop(ctx);
              _startDownload(context, info);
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
      builder: (ctx) => AeroDialog(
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
                '• Turning Beta off keeps your app until the next Stable release overrides it automatically.\n'
                '• Returning to an older Stable build requires manually uninstalling Beta first (export Safe Vault files beforehand).',
                style: TextStyle(fontSize: 12.5, height: 1.4),
              ),
            ],
          ),
        ),
        actions: [
          AeroDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          AeroDialogAction(
            isDefaultAction: true,
            child: const Text('Enroll in Beta'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  void _startDownload(BuildContext context, AppUpdateInfo info) {
    showCupertinoDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _DownloadProgressDialog(info: info),
    );
  }

  void showUpToDateDialog(BuildContext context, String version, {bool? betaEnrolled}) {
    final isBeta = betaEnrolled ?? SettingsService.instance.betaEnrolled;
    showCupertinoDialog(
      context: context,
      builder: (ctx) => AeroDialog(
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
          AeroDialogAction(
            isDefaultAction: true,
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

  const _DownloadProgressDialog({required this.info});

  @override
  State<_DownloadProgressDialog> createState() => _DownloadProgressDialogState();
}

class _DownloadProgressDialogState extends State<_DownloadProgressDialog> {
  double _progress = 0.0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  bool _isReady = false;
  String? _errorMessage;
  HttpClient? _client;
  IOSink? _fileSink;
  File? _targetFile;
  String _fileName = '';
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    _startDownload();
  }

  Future<void> _startDownload() async {
    try {
      // In Download, where the phone's own Files app can open it. AeroFiles does not have the
      // permission to install apps, so that app does it.
      final target = File(p.join(
          await LocalVfs().getDownloadsPath(), 'AeroFiles_v${widget.info.latestVersion}.apk'));
      if (widget.info.apkSha256.isNotEmpty &&
          await target.exists() &&
          await AppUpdateService.checkDownload(target, widget.info) == null) {
        _showReady(target); // Downloaded before, but not installed yet
        return;
      }
      // Has its final name only once it is complete and checked
      final file = File('${target.path}.part');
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

      final problem = await AppUpdateService.checkDownload(file, widget.info);
      if (problem != null) {
        await file.delete().catchError((_) => file);
        if (mounted) setState(() => _errorMessage = problem);
        return;
      }

      await file.rename(target.path);
      _targetFile = null;
      await RecycleBinService.notifyMediaScanner(target.path);
      _showReady(target);
    } catch (e) {
      if (!_cancelled && mounted) {
        setState(() => _errorMessage = 'Download error: $e');
      }
    }
  }

  void _showReady(File file) {
    if (!mounted) return;
    setState(() {
      _isReady = true;
      _fileName = p.basename(file.path);
    });
  }

  Future<void> _openFiles() async {
    final overlayContext = Navigator.of(context, rootNavigator: true).context;
    Navigator.pop(context);
    await FileOperationService.instance.openSystemFiles(overlayContext, downloads: true);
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
      return AeroDialog(
        title: const Text('Download Failed'),
        content: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(_errorMessage!, style: const TextStyle(fontSize: 12)),
        ),
        actions: [
          AeroDialogAction(
            isDefaultAction: true,
            child: const Text('Close'),
            onPressed: () => Navigator.pop(context),
          ),
        ],
      );
    }

    if (_isReady) {
      return AeroDialog(
        title: const Text('Update Downloaded'),
        content: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'The file is complete and checked. Your phone\'s Files app installs it:\n\n'
            '1. Tap Open Files App.\n'
            '2. Tap "$_fileName" in Downloads.\n'
            '3. Tap Install.',
            style: const TextStyle(fontSize: 13),
          ),
        ),
        actions: [
          AeroDialogAction(child: const Text('Later'), onPressed: () => Navigator.pop(context)),
          AeroDialogAction(
            isDefaultAction: true,
            onPressed: _openFiles,
            child: const Text('Open Files App'),
          ),
        ],
      );
    }

    return AeroDialog(
      title: const Text('Downloading Update'),
      content: Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: _progress,
                backgroundColor: isDark ? AppleColors.darkElevated : AppleColors.lightElevated,
                valueColor: const AlwaysStoppedAnimation<Color>(AppleColors.systemBlue),
                minHeight: 6,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '${(_downloadedBytes / (1024 * 1024)).toStringAsFixed(1)} MB / ${(_totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB (${(_progress * 100).toInt()}%)',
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
        AeroDialogAction(
          onPressed: _cancel,
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
