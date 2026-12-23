import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TraceTts implements RateAwareTtsEngine {
  _TraceTts({this.fail = false, this.failOnCall, this.firstPlayback});
  final bool fail;
  final int? failOnCall;
  final Future<void>? firstPlayback;
  final calls = <(String, ReplyPlaybackSpeed)>[];
  var disposed = false;

  @override
  Future<void> speak(
    String text, {
    ReplyPlaybackSpeed playbackSpeed = ReplyPlaybackSpeed.normal,
  }) async {
    calls.add((text, playbackSpeed));
    if (fail || calls.length == failOnCall) {
      throw StateError('Mock synthesis unavailable');
    }
    if (calls.length == 1 && firstPlayback != null) await firstPlayback;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async => disposed = true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<VoiceService> voiceService(
    _TraceTts standard,
    _TraceTts clone, {
    bool enabled = true,
  }) async {
    SharedPreferences.setMockInitialValues({
      'local_voice_clone_read_aloud': enabled,
      'voice_reply_playback_speed': 1.5,
      'voice_tts_engine': 'elevenlabs',
    });
    final service = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    service.debugTtsFactory = () => standard;
    service.debugLocalCloneTtsFactory = () => clone;
    addTearDown(service.dispose);
    return service;
  }

  const reply = 'Read this on my phone.';

  Future<void> read(VoiceService service, {String markdown = reply}) async {
    await service.toggleReadAloud(
      messageKey: 'm',
      revision: 'r',
      markdown: markdown,
    );
    await pumpEventQueue();
  }

  Future<void> autoRead(VoiceService service, {String markdown = reply}) async {
    await service.startAutoRead(
      messageKey: 'm',
      revision: 'r',
      markdown: markdown,
    );
    await pumpEventQueue();
  }

  test(
    'first tap pauses automatic read before dispatch; next uses clone',
    () async {
      final standard = _TraceTts();
      final clone = _TraceTts();
      final service = await voiceService(standard, clone);
      final automaticPreparation = Completer<bool>();
      var preparations = 0;
      service.prepareReadAloudPlayback = () async =>
          ++preparations == 1 ? automaticPreparation.future : true;
      addTearDown(() {
        if (!automaticPreparation.isCompleted) {
          automaticPreparation.complete(true);
        }
      });

      await autoRead(service);
      expect(preparations, 1);
      expect(service.readAloud.value.phase, ReadAloudPhase.preparing);
      expect(service.readAloud.value.origin, ReadAloudOrigin.automatic);
      await read(service);
      expect(service.readAloud.value.phase, ReadAloudPhase.paused);
      expect(clone.calls, isEmpty);
      expect(standard.calls, isEmpty);

      await read(service);
      automaticPreparation.complete(true);
      await pumpEventQueue();
      expect(standard.calls, isEmpty, reason: 'Manual resume must stay local');
      expect(clone.calls, [(reply, ReplyPlaybackSpeed.oneHalf)]);
    },
  );

  test(
    'a playing automatic read pauses on tap and continues locally',
    () async {
      final automaticPlayback = Completer<void>();
      final standard = _TraceTts(firstPlayback: automaticPlayback.future);
      final clone = _TraceTts();
      final service = await voiceService(standard, clone);
      addTearDown(() {
        if (!automaticPlayback.isCompleted) automaticPlayback.complete();
      });

      await autoRead(service);
      expect(service.readAloud.value.phase, ReadAloudPhase.playing);
      expect(standard.calls, [(reply, ReplyPlaybackSpeed.oneHalf)]);
      await read(service);
      expect(service.readAloud.value.phase, ReadAloudPhase.paused);
      expect(clone.calls, isEmpty);

      await read(service);
      automaticPlayback.complete();
      await pumpEventQueue();
      expect(standard.calls, [(reply, ReplyPlaybackSpeed.oneHalf)]);
      expect(clone.calls, [(reply, ReplyPlaybackSpeed.oneHalf)]);
    },
  );

  test(
    'manual retry of failed automatic read uses only clone at failed chunk',
    () async {
      const first = 'The first chunk played.';
      const second = 'The second chunk failed.';
      const markdown = '$first $second';
      final standard = _TraceTts(failOnCall: 2);
      final clone = _TraceTts(fail: true);
      final service = await voiceService(standard, clone);

      await autoRead(service, markdown: markdown);
      expect(service.readAloud.value.phase, ReadAloudPhase.failed);
      expect(service.readAloud.value.origin, ReadAloudOrigin.automatic);
      expect(standard.calls.map((call) => call.$1), [first, second]);
      expect(clone.calls, isEmpty);

      await read(service, markdown: markdown);
      expect(standard.calls.map((call) => call.$1), [
        first,
        second,
      ], reason: 'Manual retry must not send the reply to the standard voice');
      expect(clone.calls, [(second, ReplyPlaybackSpeed.oneHalf)]);
      expect(service.readAloud.value.origin, ReadAloudOrigin.manual);
      expect(
        service.readAloud.value.error,
        isA<LocalCloneReadAloudException>(),
      );
    },
  );

  test('clone-off manual retry retains the standard voice', () async {
    final standard = _TraceTts(failOnCall: 1);
    final clone = _TraceTts();
    final service = await voiceService(standard, clone, enabled: false);

    await autoRead(service);
    expect(service.readAloud.value.phase, ReadAloudPhase.failed);
    await read(service);
    expect(standard.calls.map((call) => call.$1), [reply, reply]);
    expect(clone.calls, isEmpty);
    expect(service.readAloud.value.phase, ReadAloudPhase.idle);
  });

  test(
    'an opted-in manual reply uses only the clone at the current speed',
    () async {
      final standard = _TraceTts();
      final clone = _TraceTts();
      final service = await voiceService(standard, clone);
      await read(service);
      expect(clone.calls, [
        ('Read this on my phone.', ReplyPlaybackSpeed.oneHalf),
      ]);
      expect(clone.disposed, isTrue);
      expect(standard.calls, isEmpty);
    },
  );

  test(
    'clone failure is surfaced and never falls back to the standard provider',
    () async {
      final standard = _TraceTts();
      final clone = _TraceTts(fail: true);
      final service = await voiceService(standard, clone);
      await read(service);
      expect(
        service.readAloud.value.error,
        isA<LocalCloneReadAloudException>(),
      );
      expect(standard.calls, isEmpty);
      expect(clone.disposed, isTrue);
    },
  );

  test(
    'automatic playback and the unselected manual path keep the old voice',
    () async {
      final standard = _TraceTts();
      final clone = _TraceTts();
      final service = await voiceService(standard, clone);
      await service.startAutoRead(
        messageKey: 'auto',
        revision: 'r',
        markdown: 'Automatic reply.',
      );
      await pumpEventQueue();
      expect(standard.calls.single.$1, 'Automatic reply.');
      expect(clone.calls, isEmpty);

      final secondStandard = _TraceTts();
      final secondClone = _TraceTts();
      final second = await voiceService(
        secondStandard,
        secondClone,
        enabled: false,
      );
      await read(second);
      expect(secondStandard.calls.single.$1, 'Read this on my phone.');
      expect(secondClone.calls, isEmpty);
      expect(second.readAloud.value.phase, isNot(ReadAloudPhase.failed));
    },
  );
}
