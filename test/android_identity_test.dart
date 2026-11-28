import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String read(String path) => File(path).readAsStringSync();

void main() {
  const id = 'cool.n0thing.hcon';
  const source = 'android/app/src';
  const kotlin = '$source/main/kotlin/com/hermesagent/hermes_android';

  test('hconsole launcher identities keep QA separate from production', () {
    final gradle = read('android/app/build.gradle.kts');
    expect(gradle, contains('applicationId = "$id"'));
    expect(gradle, contains('applicationIdSuffix = ".qa"'));
    for (final (flavor, label, package) in [
      ('main', 'hconsole', id),
      ('qa', 'hconsole QA', '$id.qa'),
    ]) {
      expect(
        read('$source/$flavor/AndroidManifest.xml'),
        contains('android:label="$label"'),
      );
      expect(
        read('$source/$flavor/res/values/new_session_widget.xml'),
        contains(
          'name="new_session_target_package" translatable="false">$package</string>',
        ),
      );
    }
    expect(read('scripts/voice-log.sh'), contains(':-$id.qa}'));
  });

  test('notification icon metadata keys agree between Android and Dart', () {
    final manifest = read('$source/main/AndroidManifest.xml');
    final listener = read(
      'lib/core/services/notifications/background_listener.dart',
    );
    for (final suffix in [
      'service.NOTIFICATION_ICON',
      'voice.NOTIFICATION_ICON_ACTIVE',
      'voice.NOTIFICATION_ICON_PAUSED',
    ]) {
      expect(manifest, contains('android:name="$id.$suffix"'));
      expect(listener, contains("'$id.$suffix'"));
    }
  });

  test('native service and receiver actions use the hconsole prefix', () {
    final sync = read('$kotlin/HermesExternalDataSyncService.kt');
    for (final action in [
      'START_EXTERNAL_DATA_SYNC',
      'STOP_EXTERNAL_DATA_SYNC',
      'EXTERNAL_DATA_SYNC_OWNER_STOP_REQUIRED',
    ]) {
      expect(sync, contains('"$id.action.$action"'));
    }
    expect(
      read('$kotlin/HermesRichNotifications.kt'),
      contains('"$id.action.RICH_NOTIFICATION"'),
    );
  });

  test(
    'Termux returns to hconsole without changing the native activity class',
    () {
      expect(
        read('lib/core/services/agent_runtime/agent_runtime.dart'),
        contains('am start -n $id/com.hermesagent.hermes_android.MainActivity'),
      );
    },
  );

  test('localized onboarding presents the hconsole display name', () {
    for (final locale in ['en', 'es']) {
      final messages =
          jsonDecode(read('lib/l10n/app_$locale.arb')) as Map<String, dynamic>;
      expect(messages['onbHeroTitle'], 'hconsole');
      expect(messages['wlcScreenTitle'], contains('hconsole'));
      expect(messages['wizardTitle'], contains('hconsole'));
    }
  });
}
