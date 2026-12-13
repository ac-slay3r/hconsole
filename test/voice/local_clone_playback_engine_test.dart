import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

// fake_async is provided by the pinned Flutter test SDK.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_audio.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_voice_clone_wav_fixture.dart';

class _Speaker implements TtsAudioPlayback, RateAwareTtsAudioPlayback {
  _Speaker({this.timed = false, this.rateAcknowledgement});

  final bool timed;
  final Future<void>? rateAcknowledgement;
  final completion = StreamController<void>.broadcast(sync: true);
  final plays = <(List<int>, double)>[];
  double speed = 1;
  bool stopped = false;
  Timer? _timer;

  @override
  Stream<void> get onComplete => completion.stream;
  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    expect(mimeType, 'audio/wav');
    plays.add((bytes, speed));
    if (timed) {
      final wav = ByteData.sublistView(bytes);
      final frames = wav.getUint32(40, Endian.little) ~/ 2;
      final rate = wav.getUint32(24, Endian.little);
      _timer = Timer(
        Duration(microseconds: (frames * 1000000 / rate / speed).ceil()),
        () => completion.add(null),
      );
    } else {
      completion.add(null);
    }
  }

  @override
  Future<void> setPlaybackRate(double value) async {
    speed = value;
    if (rateAcknowledgement != null) await rateAcknowledgement;
  }

  @override
  Future<void> playFile(String path) async => fail('No disk-backed playback');
  @override
  Future<void> stop() async {
    stopped = true;
    _timer?.cancel();
  }

  @override
  Future<void> dispose() => completion.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    '2× shortens the local watchdog and late rate setup cannot play',
    () async {
      final heldRate = Completer<void>();
      final player = _Speaker(rateAcknowledgement: heldRate.future);
      final wav = voiceWav(pcm: Uint8List(120 * 24000 * 2));
      Object? error;
      final clock = fakeAsync((clock) {
        final engine = LocalClonePlaybackEngine(
          synthesize: (_, _) async => wav,
          playbackFactory: () => player,
        );
        engine
            .speak('Synthetic', playbackSpeed: ReplyPlaybackSpeed.doubleSpeed)
            .then<void>((_) {}, onError: (Object value) => error = value);
        clock.elapse(const Duration(seconds: 69));
        return clock;
      });
      expect(player.speed, 2);
      expect(player.stopped, isFalse);
      clock.elapse(const Duration(seconds: 2));
      await _drainPlayback(clock);
      expect(error, isA<TimeoutException>());
      expect(player.stopped, isTrue);
      heldRate.complete();
      await _drainPlayback(clock);
      expect(player.plays, isEmpty);
    },
  );

  test('local preview allows a maximum-length WAV', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final wav = voiceWav(pcm: Uint8List(180 * 24000 * 2));
    final player = _Speaker(timed: true);
    late VoiceService service;
    var finished = false;
    Object? error;
    final clock = fakeAsync((clock) {
      service = VoiceService(prefs, SecureStorage());
      final engine = LocalClonePlaybackEngine(
        synthesize: (_, _) async => wav,
        playbackFactory: () => player,
      );
      service
          .previewTts(engine, 'Preview', timeout: const Duration(seconds: 90))
          .then<void>(
            (_) => finished = true,
            onError: (Object value) => error = value,
          );
      clock.elapse(const Duration(seconds: 91));
      return clock;
    });
    addTearDown(service.dispose);
    await _drainPlayback(clock);
    expect(error, isNull);
    expect(service.speaking.value, isTrue);
    expect(player.stopped, isFalse);
    clock.elapse(const Duration(seconds: 90));
    await _drainPlayback(clock);
    expect(error, isNull);
    expect(finished, isTrue);
    expect(service.speaking.value, isFalse);
  });

  test(
    'Read Aloud allows preparation plus a maximum-length WAV at 0.75×',
    () async {
      SharedPreferences.setMockInitialValues({
        localVoiceProfileActiveKey: 'synthetic',
      });
      final prefs = await SharedPreferences.getInstance();
      await ReplyPlaybackSpeed.threeQuarter.save(prefs);
      final wav = voiceWav(pcm: Uint8List(180 * 24000 * 2));
      final player = _Speaker(timed: true);
      late VoiceService service;
      final clock = fakeAsync((clock) {
        service = VoiceService(prefs, SecureStorage());
        service.debugTtsFactory = () =>
            throw StateError('Unexpected standard voice');
        service.debugVoiceProfileTtsFactory = (_) => LocalClonePlaybackEngine(
          synthesize: (_, _) =>
              Future.delayed(const Duration(seconds: 119), () => wav),
          playbackFactory: () => player,
        );
        unawaited(
          service.toggleReadAloud(
            messageKey: 'synthetic',
            revision: 'r',
            markdown: 'Synthetic speech.',
          ),
        );
        clock.elapse(const Duration(seconds: 201));
        return clock;
      });
      addTearDown(service.dispose);
      await _drainPlayback(clock);
      expect(player.plays.single.$2, .75);
      expect(service.readAloud.value.phase, ReadAloudPhase.playing);
      expect(player.stopped, isFalse);
      clock.elapse(const Duration(seconds: 159));
      await _drainPlayback(clock);
      expect(service.readAloud.value.phase, ReadAloudPhase.idle);
      expect(player.stopped, isTrue);
    },
  );

  test(
    'Live Voice Stop fences a late local rate ACK before any PCM dispatch',
    () async {
      SharedPreferences.setMockInitialValues({
        localVoiceProfileActiveKey: 'synthetic',
        'voice_local_profile_live_voice': true,
      });
      final prefs = await SharedPreferences.getInstance();
      await ReplyPlaybackSpeed.oneHalf.save(prefs);
      final wav = voiceWav(pcm: Uint8List(2 * 24000 * 2));
      final heldRate = Completer<void>();
      final player = _Speaker(rateAcknowledgement: heldRate.future);
      late VoiceService service;
      var providerCalls = 0;
      bool? result;
      final clock = fakeAsync((clock) {
        service = VoiceService(prefs, SecureStorage());
        service.debugTtsFactory = () {
          providerCalls++;
          throw StateError('Unexpected provider');
        };
        service.debugVoiceProfileTtsFactory = (_) => LocalClonePlaybackEngine(
          synthesize: (_, _) async => wav,
          playbackFactory: () => player,
        );
        final lease = service.beginConversationSpeechLease();
        final route = service.captureLiveVoiceReplyPlaybackRoute(lease);
        unawaited(
          service
              .speakLocalProfileConversationReply(
                lease,
                route,
                'Synthetic reply.',
                onPlaybackStarted: () => true,
              )
              .then<void>((value) => result = value),
        );
        clock.flushMicrotasks();
        return clock;
      });
      addTearDown(service.dispose);
      await _drainPlayback(clock);
      expect(player.speed, 1.5);
      expect(player.plays, isEmpty);
      clock.run((_) => unawaited(service.stopSpeaking()));
      await _drainPlayback(clock);
      expect(player.stopped, isTrue);
      expect(result, isFalse);
      heldRate.complete();
      await _drainPlayback(clock);
      expect(player.plays, isEmpty);
      expect(providerCalls, 0);
    },
  );

  test(
    'Stop retires an active long WAV without waiting for the watchdog',
    () async {
      final player = _Speaker(timed: true);
      final wav = voiceWav(pcm: Uint8List(120 * 24000 * 2));
      var completed = false;
      final clock = fakeAsync((clock) {
        final engine = LocalClonePlaybackEngine(
          synthesize: (_, _) async => wav,
          playbackFactory: () => player,
        );
        unawaited(
          engine.speak('Synthetic').then<void>((_) => completed = true),
        );
        clock.elapse(const Duration(seconds: 61));
        expect(player.plays, hasLength(1));
        expect(player.stopped, isFalse);
        unawaited(engine.stop());
        return clock;
      });
      await _drainPlayback(clock);
      expect(player.stopped, isTrue);
      expect(completed, isTrue);
    },
  );

  test(
    'a real tuned 61.11-second WAV finishes at normal playback speed',
    () async {
      const rate = 24000;
      final pcm = ByteData(55 * rate * 2);
      for (var i = 0; i < pcm.lengthInBytes ~/ 2; i++) {
        pcm.setInt16(
          i * 2,
          (8000 * math.sin(2 * math.pi * 170 * i / rate)).round(),
          Endian.little,
        );
      }
      final tuned = await LocalVoiceProfileAudio.tune(
        voiceWav(rate: rate, pcm: pcm.buffer.asUint8List()),
        const VoiceProfileTuning(pace: .9),
      );
      expect((tuned.length - 44) / 2 / rate, closeTo(61.1111, .001));
      final player = _Speaker(timed: true);
      var finished = false;
      Object? error;
      final clock = fakeAsync((clock) {
        final engine = LocalClonePlaybackEngine(
          synthesize: (_, _) async => tuned,
          playbackFactory: () => player,
        );
        engine
            .speak('Synthetic')
            .then<void>(
              (_) {
                finished = true;
              },
              onError: (Object value) {
                error = value;
              },
            );
        clock.flushMicrotasks();
        expect(player.plays.single.$1, same(tuned));
        clock.elapse(const Duration(milliseconds: 60001));
        return clock;
      });
      await _drainPlayback(clock);
      expect(error, isNull);
      expect(finished, isFalse);
      expect(player.stopped, isFalse);
      clock.elapse(const Duration(seconds: 2));
      await _drainPlayback(clock);
      expect(error, isNull);
      expect(finished, isTrue);
      expect(player.stopped, isTrue);
    },
  );

  test(
    'cancelled synthesis cannot play on the current or next player',
    () async {
      final old = Completer<Uint8List>();
      final started = Completer<void>();
      final players = <_Speaker>[];
      final engine = LocalClonePlaybackEngine(
        synthesize: (text, cancellation) {
          if (text == 'Old') {
            started.complete();
            return old.future;
          }
          return Future.value(voiceWav(pcm: [3, 4]));
        },
        playbackFactory: () {
          final player = _Speaker();
          players.add(player);
          return player;
        },
      );
      addTearDown(engine.dispose);
      final stale = engine.speak('Old');
      await started.future;
      await engine.stop();
      await stale.timeout(const Duration(seconds: 1));
      await engine.speak('New', playbackSpeed: ReplyPlaybackSpeed.oneHalf);
      old.complete(voiceWav(pcm: [1, 2]));
      await pumpEventQueue();
      expect(players, hasLength(1));
      expect(players.single.plays.single.$1, voiceWav(pcm: [3, 4]));
      expect(players.single.plays.single.$2, 1.5);
    },
  );
}

Future<void> _drainPlayback(FakeAsync clock) async {
  // Stream cancellation can acknowledge through a Future from the root zone.
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
    clock.flushMicrotasks();
  }
}
