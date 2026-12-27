import 'package:flutter/widgets.dart';

/// Whether the page is the one on screen. The home screen keeps its other pages alive, and
/// those must leave the back gesture alone. Pages opened on top of them count as on screen.
class ActivePage extends InheritedWidget {
  const ActivePage({super.key, required this.active, required super.child});
  final bool active;

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ActivePage>()?.active ?? true;

  @override
  bool updateShouldNotify(ActivePage old) => old.active != active;
}
