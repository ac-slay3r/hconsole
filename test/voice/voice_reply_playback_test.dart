import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/core/services/voice/voice_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Prefs implements SharedPreferences {
  final writes = <(double, Completer<bool>)>[];
  Object? stored;

  @override
  Object? get(String key) => stored;

  @override
  bool? getBool(String key) => null;

  @override
  Future<bool> setDouble(String key, double value) async {
    final gate = Completer<bool>();
    writes.add((value, gate));
    final committed = await gate.future;
    if (committed) stored = value;
    return committed;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Playback implements TtsAudioPlayback, RateAwareTtsAudioPlayback {
  final _completion = StreamController<void>.broadcast();
  final starts = <double>[];
  double rate = 1.0;
  Future<void>? rateGate;

  @override
  Stream<void> get onComplete => _completion.stream;

  @override
  Future<void> setPlaybackRate(double value) async {
    await rateGate;
    rate = value;
  }

  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    starts.add(rate);
  }

  void complete() => _completion.add(null);

  @override
  Future<void> playFile(String path) async => throw UnimplementedError();
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async => _completion.close();
}

HermesServerTtsEngine _engine(
  _Playback playback,
  List<String> requests, {
  TtsAudioPlaybackFactory? replacement,
}) => HermesServerTtsEngine(
  synthesize: (text) async {
    requests.add(text);
    return {'ok': true, 'data_url': 'data:audio/mpeg;base64,AAEC'};
  },
  playback: playback,
  playbackFactory: replacement ?? _Playback.new,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('preference publishes only successful saves in call order', () async {
    SharedPreferences.setMockInitialValues({});
    final initialSettings = VoiceSettings.load(
      await SharedPreferences.getInstance(),
    );
    final prefs = _Prefs();
    final service = VoiceService(
      prefs,
      SecureStorage(),
      initialSettings: initialSettings,
    );
    addTearDown(service.dispose);
    final observed = <ReplyPlaybackSpeed>[];
    service.replyPlaybackSpeed.addListener(
      () => observed.add(service.replyPlaybackSpeed.value),
    );
    expect(service.replyPlaybackSpeed.value, ReplyPlaybackSpeed.normal);

    final failed = service.setReplyPlaybackSpeed(ReplyPlaybackSpeed.oneHalf);
    final success = service.setReplyPlaybackSpeed(
      ReplyPlaybackSpeed.threeQuarter,
    );
    await pumpEventQueue();
    expect(prefs.writes.map((entry) => entry.$1), [1.5]);
    expect(observed, isEmpty);
    prefs.writes.first.$2.complete(false);
    expect(await failed, isFalse);
    await pumpEventQueue();
    expect(observed, isEmpty);
    expect(prefs.writes.map((entry) => entry.$1), [1.5, 0.75]);
    prefs.writes.last.$2.complete(true);
    expect(await success, isTrue);
    expect(observed, [ReplyPlaybackSpeed.threeQuarter]);

    final reloaded = VoiceService(
      prefs,
      SecureStorage(),
      initialSettings: initialSettings,
    );
    addTearDown(reloaded.dispose);
    expect(reloaded.replyPlaybackSpeed.value, ReplyPlaybackSpeed.threeQuarter);
  });

  test(
    'read-aloud holds its rate across chunks and a replay takes the new rate',
    () async {
      SharedPreferences.setMockInitialValues({});
      final service = VoiceService(
        await SharedPreferences.getInstance(),
        SecureStorage(),
      );
      addTearDown(service.dispose);
      final player = _Playback();
      final requests = <String>[];
      final engine = _engine(player, requests);
      service.debugTtsFactory = () => engine;
      expect(
        await service.setReplyPlaybackSpeed(ReplyPlaybackSpeed.threeQuarter),
        isTrue,
      );

      final first = service.speak('First sentence. Second sentence.');
      await pumpEventQueue();
      expect(player.starts, [0.75]);
      expect(
        await service.setReplyPlaybackSpeed(ReplyPlaybackSpeed.normal),
        isTrue,
      );
      player.complete();
      await pumpEventQueue();
      expect(player.starts, [0.75, 0.75]);
      player.complete();
      await first;

      final replay = service.speak('First sentence. Second sentence.');
      await pumpEventQueue();
      expect(player.starts, [0.75, 0.75, 1]);
      expect(requests, [
        'First sentence.',
        'Second sentence.',
        'First sentence.',
      ]);
      player.complete();
      await pumpEventQueue();
      player.complete();
      await replay;
    },
  );

  test('conversation keeps one rate for all fragments of a reply', () async {
    SharedPreferences.setMockInitialValues({});
    final service = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    addTearDown(service.dispose);
    final player = _Playback();
    service.debugTtsFactory = () => _engine(player, []);
    final lease = service.beginConversationSpeechLease();
    await service.setReplyPlaybackSpeed(ReplyPlaybackSpeed.oneHalf);
    expect(
      await service.enqueueConversationSpeech(lease, 'First fragment.'),
      isTrue,
    );
    await pumpEventQueue();
    expect(player.starts, [1.5]);
    await service.setReplyPlaybackSpeed(ReplyPlaybackSpeed.threeQuarter);
    expect(
      await service.enqueueConversationSpeech(lease, 'Later fragment.'),
      isTrue,
    );
    player.complete();
    await pumpEventQueue();
    expect(player.starts, [1.5, 1.5]);
    player.complete();
    await service.waitSpeechDone();

    service.resetConversationReplyPlaybackSpeed(lease);
    expect(
      await service.enqueueConversationSpeech(lease, 'Next reply.'),
      isTrue,
    );
    await pumpEventQueue();
    expect(player.starts, [1.5, 1.5, 0.75]);
    player.complete();
    await service.waitSpeechDone();
  });

  test(
    'a cancelled rate setup cannot start playback on the replacement',
    () async {
      final old = _Playback();
      final next = _Playback();
      final rateGate = Completer<void>();
      old.rateGate = rateGate.future;
      final engine = _engine(old, [], replacement: () => next);
      addTearDown(engine.dispose);

      final stale = engine.speak(
        'Old reply',
        playbackSpeed: ReplyPlaybackSpeed.threeQuarter,
      );
      await pumpEventQueue();
      expect(old.starts, isEmpty);
      await engine.stop();
      final current = engine.speak(
        'New reply',
        playbackSpeed: ReplyPlaybackSpeed.doubleSpeed,
      );
      await pumpEventQueue();
      expect(next.starts, [2]);
      rateGate.complete();
      await stale;
      expect(old.starts, isEmpty);
      expect(next.rate, 2);
      next.complete();
      await current;
    },
  );
}
