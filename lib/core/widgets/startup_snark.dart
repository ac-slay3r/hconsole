import 'dart:math';

import 'package:flutter/material.dart';

/// The Snark, with an incoming glider. The reflector resets after a true
/// 90-degree turn in Conway's Game of Life (B3/S23).
class SnarkRoute {
  SnarkRoute(this.orientation, this.start)
    : assert(orientation >= 0 && orientation < 8),
      assert(start == 0 || start == 8 || start == 16);

  factory SnarkRoute.random(Random random) =>
      SnarkRoute(random.nextInt(8), random.nextInt(3) * 8);

  static const lastGeneration = 120;
  static const _seed =
      r'14b2o$14bobo$16bo4b2o$12b4ob2o2bo2bo$12bo2bobobobob2o$'
      r'15bobobobo$16b2obobo$20bo2$6b2o$7bo7b2o$7bobo5b2o$8b2o7$'
      r'18b2o$18bo$19b3o$21bo7$3o$2bo$bo!';
  static final _frames = <Set<(int, int)>>[_decode(_seed)];
  static final _reflector = _frames.first.where((p) => p.$1 < 25).toSet();

  final int orientation;
  final int start;

  static Set<(int, int)> _decode(String rle) {
    final cells = <(int, int)>{};
    var row = 0;
    var col = 0;
    for (final token in RegExp(r'(\d*)([ob$!])').allMatches(rle)) {
      final n = int.tryParse(token[1]!) ?? 1;
      switch (token[2]) {
        case 'o':
          for (var i = 0; i < n; i++) {
            cells.add((row, col++));
          }
        case 'b':
          col += n;
        case r'$':
          row += n;
          col = 0;
      }
    }
    return cells;
  }

  static Set<(int, int)> _tick(Set<(int, int)> cells) {
    final counts = <(int, int), int>{};
    for (final (r, c) in cells) {
      for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
          if (x == 0 && y == 0) continue;
          final cell = (r + y, c + x);
          counts.update(cell, (n) => n + 1, ifAbsent: () => 1);
        }
      }
    }
    return {
      for (final entry in counts.entries)
        if (entry.value == 3 || entry.value == 2 && cells.contains(entry.key))
          entry.key,
    };
  }

  Iterable<({int row, int col, bool fixed})> cellsAt(int generation) sync* {
    final last = generation.clamp(0, lastGeneration);
    while (_frames.length <= last) {
      _frames.add(_tick(_frames.last));
    }
    for (final cell in _frames[last]) {
      var (r, c) = cell;
      if (orientation >= 4) c = 32 - c;
      for (var turn = 0; turn < orientation % 4; turn++) {
        (r, c) = (c, 32 - r);
      }
      yield (row: r, col: c, fixed: _reflector.contains(cell));
    }
  }
}

class StartupSnarkPainter extends CustomPainter {
  const StartupSnarkPainter({
    required this.route,
    required this.generation,
    required this.accent,
    required this.reflector,
  });

  final SnarkRoute route;
  final int generation;
  final Color accent;
  final Color reflector;

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.shortestSide / 36;
    final offset = size.center(Offset.zero) - Offset(16 * unit, 16 * unit);
    final stationary = Paint()..color = reflector;
    final moving = Paint()..color = accent;
    for (final cell in route.cellsAt(generation)) {
      canvas.drawCircle(
        offset + Offset(cell.col * unit, cell.row * unit),
        unit * (cell.fixed ? .34 : .40),
        cell.fixed ? stationary : moving,
      );
    }
  }

  @override
  bool shouldRepaint(StartupSnarkPainter oldDelegate) =>
      oldDelegate.route != route ||
      oldDelegate.generation != generation ||
      oldDelegate.accent != accent ||
      oldDelegate.reflector != reflector;
}
