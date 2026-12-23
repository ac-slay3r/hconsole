import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_pronunciation_editor.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';

import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Exercise the real legacy SharedPreferences acknowledgment/cache behavior.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'local_voice_clone_wav_fixture.dart';

const _autoKey = 'voice_local_profile_auto_read';
const _liveKey = 'voice_local_profile_live_voice';
const _reply = 'A synthetic reply.';

class _PreferenceStore extends InMemorySharedPreferencesStore {
  _PreferenceStore(super.data) : super.withData();

  Completer<bool>? nextBoolWrite;
  Completer<bool>? nextProfileWrite;
  bool throwOnProfileWrite = false;
  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.$_autoKey' || key == 'flutter.$_liveKey') {
      writes.add(key);
      final gate = nextBoolWrite;
      nextBoolWrite = null;
      if (gate != null && !await gate.future) return false;
    }
    if (key.startsWith('flutter.voice_saved_profile_')) {
      writes.add(key);
      final gate = nextProfileWrite;
      nextProfileWrite = null;
      if (gate != null && !await gate.future) return false;
      if (throwOnProfileWrite) throw StateError('Synthetic failure');
    }
    return super.setValue(valueType, key, value);
  }
}

class _Player implements RateAwareTtsEngine {
  final calls = <(String, ReplyPlaybackSpeed)>[];
  Completer<void>? hold;
  Object? failure;

  @override
  Future<void> speak(
    String text, {
    ReplyPlaybackSpeed playbackSpeed = ReplyPlaybackSpeed.normal,
  }) async {
    calls.add((text, playbackSpeed));
    if (failure case final error?) throw error;
    await hold?.future;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _CloneAudio implements TtsAudioPlayback {
  final completion = StreamController<void>.broadcast();
  final played = Completer<void>();
  int plays = 0;

  @override
  Stream<void> get onComplete => completion.stream;

  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    plays++;
    completion.add(null);
    played.complete();
  }

  @override
  Future<void> playFile(String path) async => throw UnimplementedError();

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() => completion.close();
}

Future<void> _auto(
  VoiceService voice,
  String key, {
  AutoReadPlaybackRoute? route,
}) async {
  await voice.startAutoRead(
    messageKey: key,
    revision: 'r',
    markdown: _reply,
    playbackRoute: route,
  );
  await pumpEventQueue();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late VoiceService voice;
  late SharedPreferences prefs;
  late _PreferenceStore storage;
  late _Player profile;
  late _Player provider;
  late _Player legacyClone;
  late List<String> selected;
  late int providerCalls;
  Directory? fixtureRoot;

  setUp(() async {
    final previous = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    storage = _PreferenceStore({'flutter.voice_tts_engine': 'elevenlabs'});
    SharedPreferencesStorePlatform.instance = storage;
    addTearDown(() {
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = previous;
    });
    prefs = await SharedPreferences.getInstance();
    profile = _Player();
    provider = _Player();
    legacyClone = _Player();
    selected = [];
    providerCalls = 0;
    fixtureRoot = null;
  });

  Future<void> setupVoice({
    String? selectedProfile,
    bool enableAuto = false,
  }) async {
    if (selectedProfile != null) {
      await prefs.setString(localVoiceProfileActiveKey, selectedProfile);
    }
    if (enableAuto) await prefs.setBool(_autoKey, true);
    voice = VoiceService(prefs, SecureStorage());
    addTearDown(voice.dispose);
    voice.debugTtsFactory = () {
      providerCalls++;
      return provider;
    };
    voice.debugLocalCloneTtsFactory = () => legacyClone;
    voice.debugVoiceProfileTtsFactory = (id) {
      selected.add(id);
      return profile;
    };
  }

  test(
    'separate device-local opt-ins default off and publish only after ACK',
    () async {
      await setupVoice();
      expect(voice.useLocalProfileForAutoRead, isFalse);
      expect(voice.useLocalProfileForLiveVoice, isFalse);
      final gate = storage.nextBoolWrite = Completer<bool>();
      final wait = voice.setUseLocalProfileForLiveVoice(true);
      expect(voice.useLocalProfileForLiveVoice, isFalse);
      expect(await voice.setUseLocalProfileForAutoRead(true), isTrue);
      expect(voice.useLocalProfileForAutoRead, isTrue);
      expect(voice.useLocalProfileForLiveVoice, isFalse);
      gate.complete(true);
      expect(await wait, isTrue);
      expect(voice.useLocalProfileForLiveVoice, isTrue);
      final raw = await storage.getAll();
      expect(raw['flutter.$_autoKey'], true);
      expect(raw['flutter.$_liveKey'], true);
      SharedPreferences.resetStatic();
      final restarted = VoiceService(
        await SharedPreferences.getInstance(),
        SecureStorage(),
      );
      addTearDown(restarted.dispose);
      expect(restarted.useLocalProfileForAutoRead, isTrue);
      expect(restarted.useLocalProfileForLiveVoice, isTrue);
    },
  );

  for (final throws in [false, true]) {
    test(
      'failed Auto Read opt-in (throws=$throws) never reaches a provider',
      () async {
        await setupVoice(selectedProfile: 'a');
        final originalStandardRoute = voice.captureAutoReadPlaybackRoute();
        final gate = storage.nextBoolWrite = Completer<bool>();
        final write = voice.setUseLocalProfileForAutoRead(true);
        await _auto(voice, 'pending');
        expect(
          voice.readAloud.value.error,
          isA<LocalCloneReadAloudException>(),
        );
        expect(voice.useLocalProfileForAutoRead, isFalse);
        if (throws) {
          gate.completeError(StateError('Synthetic preference error'));
        } else {
          gate.complete(false);
        }
        expect(await write, isFalse);
        expect(voice.useLocalProfileForAutoRead, isFalse);
        expect(
          prefs.getBool(_autoKey),
          isTrue,
          reason: 'The cache is speculative.',
        );
        expect((await storage.getAll())['flutter.$_autoKey'], isNull);
        final reopened = VoiceService(prefs, SecureStorage());
        addTearDown(reopened.dispose);
        // A recreated service must not interpret the same speculative cache as
        // acknowledged local consent or allow provider playback in this process.
        reopened.debugTtsFactory = () {
          providerCalls++;
          return provider;
        };
        expect(reopened.useLocalProfileForAutoRead, isFalse);
        await _auto(reopened, 'reopened');
        expect(
          reopened.readAloud.value.error,
          isA<LocalCloneReadAloudException>(),
        );
        await _auto(voice, 'after-failure');
        expect(
          voice.readAloud.value.error,
          isA<LocalCloneReadAloudException>(),
        );
        expect(providerCalls, 0);
        expect(selected, isEmpty);

        expect(await voice.setUseLocalProfileForAutoRead(false), isTrue);
        await _auto(voice, 'pre-opt-in', route: originalStandardRoute);
        expect(providerCalls, 0, reason: 'The old reply was already revoked.');
        await _auto(voice, 'after-explicit-off');
        expect(provider.calls, [(_reply, ReplyPlaybackSpeed.normal)]);
      },
    );
  }

  test(
    'missing profile stays local on retry even after explicitly opting out',
    () async {
      await setupVoice(enableAuto: true);
      await _auto(voice, 'missing');
      expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());
      expect(await voice.setUseLocalProfileForAutoRead(false), isTrue);
      await voice.toggleReadAloud(
        messageKey: 'missing',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());
      expect(providerCalls, 0);
      expect(selected, isEmpty);
      expect(legacyClone.calls, isEmpty);
    },
  );

  test(
    'retry keeps the failed profile and its original playback speed',
    () async {
      await setupVoice(selectedProfile: 'a', enableAuto: true);
      profile.failure = StateError('synthetic local failure');
      await _auto(voice, 'retry');
      expect(voice.readAloud.value.phase, ReadAloudPhase.failed);
      expect(
        await voice.setReplyPlaybackSpeed(ReplyPlaybackSpeed.oneHalf),
        isTrue,
      );
      profile.failure = null;
      await voice.toggleReadAloud(
        messageKey: 'retry',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      expect(voice.readAloud.value.phase, ReadAloudPhase.idle);
      expect(selected, ['a', 'a']);
      expect(
        profile.calls,
        List.filled(2, (_reply, ReplyPlaybackSpeed.normal)),
      );
      expect(providerCalls, 0);
    },
  );

  test('Stop revokes a captured Auto Read route before completion', () async {
    await setupVoice(selectedProfile: 'a', enableAuto: true);
    final route = voice.captureAutoReadPlaybackRoute();
    await voice.stopAndDiscardReadAloud();
    await _auto(voice, 'late', route: route);
    expect(voice.readAloud.value.phase, ReadAloudPhase.idle);
    expect(selected, isEmpty);
    expect(providerCalls, 0);
  });

  test(
    'restoring the previous voice leaves the active manual reply alone',
    () async {
      await setupVoice(selectedProfile: 'a');
      final release = profile.hold = Completer<void>();
      await voice.toggleReadAloud(
        messageKey: 'manual',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      expect(voice.readAloud.value.phase, ReadAloudPhase.playing);
      try {
        await voice.localVoiceProfiles.usePreviousVoice();
        expect(voice.localVoiceProfiles.activeProfileId, isNull);
        expect(voice.readAloud.value.phase, ReadAloudPhase.playing);
        expect(profile.calls, [(_reply, ReplyPlaybackSpeed.normal)]);
        expect(providerCalls, 0);
      } finally {
        release.complete();
        await pumpEventQueue();
      }
    },
  );

  Future<LocalVoiceProfile> syntheticProfile() async {
    if (fixtureRoot == null) {
      final dir = fixtureRoot = await Directory.systemTemp.createTemp(
        'routing-profile-',
      );
      addTearDown(() => dir.delete(recursive: true));
      const channel = MethodChannel('hermes/local_voice_clone');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'getNoBackupRoot');
        return dir.path;
      });
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
    }
    final dir = fixtureRoot!;
    final store = LocalVoiceProfileStore(rootProvider: () async => dir);
    return store.createProfile(
      name: 'Synthetic profile B',
      transcript: 'Synthetic reference words.',
      reference: voiceWav(pcm: List.filled(48000, 1)),
      tuning: const VoiceProfileTuning(),
    );
  }

  test(
    'an explicit Auto Read default never selects the manual voice',
    () async {
      final b = await syntheticProfile();
      await prefs.setString('voice_saved_profile_auto_read_v1', b.id);
      await setupVoice(selectedProfile: 'legacy-manual', enableAuto: true);

      final route = voice.captureAutoReadPlaybackRoute();
      await voice.toggleReadAloud(
        messageKey: 'manual',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      await _auto(voice, 'automatic', route: route);
      expect(selected, ['legacy-manual', b.id]);
      expect(providerCalls, 0);
    },
  );

  test('manual and Live Voice can use different explicit defaults', () async {
    final manual = await syntheticProfile();
    final live = await syntheticProfile();
    await prefs.setString(
      'voice_saved_profile_manual_read_aloud_v1',
      manual.id,
    );
    await prefs.setString('voice_saved_profile_live_voice_v1', live.id);
    await setupVoice(selectedProfile: 'legacy');
    await voice.toggleReadAloud(
      messageKey: 'manual',
      revision: 'r',
      markdown: _reply,
    );
    await pumpEventQueue();

    final lease = voice.beginConversationSpeechLease();
    final disabled = voice.captureLiveVoiceReplyPlaybackRoute(lease);
    expect(disabled.requiresLocal, isFalse);
    expect(await voice.setUseLocalProfileForLiveVoice(true), isTrue);
    final enabled = voice.captureLiveVoiceReplyPlaybackRoute(lease);
    expect(enabled.requiresLocal, isTrue);
    expect(
      await voice.speakLocalProfileConversationReply(
        lease,
        enabled,
        _reply,
        onPlaybackStarted: () => true,
      ),
      isTrue,
    );
    expect(selected, [manual.id, live.id]);
    expect(voice.useLocalProfileForAutoRead, isFalse);
    expect(providerCalls, 0);
  });

  test('Live Voice opt-out and re-enable retire the captured reply', () async {
    await prefs.setString('voice_saved_profile_live_voice_v1', 'local');
    await setupVoice();
    expect(await voice.setUseLocalProfileForLiveVoice(true), isTrue);
    final lease = voice.beginConversationSpeechLease();
    final old = voice.captureLiveVoiceReplyPlaybackRoute(lease);
    expect(await voice.setUseLocalProfileForLiveVoice(false), isTrue);
    expect(await voice.setUseLocalProfileForLiveVoice(true), isTrue);

    expect(
      await voice.speakLocalProfileConversationReply(
        lease,
        old,
        _reply,
        onPlaybackStarted: () => true,
      ),
      isFalse,
    );
    expect(selected, isEmpty);
    await voice.prewarmConversationSpeech(lease, _reply);
    expect(await voice.enqueueConversationSpeech(lease, _reply), isFalse);
    expect(providerCalls, 0);
    final fresh = voice.captureLiveVoiceReplyPlaybackRoute(lease);
    expect(
      await voice.speakLocalProfileConversationReply(
        lease,
        fresh,
        _reply,
        onPlaybackStarted: () => true,
      ),
      isTrue,
    );
    expect(selected, ['local']);
  });

  test(
    'opting out during Auto Read preparation revokes that captured reply',
    () async {
      await prefs.setString('voice_saved_profile_auto_read_v1', 'local');
      await setupVoice(enableAuto: true);
      final preparation = Completer<bool>();
      voice.prepareReadAloudPlayback = () => preparation.future;
      await voice.startAutoRead(
        messageKey: 'old',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      expect(voice.readAloud.value.phase, ReadAloudPhase.preparing);
      expect(await voice.setUseLocalProfileForAutoRead(false), isTrue);
      expect(await voice.setUseLocalProfileForAutoRead(true), isTrue);
      preparation.complete(true);
      await pumpEventQueue();
      expect(selected, isEmpty);
      expect(providerCalls, 0);
      await _auto(voice, 'fresh');
      expect(selected, ['local']);
    },
  );

  for (final throws in [false, true]) {
    test(
      'failed explicit profile write stays unacknowledged (throws=$throws)',
      () async {
        final prior = await syntheticProfile();
        final replacement = await syntheticProfile();
        await setupVoice(enableAuto: true);
        const route = PlaybackProfileRoute.autoRead;
        expect(await voice.setDefaultPlaybackProfile(route, prior.id), isTrue);
        storage.throwOnProfileWrite = throws;
        final gate = storage.nextProfileWrite = Completer<bool>();
        final pending = voice.setDefaultPlaybackProfile(route, replacement.id);
        while (storage.writes.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        expect(voice.defaultPlaybackProfileId(route), prior.id);
        gate.complete(throws);
        expect(await pending, isFalse);
        expect(
          prefs.getString('voice_saved_profile_auto_read_v1'),
          replacement.id,
        );
        final recreated = VoiceService(prefs, SecureStorage());
        addTearDown(recreated.dispose);
        expect(recreated.defaultPlaybackProfileId(route), prior.id);
        await _auto(voice, 'after-failed-write');
        expect(selected, [prior.id]);
        expect(providerCalls, 0);
      },
    );
  }

  test('a default change is for a new turn, not a delayed reply', () async {
    final prior = await syntheticProfile();
    final next = await syntheticProfile();
    await setupVoice(enableAuto: true);
    const route = PlaybackProfileRoute.autoRead;
    expect(await voice.setDefaultPlaybackProfile(route, prior.id), isTrue);
    final delayed = voice.captureAutoReadPlaybackRoute();
    expect(await voice.setDefaultPlaybackProfile(route, next.id), isTrue);
    await _auto(voice, 'delayed-turn', route: delayed);
    await _auto(voice, 'new-turn');
    expect(selected, [prior.id, next.id]);
    expect(providerCalls, 0);
  });

  test('stale picker ownership never commits after model validation', () async {
    final b = await syntheticProfile();
    await setupVoice(selectedProfile: 'a');
    bool owns = true;
    final validating = Completer<bool>();
    voice.debugVoiceProfileModelInstalled = () => validating.future;
    final switchResult = voice.selectLocalReplyPlaybackProfile(
      b.id,
      isCurrent: () => owns,
    );
    owns = false;
    validating.complete(true);
    expect(await switchResult, isFalse);
    expect(voice.localVoiceProfiles.activeProfileId, 'a');
    expect(
      (await storage.getAll())['flutter.$localVoiceProfileActiveKey'],
      'a',
    );
  });

  test(
    'switch rejects a pending Auto Read captured for a different profile',
    () async {
      final b = await syntheticProfile();
      await setupVoice(selectedProfile: 'a', enableAuto: true);
      voice.debugVoiceProfileModelInstalled = () async => true;
      final oldRoute = voice.captureAutoReadPlaybackRoute();
      final leaseGate = Completer<bool>();
      voice.prepareReadAloudPlayback = () => leaseGate.future;
      await voice.startAutoRead(
        messageKey: 'old',
        revision: 'r',
        markdown: _reply,
        playbackRoute: oldRoute,
      );
      await pumpEventQueue();
      expect(voice.readAloud.value.phase, ReadAloudPhase.preparing);
      expect(
        await voice.selectLocalReplyPlaybackProfile(
          b.id,
          isCurrent: () => true,
        ),
        isTrue,
      );
      leaseGate.complete(true);
      await pumpEventQueue();
      expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());
      expect(selected, isEmpty);
      await voice.toggleReadAloud(
        messageKey: 'old',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      expect(selected, isEmpty, reason: 'Retry cannot borrow profile B.');
      await _auto(voice, 'fresh');
      expect(selected, [b.id]);
      expect(profile.calls, [(_reply, ReplyPlaybackSpeed.normal)]);
      expect(providerCalls, 0);
    },
  );

  test(
    'switch does not interrupt local audio that already owns playback',
    () async {
      final b = await syntheticProfile();
      await setupVoice(selectedProfile: 'a', enableAuto: true);
      voice.debugVoiceProfileModelInstalled = () async => true;
      final release = profile.hold = Completer<void>();
      await voice.startAutoRead(
        messageKey: 'active',
        revision: 'r',
        markdown: 'First line. Second line.',
      );
      await pumpEventQueue();
      expect(profile.calls, [('First line.', ReplyPlaybackSpeed.normal)]);
      try {
        expect(
          await voice.selectLocalReplyPlaybackProfile(
            b.id,
            isCurrent: () => true,
          ),
          isTrue,
        );
        expect(voice.readAloud.value.phase, ReadAloudPhase.playing);
      } finally {
        release.complete();
      }
      await pumpEventQueue();
      expect(profile.calls, [
        ('First line.', ReplyPlaybackSpeed.normal),
        ('Second line.', ReplyPlaybackSpeed.normal),
      ]);
      expect(selected, ['a']);
      expect(providerCalls, 0);
    },
  );

  test(
    'failed Live Voice consent blocks its configured playback route',
    () async {
      await setupVoice(selectedProfile: 'a');
      final lease = voice.beginConversationSpeechLease();
      final gate = storage.nextBoolWrite = Completer<bool>();
      final preference = voice.setUseLocalProfileForLiveVoice(true);
      expect(voice.useLocalProfileForLiveVoice, isFalse);
      expect(await voice.enqueueConversationSpeech(lease, _reply), isFalse);
      gate.complete(false);
      expect(await preference, isFalse);
      final route = voice.captureLiveVoiceReplyPlaybackRoute(lease);
      expect(route.requiresLocal, isTrue);
      await expectLater(
        voice.speakLocalProfileConversationReply(
          lease,
          route,
          _reply,
          onPlaybackStarted: () => true,
        ),
        throwsA(isA<LocalCloneReadAloudException>()),
      );
      await voice.prewarmConversationSpeech(lease, _reply);
      expect(await voice.enqueueConversationSpeech(lease, _reply), isFalse);
      expect(providerCalls, 0);
      expect(selected, isEmpty);
    },
  );

  test(
    'a removed profile cannot play or switch provider on a retained reply',
    () async {
      final b = await syntheticProfile();
      await setupVoice(selectedProfile: b.id, enableAuto: true);
      final route = voice.captureAutoReadPlaybackRoute();
      expect(
        await voice.selectLocalReplyPlaybackProfile(
          null,
          isCurrent: () => true,
        ),
        isTrue,
      );
      await voice.localVoiceProfiles.deleteProfile(b.id);
      await _auto(voice, 'removed', route: route);
      expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());
      await voice.toggleReadAloud(
        messageKey: 'removed',
        revision: 'r',
        markdown: _reply,
      );
      await pumpEventQueue();
      expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());
      expect(providerCalls, 0);
      expect(selected, isEmpty);
    },
  );

  test(
    'profile playback rewrites rendered text once at local synthesis',
    () async {
      final saved = await syntheticProfile();
      await setupVoice(selectedProfile: saved.id, enableAuto: true);
      voice.debugVoiceProfileTtsFactory = null;
      final audio = _CloneAudio();
      final texts = <String>[];
      voice.debugLocalClonePlaybackFactory = () => audio;
      voice.debugLocalCloneSynthesis =
          (
            String? id,
            Uint8List reference,
            String text,
            Future<void> cancelled,
          ) async {
            expect(id, saved.id);
            expect(reference, isNotEmpty);
            texts.add(text);
            return voiceWav(pcm: List.filled(48000, 1));
          };
      await voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Acme', 'global acme'),
        VoicePronunciationRule('manual', 'handbook'),
        VoicePronunciationRule('ack mee', 'rewritten twice'),
      ]);
      await voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Acme', 'ack mee'),
      ], profileId: saved.id);
      await voice.startAutoRead(
        messageKey: 'dictionary',
        revision: 'r',
        markdown: 'Acme [manual](https://example.test/Acme)',
      );
      await audio.played.future.timeout(const Duration(seconds: 3));
      expect(texts, ['ack mee handbook.']);
      expect(audio.plays, 1);
      expect(providerCalls, 0);
    },
  );

  void registerAuditionTest({required bool exact}) {
    testWidgets(
      'editor auditions ${exact ? 'exact' : 'default'} profile without a second rewrite',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        Future<void> waitFor(bool Function() ready) async {
          for (var i = 0; i < 100 && !ready(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(ready(), isTrue);
        }

        final wav = voiceWav(pcm: List.filled(48000, 1));
        late String exactId;
        late String defaultId;
        late String activeId;
        final started = <(String?, String)>[];
        final result = Completer<Uint8List>();
        var cancelled = false;
        var plays = 0;
        await tester.runAsync(() async {
          exactId = (await syntheticProfile()).id;
          defaultId = (await syntheticProfile()).id;
          activeId = (await syntheticProfile()).id;
          await setupVoice(selectedProfile: activeId);
          expect(
            await voice.setDefaultPlaybackProfile(
              PlaybackProfileRoute.manualReadAloud,
              defaultId,
            ),
            isTrue,
          );
          voice.debugLocalClonePlaybackFactory = () {
            plays++;
            return _CloneAudio();
          };
          voice.debugLocalCloneSynthesis =
              (id, reference, text, cancellation) async {
                started.add((id, text));
                unawaited(cancellation.then((_) => cancelled = true));
                return exact ? result.future : wav;
              };
          await voice.voicePronunciationStore.replaceRules([
            VoicePronunciationRule('Acme', 'ack mee'),
            VoicePronunciationRule('ack mee', 'rewritten twice'),
          ], profileId: exact ? exactId : null);
        });
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: Strings.localizationsDelegates,
            supportedLocales: Strings.supportedLocales,
            home: VoicePronunciationEditor(
              store: voice.voicePronunciationStore,
              profileId: exact ? exactId : null,
              playPreview: voice.previewVoicePronunciation,
            ),
          ),
        );
        final play = find.text('Play preview');
        await waitFor(
          () => find.text('Add pronunciation rule').evaluate().isNotEmpty,
        );
        await tester.scrollUntilVisible(
          play,
          100,
          scrollable: find
              .descendant(
                of: find.byKey(const ValueKey('voice-pronunciation-list')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.ensureVisible(play);
        await tester.tap(play.hitTestable());
        await tester.pump();
        await waitFor(
          () =>
              started.isNotEmpty ||
              find
                  .text('Couldn’t play the on-device preview. Try again.')
                  .evaluate()
                  .isNotEmpty,
        );
        expect(started, [(exact ? exactId : defaultId, 'ack mee')]);
        if (exact) {
          final stop = find.text('Stop preview');
          await tester.ensureVisible(stop);
          await tester.tap(stop.hitTestable());
          await waitFor(() => cancelled);
          result.complete(wav);
          await tester.pumpAndSettle();
          expect(plays, 0);
        } else {
          await waitFor(() => plays == 1 && !voice.speaking.value);
        }
        expect(prefs.getString(localVoiceProfileActiveKey), activeId);
        expect(providerCalls, 0);
      },
    );
  }

  test(
    'unreadable dictionary blocks profile synthesis without a provider',
    () async {
      final saved = await syntheticProfile();
      await setupVoice(selectedProfile: saved.id, enableAuto: true);
      voice.debugVoiceProfileTtsFactory = null;
      var synthCalls = 0;
      voice.debugLocalClonePlaybackFactory = _CloneAudio.new;
      voice.debugLocalCloneSynthesis = (_, _, _, _) async {
        synthCalls++;
        return voiceWav(pcm: List.filled(48000, 1));
      };
      await voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('synthetic', 'test'),
      ]);
      final rules = File.fromUri(
        fixtureRoot!.uri.resolve('pronunciation/rules.json'),
      );
      await rules.writeAsString('not valid JSON');
      final failed = Completer<void>();
      void observe() {
        if (!failed.isCompleted && voice.readAloud.value.error != null) {
          failed.complete();
        }
      }

      voice.readAloud.addListener(observe);
      try {
        await _auto(voice, 'corrupt');
        await failed.future.timeout(const Duration(seconds: 3));
        expect(
          voice.readAloud.value.error,
          isA<LocalCloneReadAloudException>(),
        );
        expect(synthCalls, 0);
        expect(providerCalls, 0);
      } finally {
        voice.readAloud.removeListener(observe);
      }
    },
  );

  test('missing local model fails closed on the real engine path', () async {
    final b = await syntheticProfile();
    await setupVoice(selectedProfile: b.id, enableAuto: true);
    voice.debugVoiceProfileTtsFactory = null;
    await _auto(voice, 'missing-model');
    expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());
    expect(providerCalls, 0);
    expect(legacyClone.calls, isEmpty);
  });

  test(
    'disposed service rejects a previously captured automatic reply',
    () async {
      await setupVoice(selectedProfile: 'a', enableAuto: true);
      final route = voice.captureAutoReadPlaybackRoute();
      await voice.dispose();
      await _auto(voice, 'after-dispose', route: route);
      expect(selected, isEmpty);
      expect(providerCalls, 0);
    },
  );

  test('Stop fences a late lease ACK and a later reply still plays', () async {
    await setupVoice(selectedProfile: 'a', enableAuto: true);
    final blocked = Completer<bool>();
    voice.prepareReadAloudPlayback = () => blocked.future;
    await voice.startAutoRead(
      messageKey: 'old',
      revision: '1',
      markdown: 'Old synthetic reply.',
    );
    await pumpEventQueue();
    expect(voice.readAloud.value.phase, ReadAloudPhase.preparing);
    await voice.stopAndDiscardReadAloud();
    voice.prepareReadAloudPlayback = () async => true;
    await voice.startAutoRead(
      messageKey: 'new',
      revision: '2',
      markdown: _reply,
    );
    await pumpEventQueue();
    blocked.complete(true);
    await pumpEventQueue();
    expect(profile.calls, [(_reply, ReplyPlaybackSpeed.normal)]);
    expect(providerCalls, 0);
  });

  registerAuditionTest(exact: true);
}
