import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../theme/apple_theme.dart';

class BreadcrumbItem {
  final String name;
  final String path;
  const BreadcrumbItem({required this.name, required this.path});
}

class BreadcrumbBar extends StatefulWidget {
  final String currentPath;
  final String rootPath;
  final String rootName;
  final ValueChanged<String> onPathSelected;
  final VoidCallback? onNavigateUp;

  const BreadcrumbBar({
    super.key,
    required this.currentPath,
    required this.rootPath,
    this.rootName = 'Main',
    required this.onPathSelected,
    this.onNavigateUp,
  });

  static String _normalizePath(String path) {
    final trimmed = path.trim();
    if (trimmed == '/') return '/';
    var res = trimmed;
    while (res.length > 1 && res.endsWith('/')) {
      res = res.substring(0, res.length - 1);
    }
    return res;
  }

  static bool _isWithinRoot(String path, String root) {
    if (root.isEmpty) return true;
    if (path == root) return true;
    if (root == '/') return path.startsWith('/');
    return path.startsWith('$root/');
  }

  /// Builds breadcrumb segments from [rootPath] down to [currentPath], preserving empty
  /// [rootPath] values used by SMB shares instead of collapsing the trail into one segment.
  @visibleForTesting
  static List<BreadcrumbItem> generateBreadcrumbs({
    required String currentPath,
    required String rootPath,
    String rootName = 'Main',
  }) {
    final List<BreadcrumbItem> items = [];
    final effectiveRoot = _normalizePath(rootPath);
    final normalizedCurrent = _normalizePath(currentPath);
    final baseName = rootName.isNotEmpty ? rootName : 'Main';

    items.add(BreadcrumbItem(name: baseName, path: effectiveRoot));

    if (normalizedCurrent == effectiveRoot || normalizedCurrent.isEmpty) {
      return items;
    }

    String rel;
    String accumulated;
    if (effectiveRoot.isNotEmpty && _isWithinRoot(normalizedCurrent, effectiveRoot)) {
      rel = effectiveRoot == '/'
          ? normalizedCurrent.substring(1)
          : normalizedCurrent.substring(effectiveRoot.length);
      accumulated = effectiveRoot;
    } else if (effectiveRoot.isEmpty) {
      rel = normalizedCurrent;
      accumulated = '';
    } else {
      rel = normalizedCurrent;
      accumulated = normalizedCurrent.startsWith('/') ? '/' : '';
    }

    while (rel.startsWith('/')) {
      rel = rel.substring(1);
    }

    final segments = rel.split('/').where((s) => s.isNotEmpty).toList();
    for (final seg in segments) {
      accumulated = accumulated.isEmpty ? seg : p.posix.join(accumulated, seg);
      items.add(BreadcrumbItem(name: seg, path: accumulated));
    }

    return items;
  }

  @override
  State<BreadcrumbBar> createState() => _BreadcrumbBarState();
}

class _BreadcrumbBarState extends State<BreadcrumbBar> {
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollToEnd();
  }

  @override
  void didUpdateWidget(covariant BreadcrumbBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentPath != widget.currentPath ||
        oldWidget.rootPath != widget.rootPath) {
      _scrollToEnd();
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final maxExtent = _scrollController.position.maxScrollExtent;
      if (maxExtent > 0) {
        _scrollController.animateTo(
          maxExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final crumbs = BreadcrumbBar.generateBreadcrumbs(
      currentPath: widget.currentPath,
      rootPath: widget.rootPath,
      rootName: widget.rootName,
    );
    final showUpButton = widget.onNavigateUp != null && crumbs.length > 1;

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      color: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      child: Row(
        children: [
          if (showUpButton) ...[
            Semantics(
              button: true,
              label: 'Up to parent folder',
              child: CupertinoButton(
                key: const ValueKey('breadcrumb_up_button'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                minimumSize: Size.zero,
                color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                borderRadius: BorderRadius.circular(8),
                onPressed: widget.onNavigateUp,
                child: Icon(
                  CupertinoIcons.arrow_turn_up_left,
                  size: 14,
                  color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: ListView.separated(
              controller: _scrollController,
              scrollDirection: Axis.horizontal,
              itemCount: crumbs.length,
              separatorBuilder: (_, _) => Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  CupertinoIcons.chevron_right,
                  size: 14,
                  color: isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight,
                ),
              ),
              itemBuilder: (context, index) {
                final isLast = index == crumbs.length - 1;
                final item = crumbs[index];

                return Center(
                  child: CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    minimumSize: Size.zero,
                    onPressed: isLast ? null : () => widget.onPathSelected(item.path),
                    child: Text(
                      item.name,
                      style: TextStyle(
                        color: isLast
                            ? (isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight)
                            : (isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight),
                        fontSize: 14,
                        fontWeight: isLast ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
