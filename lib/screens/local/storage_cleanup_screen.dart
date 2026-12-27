import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../services/file_review_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/storage_cleanup_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/apple_card.dart';
import '../../services/whatsapp_sent_service.dart';
import '../../widgets/aero_dialog.dart';
import 'file_review_screen.dart';
import 'whatsapp_sent_screen.dart';
import '../../models/file_size.dart';

/// The storage cleaner: cache and temp files to remove in one go, and the user's own files to
/// look through. Pops with true if anything was cleaned.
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
  ReviewScan? _review;
  int? _whatsAppBytes;
  bool _busy = false;
  bool _changed = false;
  bool _isReloading = false;
  late final StreamSubscription<BinChange> _binSub;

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
    // Undo can be tapped after leaving the list it belongs to
    _binSub = RecycleBinService.instance.onChanged.listen((change) {
      if (!change.restored || _busy || _isReloading) return;
      _isReloading = true;
      _load().whenComplete(() => _isReloading = false);
    });
    _load();
  }

  @override
  void dispose() {
    _binSub.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final scan = await _cleanup.scan(widget.rootPath);
    if (mounted) setState(() => _scan = scan);
    final review = await FileReviewService().scan(widget.rootPath);
    if (mounted) setState(() => _review = review);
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
      builder: (ctx) => AeroDialog(
        title: Text('Delete $count ${count == 1 ? 'file' : 'files'}?'),
        content: Text(
          '${categories.map((c) => _details[c]!.$1).join('\n')}\n\n'
          'This frees ${formatBytes(scan.bytesIn(categories), gbDecimals: 1)}. These files are deleted '
          'permanently and do not go to the Recycle Bin.',
        ),
        actions: [
          AeroDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          AeroDialogAction(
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
    final freed = 'Freed ${formatBytes(result.freedBytes, gbDecimals: 1)}';
    AeroToast.show(
      context,
      message: result.failedCount == 0
          ? freed
          : '$freed. ${result.failedCount} files could not be deleted',
      tone: result.failedCount == 0 ? AeroToastTone.success : AeroToastTone.warning,
    );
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

  Future<void> _openReview(ReviewCategory category) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FileReviewScreen(
          rootPath: widget.rootPath,
          category: category,
          items: _review![category]!,
        ),
      ),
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
      clipBehavior: Clip.antiAlias,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kAeroPopupRadius)),
      ),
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
                      formatBytes(files[i].size, gbDecimals: 1),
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
                  formatBytes(_scan!.bytesOf(category), gbDecimals: 1),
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

  Widget _reviewRow(ReviewCategory category, Widget chevron) {
    final (title, subtitle, icon, color) = reviewDetails[category]!;
    final items = _review?[category];
    return _row(
      icon: icon,
      color: color,
      title: title,
      subtitle: subtitle,
      onTap: _busy || items == null || items.isEmpty ? null : () => _openReview(category),
      trailing: items == null
          ? const CupertinoActivityIndicator(radius: 8)
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  items.isEmpty
                      ? 'None'
                      : category == ReviewCategory.emptyFolders
                          ? '${items.length}'
                          : formatBytes(items.fold(0, (sum, n) => sum + n.size), gbDecimals: 1),
                  style: items.isEmpty
                      ? const TextStyle(color: AppleColors.textSecondary, fontSize: 13)
                      : const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                if (items.isNotEmpty) ...[const SizedBox(width: 8), chevron],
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
        appBar: AppBar(title: const Text('Storage Cleaner')),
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
                              : 'Clean ${formatBytes(scan.bytesIn(_toClean), gbDecimals: 1)}',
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
                  _sectionTitle('Your Files'),
                  for (final category in ReviewCategory.values) _reviewRow(category, chevron),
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
                            formatBytes(_whatsAppBytes!, gbDecimals: 1),
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                          ),
                        const SizedBox(width: 8),
                        chevron,
                      ],
                    ),
                  ),
                  _row(
                    icon: CupertinoIcons.gear_alt_fill,
                    color: AppleColors.systemTeal,
                    title: 'Phone Storage Settings',
                    subtitle: 'Clear the cache of other apps from here',
                    onTap: _openSettings,
                    trailing: chevron,
                  ),
                ],
              ),
      ),
    );
  }
}
