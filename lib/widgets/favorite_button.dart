import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../models/vfs_node.dart';
import '../services/quick_access_service.dart';
import '../theme/apple_theme.dart';
import 'aero_toast.dart';

/// A heart that adds [node] to Favorites or removes it. Nothing for files on a network drive.
class FavoriteButton extends StatelessWidget {
  final VfsNode node;
  final Color color;
  final double size;

  /// With a label under the icon, as in the image viewer's bottom bar.
  final bool labeled;

  const FavoriteButton({super.key, required this.node, this.color = Colors.white, this.size = 22, this.labeled = false});

  @override
  Widget build(BuildContext context) {
    if (node.isRemote) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: QuickAccessService.instance,
      builder: (context, _) {
        final on = QuickAccessService.instance.isFavoritePath(node.path);
        final icon = Icon(
          on ? CupertinoIcons.heart_fill : CupertinoIcons.heart,
          color: on ? AppleColors.systemPink : color,
          size: size,
        );
        Future<void> toggle() async {
          final added = await QuickAccessService.instance.toggleFavorites([node]);
          if (context.mounted) {
            AeroToast.show(
              context,
              message: added ? 'Added to Favorites' : 'Removed from Favorites',
              tone: AeroToastTone.success,
              position: AeroToastPosition.top,
              topOffset: MediaQuery.of(context).padding.top + 64,
            );
          }
        }

        if (labeled) {
          return CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: toggle,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon,
                const SizedBox(height: 4),
                Text('Favorite', style: TextStyle(color: color.withValues(alpha: 0.7), fontSize: 11)),
              ],
            ),
          );
        }
        return IconButton(
          key: const ValueKey('favorite_button'),
          icon: icon,
          tooltip: on ? 'Remove from Favorites' : 'Add to Favorites',
          onPressed: toggle,
        );
      },
    );
  }
}
