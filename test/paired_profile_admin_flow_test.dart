import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/paired_server_admin_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final (profile, readOnly) in [
    ('default', false),
    ('default', true),
    ('isolated', false),
  ]) {
    testWidgets(
      'Manage profiles does not offer creation ($profile, read-only: $readOnly)',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        final saved = SavedConnection(
          id: 'profile-admin-inspection',
          label: 'Lab',
          host: 'gateway.invalid',
          port: 8642,
          apiKey: 'unused-chat-key',
          dashboardUrl: 'https://fixture.invalid/Hermes',
          dashboardAuthMode: AuthMode.basicAuth,
          readOnly: readOnly,
        );
        final manager = (await tester.runAsync(() async {
          final manager = await ConnectionManager.create(
            await SharedPreferences.getInstance(),
          );
          await manager.savePairing(
            PairingSave(
              connection: saved,
              dashboardUsername: 'fixture-owner',
              dashboardPassword: 'fixture-password',
              activate: false,
            ),
          );
          return manager;
        }))!;
        addTearDown(manager.dispose);
        final requests = <String>[];
        final client = MockClient((request) async {
          expect(request.followRedirects, isFalse);
          expect(request.url.host, 'fixture.invalid');
          expect(request.url.hasQuery, isFalse);
          final method = request.method;
          final path = request.url.path;
          requests.add('$method $path');
          if (method == 'POST' && path == '/Hermes/auth/password-login') {
            return http.Response(
              '{}',
              200,
              headers: {
                'set-cookie':
                    'hermes_session_at_0123456789abcdef=fixture-access; Path=/Hermes; HttpOnly, '
                    'hermes_webapp_signin_0123456789abcdef=fixture-binding; Path=/Hermes; HttpOnly',
              },
            );
          }
          expect(request.headers['Cookie'], contains('fixture-binding'));
          final result = switch ((method, path)) {
            ('GET', '/Hermes/api/auth/me') => {
              'user_id': 'owner',
              'provider': 'basic',
            },
            ('GET', '/Hermes/api/profiles') => {
              'profiles': [
                {'name': profile, 'path': '/fixture/profiles/$profile'},
              ],
            },
            ('GET', final p) when p == '/Hermes/api/profiles/$profile/soul' => {
              'exists': true,
              'content': 'Fixture SOUL document',
            },
            _ => throw StateError('Unexpected fixture request: $method $path'),
          };
          return http.Response(jsonEncode(result), 200);
        });
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: Strings.localizationsDelegates,
            supportedLocales: Strings.supportedLocales,
            home: PairedServerAdminScreen(
              connectionId: saved.id,
              connManager: manager,
              createClient: (conn) => DashboardClient.pairedAdministration(
                conn,
                httpClientOverride: client,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(requests.first, 'POST /Hermes/auth/password-login');
        requests.clear();
        await tester.tap(find.text('Manage profiles').hitTestable());
        await tester.pumpAndSettle();
        expect(find.text('New profile'), findsNothing);
        expect(find.text('Create profile'), findsNothing);
        expect(
          find.textContaining('also creates a shell command'),
          findsOneWidget,
        );
        await tester.tap(find.text(profile).hitTestable());
        await tester.pumpAndSettle();
        expect(find.text('Fixture SOUL document'), findsOneWidget);
        expect(
          tester.widget<TextField>(find.byType(TextField)).readOnly,
          isTrue,
        );
        expect(find.text('Save SOUL.md'), findsNothing);
        expect(requests, [
          'GET /Hermes/api/auth/me',
          'GET /Hermes/api/profiles',
          'GET /Hermes/api/auth/me',
          'GET /Hermes/api/profiles',
          'GET /Hermes/api/profiles/$profile/soul',
        ]);
      },
    );
  }
}
