import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'local_voice_clone_sample.dart';
import 'local_voice_profile.dart';

/// Playback settings for the same synthetic reference, not different speakers.
enum VoiceStarterVariation {
  balanced('Balanced', 'No playback adjustments.', VoiceProfileTuning()),
  measured(
    'Measured',
    'Slightly slower and lower, with longer pauses.',
    VoiceProfileTuning(pace: 0.92, pitchSemitones: -0.6, pauseScale: 1.15),
  ),
  brisk(
    'Brisk',
    'Slightly faster and higher, with shorter pauses.',
    VoiceProfileTuning(pace: 1.10, pitchSemitones: 0.5, pauseScale: 0.85),
  );

  const VoiceStarterVariation(this.label, this.description, this.tuning);

  final String label;
  final String description;
  final VoiceProfileTuning tuning;
}

/// Unsaved draft ingredients. The caller owns these WAV bytes.
class VoiceStarterSelection {
  const VoiceStarterSelection({
    required this.wav,
    required this.transcript,
    required this.variation,
    required this.tuning,
    required this.suggestedName,
  });

  final Uint8List wav;
  final String transcript;
  final VoiceStarterVariation variation;
  final VoiceProfileTuning tuning;
  final String suggestedName;
}

/// Reads only the explicitly bundled reference; no install or fallback path.
class LocalVoiceStarterLibrary {
  const LocalVoiceStarterLibrary({this.bundle});

  static const name = 'Field Notes';
  static const _asset = 'assets/voice_starters/field_notes.wav';
  static const _bytes = 594284;
  static const _sha256 =
      '760b9296b8d1ddcb75bafe6a4edb16fe586bd0c9d1f2373c73bf4324bf131d89';
  static const _transcript =
      'Morning light fell across the workbench. '
      'I checked the map, packed a blue pencil, and walked toward the river.';

  final AssetBundle? bundle;

  Future<VoiceStarterSelection> load(VoiceStarterVariation variation) async {
    final data = await (bundle ?? rootBundle).load(_asset);
    final wav = Uint8List.sublistView(data);
    if (wav.length != _bytes || sha256.convert(wav).toString() != _sha256) {
      throw const FormatException('The built-in starter reference is invalid.');
    }
    LocalVoiceCloneSample.validate(wav);
    return VoiceStarterSelection(
      wav: Uint8List.fromList(wav),
      transcript: _transcript,
      variation: variation,
      tuning: variation.tuning,
      suggestedName: '$name · ${variation.label}',
    );
  }
}
