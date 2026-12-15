import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../models/storage_info.dart';
import '../../services/storage_analyzer_service.dart';
import '../../services/storage_cleanup_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/apple_card.dart';
import '../../services/whatsapp_sent_service.dart';
import 'whatsapp_sent_screen.dart';

/// Lets the user review and remove cache and temp files. Pops with true if anything was cleaned.
class StorageCleanupScreen extends StatefulWidget {
  final String rootPath;

  const StorageCleanupScreen({super.key, required this.rootPath});

  @override
  State<StorageCleanupScreen> createState() => _StorageCleanupScreenState();
}

class _StorageCleanupScreenState extends State<StorageCleanupScreen> {
  final _cleanup = StorageCleanupService();
  final _selected = {...StorageCleanupService.defaultSelection};
  CleanupScan? _scan;
  int? _whatsAppBytes;
  bool _busy = false;
  bool _changed = false;

  static const _details = {
    CleanupCategory.appCache: (
      'AeroFiles Cache',
      'Video thumbnails and temporary copies made by this app',
      CupertinoIcons.folder_fill,
      AppleColors.systemBlue,
    ),
    CleanupCategory.thumbnails: (
      'Gallery Thumbnails',
      'Small previews; Android creates them again when needed',
      CupertinoIcons.photo_fill,
      AppleColors.systemPink,
    ),
    CleanupCategory.tempFiles: (
      'Temp Files & Failed Downloads',
      'Temp files over 1 day old, unfinished downloads over 7 days old',
      CupertinoIcons.clock_fill,
      AppleColors.systemOrange,
    ),
    CleanupCategory.logFiles: (
      'Log Files',
      'Not selected by default, in case you saved some on purpose',
      CupertinoIcons.doc_text_fill,
      AppleColors.systemIndigo,
    ),
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final scan = await _cleanup.scan(widget.rootPath);
    if (mounted) setState(() => _scan = scan);
    final sent = await WhatsAppSentService().scan(widget.rootPath);
    final bytes = sent.values.expand((items) => items).fold<int>(0, (sum, n) => sum + n.size);
    if (mounted) setState(() => _whatsAppBytes = bytes);
  }

  Set<CleanupCategory> get _toClean =>
      _selected.where((c) => _scan?[c]?.isNotEmpty ?? false).toSet();

  Future<void> _clean() async {
    final scan = _scan!;
    final categories = _toClean;
    final count = categories.fold<int>(0, (sum, c) => sum + scan[c]!.length);
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: Text('Delete $count ${count == 1 ? 'file' : 'files'}?'),
        content: Text(
          '${categories.map((c) => _details[c]!.$1).join('\n')}\n\n'
          'This frees ${StorageInfo.formatBytes(scan.bytesIn(categories))}. These files are deleted '
          'permanently and do not go to the Recycle Bin.',
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            child: const Text('Delete'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    final result = await _cleanup.clean(scan, categories);
    _changed = _changed || result.deletedCount > 0;
    await _load();
    if (!mounted) return;
    setState(() => _busy = false);
    final freed = 'Freed ${StorageInfo.formatBytes(result.freedBytes)}';
    AeroToast.show(
      context,
      message: result.failedCount == 0
          ? freed
          : '$freed. ${result.failedCount} files could not be deleted',
      tone: result.failedCount == 0 ? AeroToastTone.success : AeroToastTone.warning,
    );
  }

  Future<void> _clearOtherApps() async {
    setState(() => _busy = true);
    final analyzer = StorageAnalyzerService();
    final before = (await analyzer.getHardwareStorage(path: widget.rootPath))['free']!;
    final result = await _cleanup.clearOtherAppsCache();
    final after = (await analyzer.getHardwareStorage(path: widget.rootPath))['free']!;
    if (!mounted) return;
    setState(() => _busy = false);

    final freed = after - before;
    switch (result) {
      case AppCacheClearResult.cleared || AppCacheClearResult.partial when freed > 1024 * 1024:
        _changed = true;
        AeroToast.show(
          context,
          message: 'App cache cleared, about ${StorageInfo.formatBytes(freed)} freed',
          tone: AeroToastTone.success,
        );
      case AppCacheClearResult.cleared:
        AeroToast.show(
          context,
          message: 'Done. Other apps had almost no shared cache to clear',
          tone: AeroToastTone.success,
        );
      case AppCacheClearResult.cancelled:
        break;
      case AppCacheClearResult.noPermission:
        AeroToast.show(
          context,
          message: 'Allow "All files access" for AeroFiles first',
          tone: AeroToastTone.warning,
        );
      case AppCacheClearResult.partial ||
            AppCacheClearResult.blocked ||
            AppCacheClearResult.unsupported:
        await _offerSettings();
    }
  }

  Future<void> _offerSettings() async {
    final open = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Text('Your Phone Did Not Allow This'),
        content: const Text(
          'This phone does not let AeroFiles clear other apps\' cache in one go.\n\n'
          'You can do it in Settings: open Apps, choose an app, then Storage, then Clear Cache.',
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('Close'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            child: const Text('Open Settings'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    if (open == true && mounted) await _openSettings();
  }

  Future<void> _openWhatsApp() async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => WhatsAppSentScreen(rootPath: widget.rootPath)),
    );
    if (changed == true && mounted) {
      _changed = true;
      await _load();
    }
  }

  Future<void> _openSettings() async {
    final opened = await _cleanup.openStorageSettings();
    if (!opened && mounted) {
      AeroToast.show(context, message: 'Could not open storage settings', tone: AeroToastTone.error);
    }
  }

  void _showFiles(CleanupCategory category) {
    final files = _scan![category]!;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? AppleColors.darkCard : AppleColors.lightCard,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '${_details[category]!.$1} (${files.length})',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                ),
              ),
              Expanded(
                child: ListView.builder(
                  itemCount: files.length,
                  itemBuilder: (_, i) => ListTile(
                    dense: true,
                    title: Text(p.basename(files[i].path), maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      p.dirname(files[i].path),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: AppleColors.textSecondary, fontSize: 11),
                    ),
                    trailing: Text(
                      StorageInfo.formatBytes(files[i].size),
                      style: const TextStyle(color: AppleColors.textSecondary, fontSize: 12),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required Widget trailing,
    VoidCallback? onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: AppleCard(
        onTap: onTap,
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: color, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                  const SizedBox(height: 2),
                  Text(subtitle, style: const TextStyle(color: AppleColors.textSecondary, fontSize: 12)),
                ],
              ),
            ),
            const SizedBox(width: 8),
            trailing,
          ],
        ),
      ),
    );
  }

  Widget _categoryRow(CleanupCategory category) {
    final (title, subtitle, icon, color) = _details[category]!;
    final isEmpty = _scan![category]!.isEmpty;
    return _row(
      icon: icon,
      color: color,
      title: title,
      subtitle: subtitle,
      onTap: isEmpty ? null : () => _showFiles(category),
      trailing: isEmpty
          ? const Text('0 B', style: TextStyle(color: AppleColors.textSecondary, fontSize: 13))
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  StorageInfo.formatBytes(_scan!.bytesOf(category)),
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                Checkbox(
                  value: _selected.contains(category),
                  activeColor: AppleColors.systemBlue,
                  onChanged: _busy
                      ? null
                      : (on) => setState(
                          () => on! ? _selected.add(category) : _selected.remove(category)),
                ),
              ],
            ),
    );
  }

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 10),
        child: Text(
          text,
          style: const TextStyle(
            color: AppleColors.textSecondary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scan = _scan;
    const chevron = Icon(CupertinoIcons.chevron_right, size: 14, color: AppleColors.textTertiary);

    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        appBar: AppBar(title: const Text('Cleanup')),
        bottomNavigationBar: scan == null
            ? null
            : SafeArea(
                minimum: const EdgeInsets.all(16),
                child: CupertinoButton(
                  color: AppleColors.systemBlue,
                  borderRadius: BorderRadius.circular(14),
                  onPressed: _busy || _toClean.isEmpty ? null : _clean,
                  child: _busy
                      ? const CupertinoActivityIndicator()
                      : Text(
                          _toClean.isEmpty
                              ? 'Nothing to Clean'
                              : 'Clean ${StorageInfo.formatBytes(scan.bytesIn(_toClean))}',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                        ),
                ),
              ),
        body: scan == null
            ? const Center(child: CupertinoActivityIndicator(radius: 16))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _sectionTitle('Cache & Temp Files'),
                  ...CleanupCategory.values.map(_categoryRow),
                  const SizedBox(height: 16),
                  _sectionTitle('Other Apps'),
                  _row(
                    icon: CupertinoIcons.paperplane_fill,
                    color: AppleColors.systemGreen,
                    title: 'WhatsApp Sent Items',
                    subtitle: 'Choose sent images, videos, documents and audio to delete',
                    onTap: _busy ? null : _openWhatsApp,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_whatsAppBytes != null)
                          Text(
                            StorageInfo.formatBytes(_whatsAppBytes!),
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                          ),
                        const SizedBox(width: 8),
                        chevron,
                      ],
                    ),
                  ),
                  _row(
                    icon: CupertinoIcons.square_grid_2x2_fill,
                    color: AppleColors.systemPurple,
                    title: 'Clear App Cache',
                    subtitle: 'Cache other apps keep in shared storage. Android asks you to confirm.',
                    onTap: _busy ? null : _clearOtherApps,
                    trailing: chevron,
                  ),
                  _row(
                    icon: CupertinoIcons.gear_alt_fill,
                    color: AppleColors.systemTeal,
                    title: 'Phone Storage Settings',
                    subtitle: 'Android only lets you clear an app\'s private cache from here',
                    onTap: _openSettings,
                    trailing: chevron,
                  ),
                ],
              ),
      ),
    );
  }
}
