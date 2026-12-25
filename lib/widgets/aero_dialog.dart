import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../theme/apple_theme.dart';

/// Corner radius of every popup in the app.
const double kAeroPopupRadius = 22;

bool _isDark(BuildContext context) => Theme.of(context).brightness == Brightness.dark;

Color _accent(bool isDark) => isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight;

Color _neutralFill(bool isDark) => isDark ? AppleColors.darkElevated : AppleColors.lightElevated;

Color _primaryText(bool isDark) => isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;

Color _secondaryText(bool isDark) => isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;

/// The app's only alert design. Show it with `showCupertinoDialog`.
class AeroDialog extends StatelessWidget {
  final Widget? title;
  final Widget? content;
  final List<AeroDialogAction> actions;

  const AeroDialog({super.key, this.title, this.content, this.actions = const []});

  static const double _buttonPadding = 12;
  static const double _gap = 10;

  bool _fitsInRow(BuildContext context, double width) {
    if (actions.length != 2) return false;
    final each = (width - _gap) / 2 - _buttonPadding * 2;
    return actions.every((action) {
      final child = action.child;
      if (child is! Text || child.data == null) return false;
      final painter = TextPainter(
        text: TextSpan(text: child.data, style: DefaultTextStyle.of(context).style.merge(AeroDialogAction._style)),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final fits = painter.width <= each;
      painter.dispose();
      return fits;
    });
  }

  /// Stacked buttons have the way out at the bottom.
  List<AeroDialogAction> get _stacked {
    final first = actions.first.child;
    if (first is Text && first.data == 'Cancel') return [...actions.skip(1), actions.first];
    return actions;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = _isDark(context);
    final media = MediaQuery.of(context);

    return AnimatedPadding(
      duration: const Duration(milliseconds: 120),
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Material(
                color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                clipBehavior: Clip.antiAlias,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(kAeroPopupRadius),
                  side: BorderSide(
                    color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
                    width: 0.6,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (title != null)
                                DefaultTextStyle.merge(
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: _primaryText(isDark),
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                    height: 1.25,
                                  ),
                                  child: title!,
                                ),
                              if (title != null && content != null) const SizedBox(height: 8),
                              if (content != null)
                                DefaultTextStyle.merge(
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: _secondaryText(isDark),
                                    fontSize: 14,
                                    fontWeight: FontWeight.w400,
                                    height: 1.35,
                                  ),
                                  child: content!,
                                ),
                            ],
                          ),
                        ),
                      ),
                      if (actions.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        LayoutBuilder(
                          builder: (context, box) => _fitsInRow(context, box.maxWidth)
                              ? Row(
                                  children: [
                                    Expanded(child: actions[0]),
                                    const SizedBox(width: _gap),
                                    Expanded(child: actions[1]),
                                  ],
                                )
                              : Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    for (final (i, action) in _stacked.indexed) ...[
                                      if (i > 0) const SizedBox(height: 8),
                                      action,
                                    ],
                                  ],
                                ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A button of an [AeroDialog]: blue for the main action, red for a destructive one, otherwise grey.
class AeroDialogAction extends StatelessWidget {
  final Widget child;
  final VoidCallback? onPressed;
  final bool isDefaultAction;
  final bool isDestructiveAction;

  const AeroDialogAction({
    super.key,
    required this.child,
    this.onPressed,
    this.isDefaultAction = false,
    this.isDestructiveAction = false,
  });

  static const _style = TextStyle(fontSize: 15, fontWeight: FontWeight.w600);

  @override
  Widget build(BuildContext context) {
    final isDark = _isDark(context);
    final (fill, text) = isDestructiveAction
        ? (AppleColors.systemRed, Colors.white)
        : isDefaultAction
            ? (_accent(isDark), Colors.white)
            : (_neutralFill(isDark), _primaryText(isDark));

    return CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: AeroDialog._buttonPadding, vertical: 12),
      minimumSize: const Size(0, 46),
      color: fill,
      disabledColor: fill.withValues(alpha: 0.35),
      borderRadius: BorderRadius.circular(13),
      onPressed: onPressed,
      child: DefaultTextStyle.merge(
        style: _style.copyWith(color: text),
        textAlign: TextAlign.center,
        child: child,
      ),
    );
  }
}

/// The app's only bottom menu design. Show it with `showCupertinoModalPopup`.
class AeroActionSheet extends StatelessWidget {
  final Widget? title;
  final Widget? message;
  final List<Widget> actions;

  /// Label of the button that closes the menu without choosing anything.
  final String closeLabel;

  const AeroActionSheet({
    super.key,
    this.title,
    this.message,
    this.actions = const [],
    this.closeLabel = 'Cancel',
  });

  @override
  Widget build(BuildContext context) {
    final isDark = _isDark(context);
    final media = MediaQuery.of(context);

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: 520, maxHeight: media.size.height * 0.88),
      child: Material(
        color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
        clipBehavior: Clip.antiAlias,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(kAeroPopupRadius)),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (title != null || message != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (title != null)
                                DefaultTextStyle.merge(
                                  style: TextStyle(
                                    color: _primaryText(isDark),
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                    height: 1.25,
                                  ),
                                  child: title!,
                                ),
                              if (title != null && message != null) const SizedBox(height: 4),
                              if (message != null)
                                DefaultTextStyle.merge(
                                  style: TextStyle(
                                    color: _secondaryText(isDark),
                                    fontSize: 13,
                                    fontWeight: FontWeight.w400,
                                    height: 1.35,
                                  ),
                                  child: message!,
                                ),
                            ],
                          ),
                        )
                      else
                        const SizedBox(height: 10),
                      ...actions,
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: AeroDialogAction(
                  onPressed: () => Navigator.pop(context),
                  child: Text(closeLabel),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One row of an [AeroActionSheet].
class AeroSheetAction extends StatelessWidget {
  final String label;
  final String? subtitle;
  final IconData? icon;

  /// Colour of the icon. The text keeps the normal colour, so rows read alike.
  final Color? iconColor;

  /// Shows a tick, for menus where one option is the current one.
  final bool selected;
  final bool isDestructiveAction;
  final VoidCallback? onPressed;

  const AeroSheetAction({
    super.key,
    required this.label,
    this.subtitle,
    this.icon,
    this.iconColor,
    this.selected = false,
    this.isDestructiveAction = false,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = _isDark(context);
    final accent = _accent(isDark);
    final enabled = onPressed != null;
    final textColor = isDestructiveAction
        ? AppleColors.systemRed
        : selected
            ? accent
            : _primaryText(isDark);

    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onPressed,
        child: Opacity(
          opacity: enabled ? 1 : 0.4,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 50),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Row(
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 21, color: isDestructiveAction ? AppleColors.systemRed : iconColor ?? accent),
                    const SizedBox(width: 16),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textColor,
                            fontSize: 16,
                            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          ),
                        ),
                        if (subtitle != null)
                          Text(
                            subtitle!,
                            style: TextStyle(color: _secondaryText(isDark), fontSize: 12, height: 1.3),
                          ),
                      ],
                    ),
                  ),
                  if (selected) ...[
                    const SizedBox(width: 12),
                    Icon(CupertinoIcons.checkmark_alt, size: 20, color: accent),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Text field for use inside an [AeroDialog].
class AeroDialogField extends StatelessWidget {
  final TextEditingController controller;
  final String? placeholder;
  final String? error;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onSubmitted;

  const AeroDialogField({
    super.key,
    required this.controller,
    this.placeholder,
    this.error,
    this.onChanged,
    this.onSubmitted,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = _isDark(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CupertinoTextField(
            controller: controller,
            placeholder: placeholder,
            autofocus: true,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            style: TextStyle(color: _primaryText(isDark), fontSize: 15),
            decoration: BoxDecoration(
              color: _neutralFill(isDark),
              borderRadius: BorderRadius.circular(12),
              border: error == null ? null : Border.all(color: AppleColors.systemRed),
            ),
            onChanged: onChanged,
            onSubmitted: (_) => onSubmitted?.call(),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(error!, style: const TextStyle(color: AppleColors.systemRed, fontSize: 12)),
            ),
        ],
      ),
    );
  }
}

/// The app's only drop-down menu: rows under an optional line of buttons, opening from the top
/// right corner like a browser's menu. Returns the value of what was tapped.
Future<T?> showAeroMenu<T>(
  BuildContext context, {
  required List<(String, IconData, T)> rows,
  List<(String, IconData, T?)> buttons = const [],
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close menu',
    barrierColor: Colors.black26,
    transitionDuration: const Duration(milliseconds: 160),
    transitionBuilder: (context, animation, _, child) {
      final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween(begin: 0.92, end: 1.0).animate(curved),
          alignment: Alignment.topRight,
          child: child,
        ),
      );
    },
    pageBuilder: (context, _, _) {
      final isDark = _isDark(context);
      return SafeArea(
        child: Align(
          alignment: Alignment.topRight,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Material(
              color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
              elevation: 8,
              borderRadius: BorderRadius.circular(kAeroPopupRadius),
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: 260,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (buttons.isNotEmpty)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            for (final (label, icon, value) in buttons)
                              IconButton(
                                tooltip: label,
                                icon: Icon(icon, size: 22),
                                color: _primaryText(isDark),
                                onPressed: value == null ? null : () => Navigator.pop(context, value),
                              ),
                          ],
                        ),
                      for (final (label, icon, value) in rows)
                        AeroSheetAction(label: label, icon: icon, onPressed: () => Navigator.pop(context, value)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
