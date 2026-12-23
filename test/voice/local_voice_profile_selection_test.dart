import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Prefs extends InMemorySharedPreferencesStore {
  _Prefs() : super.withData({'flutter.$localVoiceProfileActiveKey': 'old'});

  Completer<bool>? write;
  bool rejectRemoval = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    final gate = write;
    if (gate != null && !await gate.future) return false;
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) async =>
      rejectRemoval ? false : super.remove(key);
}

void main() {
  late _Prefs platform;
  late SharedPreferences prefs;

  setUp(() async {
    final previous = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    platform = _Prefs();
    SharedPreferencesStorePlatform.instance = platform;
    prefs = await SharedPreferences.getInstance();
    addTearDown(() {
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = previous;
    });
  });

  test(
    'holds the acknowledged local profile until a new choice commits',
    () async {
      final selection = LocalVoiceProfileSelection(prefs);
      platform.write = Completer<bool>();
      final change = selection.select('new');
      expect(selection.changing, isTrue);
      expect(selection.id, 'old');
      platform.write!.complete(false);
      await expectLater(change, throwsStateError);
      expect(selection.changing, isFalse);
      expect(selection.id, 'old');
      await prefs.reload();
      expect(LocalVoiceProfileSelection(prefs).id, 'old');
    },
  );

  test(
    'rejecting clear never exposes default TTS or loses the local choice',
    () async {
      final selection = LocalVoiceProfileSelection(prefs);
      platform.rejectRemoval = true;
      await expectLater(selection.restore(), throwsStateError);
      expect(selection.id, 'old');
      await prefs.reload();
      expect(LocalVoiceProfileSelection(prefs).id, 'old');
      platform.rejectRemoval = false;
      await selection.restore();
      expect(selection.id, isNull);
      await prefs.reload();
      expect(LocalVoiceProfileSelection(prefs).id, isNull);
    },
  );

  test('an unexpected stored type does not opt into standard speech', () async {
    await prefs.setBool(localVoiceProfileActiveKey, true);
    expect(LocalVoiceProfileSelection(prefs).id, isNotNull);
  });
}
