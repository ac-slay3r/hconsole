import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:record/record.dart';

/// Validates imported WAVs and captures pending reference audio in memory only.
class LocalVoiceCloneSample with WidgetsBindingObserver {
  LocalVoiceCloneSample({AudioRecorder Function()? recorderFactory})
    : _recorderFactory = recorderFactory ?? AudioRecorder.new;

  static const maxDuration = Duration(seconds: 30);
  static const recordingSampleRate = 24000;
  // Up to 30 seconds of 48 kHz PCM16 mono, plus RIFF headers/metadata.
  static const maxWavBytes = 30 * 48000 * 2 + 64 * 1024;
  static const _maxPcmBytes = 30 * recordingSampleRate * 2;
  static const _supportedRates = {16000, 24000, 44100, 48000};

  final AudioRecorder Function() _recorderFactory;
  final BytesBuilder _pcm = BytesBuilder();
  Future<void> _tail = Future<void>.value();
  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _stream;
  Timer? _deadline;
  Object? _activeCapture;
  int _cancelGeneration = 0;
  bool _limitReached = false;
  bool _captureFailed = false;
  bool _discard = false;
  bool _disposed = false;

  static void validate(Uint8List wav) => _parseWav(wav);

  /// Drops ancillary chunks (such as tags) without changing the sample rate.
  static Uint8List canonicalWav(Uint8List wav) {
    final (rate, offset, length) = _parseWav(wav);
    return _encodeWav(
      rate,
      Uint8List.sublistView(wav, offset, offset + length),
    );
  }

  /// Reads an already accessible local file without copying it to disk.
  /// Callers must not create a picker cache copy of sensitive audio first.
  static Future<Uint8List> importFile(File file) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('Could not read the WAV sample.');
      }
      _checkSize(await file.length());
      return await importStream(file.openRead());
    } on FileSystemException {
      throw const FormatException('Could not read the WAV sample.');
    }
  }

  /// Bounds the bytes consumed even if the input has no trustworthy length.
  static Future<Uint8List> importStream(Stream<List<int>> source) async {
    final wav = BytesBuilder();
    await for (final chunk in source) {
      _checkSize(wav.length + chunk.length);
      wav.add(chunk);
    }
    return canonicalWav(wav.takeBytes());
  }

  static void _checkSize(int bytes) {
    if (bytes > maxWavBytes) {
      throw const FormatException('The WAV sample is too large.');
    }
  }

  static (int, int, int) _parseWav(Uint8List wav) {
    _checkSize(wav.length);
    const invalid = FormatException('The sample is not a valid PCM WAV.');
    if (wav.length < 44) throw invalid;
    final data = ByteData.sublistView(wav);
    int u32(int offset) => data.getUint32(offset, Endian.little);
    int u16(int offset) => data.getUint16(offset, Endian.little);
    int tag(int offset) => data.getUint32(offset, Endian.big);

    if (tag(0) != 0x52494646 || // RIFF
        tag(8) != 0x57415645 || // WAVE
        u32(4) != wav.length - 8) {
      throw invalid;
    }
    int? rate;
    int? pcmOffset;
    int? pcmLength;
    var chunks = 0;
    for (var pos = 12; pos < wav.length;) {
      if (wav.length - pos < 8 || ++chunks > 256) throw invalid;
      final id = tag(pos);
      final length = u32(pos + 4);
      final start = pos + 8;
      final end = start + length;
      pos = end + (length & 1);
      if (pos > wav.length || (length.isOdd && wav[end] != 0)) throw invalid;
      if (id == 0x666d7420) {
        // fmt + space
        if (rate != null || (length != 16 && length != 18)) throw invalid;
        rate = u32(start + 4);
        if (u16(start) != 1 || // Uncompressed integer PCM.
            u16(start + 2) != 1 ||
            !_supportedRates.contains(rate) ||
            u32(start + 8) != rate * 2 ||
            u16(start + 12) != 2 ||
            u16(start + 14) != 16 ||
            (length == 18 && u16(start + 16) != 0)) {
          throw const FormatException(
            'Use a mono 16-bit PCM WAV at 16, 24, 44.1, or 48 kHz.',
          );
        }
      } else if (id == 0x64617461) {
        // data
        if (rate == null || pcmOffset != null || length == 0 || length.isOdd) {
          throw invalid;
        }
        if (length > maxDuration.inSeconds * rate * 2) {
          throw const FormatException('The WAV sample exceeds 30 seconds.');
        }
        pcmOffset = start;
        pcmLength = length;
      }
    }
    if (rate == null || pcmOffset == null || pcmLength == null) throw invalid;
    return (rate, pcmOffset, pcmLength);
  }

  static Uint8List _encodeWav(int rate, Uint8List pcm) {
    final wav = Uint8List(44 + pcm.length);
    final header = ByteData.sublistView(wav)
      ..setUint32(0, 0x52494646) // RIFF
      ..setUint32(4, wav.length - 8, Endian.little)
      ..setUint32(8, 0x57415645) // WAVE
      ..setUint32(12, 0x666d7420) // fmt + space
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little) // PCM
      ..setUint16(22, 1, Endian.little) // Mono
      ..setUint32(24, rate, Endian.little)
      ..setUint32(28, rate * 2, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little)
      ..setUint32(36, 0x64617461); // data
    header.setUint32(40, pcm.length, Endian.little);
    wav.setAll(44, pcm);
    return wav;
  }

  /// The only operation that can request microphone permission.
  Future<void> startRecording() {
    final requestedGeneration = _cancelGeneration;
    return _ordered(() => _startRecording(requestedGeneration));
  }

  Future<void> _startRecording(int requestedGeneration) async {
    if (requestedGeneration != _cancelGeneration) return;
    if (_disposed) throw StateError('The recorder has been closed.');
    if (_activeCapture != null) {
      throw StateError('A recording is already pending.');
    }
    _discard = false;
    final recorder = _recorderFactory();
    final bool granted;
    try {
      granted = await recorder.hasPermission(request: true);
    } catch (_) {
      await recorder.dispose();
      rethrow;
    }
    if (requestedGeneration != _cancelGeneration || !granted) {
      await recorder.dispose();
      if (requestedGeneration != _cancelGeneration) return;
      throw StateError('Microphone permission is required to record.');
    }
    _recorder = recorder;
    _activeCapture = Object();
    WidgetsBinding.instance.addObserver(this);
    try {
      final pcm = await recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: recordingSampleRate,
          numChannels: 1,
        ),
      );
      _stream = pcm.listen(
        _acceptPcm,
        onError: (Object _, StackTrace _) {
          _captureFailed = true;
          _stopAtLimit();
        },
      );
      _deadline = Timer(maxDuration, _stopAtLimit);
    } catch (_) {
      try {
        await _finishCapture(keep: false);
      } finally {
        _resetCapture();
      }
      throw StateError('Could not start the voice recording.');
    }
  }

  /// Ends capture and returns a pending WAV; it is not saved by this helper.
  Future<Uint8List?> stopRecording() => _ordered(() async {
    if (_activeCapture == null) return null;
    try {
      await _finishCapture(keep: !_discard && !_captureFailed);
      if (_discard) return null;
      if (_captureFailed) throw StateError('The voice recording failed.');
      final pcm = _pcm.takeBytes();
      if (pcm.isEmpty) return null;
      if (pcm.length.isOdd) {
        throw const FormatException('The voice recording was incomplete.');
      }
      return _encodeWav(recordingSampleRate, pcm);
    } finally {
      _resetCapture();
    }
  });

  Future<void> cancelRecording() {
    _cancelGeneration++;
    _discard = true;
    return _ordered(() async {
      if (_activeCapture == null) return;
      try {
        await _finishCapture(keep: false);
      } finally {
        _resetCapture();
      }
    });
  }

  Future<void> dispose() {
    _disposed = true;
    return cancelRecording();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      // Flutter cannot await a lifecycle observer. Release what we can without
      // logging plugin errors or personal data.
      unawaited(cancelRecording().catchError((Object _) {}));
    }
  }

  void _acceptPcm(Uint8List data) {
    if (_discard || _captureFailed || _limitReached) return;
    final remaining = _maxPcmBytes - _pcm.length;
    if (data.length >= remaining) {
      _pcm.add(Uint8List.sublistView(data, 0, remaining));
      _stopAtLimit();
    } else {
      _pcm.add(data);
    }
  }

  void _stopAtLimit() {
    if (_limitReached || _recorder == null) return;
    final capture = _activeCapture;
    _limitReached = true;
    unawaited(
      _ordered(() async {
        if (!identical(capture, _activeCapture)) return;
        try {
          await _finishCapture(keep: !_discard && !_captureFailed);
        } catch (_) {
          _captureFailed = true;
        }
        if (_discard || _captureFailed) _pcm.clear();
      }),
    );
  }

  Future<void> _finishCapture({required bool keep}) async {
    _deadline?.cancel();
    _deadline = null;
    final recorder = _recorder;
    if (recorder == null) return;
    _recorder = null;
    try {
      if (keep) {
        await recorder.stop();
      } else {
        await recorder.cancel();
      }
    } finally {
      try {
        await _stream?.cancel();
      } finally {
        _stream = null;
        await recorder.dispose();
      }
    }
  }

  void _resetCapture() {
    WidgetsBinding.instance.removeObserver(this);
    _pcm.clear();
    _activeCapture = null;
    _limitReached = false;
    _captureFailed = false;
  }

  Future<T> _ordered<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
