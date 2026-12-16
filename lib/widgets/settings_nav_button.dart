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
