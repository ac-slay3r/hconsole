import 'package:flutter/services.dart';

const _picker = MethodChannel('hermes/local_voice_clone_picker');

/// Reads one Android SAF document into memory without a file-picker cache.
/// Cancellation returns null; an unavailable native picker fails closed.
Future<Uint8List?> pickLocalVoiceCloneWav() =>
    _picker.invokeMethod<Uint8List>('pickWavBytes');
