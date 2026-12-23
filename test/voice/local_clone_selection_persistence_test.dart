import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_store.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
// The legacy store is the platform seam used by the real SharedPreferences.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'local_voice_clone_wav_fixture.dart';

const _selection = 'flutter.$localVoiceCloneReadAloudKey';
const _removalPending = 'flutter.local_voice_clone_removal_pending';
const _channel = MethodChannel('hermes/local_voice_clone');

class _Persistence extends InMemorySharedPreferencesStore {
  _Persistence() : super.withData({_selection: true});

  String? removeFailure;
  bool failFinishingRemoval = false;

  @override
  Future<bool> remove(String key) async {
    if (key == _selection) {
      if (removeFailure == 'false') return false;
      if (removeFailure == 'throw') throw PlatformException(code: 'test');
    }
    if (key == _removalPending && failFinishingRemoval) return false;
    return super.remove(key);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late SharedPreferences prefs;
  late _Persistence platform;
  late LocalVoiceCloneStore store;
  late VoiceService service;

  setUp(() async {
    final previous = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    platform = _Persistence();
    SharedPreferencesStorePlatform.instance = platform;
    addTearDown(() {
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = previous;
    });
    prefs = await SharedPreferences.getInstance();
    dir = await Directory.systemTemp.createTemp('local-clone-selection-');
    addTearDown(() => dir.delete(recursive: true));
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      expect(call.method, 'getNoBackupRoot');
      return dir.path;
    });
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        null,
      ),
    );
    store = LocalVoiceCloneStore(rootProvider: () async => dir);
    await store.saveReference(voiceWav(pcm: List.filled(48000, 1)));
    service = VoiceService(prefs, SecureStorage());
    addTearDown(service.dispose);
    await service.localVoiceClone.refresh();
    expect(service.localVoiceClone.hasSavedVoice, isTrue);
  });

  test(
    'filesystem failure keeps the remove retry local after reload',
    () async {
      final obstruction = Directory('${dir.path}/.reference.pending');
      await obstruction.create();
      await File('${obstruction.path}/blocked').writeAsString('synthetic');
      await service.localVoiceClone.removeVoice();
      expect(service.localVoiceClone.error, isNotNull);
      expect(service.localVoiceClone.hasSavedVoice, isTrue);
      await _expectNoStandardProvider(service);
      await obstruction.delete(recursive: true);
      expect(await store.loadReference(), isNotNull);

      final fresh = await _freshPreferences();
      expect(fresh.containsKey(localVoiceCloneReadAloudKey), isFalse);
      final restarted = VoiceService(fresh, SecureStorage());
      addTearDown(restarted.dispose);
      await restarted.localVoiceClone.refresh();
      expect(restarted.localVoiceClone.hasSavedVoice, isTrue);
      expect(restarted.localVoiceClone.isRemovalPending, isTrue);
      expect(restarted.localVoiceClone.isVoiceSelected, isFalse);
      await _expectNoStandardProvider(restarted);
      await restarted.localVoiceClone.removeVoice();
      expect(restarted.localVoiceClone.error, isNull);
      expect(restarted.localVoiceClone.hasSavedVoice, isFalse);
      expect(await store.loadReference(), isNull);
      await prefs.reload();
      expect(prefs.containsKey(localVoiceCloneReadAloudKey), isFalse);
    },
  );

  test(
    'manual retry of an automatic failure stays local during removal recovery',
    () async {
      platform.failFinishingRemoval = true;
      await service.localVoiceClone.removeVoice();
      final fresh = await _freshPreferences();
      expect(fresh.containsKey(localVoiceCloneReadAloudKey), isFalse);
      final restarted = VoiceService(fresh, SecureStorage());
      addTearDown(restarted.dispose);
      final standard = _TraceEngine(fail: true);
      final clone = _TraceEngine();
      restarted.debugTtsFactory = () => standard;
      restarted.debugLocalCloneTtsFactory = () => clone;
      await restarted.startAutoRead(
        messageKey: 'synthetic',
        revision: '1',
        markdown: 'Synthetic retry text.',
      );
      await pumpEventQueue();
      expect(restarted.readAloud.value.phase, ReadAloudPhase.failed);
      expect(standard.calls, 1);
      await restarted.toggleReadAloud(
        messageKey: 'synthetic',
        revision: '1',
        markdown: 'Synthetic retry text.',
      );
      await pumpEventQueue();
      expect(
        standard.calls,
        1,
        reason: 'Manual retry must not use standard TTS',
      );
      expect(clone.calls, 1);
    },
  );

  test(
    'failed final acknowledgement does not claim a saved voice exists',
    () async {
      platform.failFinishingRemoval = true;
      await service.localVoiceClone.removeVoice();
      expect(service.localVoiceClone.error, isNotNull);
      expect(await store.loadReference(), isNull);
      await _expectNoStandardProvider(service);

      final restarted = VoiceService(
        await _freshPreferences(),
        SecureStorage(),
      );
      addTearDown(restarted.dispose);
      await restarted.localVoiceClone.refresh();
      expect(restarted.localVoiceClone.isRemovalPending, isTrue);
      expect(restarted.localVoiceClone.isVoiceSelected, isFalse);
      await _expectNoStandardProvider(restarted);
      platform.failFinishingRemoval = false;
      await restarted.localVoiceClone.removeVoice();
      expect(restarted.localVoiceClone.error, isNull);
      expect(restarted.localVoiceClone.hasSavedVoice, isFalse);
      expect(restarted.localCloneSelectedForReadAloud, isFalse);
    },
  );

  for (final failure in ['false', 'throw']) {
    test(
      'preference remove $failure preserves reference and local routing',
      () async {
        platform.removeFailure = failure;
        await service.localVoiceClone.removeVoice();
        expect(service.localVoiceClone.error, isNotNull);
        expect(await store.loadReference(), isNotNull);
        await _expectNoStandardProvider(service);

        final fresh = await _freshPreferences();
        final restarted = VoiceService(fresh, SecureStorage());
        addTearDown(restarted.dispose);
        await restarted.localVoiceClone.refresh();
        expect(restarted.localVoiceClone.hasSavedVoice, isTrue);
        expect(fresh.getBool(localVoiceCloneReadAloudKey), isTrue);
        await _expectNoStandardProvider(restarted);

        platform.removeFailure = null;
        await restarted.localVoiceClone.removeVoice();
        expect(restarted.localVoiceClone.error, isNull);
        expect(restarted.localVoiceClone.hasSavedVoice, isFalse);
        expect(await store.loadReference(), isNull);
        await prefs.reload();
        expect(prefs.containsKey(localVoiceCloneReadAloudKey), isFalse);
      },
    );
  }
}

Future<SharedPreferences> _freshPreferences() {
  SharedPreferences.resetStatic();
  return SharedPreferences.getInstance();
}

class _TraceEngine implements TtsEngine {
  _TraceEngine({this.fail = false});
  final bool fail;
  int calls = 0;

  @override
  Future<void> speak(String text) async {
    calls++;
    if (fail) throw StateError('Synthetic TTS failure');
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

Future<void> _expectNoStandardProvider(VoiceService service) async {
  final standard = _TraceEngine();
  final clone = _TraceEngine();
  service.debugTtsFactory = () => standard;
  service.debugLocalCloneTtsFactory = () => clone;
  await service.toggleReadAloud(
    messageKey: 'synthetic',
    revision: '1',
    markdown: 'Synthetic test text.',
  );
  await pumpEventQueue();
  expect(clone.calls, 1);
  expect(standard.calls, 0);
}
