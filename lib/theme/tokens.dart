import 'package:flutter/widgets.dart';

/// Shared spacing / radius / motion scale, so screens stop reinventing slightly different numbers.
/// Pure constants — zero runtime cost, zero app-size cost.

/// Spacing scale (logical pixels). Use instead of ad-hoc EdgeInsets/SizedBox numbers.
class AppSpacing {
  const AppSpacing._();
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}

/// Corner radii.
class AppRadius {
  const AppRadius._();
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;

  static BorderRadius get rSm => BorderRadius.circular(sm);
  static BorderRadius get rMd => BorderRadius.circular(md);
  static BorderRadius get rLg => BorderRadius.circular(lg);
}

/// Motion — one set of durations and curves so every animation feels like one system.
class AppMotion {
  const AppMotion._();

  /// Micro-interactions: press, toggle, checkmark.
  static const Duration fast = Duration(milliseconds: 160);

  /// Standard transitions: list entrance, fades, reveals.
  static const Duration base = Duration(milliseconds: 260);

  /// Larger movements that should feel deliberate.
  static const Duration slow = Duration(milliseconds: 420);

  /// The house easing — settles softly without overshoot.
  static const Curve standard = Curves.easeOutCubic;

  /// A touch of life for things that pop in (checkmarks, badges).
  static const Curve emphasized = Curves.easeOutBack;

  /// Per-item delay for staggered list entrances (capped by the caller).
  static const Duration stagger = Duration(milliseconds: 28);
}
