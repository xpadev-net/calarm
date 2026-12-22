import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'calarm_theme.dart';

/// The alarm-clock-with-calendar mark from the store feature graphic.
class CalarmMark extends StatelessWidget {
  const CalarmMark({super.key, required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return ExcludeSemantics(
      child: CustomPaint(
        size: Size.square(size),
        painter: _CalarmMarkPainter(
          background: scheme.surface,
          frame: isDark ? CalarmPalette.silver : const Color(0xFF8D959E),
          highlight: isDark ? CalarmPalette.ivory : CalarmPalette.navy,
          detail: isDark ? CalarmPalette.slate : CalarmPalette.silver,
        ),
      ),
    );
  }
}

class _CalarmMarkPainter extends CustomPainter {
  const _CalarmMarkPainter({
    required this.background,
    required this.frame,
    required this.highlight,
    required this.detail,
  });

  final Color background;
  final Color frame;
  final Color highlight;
  final Color detail;

  // Coordinates are the feature graphic's own pixels, shifted so that this
  // square's top-left corner is the origin.
  static const _artOrigin = Offset(558, 33);
  static const _artSize = 400.0;
  static const _center = Offset(758, 249);

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / _artSize, size.height / _artSize)
      ..translate(-_artOrigin.dx, -_artOrigin.dy);

    final framePaint = Paint()..color = frame;
    final highlightPaint = Paint()..color = highlight;
    Paint stroke(Color color, double width) => Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;

    canvas
      ..drawCircle(const Offset(631, 104), 65, framePaint)
      ..drawCircle(const Offset(885, 104), 65, framePaint)
      // Clears the gap between the bells and the clock body.
      ..drawCircle(_center, 198, Paint()..color = background)
      ..drawLine(
        const Offset(664, 394),
        const Offset(649, 411),
        stroke(frame, 28),
      )
      ..drawLine(
        const Offset(852, 394),
        const Offset(867, 411),
        stroke(frame, 28),
      );

    canvas
      ..save()
      ..clipPath(Path()..addOval(Rect.fromCircle(center: _center, radius: 158)))
      ..drawCircle(const Offset(758, 362), 57, highlightPaint)
      ..drawLine(
        const Offset(758, 362),
        const Offset(805, 308),
        stroke(detail, 13),
      )
      ..drawLine(
        const Offset(758, 362),
        const Offset(733, 344),
        stroke(detail, 13),
      )
      ..drawCircle(const Offset(758, 362), 15, Paint()..color = detail)
      ..restore()
      ..drawCircle(_center, 166, stroke(frame, 23));

    canvas.drawRRect(
      RRect.fromLTRBR(656, 147, 861, 211, const Radius.circular(12)),
      highlightPaint,
    );
    for (final x in const [708.0, 809.0]) {
      canvas.drawLine(Offset(x, 138), Offset(x, 170), stroke(detail, 23));
    }

    const columns = [672.0, 708.0, 743.0, 779.0, 815.0, 850.0];
    const rows = [234.0, 270.0, 305.0];
    for (final (row, y) in rows.indexed) {
      for (final (column, x) in columns.indexed) {
        final hiddenByClock = row == 2 && column >= 2 && column <= 4;
        if (hiddenByClock) {
          continue;
        }
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(x, y), width: 20, height: 20),
            const Radius.circular(5),
          ),
          column == columns.length - 1 ? highlightPaint : framePaint,
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CalarmMarkPainter oldDelegate) {
    return oldDelegate.background != background ||
        oldDelegate.frame != frame ||
        oldDelegate.highlight != highlight ||
        oldDelegate.detail != detail;
  }
}

/// The feature graphic's faint rows of calendar tiles and knobbed lines.
class CalarmPatternBackground extends StatelessWidget {
  const CalarmPatternBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _CalarmPatternPainter(
        color: Theme.of(
          context,
        ).colorScheme.surfaceContainer.withValues(alpha: 0.7),
      ),
      child: child,
    );
  }
}

class _CalarmPatternPainter extends CustomPainter {
  const _CalarmPatternPainter({required this.color});

  final Color color;

  static const _pitch = 60.0;
  static const _tile = 40.0;
  static const _rowPitch = 80.0;

  // Each row alternates tile runs (positive) with knobbed lines (negative),
  // measured in grid columns.
  static const _rows = [
    [3, -3, 4, -2],
    [-1, 6, -3, 2],
    [-3, 4, -3, 2],
    [5, -3, 3, -1],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint()..color = color;
    final line = Paint()
      ..color = color
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;

    for (var row = 0; row * _rowPitch < size.height; row++) {
      final runs = _rows[row % _rows.length];
      final y = row * _rowPitch + _rowPitch / 2;
      var column = 0;
      for (var run = 0; column * _pitch < size.width; run++) {
        final length = runs[run % runs.length];
        final left = column * _pitch;
        if (length > 0) {
          for (var index = 0; index < length; index++) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                Rect.fromLTWH(
                  left + index * _pitch,
                  y - _tile / 2,
                  _tile,
                  _tile,
                ),
                const Radius.circular(8),
              ),
              fill,
            );
          }
        } else {
          final right = left + length.abs() * _pitch - (_pitch - _tile);
          canvas
            ..drawLine(Offset(left + 3, y), Offset(right - 18, y), line)
            ..drawCircle(Offset(math.max(left, right - 9), y), 9, fill);
        }
        column += length.abs();
      }
    }
  }

  @override
  bool shouldRepaint(_CalarmPatternPainter oldDelegate) =>
      oldDelegate.color != color;
}
