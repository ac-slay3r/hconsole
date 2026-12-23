import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/paired_server_admin.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final outcome in [
    'allowed',
    'denied',
    'read-only',
    'redirect',
    'missing-token',
    'changed-mount',
  ]) {
    test('saved admin pairing: $outcome', () async {
      final saved = SavedConnection(
        id: 'paired-admin-$outcome',
        label: 'Lab',
        host: 'gateway.invalid',
        port: 8642,
        apiKey: 'chat-key-must-not-be-used',
        dashboardUrl: 'https://dashboard.invalid/Hermes',
        dashboardAuthMode: AuthMode.sessionToken,
      );
      final connection = saved.copyWith(readOnly: outcome == 'read-only');
      SharedPreferences.setMockInitialValues({});

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const secure = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final storage = <String, String>{};
      messenger.setMockMethodCallHandler(secure, (call) async {
        final args = call.arguments as Map?;
        return switch (call.method) {
          'read' => storage[args?['key']],
          'readAll' => Map<String, String>.from(storage),
          'write' => storage[args!['key'] as String] = args['value'] as String,
          'delete' => storage.remove(args?['key']),
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(secure, null));
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      await manager.savePairing(
        PairingSave(
          connection: connection,
          dashboardToken: outcome == 'missing-token'
              ? null
              : 'admin-fixture-token',
          activate: false,
        ),
      );
      if (outcome == 'changed-mount') {
        await manager.savePairing(
          PairingSave(
            connection: connection.copyWith(
              dashboardUrl: 'https://dashboard.invalid/Other',
              apiKey: '',
            ),
            activate: false,
          ),
        );
      }
      final requests = <String>[];
      final client = DashboardClient.pairedAdministration(
        (await manager.currentConnectionForAdministration(connection.id))!,
        httpClientOverride: MockClient((request) async {
          if (outcome == 'missing-token' || outcome == 'changed-mount') {
            fail(
              'No request is allowed without a credential bound to this mount',
            );
          }
          expect(request.url.host, 'dashboard.invalid');
          expect(request.url.path, startsWith('/Hermes/api/'));
          final headers = request.headers.map(
            (key, value) => MapEntry(key.toLowerCase(), value),
          );
          expect(headers['x-hermes-session-token'], 'admin-fixture-token');
          expect(headers['authorization'], isNull);
          final route = request.url.path;
          requests.add('${request.method} $route');
          http.Response json(Object data, [int status = 200]) =>
              http.Response(jsonEncode(data), status);
          if (route.endsWith('/auth/me')) {
            if (outcome == 'redirect') {
              return http.Response(
                '',
                302,
                headers: {'location': '/Other/api/auth/me'},
              );
            }
            if (outcome == 'denied') return json({'detail': 'denied'}, 403);
            return json({'user_id': 'owner', 'provider': 'basic'});
          }
          if (route.endsWith('/profiles')) {
            return json({
              'profiles': [
                {'name': 'default', 'path': '/fixtures/default'},
                {'name': 'work', 'path': '/fixtures/work'},
              ],
            });
          }
          fail('Unexpected paired roster request: ${request.method} $route');
        }),
      );
      addTearDown(client.close);
      final admin = PairedServerAdmin(client, readOnly: connection.readOnly);
      if (outcome == 'missing-token' || outcome == 'changed-mount') {
        await expectLater(
          admin.profiles(),
          throwsA(isA<DashboardAuthException>()),
        );
        expect(requests, isEmpty);
        return;
      }
      if (outcome == 'redirect') {
        await expectLater(
          admin.profiles(),
          throwsA(isA<DashboardHttpException>()),
        );
        expect(requests, ['GET /Hermes/api/auth/me']);
        return;
      }
      if (outcome == 'denied') {
        await expectLater(
          admin.profiles(),
          throwsA(
            isA<DashboardHttpException>().having(
              (e) => e.statusCode,
              'status',
              403,
            ),
          ),
        );
        expect(requests, ['GET /Hermes/api/auth/me']);
        return;
      }
      final profiles = await admin.profiles();
      expect(profiles.map((profile) => profile.name), ['default', 'work']);
      expect(requests, ['GET /Hermes/api/auth/me', 'GET /Hermes/api/profiles']);
      requests.clear();
      await expectLater(
        admin.items(
          PairedServerFeature.mcp,
          profiles.last,
          canDispatch: () => true,
        ),
        throwsUnsupportedError,
      );
      expect(requests, isEmpty);
    });
  }
}
