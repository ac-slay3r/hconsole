import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Engine implements TtsEngine {
  final spoken = <String>[];
  @override
  Future<void> speak(String text) async => spoken.add(text);
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const messageKey = 'synthetic';
  const revision = 'r';
  const text = 'A small synthetic example.';
  late VoiceService service;
  late _Engine standard;
  late _Engine originalClone;
  late _Engine profile;
  late List<String> selectedIds;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      localVoiceProfileActiveKey: 'synthetic-profile',
      localVoiceCloneReadAloudKey: true,
      'voice_tts_engine': 'elevenlabs',
    });
    service = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    addTearDown(service.dispose);
    standard = _Engine();
    originalClone = _Engine();
    profile = _Engine();
    selectedIds = [];
    service.debugTtsFactory = () => standard;
    service.debugLocalCloneTtsFactory = () => originalClone;
    service.debugVoiceProfileTtsFactory = (id) {
      selectedIds.add(id);
      return profile;
    };
  });

  Future<void> manual() async {
    await service.toggleReadAloud(
      messageKey: messageKey,
      revision: revision,
      markdown: text,
    );
    await pumpEventQueue();
  }

  test(
    'manual playback selects the exact saved profile instead of the legacy clone',
    () async {
      await manual();
      expect(selectedIds, ['synthetic-profile']);
      expect(profile.spoken, [text]);
      expect(originalClone.spoken, isEmpty);
      expect(standard.spoken, isEmpty);
    },
  );

  test(
    'a paused automatic reply adopts the selected profile on manual resume',
    () async {
      final first = Completer<bool>();
      var preparations = 0;
      service.prepareReadAloudPlayback = () async =>
          ++preparations == 1 ? first.future : true;
      addTearDown(() {
        if (!first.isCompleted) first.complete(true);
      });
      await service.startAutoRead(
        messageKey: messageKey,
        revision: revision,
        markdown: text,
      );
      await pumpEventQueue();
      expect(service.readAloud.value.origin, ReadAloudOrigin.automatic);
      await manual();
      expect(service.readAloud.value.phase, ReadAloudPhase.paused);
      await manual();
      first.complete(true);
      await pumpEventQueue();
      expect(selectedIds, ['synthetic-profile']);
      expect(profile.spoken, [text]);
      expect(originalClone.spoken, isEmpty);
      expect(standard.spoken, isEmpty);
    },
  );

  test(
    'missing profile fails closed instead of borrowing another voice',
    () async {
      service.debugVoiceProfileTtsFactory = (id) =>
          throw StateError('Synthetic missing profile');
      await manual();
      expect(
        service.readAloud.value.error,
        isA<LocalCloneReadAloudException>(),
      );
      expect(originalClone.spoken, isEmpty);
      expect(standard.spoken, isEmpty);
    },
  );

  test('persisted Auto Read opt-in uses the exact active profile', () async {
    SharedPreferences.setMockInitialValues({
      localVoiceProfileActiveKey: 'synthetic-profile',
      'voice_local_profile_auto_read': true,
    });
    final optedIn = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    addTearDown(optedIn.dispose);
    var providerCalls = 0;
    optedIn.debugTtsFactory = () {
      providerCalls++;
      return standard;
    };
    optedIn.debugVoiceProfileTtsFactory = (id) {
      selectedIds.add(id);
      return profile;
    };
    await optedIn.startAutoRead(
      messageKey: messageKey,
      revision: revision,
      markdown: text,
    );
    await pumpEventQueue();
    expect(selectedIds, ['synthetic-profile']);
    expect(profile.spoken, [text]);
    expect(providerCalls, 0);
  });

  test('automatic reading still uses its configured voice', () async {
    await service.startAutoRead(
      messageKey: messageKey,
      revision: revision,
      markdown: text,
    );
    await pumpEventQueue();
    expect(selectedIds, isEmpty);
    expect(originalClone.spoken, isEmpty);
    expect(standard.spoken, [text]);
  });
}
