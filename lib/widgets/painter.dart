
import 'package:flutter/material.dart';
import 'dart:math' as math;

class ElectronOrbitPainter extends CustomPainter {
  final double progress;

  ElectronOrbitPainter({required this.progress});

  static const Color cyan = Color(0xFF22D3EE);
  static const Color purple = Color(0xFF818CF8);

  static const double rotationSpeed = 2 * math.pi;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    final minDimension = math.min(size.width, size.height);

    final radiusX = minDimension * 0.36;
    final radiusY = minDimension * 0.11;

    final time = progress * rotationSpeed;

    // Orbital configurations
    final orbits = [
      OrbitConfig(
        rotation: math.pi / 4,
        tilt: 0.20,
        phase: 0,
        color: cyan,
      ),
      OrbitConfig(
        rotation: -math.pi / 4,
        tilt: -0.20,
        phase: math.pi,
        color: purple,
      ),
    ];

    // Draw orbital paths
    for (final orbit in orbits) {
      _drawOrbit(
        canvas,
        center,
        radiusX,
        radiusY,
        orbit,
      );
    }

    // Draw electrons and their trails
    for (final orbit in orbits) {
      final angle = time + orbit.phase;

      _drawTrail(
        canvas,
        center,
        radiusX,
        radiusY,
        orbit,
        angle,
      );

      final electronPosition = _getPosition(
        center,
        radiusX,
        radiusY,
        orbit,
        angle,
      );

      _drawElectron(
        canvas,
        electronPosition,
        orbit.color,
        time,
      );
    }

    // Central nucleus
    _drawNucleus(canvas, center, time);
  }

  Offset _getPosition(
    Offset center,
    double radiusX,
    double radiusY,
    OrbitConfig orbit,
    double angle,
  ) {
    final x = radiusX * math.cos(angle);
    final y = radiusY * math.sin(angle);

    // Tilted orbital projection
    final tiltedY = y * math.cos(orbit.tilt);

    final rotatedX =
        x * math.cos(orbit.rotation) -
        tiltedY * math.sin(orbit.rotation);

    final rotatedY =
        x * math.sin(orbit.rotation) +
        tiltedY * math.cos(orbit.rotation);

    return Offset(
      center.dx + rotatedX,
      center.dy + rotatedY,
    );
  }

  void _drawOrbit(
    Canvas canvas,
    Offset center,
    double radiusX,
    double radiusY,
    OrbitConfig orbit,
  ) {
    final path = Path();

    const segments = 240;

    for (int i = 0; i <= segments; i++) {
      final angle = (i / segments) * 2 * math.pi;

      final position = _getPosition(
        center,
        radiusX,
        radiusY,
        orbit,
        angle,
      );

      if (i == 0) {
        path.moveTo(position.dx, position.dy);
      } else {
        path.lineTo(position.dx, position.dy);
      }
    }

    canvas.drawPath(
      path,
      Paint()
        ..color = orbit.color.withValues(alpha: 0.22)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.3,
    );
  }

  void _drawTrail(
    Canvas canvas,
    Offset center,
    double radiusX,
    double radiusY,
    OrbitConfig orbit,
    double angle,
  ) {
    const trailCount = 32;

    final positions = <Offset>[];

    for (int i = 0; i < trailCount; i++) {
      final trailAngle = angle - i * 0.055;

      positions.add(
        _getPosition(
          center,
          radiusX,
          radiusY,
          orbit,
          trailAngle,
        ),
      );
    }

    // Fading line segments
    for (int i = 0; i < positions.length - 1; i++) {
      final opacity = (1 - i / trailCount) * 0.75;

      canvas.drawLine(
        positions[i],
        positions[i + 1],
        Paint()
          ..color = orbit.color.withValues(alpha: opacity)
          ..strokeWidth = 2.5 * (1 - i / trailCount)
          ..strokeCap = StrokeCap.round,
      );
    }

    // Small fading particles
    for (int i = 1; i < positions.length; i++) {
      final opacity = (1 - i / trailCount) * 0.65;
      final radius = 2.5 * (1 - i / trailCount);

      canvas.drawCircle(
        positions[i],
        radius,
        Paint()
          ..color = orbit.color.withValues(alpha: opacity),
      );
    }
  }

  void _drawElectron(
    Canvas canvas,
    Offset position,
    Color color,
    double time,
  ) {
    final pulse = 1 + math.sin(time * 5) * 0.08;

    // Outer glow
    canvas.drawCircle(
      position,
      16 * pulse,
      Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: 0.42),
            color.withValues(alpha: 0.12),
            color.withValues(alpha: 0),
          ],
        ).createShader(
          Rect.fromCircle(
            center: position,
            radius: 16 * pulse,
          ),
        ),
    );

    // Electron body
    canvas.drawCircle(
      position,
      5.5 * pulse,
      Paint()
        ..shader = RadialGradient(
          colors: [
            Colors.white,
            color,
            color.withValues(alpha: 0.8),
          ],
        ).createShader(
          Rect.fromCircle(
            center: position,
            radius: 5.5 * pulse,
          ),
        ),
    );

    // Bright core
    canvas.drawCircle(
      position,
      2,
      Paint()..color = Colors.white,
    );
  }

  void _drawNucleus(
    Canvas canvas,
    Offset center,
    double time,
  ) {
    final pulse = 1 + math.sin(time * 3) * 0.1;

    canvas.drawCircle(
      center,
      24 * pulse,
      Paint()
        ..shader = RadialGradient(
          colors: [
            cyan.withValues(alpha: 0.28),
            cyan.withValues(alpha: 0.08),
            Colors.transparent,
          ],
        ).createShader(
          Rect.fromCircle(
            center: center,
            radius: 24 * pulse,
          ),
        ),
    );

    canvas.drawCircle(
      center,
      7,
      Paint()
        ..color = Colors.white
        ..maskFilter = const MaskFilter.blur(
          BlurStyle.normal,
          2,
        ),
    );

    canvas.drawCircle(
      center,
      4,
      Paint()..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant ElectronOrbitPainter oldDelegate) {
    return oldDelegate.progress != progress;
  }
}

class OrbitConfig {
  final double rotation;
  final double tilt;
  final double phase;
  final Color color;

  const OrbitConfig({
    required this.rotation,
    required this.tilt,
    required this.phase,
    required this.color,
  });
}