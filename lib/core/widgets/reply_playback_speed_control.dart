import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../design/content.dart';
import '../design/modal.dart';
import '../services/voice/reply_playback_speed.dart';
import 'hermes_notice.dart';

/// The chip and settings row change the same on-device listening preference.
class ReplyPlaybackSpeedControl extends StatefulWidget {
  final ValueListenable<ReplyPlaybackSpeed> speed;
  final Future<bool> Function(ReplyPlaybackSpeed) onChanged;
  final bool asSettingsRow;
  final ValueChanged<bool>? onCoveringPageChanged;

  const ReplyPlaybackSpeedControl({
    super.key,
    required this.speed,
    required this.onChanged,
    this.asSettingsRow = false,
    this.onCoveringPageChanged,
  });

  @override
  State<ReplyPlaybackSpeedControl> createState() =>
      _ReplyPlaybackSpeedControlState();
}

class _ReplyPlaybackSpeedControlState extends State<ReplyPlaybackSpeedControl> {
  bool _busy = false;

  Future<void> _choose() async {
    if (_busy) return;
    setState(() => _busy = true);
    final strings = Strings.of(context);
    final ownerRoute = ModalRoute.of(context);
    try {
      final chosen = await showHermesOptions<ReplyPlaybackSpeed>(
        context: context,
        title: strings.voiceReplyPlaybackSpeed,
        subtitle: strings.voiceReplyPlaybackSpeedNext,
        surfaceKey: const ValueKey('reply-playback-speed-options'),
        onCoveringPageChanged: widget.onCoveringPageChanged,
        options: [
          for (final option in ReplyPlaybackSpeed.values)
            HermesOption(value: option, label: option.label),
        ],
        selected: widget.speed.value,
      );
      if (!mounted ||
          ownerRoute?.isCurrent == false ||
          chosen == null ||
          chosen == widget.speed.value) {
        return;
      }
      if (await widget.onChanged(chosen) || !mounted) return;
      _showSaveFailed(strings);
    } on Exception {
      if (mounted) _showSaveFailed(strings);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showSaveFailed(Strings strings) {
    HermesNotice.of(context).showSnackBar(
      SnackBar(content: Text(strings.voiceReplyPlaybackSpeedSaveFailed)),
      kind: HermesNoticeKind.warning,
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = Strings.of(context);
    final label = strings.voiceReplyPlaybackSpeed;
    return ValueListenableBuilder<ReplyPlaybackSpeed>(
      valueListenable: widget.speed,
      builder: (context, speed, _) => widget.asSettingsRow
          ? HermesSelectRow(
              title: label,
              subtitle: strings.voiceReplyPlaybackSpeedNext,
              value: speed.label,
              icon: Icons.speed_outlined,
              onTap: _busy ? null : _choose,
            )
          : Tooltip(
              message: label,
              excludeFromSemantics: true,
              child: TextButton(
                key: const ValueKey('reply-playback-speed-button'),
                onPressed: _busy ? null : _choose,
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                ),
                child: Text(
                  speed.label,
                  semanticsLabel: '$label: ${speed.label}',
                ),
              ),
            ),
    );
  }
}
