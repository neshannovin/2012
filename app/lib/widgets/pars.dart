// Original vector artwork. All coordinates are logical pixels.
import 'dart:math' as math;
import 'package:flutter/material.dart';

const _brass = Color(0xFFFFBE68),
    _clay = Color(0xFFF17050),
    _tile = Color(0xFF59DDC3),
    _paper = Color(0xFFFFEED6);

void _rosette(Canvas c, Offset at, double r, double alpha) {
  c.save();
  c.translate(at.dx, at.dy);
  c.scale(r);
  final ink = Paint()..color = _brass.withValues(alpha: alpha);
  final leaf = Path()
    ..moveTo(0, -.26)
    ..quadraticBezierTo(-.195, -.49, 0, -.9)
    ..quadraticBezierTo(.195, -.49, 0, -.26)
    ..close();
  for (int i = 0; i < 12; i++) {
    ink.color = (i.isEven ? _brass : _tile).withValues(alpha: alpha);
    c.drawPath(leaf, ink);
    c.rotate(math.pi / 6);
  }
  c.drawCircle(Offset.zero, .19, ink..color = _clay.withValues(alpha: alpha));
  c.drawCircle(
      Offset.zero,
      1,
      ink
        ..style = PaintingStyle.stroke
        ..strokeWidth = .028
        ..color = _brass.withValues(alpha: alpha));
  c.restore();
}

class ParsBackdrop extends CustomPainter {
  const ParsBackdrop();
  @override
  void paint(Canvas c, Size size) {
    final rect = Offset.zero & size;
    c.drawRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF15393A), Color(0xFF07161D), Color(0xFF211320)]).createShader(rect));
    final braid = Path();
    for (double y = 0; y < size.height + 140; y += 140) {
      for (double x = 0; x < size.width + 140; x += 140) {
        for (int i = 0; i < 16; i++) {
          final a = math.pi * i / 8;
          final r = i.isEven ? 70.0 : 37.9;
          final dx = x + math.cos(a) * r, dy = y + math.sin(a) * r;
          if (i == 0) {
            braid.moveTo(dx, dy);
          } else {
            braid.lineTo(dx, dy);
          }
        }
        braid.close();
        braid.addRect(Rect.fromCenter(center: Offset(x, y), width: 70, height: 70));
      }
    }
    c.drawPath(
        braid,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = .85
          ..color = const Color(0x18F8CF88));
    _rosette(c, Offset(size.width, 0), 176, .085);
    _rosette(c, Offset(0, size.height), 220, .07);
  }

  @override
  bool shouldRepaint(ParsBackdrop old) => false;
}

class ParsMark extends StatelessWidget {
  const ParsMark({super.key, required this.fa});
  final bool fa;
  @override
  Widget build(BuildContext context) => Row(children: [
        const SizedBox.square(dimension: 52, child: CustomPaint(painter: _Seal())),
        const SizedBox(width: 12),
        Flexible(
            child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(fa ? 'سهرابی' : 'SOHRABI',
                      style: const TextStyle(
                          height: 1.24,
                          fontSize: 29,
                          color: _paper,
                          fontWeight: FontWeight.w900,
                          shadows: [Shadow(offset: Offset(1.6, 1.6), color: Color(0xFFAA4832))])),
                  Text(fa ? 'S O H R A B I' : 'PARS  •  NIGHT',
                      textDirection: TextDirection.ltr,
                      style: const TextStyle(
                          color: _brass, fontSize: 10, letterSpacing: 2, fontWeight: FontWeight.w700))
                ]))),
        const SizedBox(width: 14),
        const Expanded(child: SizedBox(height: 48, child: CustomPaint(painter: _Band()))),
        const SizedBox(width: 8),
      ]);
}

class _Seal extends CustomPainter {
  const _Seal();
  @override
  void paint(Canvas c, Size s) => _rosette(c, s.center(Offset.zero), s.shortestSide * .48, 1);
  @override
  bool shouldRepaint(_Seal old) => false;
}

class _Band extends CustomPainter {
  const _Band();
  @override
  void paint(Canvas c, Size s) {
    final w = s.width;
    if (w < 30) return;
    for (int i = 0; i < 3; i++) {
      final y = 30 + i * 6.0;
      c.drawPath(
          Path()
            ..moveTo(2, y)
            ..lineTo(w * .37, y)
            ..cubicTo(w * .58, y, w * .55, y - 24, w * .77, y - 24)
            ..lineTo(w - 2, y - 24),
          Paint()
            ..strokeWidth = 4
            ..style = PaintingStyle.stroke
            ..color = [_clay, _brass, _tile][i]);
    }
  }

  @override
  bool shouldRepaint(_Band old) => false;
}

class ParsDial extends StatelessWidget {
  const ParsDial({super.key, required this.ms, required this.fa});
  final int ms;
  final bool fa;
  @override
  Widget build(BuildContext context) => Semantics(
      label: fa ? 'تأخیر مسیر' : 'Path latency',
      value: ms > 0 ? '$ms ms' : '—',
      child: Container(
          height: 49,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
              color: const Color(0xFF08161A),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: const Color(0x6559DDC3))),
          child: Row(textDirection: TextDirection.ltr, children: [
            Expanded(
                child: RepaintBoundary(
                    child: CustomPaint(size: const Size(double.infinity, 40), painter: _Scale(ms)))),
            const SizedBox(width: 14),
            ExcludeSemantics(
                child: Text(ms > 0 ? '$ms ms' : '— ms',
                    textDirection: TextDirection.ltr,
                    style: TextStyle(
                        color: ms == 0
                            ? _paper
                            : ms < 250
                                ? _tile
                                : ms < 500
                                    ? _brass
                                    : _clay,
                        fontWeight: FontWeight.w800)))
          ])));
}

class _Scale extends CustomPainter {
  const _Scale(this.ms);
  final int ms;
  @override
  void paint(Canvas c, Size s) {
    if (s.width < 95) return;
    const marks = [0, 100, 250, 500, 1000];
    final w = (s.width - 26) / 4;
    final pen = Paint();
    for (int i = 0; i <= 40; i++) {
      final x = 10 + w * i / 10;
      final major = i % 10 == 0;
      c.drawLine(
          Offset(x, 6),
          Offset(
              x,
              major
                  ? 19
                  : i % 5 == 0
                      ? 15
                      : 11),
          pen
            ..strokeWidth = major ? 1.5 : 1
            ..color = major ? _brass : const Color(0xFF709999));
      if (major && (s.width > 150 || i % 20 == 0)) {
        final label = TextPainter(
            text: TextSpan(text: '${marks[i ~/ 10]}', style: const TextStyle(fontSize: 10, color: _paper)),
            textDirection: TextDirection.ltr)
          ..layout();
        label.paint(c, Offset(x - label.width / 2, 21));
        label.dispose();
      }
    }
    if (ms <= 0) return;
    var k = 0;
    while (k < 3 && ms > marks[k + 1]) {
      k++;
    }
    final x = 10 + w * (k + ((ms - marks[k]) / (marks[k + 1] - marks[k])).clamp(0.0, 1.0));
    c.drawPath(
        Path()
          ..moveTo(x - 4, 2)
          ..lineTo(x + 4, 2)
          ..lineTo(x, 11)
          ..close(),
        pen..color = _clay);
    c.drawLine(Offset(x, 5), Offset(x, 21), pen..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(_Scale old) => old.ms != ms;
}
