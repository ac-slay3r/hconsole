import 'package:flutter/material.dart';

import '../design/page.dart';
import '../services/voice/local_voice_starter.dart';

/// Opens the built-in starter chooser. Back returns null. Continue returns an
/// unsaved draft for the caller to audition and save explicitly; it never
/// starts playback, installs a model, records, or changes the active voice.
Future<VoiceStarterSelection?> showLocalVoiceStarterPicker(
  BuildContext context, {
  LocalVoiceStarterLibrary library = const LocalVoiceStarterLibrary(),
}) => Navigator.of(context).push<VoiceStarterSelection>(
  MaterialPageRoute<VoiceStarterSelection>(
    builder: (_) => _LocalVoiceStarterPicker(library: library),
  ),
);

class _LocalVoiceStarterPicker extends StatefulWidget {
  const _LocalVoiceStarterPicker({required this.library});

  final LocalVoiceStarterLibrary library;

  @override
  State<_LocalVoiceStarterPicker> createState() =>
      _LocalVoiceStarterPickerState();
}

class _LocalVoiceStarterPickerState extends State<_LocalVoiceStarterPicker> {
  VoiceStarterVariation _variation = VoiceStarterVariation.balanced;
  bool _loading = false;
  bool _failed = false;

  Future<void> _continue() async {
    final route = ModalRoute.of(context);
    if (_loading || route?.isCurrent != true) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final selection = await widget.library.load(_variation);
      if (!mounted || route?.isActive != true) return;
      if (route?.isCurrent == true) {
        Navigator.of(context).pop(selection);
      } else {
        setState(() => _loading = false);
      }
    } catch (_) {
      if (!mounted || route?.isActive != true) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) => HermesPage(
    title: 'Starter voice',
    children: [
      Text(
        LocalVoiceStarterLibrary.name,
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 8),
      const Text(
        'A built-in synthetic voice. No recording needed. '
        'Choose a variation, then audition it before saving.',
      ),
      const SizedBox(height: 16),
      Text('Variation', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 4),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          for (final option in VoiceStarterVariation.values)
            ChoiceChip(
              label: Text(option.label),
              selected: _variation == option,
              onSelected: _loading
                  ? null
                  : (_) => setState(() => _variation = option),
            ),
        ],
      ),
      const SizedBox(height: 8),
      Text(_variation.description),
      const SizedBox(height: 16),
      if (_failed)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Semantics(
            liveRegion: true,
            child: const Text(
              'Could not load the built-in starter. Try again or go back.',
            ),
          ),
        ),
      HermesActionButton(
        label: _loading ? 'Loading…' : 'Continue',
        onPressed: _loading ? null : _continue,
        primary: true,
      ),
    ],
  );
}
