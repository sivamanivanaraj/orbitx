import 'dart:math' as math;
import 'package:flutter/material.dart';

enum PageTransitionType {
  scaleFade,
  cube3D,
  cardStack,
  flip3D,
  parallaxSlide,
  wheelRotate,
  accordion,
}

class CustomAnimatedPageView extends StatelessWidget {
  final List<Widget> pages;
  final PageController controller;
  final ValueChanged<int>? onPageChanged;
  final PageTransitionType type;
  final ScrollPhysics? physics;

  const CustomAnimatedPageView({
    super.key,
    required this.pages,
    required this.controller,
    this.onPageChanged,
    this.type = PageTransitionType.cube3D,
    this.physics,
  });

  @override
  Widget build(BuildContext context) {
    return PageView.builder(
      controller: controller,
      onPageChanged: onPageChanged,
      physics: physics,
      itemCount: pages.length,
      itemBuilder: (context, index) {
        return AnimatedBuilder(
          animation: controller,
          builder: (context, child) {
            // Safely calculate page offset (-1.0 = left, 0.0 = center, +1.0 = right)
            double pageOffset = 0.0;
            if (controller.hasClients && controller.position.haveDimensions) {
              pageOffset = (controller.page ?? controller.initialPage.toDouble()) - index;
            } else {
              pageOffset = (controller.initialPage - index).toDouble();
            }

            return _buildTransition(
              context: context,
              type: type,
              offset: pageOffset,
              child: child!,
            );
          },
          child: pages[index],
        );
      },
    );
  }

  Widget _buildTransition({
    required BuildContext context,
    required PageTransitionType type,
    required double offset,
    required Widget child,
  }) {
    final double absOffset = offset.abs().clamp(0.0, 1.0);

    switch (type) {
      case PageTransitionType.scaleFade:
        final double scale = 1.0 - (absOffset * 0.2);
        final double opacity = 1.0 - (absOffset * 0.4);
        return Opacity(
          opacity: opacity.clamp(0.0, 1.0),
          child: Transform.scale(scale: scale, child: child),
        );

      case PageTransitionType.cube3D:
        final bool isLeaving = offset > 0;
        final double angle = offset * (math.pi / 2);
        return Transform(
          alignment: isLeaving ? Alignment.centerRight : Alignment.centerLeft,
          transform: Matrix4.identity()
            ..setEntry(3, 2, 0.0015)
            ..rotateY(angle),
          child: child,
        );

      case PageTransitionType.cardStack:
        if (offset <= 0) return child;
        final double scale = 1.0 - (absOffset * 0.12);
        return Transform.translate(
          offset: Offset(-offset * MediaQuery.sizeOf(context).width, 0),
          child: Transform.scale(
            scale: scale,
            child: Opacity(
              opacity: (1.0 - absOffset * 0.3).clamp(0.0, 1.0),
              child: child,
            ),
          ),
        );

      case PageTransitionType.flip3D:
        final double angle = offset * math.pi;
        if (absOffset > 0.5) return const SizedBox.shrink();
        return Transform(
          alignment: Alignment.center,
          transform: Matrix4.identity()
            ..setEntry(3, 2, 0.0012)
            ..rotateY(angle),
          child: child,
        );

      case PageTransitionType.parallaxSlide:
        return ClipRect(
          child: Transform.translate(
            offset: Offset(offset * 120, 0),
            child: child,
          ),
        );

      case PageTransitionType.wheelRotate:
        final double angle = -offset * 0.35;
        final double verticalDrop = absOffset * 60;
        return Transform.translate(
          offset: Offset(0, verticalDrop),
          child: Transform.rotate(
            angle: angle,
            alignment: Alignment.bottomCenter,
            child: child,
          ),
        );

      case PageTransitionType.accordion:
        final bool isLeft = offset > 0;
        final double scaleX = (1.0 - absOffset).clamp(0.0, 1.0);
        return Transform(
          alignment: isLeft ? Alignment.centerRight : Alignment.centerLeft,
          transform: Matrix4.diagonal3Values(scaleX, 1.0, 1.0),
          child: child,
        );
    }
  }
}
