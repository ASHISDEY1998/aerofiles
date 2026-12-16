import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../screens/settings/settings_screen.dart';
import '../theme/apple_theme.dart';

/// Shared navigation bar gear button that opens [SettingsScreen] consistently across tabs.
class SettingsNavButton extends StatelessWidget {
  final VoidCallback? onReturned;

  const SettingsNavButton({super.key, this.onReturned});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return CupertinoButton(
      key: const ValueKey('nav_settings_button'),
      padding: EdgeInsets.zero,
      minimumSize: Size.zero,
      onPressed: () {
        Navigator.push(
          context,
          CupertinoPageRoute(
            builder: (_) => const SettingsScreen(),
          ),
        ).then((_) => onReturned?.call());
      },
      child: Icon(
        CupertinoIcons.gear_alt_fill,
        size: 22,
        color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
      ),
    );
  }
}

/// Single-row sliver header keeping the tab title and Settings/action icons aligned horizontally
/// without wasting an extra bar row above the title.
class TabSliverAppBar extends StatelessWidget {
  final String title;
  final List<Widget> actions;
  final VoidCallback? onSettingsReturned;
  final bool showBottomBorder;

  const TabSliverAppBar({
    super.key,
    required this.title,
    this.actions = const [],
    this.onSettingsReturned,
    this.showBottomBorder = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SliverAppBar(
      pinned: true,
      automaticallyImplyLeading: false,
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      elevation: 0,
      toolbarHeight: 56,
      titleSpacing: 16,
      centerTitle: false,
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: isDark ? Colors.white : AppleColors.textPrimaryLight,
          fontSize: 28,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.6,
        ),
      ),
      actions: [
        for (final action in actions) ...[
          Center(child: action),
          const SizedBox(width: 14),
        ],
        Padding(
          padding: const EdgeInsets.only(right: 16),
          child: Center(
            child: SettingsNavButton(onReturned: onSettingsReturned),
          ),
        ),
      ],
      bottom: showBottomBorder
          ? PreferredSize(
              preferredSize: const Size.fromHeight(0.5),
              child: Divider(
                height: 0.5,
                thickness: 0.5,
                color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
              ),
            )
          : null,
    );
  }
}
