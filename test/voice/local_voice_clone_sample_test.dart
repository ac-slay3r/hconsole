import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_sample.dart';
import 'package:record/record.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('validates each supported PCM16 mono sample rate', () {
    for (final rate in [16000, 24000, 44100, 48000]) {
      LocalVoiceCloneSample.validate(voiceWav(rate: rate));
    }
  });

  test('rejects unsupported PCM layouts and inconsistent chunk lengths', () {
    for (final wav in [
      voiceWav(rate: 22050),
      voiceWav(channels: 2),
      voiceWav(pcm: [1, 2, 3]),
      voiceWav(pcm: []),
      voiceWav()..buffer.asByteData().setUint16(20, 3, Endian.little),
      voiceWav()..buffer.asByteData().setUint32(28, 0, Endian.little),
      voiceWav()..buffer.asByteData().setUint32(40, 0xffffffff, Endian.little),
      Uint8List.fromList([...voiceWav(), 0]),
      Uint8List.sublistView(voiceWav(), 0, 42),
    ]) {
      expect(() => LocalVoiceCloneSample.validate(wav), throwsFormatException);
    }
  });

  test('import strips ancillary chunks and rejects oversize files', () async {
    final dir = await Directory.systemTemp.createTemp('clone-import-test-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/sample');
    await file.writeAsBytes(voiceWav(withMetadata: true));
    expect(await LocalVoiceCloneSample.importFile(file), voiceWav());
    final handle = await file.open(mode: FileMode.append);
    await handle.truncate(LocalVoiceCloneSample.maxWavBytes + 1);
    await handle.close();
    await expectLater(
      LocalVoiceCloneSample.importFile(file),
      throwsFormatException,
    );
  });

  test('rejects a sample exceeding the duration limit at 16 kHz', () {
    final wav = voiceWav(rate: 16000, pcm: Uint8List(30 * 16000 * 2 + 2));
    expect(() => LocalVoiceCloneSample.validate(wav), throwsFormatException);
  });

  test('record requests permission lazily and returns a 24 kHz WAV', () async {
    final recorder = _Recorder();
    var constructed = 0;
    final sample = LocalVoiceCloneSample(
      recorderFactory: () {
        constructed++;
        return recorder;
      },
    );
    addTearDown(sample.dispose);
    expect(constructed, 0);
    expect(await sample.stopRecording(), isNull);
    await sample.startRecording();
    expect(constructed, 1);
    expect(recorder.permissionRequests, 1);
    expect(recorder.config!.encoder, AudioEncoder.pcm16bits);
    expect(recorder.config!.sampleRate, 24000);
    expect(recorder.config!.numChannels, 1);
    recorder.pcm.add(Uint8List.fromList([1, 2, 3, 4]));
    expect(await sample.stopRecording(), voiceWav());
    expect(recorder.disposed, isTrue);
  });

  test(
    'denied permission never starts capture and releases the recorder',
    () async {
      final recorder = _Recorder(grant: false);
      final sample = LocalVoiceCloneSample(recorderFactory: () => recorder);
      addTearDown(sample.dispose);
      await expectLater(sample.startRecording(), throwsStateError);
      expect(recorder.config, isNull);
      expect(recorder.disposed, isTrue);
      expect(await sample.stopRecording(), isNull);
    },
  );

  test('cancel discards pending PCM and releases the recorder', () async {
    final recorder = _Recorder();
    final sample = LocalVoiceCloneSample(recorderFactory: () => recorder);
    addTearDown(sample.dispose);
    await sample.startRecording();
    recorder.pcm.add(Uint8List.fromList([1, 2, 3, 4]));
    await sample.cancelRecording();
    expect(recorder.wasCancelled, isTrue);
    expect(recorder.disposed, isTrue);
    expect(await sample.stopRecording(), isNull);
  });

  test('cancel before queued start does not prompt for permission', () async {
    final recorder = _Recorder();
    final sample = LocalVoiceCloneSample(recorderFactory: () => recorder);
    addTearDown(sample.dispose);
    final start = sample.startRecording();
    await sample.cancelRecording();
    await start;
    expect(recorder.permissionRequests, 0);
    expect(recorder.config, isNull);
  });

  test('backgrounding cancels a live capture and drops its PCM', () async {
    final recorder = _Recorder();
    final sample = LocalVoiceCloneSample(recorderFactory: () => recorder);
    await sample.startRecording();
    recorder.pcm.add(Uint8List.fromList([1, 2, 3, 4]));
    sample.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(await sample.stopRecording(), isNull);
    expect(recorder.wasCancelled, isTrue);
    expect(recorder.disposed, isTrue);
    await sample.dispose();
  });

  test('capture cannot exceed 30 seconds of PCM', () async {
    final recorder = _Recorder();
    final sample = LocalVoiceCloneSample(recorderFactory: () => recorder);
    addTearDown(sample.dispose);
    await sample.startRecording();
    const maxPcmBytes = 30 * 24000 * 2;
    recorder.pcm.add(Uint8List(maxPcmBytes + 1024));
    final result = await sample.stopRecording();
    expect(result?.length, 44 + maxPcmBytes);
    LocalVoiceCloneSample.validate(result!);
    expect(recorder.disposed, isTrue);
  });

  test(
    'stream import cancels upstream as soon as its byte cap is exceeded',
    () async {
      var cancelled = false;
      final input = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      final result = LocalVoiceCloneSample.importStream(input.stream);
      input.add(Uint8List(LocalVoiceCloneSample.maxWavBytes));
      input.add(const [0]);
      await expectLater(result, throwsFormatException);
      expect(cancelled, isTrue);
      await input.close();
    },
  );
}

class _Recorder implements AudioRecorder {
  _Recorder({this.grant = true});

  final bool grant;
  final pcm = StreamController<Uint8List>.broadcast();
  int permissionRequests = 0;
  RecordConfig? config;
  bool disposed = false;
  bool wasCancelled = false;

  @override
  Future<bool> hasPermission({bool request = true}) async {
    if (request) permissionRequests++;
    return grant;
  }

  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    this.config = config;
    return pcm.stream;
  }

  @override
  Future<String?> stop() async {
    await pcm.close();
    return null;
  }

  @override
  Future<void> cancel() async {
    wasCancelled = true;
    await pcm.close();
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await pcm.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
