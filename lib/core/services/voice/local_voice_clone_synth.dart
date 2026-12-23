import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'local_voice_clone_model.dart';

class LocalVoiceCloneSynthesisCancelled implements Exception {
  const LocalVoiceCloneSynthesisCancelled();

  @override
  String toString() => 'Local voice clone synthesis was cancelled.';
}

/// Runs one CPU-only PocketTTS job at a time, off the UI isolate. The worker
/// owns the native handle and releases it before a subsequent job can start.
class LocalVoiceCloneSynth {
  static const maxTextLength = 1200;
  static const _jobTimeout = Duration(minutes: 2);
  static bool _inFlight = false;
  Completer<Uint8List>? _job;

  /// Stops delivery for this instance's current job. Native FFI is synchronous;
  /// killing its isolate could bypass native cleanup. The global slot stays
  /// occupied until that worker finishes, even after cancellation or timeout.
  Future<void> cancel() async {
    final job = _job;
    if (job != null && !job.isCompleted) {
      job.completeError(const LocalVoiceCloneSynthesisCancelled());
    }
  }

  Future<Uint8List> synthesize({
    required Directory modelDirectory,
    required Uint8List referenceWav,
    required String text,
  }) async {
    final inputText = text.trim();
    if (inputText.isEmpty ||
        inputText.length > maxTextLength ||
        inputText.contains('\u0000')) {
      throw ArgumentError(
        'Local voice clone text is empty, too long, or invalid.',
      );
    }
    if (referenceWav.length < 44 || referenceWav.length > 3 * 1024 * 1024) {
      throw const FormatException('Invalid local voice clone reference WAV.');
    }
    if (_inFlight) {
      throw StateError('Local voice clone synthesis is still busy.');
    }
    final input = (
      modelDirectory.absolute.path,
      TransferableTypedData.fromList([referenceWav]),
      inputText,
    );
    final job = Completer<Uint8List>();
    _job = job;
    _inFlight = true;
    final timeout = Timer(_jobTimeout, () {
      if (!job.isCompleted) {
        job.completeError(
          TimeoutException('Local voice clone synthesis timed out.'),
        );
      }
    });
    unawaited(_finishJob(input, job, timeout));
    return job.future;
  }

  Future<void> _finishJob(
    (String, TransferableTypedData, String) input,
    Completer<Uint8List> job,
    Timer timeout,
  ) async {
    try {
      final wav = await _runWorker(input);
      if (!job.isCompleted) job.complete(wav.materialize().asUint8List());
    } catch (error, stack) {
      if (!job.isCompleted) job.completeError(error, stack);
    } finally {
      timeout.cancel();
      _job = null;
      _inFlight = false;
    }
  }

  // A static trampoline prevents the isolate closure from capturing service
  // state, a timer, or the caller's reference buffer.
  static Future<TransferableTypedData> _runWorker(
    (String, TransferableTypedData, String) input,
  ) => Isolate.run(() => _synthesize(input), debugName: 'pocket-tts');

  static Future<TransferableTypedData> _synthesize(
    (String, TransferableTypedData, String) input,
  ) async {
    final (path, reference, text) = input;
    final (referenceSamples, referenceRate) = _readReference(
      reference.materialize().asUint8List(),
    );
    if (!await LocalVoiceCloneModel.verifyInstalledDirectory(Directory(path))) {
      throw StateError('The local voice clone model is missing or damaged.');
    }
    sherpa.initBindings();
    final tts = sherpa.OfflineTts(
      sherpa.OfflineTtsConfig(
        model: sherpa.OfflineTtsModelConfig(
          pocket: sherpa.OfflineTtsPocketModelConfig(
            lmFlow: '$path/lm_flow.int8.onnx',
            lmMain: '$path/lm_main.int8.onnx',
            encoder: '$path/encoder.onnx',
            decoder: '$path/decoder.int8.onnx',
            textConditioner: '$path/text_conditioner.onnx',
            vocabJson: '$path/vocab.json',
            tokenScoresJson: '$path/token_scores.json',
            voiceEmbeddingCacheCapacity: 0,
          ),
          numThreads: 2,
          provider: 'cpu',
          debug: false,
        ),
        maxNumSenetences: 1,
      ),
    );
    try {
      final clock = Stopwatch()..start();
      var samplesGenerated = 0;
      final audio = tts.generateWithConfig(
        text: text,
        config: sherpa.OfflineTtsGenerationConfig(
          referenceAudio: referenceSamples,
          referenceSampleRate: referenceRate,
          extra: const {'max_reference_audio_len': 12},
        ),
        onProgress: (samples, _) {
          samplesGenerated += samples.length;
          return clock.elapsed < _jobTimeout && samplesGenerated < 24000 * 180
              ? 1
              : 0;
        },
      );
      if (clock.elapsed >= _jobTimeout || samplesGenerated >= 24000 * 180) {
        throw TimeoutException(
          'Local voice clone synthesis exceeded its limit.',
        );
      }
      return TransferableTypedData.fromList([
        _writeWave(audio.samples, audio.sampleRate),
      ]);
    } finally {
      tts.free();
    }
  }

  static (Float32List, int) _readReference(Uint8List bytes) {
    final wav = ByteData.sublistView(bytes);
    const pcm = 1;
    const inputError = FormatException(
      'Expected a mono 16-bit PCM reference WAV.',
    );
    if (wav.getUint32(0) != 0x52494646 || wav.getUint32(8) != 0x57415645) {
      throw inputError;
    }
    final end = wav.getUint32(4, Endian.little) + 8;
    if (end != bytes.length) throw inputError;
    int? rate;
    int? sampleStart;
    int? sampleBytes;
    var offset = 12;
    while (offset + 8 <= end) {
      final type = wav.getUint32(offset);
      final size = wav.getUint32(offset + 4, Endian.little);
      final data = offset + 8;
      final next = data + size + (size & 1);
      if (next > end) throw inputError;
      if (type == 0x666d7420) {
        // fmt
        if (rate != null ||
            size < 16 ||
            wav.getUint16(data, Endian.little) != pcm ||
            wav.getUint16(data + 2, Endian.little) != 1 ||
            wav.getUint16(data + 12, Endian.little) != 2 ||
            wav.getUint16(data + 14, Endian.little) != 16) {
          throw inputError;
        }
        rate = wav.getUint32(data + 4, Endian.little);
        if (rate < 8000 ||
            rate > 48000 ||
            wav.getUint32(data + 8, Endian.little) != rate * 2) {
          throw inputError;
        }
      } else if (type == 0x64617461) {
        // data
        if (sampleStart != null || size.isOdd) throw inputError;
        sampleStart = data;
        sampleBytes = size;
      }
      offset = next;
    }
    if (offset != end ||
        rate == null ||
        sampleStart == null ||
        sampleBytes == null ||
        sampleBytes < rate) {
      throw inputError;
    }
    final count = math.min(sampleBytes ~/ 2, rate * 12);
    final samples = Float32List(count);
    var audible = false;
    for (var index = 0; index < count; index++) {
      final value =
          wav.getInt16(sampleStart + 2 * index, Endian.little) / 32768;
      samples[index] = value;
      if (value.abs() > 0.003) audible = true;
    }
    if (!audible) {
      throw const FormatException('The local voice reference is silent.');
    }
    return (samples, rate);
  }

  static Uint8List _writeWave(Float32List samples, int rate) {
    if (rate != 24000 ||
        samples.length < rate ~/ 10 ||
        samples.length > rate * 180) {
      throw StateError('PocketTTS did not generate valid 24 kHz audio.');
    }
    final size = samples.length * 2;
    final wav = ByteData(size + 44)
      ..setUint32(0, 0x52494646) // RIFF
      ..setUint32(4, size + 36, Endian.little)
      ..setUint32(8, 0x57415645) // WAVE
      ..setUint32(12, 0x666d7420) // fmt
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little) // PCM
      ..setUint16(22, 1, Endian.little)
      ..setUint32(24, rate, Endian.little)
      ..setUint32(28, rate * 2, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little)
      ..setUint32(36, 0x64617461) // data
      ..setUint32(40, size, Endian.little);
    var audible = false;
    for (var index = 0; index < samples.length; index++) {
      final value = samples[index];
      if (!value.isFinite) {
        throw StateError('PocketTTS generated invalid samples.');
      }
      if (value.abs() > 0.003) audible = true;
      final pcm = (value.clamp(-1.0, 1.0) * 32767).round();
      wav.setInt16(44 + 2 * index, pcm, Endian.little);
    }
    if (!audible) throw StateError('PocketTTS generated silent audio.');
    return wav.buffer.asUint8List();
  }
}
