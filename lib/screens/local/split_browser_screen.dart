import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import 'directory_browser_screen.dart';

/// Two folders side by side, for tablets and unfolded foldables. Each side browses on its own;
/// Copy and Move to Other Side send the selected items to the folder open on the other side.
class SplitBrowserScreen extends StatefulWidget {
  final VfsProvider leftVfs;
  final String leftPath;
  final String leftTitle;
  final VfsProvider rightVfs;
  final String rightPath;
  final String rightTitle;

  const SplitBrowserScreen({
    super.key,
    required this.leftVfs,
    required this.leftPath,
    required this.leftTitle,
    required this.rightVfs,
    required this.rightPath,
    required this.rightTitle,
  });

  /// Wide enough for two lists: tablets, unfolded foldables, phones in landscape are not.
  static const minWidth = 840.0;

  static bool fits(BuildContext context) => MediaQuery.sizeOf(context).width >= minWidth;

  /// Opens [path] on both sides, so one side can then go somewhere else.
  static Future<void> open(BuildContext context, {required VfsProvider vfs, required String path, required String title}) {
    return Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => SplitBrowserScreen(
          leftVfs: vfs,
          leftPath: path,
          leftTitle: title,
          rightVfs: vfs,
          rightPath: path,
          rightTitle: title,
        ),
      ),
    );
  }

  @override
  State<SplitBrowserScreen> createState() => _SplitBrowserScreenState();
}

class _SplitBrowserScreenState extends State<SplitBrowserScreen> {
  late final _leftPath = ValueNotifier(widget.leftPath);
  late final _rightPath = ValueNotifier(widget.rightPath);

  @override
  void dispose() {
    _leftPath.dispose();
    _rightPath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    void close() => Navigator.of(context).pop();
    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      body: Row(
        children: [
          Expanded(
            child: DirectoryBrowserScreen(
              key: const ValueKey('split_left'),
              vfs: widget.leftVfs,
              initialPath: widget.leftPath,
              title: widget.leftTitle,
              showSplitButton: false,
              onClose: close,
              pathOut: _leftPath,
              otherSide: (vfs: widget.rightVfs, path: _rightPath),
            ),
          ),
          VerticalDivider(
            width: 1,
            thickness: 1,
            color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
          ),
          Expanded(
            child: DirectoryBrowserScreen(
              key: const ValueKey('split_right'),
              vfs: widget.rightVfs,
              initialPath: widget.rightPath,
              title: widget.rightTitle,
              showSplitButton: false,
              onClose: close,
              pathOut: _rightPath,
              otherSide: (vfs: widget.leftVfs, path: _leftPath),
            ),
          ),
        ],
      ),
    );
  }
}
