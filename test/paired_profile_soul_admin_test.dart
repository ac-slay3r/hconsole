import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/paired_profile_admin_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final readOnly in [false, true]) {
    testWidgets('named SOUL is view-only (device Read-only: $readOnly)', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final saved = SavedConnection(
        id: 'profile-viewer',
        label: 'Lab',
        host: 'gateway.invalid',
        port: 8642,
        apiKey: 'unused-chat-key',
        dashboardUrl: 'https://fixture.invalid/Hermes',
        dashboardAuthMode: AuthMode.sessionToken,
        readOnly: readOnly,
      );
      final (manager, pairing) = (await tester.runAsync(() async {
        final manager = await ConnectionManager.create(
          await SharedPreferences.getInstance(),
        );
        await manager.savePairing(
          PairingSave(
            connection: saved,
            dashboardToken: 'dashboard-fixture',
            activate: false,
          ),
        );
        return (
          manager,
          (await manager.currentConnectionForAdministration(saved.id))!,
        );
      }))!;
      addTearDown(manager.dispose);
      const content = '# Original instructions\n';
      const replacement = '# Replacement instructions\n';
      var replacementContent = replacement;
      var soulReads = 0;
      final writes = <String>[];
      final client = DashboardClient.pairedAdministration(
        pairing,
        httpClientOverride: MockClient((request) async {
          expect(request.url.host, 'fixture.invalid');
          expect(request.url.hasQuery, isFalse);
          expect(request.followRedirects, isFalse);
          expect(
            request.headers['x-hermes-session-token'],
            'dashboard-fixture',
          );
          http.Response json(Object body) =>
              http.Response(jsonEncode(body), 200);
          switch ((request.method, request.url.path)) {
            case ('GET', '/Hermes/api/auth/me'):
              return json({'user_id': 'owner', 'provider': 'basic'});
            case ('GET', '/Hermes/api/profiles'):
              return json({
                'profiles': [
                  {'name': 'default', 'path': '/fixture/default'},
                  {'name': 'work', 'path': '/fixture/profiles/work'},
                ],
              });
            case ('GET', '/Hermes/api/profiles/work/soul'):
              soulReads++;
              return json({
                'exists': true,
                'content': writes.isEmpty ? content : replacementContent,
              });
            case ('PUT', '/Hermes/api/profiles/work/soul'):
              // The old profile can be replaced after the final client GET,
              // reusing both its ID and path. The peer writes by ID only.
              writes.add(request.url.path);
              replacementContent =
                  jsonDecode(request.body)['content'] as String;
              return json({'ok': true});
            default:
              fail('Unexpected request: ${request.method} ${request.url}');
          }
        }),
      );
      addTearDown(client.close);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: Strings.localizationsDelegates,
          supportedLocales: Strings.supportedLocales,
          home: PairedProfileAdminScreen(
            connection: pairing,
            dashboard: client,
            pairingChanges: manager.connectionWillChangeFor(saved.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('New profile'), findsNothing);
      await tester.tap(find.text('work').hitTestable());
      await tester.pumpAndSettle();
      expect(soulReads, 1);
      final field = find.byType(TextField);
      expect(tester.widget<TextField>(field).controller?.text, content);

      // Exercise the old entry point if exposed, rather than only asserting
      // that an untouched screen made no PUT.
      final save = find.text('Save SOUL');
      if (save.evaluate().isNotEmpty) {
        await tester.enterText(field, '# Stale approved edit\n');
        await tester.ensureVisible(save);
        await tester.tap(save.hitTestable());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Apply').hitTestable());
        await tester.pumpAndSettle();
      }
      expect(writes, isEmpty);
      expect(replacementContent, replacement);
      expect(tester.widget<TextField>(field).readOnly, isTrue);
      expect(save, findsNothing);
      expect(find.textContaining('SOUL.md is view-only here.'), findsOneWidget);
      expect(
        find.text('Read-only is on for this device.'),
        readOnly ? findsOneWidget : findsNothing,
      );
    });
  }
}
