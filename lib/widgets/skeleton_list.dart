import 'package:flutter/material.dart';

import '../theme/apple_theme.dart';
import '../theme/tokens.dart';

/// A shimmering placeholder list shown while a folder/library/remote directory is loading, instead
/// of a bare spinner. Built with a single AnimationController driving a gradient sweep — no images,
/// no package, so it adds nothing to the app size. Honors Reduce Motion (static blocks, no sweep).
class SkeletonList extends StatefulWidget {
  const SkeletonList({super.key, this.rows = 9});

  final int rows;

  @override
  State<SkeletonList> createState() => _SkeletonListState();
}

class _SkeletonListState extends State<SkeletonList> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final base = isDark ? AppleColors.darkElevated : AppleColors.lightElevated;
    final highlight = isDark ? AppleColors.darkTertiary : const Color(0xFFF2F2F7);
    final reduce = MediaQuery.of(context).disableAnimations;

    return ListView.builder(
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      itemCount: widget.rows,
      itemBuilder: (context, i) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg, vertical: 10),
        child: Row(
          children: [
            _Shimmer(_c, base, highlight, reduce,
                child: Container(width: 40, height: 40, decoration: BoxDecoration(color: base, borderRadius: AppRadius.rSm))),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _Shimmer(_c, base, highlight, reduce,
                      child: Container(height: 13, width: double.infinity, decoration: BoxDecoration(color: base, borderRadius: BorderRadius.circular(4)))),
                  const SizedBox(height: 8),
                  _Shimmer(_c, base, highlight, reduce,
                      child: Container(height: 10, width: 120, decoration: BoxDecoration(color: base, borderRadius: BorderRadius.circular(4)))),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Shimmer extends StatelessWidget {
  const _Shimmer(this.controller, this.base, this.highlight, this.reduce, {required this.child});

  final AnimationController controller;
  final Color base;
  final Color highlight;
  final bool reduce;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduce) return child;
    return AnimatedBuilder(
      animation: controller,
      child: child,
      builder: (context, child) {
        final v = controller.value;
        return ShaderMask(
          blendMode: BlendMode.srcATop,
          shaderCallback: (rect) {
            final dx = rect.width * (v * 2 - 1);
            return LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: [base, highlight, base],
              stops: const [0.35, 0.5, 0.65],
              transform: _SlideGradient(dx),
            ).createShader(rect);
          },
          child: child,
        );
      },
    );
  }
}

class _SlideGradient extends GradientTransform {
  const _SlideGradient(this.dx);
  final double dx;
  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) => Matrix4.translationValues(dx, 0, 0);
}
