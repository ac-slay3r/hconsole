import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/paired_server_admin_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final capable in [false, true]) {
    testWidgets(
      'Server controls never probes legacy toolsets (versioned model: $capable)',
      (tester) async {
        tester.view.physicalSize = const Size(800, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SharedPreferences.setMockInitialValues({});
        final manager = await ConnectionManager.create(
          await SharedPreferences.getInstance(),
        );
        addTearDown(manager.dispose);
        final connection = SavedConnection(
          id: 'screen-fixture',
          label: 'Lab',
          host: 'gateway.invalid',
          port: 8642,
          apiKey: 'unused-fixture-key',
          dashboardUrl: 'https://fixture.invalid',
        );
        FlutterSecureStorage.setMockInitialValues({});
        await tester.runAsync(() => manager.upsertConnection(connection));
        var writes = 0;
        var toolsetReads = 0;
        var versionedReads = 0;
        final dashboard = DashboardClient(
          host: 'fixture.invalid',
          useHttps: true,
          manualToken: 'fixture-token',
          httpClientOverride: MockClient((request) async {
            final route = request.url.path;
            if (request.method == 'PUT') writes++;
            if (route == '/api/tools/toolsets') {
              expect(request.url.queryParameters, {'profile': 'work'});
              toolsetReads++;
            }
            if (route == '/api/admin/v1/model/default') {
              versionedReads++;
              if (!capable) return http.Response('{"detail":"Not Found"}', 404);
            }
            final result = switch ((request.method, route)) {
              ('GET', '/api/auth/me') => {
                'user_id': 'owner',
                'provider': 'basic',
              },
              ('GET', '/api/profiles') => {
                'profiles': [
                  {'name': 'work', 'path': '/profiles/work'},
                ],
              },
              ('GET', '/api/admin/v1/model/default') => {
                'main': {
                  'provider': 'fixture',
                  'model': 'fixture-model',
                  'revision': '"fixture-revision"',
                },
              },
              ('GET', '/api/model/auxiliary') => {
                'main': {'provider': 'fixture', 'model': 'fixture-model'},
              },
              ('GET', '/api/tools/toolsets') => [
                {
                  'name': 'stt',
                  'label': 'Speech recognition',
                  'enabled': false,
                },
              ],
              ('PUT', '/api/tools/toolsets/stt') => {'ok': true},
              _ => throw StateError('Unexpected fixture request'),
            };
            return http.Response(jsonEncode(result), 200);
          }),
        );
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: Strings.localizationsDelegates,
            supportedLocales: Strings.supportedLocales,
            home: PairedServerAdminScreen(
              connectionId: connection.id,
              connManager: manager,
              createClient: (_) => dashboard,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(toolsetReads, 0);
        await tester.tap(find.text('Select a profile'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('work').last);
        await tester.pumpAndSettle();
        expect(toolsetReads, 0);
        final refresh = find.text('Refresh from Hermes').last;
        await tester.ensureVisible(refresh);
        await tester.tap(refresh);
        await tester.pumpAndSettle();
        expect(writes, 0);
        expect(toolsetReads, 0);
        expect(versionedReads, 1);
        expect(
          find.text('Choose model'),
          capable ? findsOneWidget : findsNothing,
        );
        expect(
          find.textContaining('Toolset inspection is unavailable'),
          findsOneWidget,
        );
      },
    );
  }

  for (final (savedUrl, launchedUrl) in [
    (
      'https://webapp.invalid/OwnerMount/',
      'https://webapp.invalid/OwnerMount/',
    ),
    ('192.168.1.1:9119/OwnerMount/', 'http://192.168.1.1:9119/OwnerMount/'),
    ('http://[fd00::1]:9119/OwnerMount/', 'http://[fd00::1]:9119/OwnerMount/'),
  ]) {
    testWidgets(
      'Webapp opens only the saved mount without forwarding credentials ($savedUrl)',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        final manager = await ConnectionManager.create(
          await SharedPreferences.getInstance(),
        );
        addTearDown(manager.dispose);
        final saved = SavedConnection(
          id: 'webapp-shortcut',
          label: 'Lab',
          host: 'gateway.invalid',
          port: 8642,
          apiKey: 'synthetic-gateway-key',
          dashboardUrl: savedUrl,
        );
        await tester.runAsync(() => manager.upsertConnection(saved));
        const channel = MethodChannel('plugins.flutter.io/url_launcher');
        final messenger = tester.binding.defaultBinaryMessenger;
        final opened = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          opened.add(call);
          return true;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: Strings.localizationsDelegates,
            supportedLocales: Strings.supportedLocales,
            home: PairedServerAdminScreen(
              connectionId: saved.id,
              connManager: manager,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final shortcut = find.text('Open Hermes Webapp');
        expect(opened, isEmpty);
        expect(shortcut, findsOneWidget);
        await tester.tap(shortcut);
        await tester.pumpAndSettle();
        expect(opened, hasLength(1));
        final args = opened.single.arguments as Map;
        expect(args['url'], launchedUrl);
        expect(args['useWebView'], isFalse);
        expect(args['headers'], isEmpty);
        await tester.runAsync(
          () => manager.upsertConnection(
            saved.copyWith(dashboardUrl: 'https://webapp.invalid/Other'),
          ),
        );
        await tester.pumpAndSettle();
        expect(shortcut, findsNothing);
      },
    );
  }

  for (final (kind, browserUrl) in [
    ('localhost', 'http://localhost:9119'),
    ('empty userinfo', 'https://@webapp.invalid/OwnerMount/'),
    ('userinfo', 'https://synthetic-user:synthetic-pass@webapp.invalid/'),
    ('query', 'https://webapp.invalid/?token=synthetic'),
    ('empty query', 'https://webapp.invalid/?'),
    ('empty fragment', 'https://webapp.invalid/#'),
    ('signed port', '192.168.1.1:+9119'),
    ('hexadecimal port', '192.168.1.1:0x239f'),
    ('zero port', '192.168.1.1:0'),
  ]) {
    testWidgets('browser-ineligible $kind does not block native controls', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final saved = SavedConnection(
        id: 'webapp-localhost',
        label: 'Emulator fixture',
        host: '10.0.2.2',
        port: 8642,
        apiKey: 'synthetic-gateway-key',
        dashboardUrl: browserUrl,
      );
      await tester.runAsync(() => manager.upsertConnection(saved));
      final calls = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: Strings.localizationsDelegates,
          supportedLocales: Strings.supportedLocales,
          home: PairedServerAdminScreen(
            connectionId: saved.id,
            connManager: manager,
            // The native path can resolve localhost to the Android emulator host.
            createClient: (_) => DashboardClient(
              host: '10.0.2.2',
              manualToken: 'synthetic-dashboard-token',
              httpClientOverride: MockClient((request) async {
                expect(request.url.host, '10.0.2.2');
                calls.add(request.url.path);
                return http.Response(
                  jsonEncode(switch (request.url.path) {
                    '/api/auth/me' => {'user_id': 'owner', 'provider': 'basic'},
                    '/api/profiles' => {
                      'profiles': [
                        {'name': 'work', 'path': '/profiles/work'},
                      ],
                    },
                    final path => throw StateError(
                      'Unexpected fixture request: $path',
                    ),
                  }),
                  200,
                );
              }),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, ['/api/auth/me', '/api/profiles']);
      expect(find.text('Select a profile'), findsOneWidget);
      expect(find.text('Open Hermes Webapp'), findsNothing);
    });
  }

  testWidgets('saved edit is reflected on opening server controls', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    final saved = SavedConnection(
      id: 'changed-fixture',
      label: 'Lab',
      host: 'fixture.invalid',
      port: 8642,
      apiKey: 'unused-fixture-key',
      dashboardUrl: 'https://fixture.invalid',
    );
    await tester.runAsync(() => manager.upsertConnection(saved));
    final screen = PairedServerAdminScreen(
      connectionId: saved.id,
      connManager: manager,
    );
    await tester.runAsync(
      () => manager.upsertConnection(
        saved.copyWith(
          readOnly: true,
          dashboardUrl: 'http://untrusted.invalid',
        ),
      ),
    );
    await tester.pumpWidget(MaterialApp(home: screen));
    await tester.pumpAndSettle();
    expect(find.text('Read-only is on for this device.'), findsOneWidget);
    expect(find.text('Open Hermes Webapp'), findsNothing);
    expect(
      find.text(
        'Use an HTTPS or private-network administration URL in Edit instance.',
      ),
      findsOneWidget,
    );
  });
}
