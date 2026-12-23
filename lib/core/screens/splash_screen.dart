import 'dart:math';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/theme_contrast.dart';
import '../widgets/startup_snark.dart';
import '../../l10n/app_localizations.dart';

class SplashScreen extends StatefulWidget {
  final VoidCallback onDone;
  final bool ready;
  final ValueListenable<double>? progress;

  const SplashScreen({
    required this.onDone,
    this.ready = true,
    this.progress,
    super.key,
  });

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _intro;
  final _route = SnarkRoute.random(Random());
  bool _completed = false;

  @override
  void initState() {
    super.initState();
    _intro = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1440),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.ready) {
        _completeIfReady();
      } else if (!(MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
        _intro.forward();
      }
    });
  }

  @override
  void didUpdateWidget(covariant SplashScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.ready && widget.ready) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _completeIfReady());
    }
  }

  void _completeIfReady() {
    if (!mounted || !widget.ready || _completed) return;
    _completed = true;
    _intro.stop();
    widget.onDone();
  }

  @override
  void dispose() {
    _intro.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).hermes;
    final accent =
        ThemeContrast.meets(colors.accent, colors.background, minimum: 3)
        ? colors.accent
        : colors.accentText;
    final quiet = Color.lerp(colors.background, colors.textSecondary, 0.66)!;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return Scaffold(
      backgroundColor: colors.background,
      body: SafeArea(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: AnimatedBuilder(
                  animation: _intro,
                  builder: (_, _) => CustomPaint(
                    key: const ValueKey('splash-snark'),
                    size: const Size.square(220),
                    painter: StartupSnarkPainter(
                      route: _route,
                      generation: reduceMotion
                          ? SnarkRoute.lastGeneration
                          : _route.start +
                                ((SnarkRoute.lastGeneration - _route.start) *
                                        _intro.value)
                                    .floor(),
                      accent: accent,
                      reflector: quiet,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'hconsole',
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 26,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (widget.progress != null) ...[
                const SizedBox(height: 24),
                _StartupProgressBar(
                  progress: widget.progress!,
                  color: accent,
                  reduceMotion: reduceMotion,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _StartupProgressBar extends StatelessWidget {
  const _StartupProgressBar({
    required this.progress,
    required this.color,
    required this.reduceMotion,
  });

  final ValueListenable<double> progress;
  final Color color;
  final bool reduceMotion;

  Widget _bar(BuildContext context, double rawProgress) {
    final value = rawProgress.clamp(0.0, 1.0);
    final percent = (value * 100).round();
    final colors = Theme.of(context).hermes;
    return Semantics(
      label:
          Localizations.of<Strings>(context, Strings)?.splashLoadingProgress ??
          'Startup progress',
      value: '$percent%',
      child: SizedBox(
        key: const ValueKey('splash-progress-bar'),
        width: 168,
        height: 18,
        child: Row(
          children: [
            SizedBox(
              width: 120,
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(end: value),
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                builder: (context, animatedValue, _) => ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    key: const ValueKey('splash-progress-track'),
                    height: 3,
                    color: colors.divider.withValues(alpha: 0.48),
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: animatedValue.clamp(0.0, 1.0),
                      child: Container(
                        key: const ValueKey('splash-progress-fill'),
                        color: color,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              key: const ValueKey('splash-progress-percent-slot'),
              width: 40,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '$percent%',
                  key: const ValueKey('splash-progress-percent'),
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 10.5,
                    height: 1,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: progress,
    builder: (context, value, _) => _bar(context, value),
  );
}
