import 'package:flutter/foundation.dart';

import 'local_voice_clone_sample.dart';
import 'model_download.dart';

/// One device-local voice for Chat Read Aloud. This preference is not a TTS
/// provider credential or the reference itself, and does not change Voice mode.
const localVoiceCloneReadAloudKey = 'local_voice_clone_read_aloud';

/// Holds only the next reference in memory until the user saves it explicitly.
/// No callback is given a connection, profile, upload endpoint, or HTTP client.
class LocalVoiceCloneController extends ChangeNotifier {
  LocalVoiceCloneController({
    required this._checkModel,
    required this._downloadModel,
    required this._checkSavedVoice,
    required this._saveVoice,
    required this._deleteVoice,
    required this._record,
    required this._finishRecording,

    required this._playPreview,
    required this._cancelPreview,
    required this._closeRecorder,
    this._cancelRecording,
    this._cancelModelInstall,
    this._prepareRecording,
    this._isVoiceSelected,
    this._isRemovalPending,
  });

  final Future<bool> Function() _checkModel;
  final Future<void> Function(void Function(double)) _downloadModel;
  final Future<bool> Function() _checkSavedVoice;
  final Future<void> Function(Uint8List) _saveVoice;
  final Future<void> Function() _deleteVoice;
  final Future<void> Function() _record;
  final Future<Uint8List?> Function() _finishRecording;

  final Future<void> Function(Uint8List, String) _playPreview;
  final Future<void> Function() _cancelPreview;
  final Future<void> Function() _closeRecorder;
  final Future<void> Function()? _cancelRecording;
  final VoidCallback? _cancelModelInstall;
  final Future<void> Function()? _prepareRecording;
  final bool Function()? _isVoiceSelected;
  final bool Function()? _isRemovalPending;

  Uint8List? _draft;
  bool _modelReady = false;
  bool _hasSavedVoice = false;
  bool _previewed = false;
  bool _busy = false;
  bool _recording = false;
  bool _disposed = false;
  bool _cancellingModelInstall = false;
  bool _modelInstallCancelled = false;
  double? _downloadProgress;
  String? _error;
  int _epoch = 0;
  int _previewEpoch = 0;

  bool get modelReady => _modelReady;
  bool get hasSavedVoice => _hasSavedVoice;
  bool get isVoiceSelected => _isVoiceSelected?.call() ?? _hasSavedVoice;
  bool get isRemovalPending => _isRemovalPending?.call() ?? false;
  bool get hasDraft => _draft != null;
  bool get previewed => _previewed;
  bool get isBusy => _busy;
  bool get isRecording => _recording;
  double? get downloadProgress => _downloadProgress;
  bool get isCancellingModelInstall => _cancellingModelInstall;
  bool get modelInstallCancelled => _modelInstallCancelled;
  bool get canCancelModelInstall =>
      !_disposed &&
      _cancelModelInstall != null &&
      !_cancellingModelInstall &&
      (_downloadProgress ?? 1) < 1;
  String? get error => _error;

  bool _current(int epoch) => !_disposed && epoch == _epoch;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _run(
    String errorMessage,
    Future<void> Function(int) task,
  ) async {
    if (_disposed || _busy) return;
    final epoch = _epoch;
    _busy = true;
    _error = null;
    _notify();
    try {
      await task(epoch);
    } catch (_) {
      // Filesystem errors can contain the clip's path/name. Never surface raw
      // exceptions, reference audio, or preview text in UI or diagnostics.
      if (_current(epoch)) _error = errorMessage;
    } finally {
      _busy = false;
      _notify();
    }
  }

  Future<void> refresh() =>
      _run('Could not check this device’s voice setup.', (epoch) async {
        final ready = await _checkModel();
        final saved = await _checkSavedVoice();
        if (!_current(epoch)) return;
        _modelReady = ready;
        _hasSavedVoice = saved;
      });

  Future<void> installModel() {
    if (_recording || _modelReady) return Future.value();
    return _run('Model download failed. Try again when you’re online.', (
      epoch,
    ) async {
      _modelInstallCancelled = false;
      _downloadProgress = 0;
      var acceptsProgress = true;
      _notify();
      try {
        await _downloadModel((progress) {
          if (!acceptsProgress ||
              !_current(epoch) ||
              _cancellingModelInstall ||
              !progress.isFinite) {
            return;
          }
          _downloadProgress = progress.clamp(0, 1).toDouble();
          _notify();
        });
        final ready = await _checkModel();
        if (!_current(epoch)) return;
        _modelReady = ready;
        if (!ready) throw StateError('Model installation not verified');
      } on ModelDownloadCancelled {
        if (!_cancellingModelInstall || !_current(epoch)) rethrow;
        _modelInstallCancelled = true;
      } finally {
        acceptsProgress = false;
        _downloadProgress = null;
        _cancellingModelInstall = false;
      }
    });
  }

  /// Requests cancellation without disposing the shared controller. Installation
  /// stays busy until the existing downloader has finished staging cleanup.
  void cancelModelInstall() {
    if (!canCancelModelInstall) return;
    _cancellingModelInstall = true;
    _cancelModelInstall!();
    _notify();
  }

  Future<void> startRecording() {
    if (!_modelReady || _recording) return Future.value();
    return _run('Could not start recording. Check microphone access.', (
      epoch,
    ) async {
      await _prepareRecording?.call();
      if (!_current(epoch)) return;
      await _record();
      if (!_current(epoch)) {
        if (!_disposed) await _finishRecording();
        return;
      }
      _recording = true;
    });
  }

  Future<void> stopRecording() {
    if (!_recording) return Future.value();
    return _run('No usable recording. Try a short clip with one speaker.', (
      epoch,
    ) async {
      _recording = false;
      final wav = await _finishRecording();
      if (!_current(epoch)) return;
      if (wav == null || wav.isEmpty) {
        throw const FormatException('No reference');
      }
      _setDraft(wav);
    });
  }

  Future<void> importWavBytes(Uint8List bytes) {
    if (!_modelReady || _recording) return Future.value();
    return _run(
      'Could not use this WAV. Choose a short, uncompressed mono recording.',
      (epoch) async {
        final canonical = LocalVoiceCloneSample.canonicalWav(bytes);
        if (_current(epoch)) _setDraft(canonical);
      },
    );
  }

  void _setDraft(Uint8List wav) {
    _draft = wav;
    _previewed = false;
  }

  Future<void> preview(String text) {
    final sample = _draft;
    if (!_modelReady || _recording || sample == null || text.trim().isEmpty) {
      return Future.value();
    }
    return _run(
      'Could not play the on-device preview. Try a different sample.',
      (epoch) async {
        final previewEpoch = ++_previewEpoch;
        _previewed = false;
        await _playPreview(sample, text);
        if (_current(epoch) && previewEpoch == _previewEpoch) _previewed = true;
      },
    );
  }

  Future<void> useVoice() {
    final sample = _draft;
    if (!_modelReady || _recording || !_previewed || sample == null) {
      return Future.value();
    }
    return _run('Could not save this voice on the device.', (epoch) async {
      await _saveVoice(sample);
      if (!_current(epoch)) return;
      _hasSavedVoice = true;
      _draft = null;
      _previewed = false;
    });
  }

  Future<void> removeVoice() {
    if (!_hasSavedVoice || _recording) return Future.value();
    return _run('Could not remove the saved voice. Try again.', (epoch) async {
      await _deleteVoice();
      if (_current(epoch)) _hasSavedVoice = false;
    });
  }

  Future<void> stopPreview() async {
    _previewEpoch++;
    try {
      await _cancelPreview();
    } catch (_) {
      // The preview engine still checks cancellation before a late synthesis
      // result can start playback.
    }
  }

  Future<void> clearDraft() async {
    final wasRecording = _recording;
    _epoch++;
    _draft = null;
    _previewed = false;
    _recording = false;
    _error = null;
    _notify();
    try {
      final cancelRecording = _cancelRecording;
      await Future.wait<void>([
        stopPreview(),
        if (cancelRecording != null) cancelRecording(),
      ]);
      if (wasRecording && cancelRecording == null) {
        await _finishRecording();
      }
    } catch (_) {
      // The recorder owns cleanup even when a cancelled clip is invalid.
    }
  }

  Future<void> close() async {
    if (_disposed) return;
    _disposed = true;
    _draft = null;
    _cancelModelInstall?.call();
    try {
      await Future.wait<void>([stopPreview(), _closeRecorder()]);
    } finally {
      dispose();
    }
  }
}
