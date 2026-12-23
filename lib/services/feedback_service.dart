import 'package:flutter/services.dart';

import 'settings_service.dart';

/// Light, centralized tactile + audible feedback. Both channels are off unless the user turns them
/// on in Settings (vibration defaults on, sound defaults off). Uses only the OS haptic engine and
/// the OS system sounds — no bundled audio, so this adds nothing to the app size.
class AppFeedback {
  const AppFeedback._();

  static bool get _haptics => SettingsService.instance.hapticsEnabled;
  static bool get _sound => SettingsService.instance.soundEnabled;

  static void _h(void Function() fn) {
    if (_haptics) fn();
  }

  static void _click() {
    if (_sound) SystemSound.play(SystemSoundType.click);
  }

  // Haptic-only — respects the Vibration toggle but never plays a sound. For frequent or continuous
  // feedback (player scrub, PIN digits) where a click on every event would be noise.
  static void vibrateSelect() => _h(HapticFeedback.selectionClick);
  static void vibrateLight() => _h(HapticFeedback.lightImpact);
  static void vibrateMedium() => _h(HapticFeedback.mediumImpact);
  static void vibrateHeavy() => _h(HapticFeedback.heavyImpact);

  /// A row/tile tap or a light confirmation.
  static void tap() {
    if (_haptics) HapticFeedback.selectionClick();
    _click();
  }

  /// Entering selection mode, toggling a checkbox, long-press.
  static void select() {
    if (_haptics) HapticFeedback.lightImpact();
    _click();
  }

  /// A destructive or important press (delete, lock, swipe action).
  static void impact() {
    if (_haptics) HapticFeedback.mediumImpact();
    _click();
  }

  /// A completed action worth noting (copy finished, unlocked).
  static void success() {
    if (_haptics) HapticFeedback.mediumImpact();
    _click();
  }

  /// A warning or blocked action.
  static void warning() {
    if (_haptics) HapticFeedback.heavyImpact();
    if (_sound) SystemSound.play(SystemSoundType.alert);
  }
}
