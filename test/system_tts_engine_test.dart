import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_tts');
  const settingsChannel = MethodChannel('hermes/platform_info');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(settingsChannel, null);
    debugDefaultTargetPlatformOverride = null;
    resetSystemTtsDiscoveryForTesting();
  });

  List<(String, int)> mockAndroidTts({
    required int Function() systemRate,
    Future<int> Function()? readSystemRate,
    Future<void> Function(int)? acknowledgeRate,
  }) {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final spoken = <(String, int)>[];
    int? override;
    messenger.setMockMethodCallHandler(settingsChannel, (call) async {
      expect(call.method, 'getTtsDefaultRate');
      expect(call.arguments, isNull);
      return readSystemRate == null ? systemRate() : await readSystemRate();
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getLanguages':
          return ['en-US'];
        case 'setSpeechRate':
          // flutter_tts doubles a Kotlin Float; Android multiplies it by 100
          // and truncates to an integer stored on the shared engine.
          final rate = Float32List(1)..[0] = call.arguments as double;
          rate[0] = rate[0] * 2 * 100;
          final applied = rate[0].truncate();
          override = applied;
          await acknowledgeRate?.call(applied);
        case 'speak':
          spoken.add((call.arguments as String, override ?? systemRate()));
      }
      return 1;
    });
    return spoken;
  }

  Future<VoiceService> withSystemVoice(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    final service = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    addTearDown(service.dispose);
    service.debugTtsFactory = () => DeviceTtsEngine(lang: 'en');
    return service;
  }

  test('Android replies without an app preference use the OS rate', () async {
    final spoken = mockAndroidTts(systemRate: () => 53);
    final service = await withSystemVoice({});
    expect(service.replyPlaybackSpeed.value, ReplyPlaybackSpeed.normal);
    await service.speak('Default reply.');
    expect(spoken, [('Default reply.', 53)]);
  });

  test(
    'Android notice and preview restore the OS rate after a reply',
    () async {
      var osRate = 53;
      final spoken = mockAndroidTts(systemRate: () => osRate);
      final service = await withSystemVoice({
        'voice_reply_playback_speed': 1.5,
      });
      final notice = DeviceTtsEngine(lang: 'en');
      final preview = DeviceTtsEngine(lang: 'en');
      expect(service.replyPlaybackSpeed.value, ReplyPlaybackSpeed.oneHalf);
      await service.speak('Read this reply.');
      await notice.speak('Notice.');
      osRate = 125;
      await preview.speak('Preview.');
      expect(spoken, [
        ('Read this reply.', 150),
        ('Notice.', 53),
        ('Preview.', 125),
      ]);
    },
  );

  test(
    'Android stop during a rate read lets the next reply speak first',
    () async {
      final reading = Completer<void>();
      final release = Completer<int>();
      final spoken = mockAndroidTts(
        systemRate: () => 125,
        readSystemRate: () {
          reading.complete();
          return release.future;
        },
      );
      final engine = DeviceTtsEngine(lang: 'en');
      await engine.speak('Reply.', playbackSpeed: ReplyPlaybackSpeed.oneHalf);
      final stale = engine.speak('Stale notice.');
      await Future.any([reading.future, stale]);
      expect(reading.isCompleted, isTrue);
      await engine.stop();
      try {
        await engine
            .speak('Next reply.', playbackSpeed: ReplyPlaybackSpeed.oneHalf)
            .timeout(const Duration(seconds: 1));
      } finally {
        release.complete(125);
        await stale;
      }
      expect(spoken, [('Reply.', 150), ('Next reply.', 150)]);
    },
  );

  for (final dispose in [false, true]) {
    final action = dispose ? 'dispose' : 'stop';
    test('Android $action releases a held rate acknowledgement', () async {
      final rateApplied = Completer<int>();
      final release = Completer<void>();
      final spoken = mockAndroidTts(
        systemRate: () => 53,
        acknowledgeRate: (rate) async {
          if (rateApplied.isCompleted) return;
          rateApplied.complete(rate);
          await release.future;
        },
      );
      final engine = DeviceTtsEngine(lang: 'en');
      final stale = engine.speak(
        'Stale reply.',
        playbackSpeed: ReplyPlaybackSpeed.oneHalf,
      );
      Future<void>? replacement;
      try {
        expect(
          await Future.any([rateApplied.future, stale.then((_) => null)]),
          150,
        );
        if (dispose) {
          await engine.dispose();
        } else {
          await engine.stop();
        }
        replacement = DeviceTtsEngine(lang: 'en').speak('Replacement.');
        // Drain ready channel work without releasing the old native reply.
        await Future<void>.delayed(Duration.zero);
        expect(spoken, [('Replacement.', 53)]);
      } finally {
        release.complete();
        await stale;
        await replacement;
      }
      await Future<void>.delayed(Duration.zero);
      expect(spoken, [('Replacement.', 53)]);
    });
  }

  test('elige el motor instalado cuando no hay predeterminado', () {
    expect(
      selectSystemTtsEngine(const ['app.grapheneos.speechservices'], null),
      'app.grapheneos.speechservices',
    );
  });

  test('descubre y cachea un motor TTS disponible', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'getEngines' => ['app.grapheneos.speechservices'],
            'getDefaultEngine' => null,
            'getLanguages' => ['es-ES'],
            'setEngine' ||
            'setLanguage' ||
            'awaitSpeakCompletion' ||
            'stop' ||
            'speak' => 1,
            _ => null,
          };
        });

    final engine = await systemTtsEngine();
    final cached = await systemTtsEngine();

    expect(engine, 'app.grapheneos.speechservices');
    expect(cached, engine);
    expect(calls.where((call) => call.method == 'getEngines'), hasLength(1));
  });

  test(
    'una ausencia inicial no impide descubrir un motor instalado después',
    () async {
      var discoveries = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            return switch (call.method) {
              'getEngines' =>
                ++discoveries == 1
                    ? <String>[]
                    : ['app.grapheneos.speechservices'],
              'getDefaultEngine' => null,
              _ => null,
            };
          });

      expect(await systemTtsEngine(), isNull);
      expect(await systemTtsEngine(), 'app.grapheneos.speechservices');
      expect(discoveries, 2);
    },
  );
}
