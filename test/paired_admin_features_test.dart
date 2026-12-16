import 'dart:async';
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

final _connection = SavedConnection(
  id: 'server-features-fixture',
  label: 'Fixture Gateway',
  host: 'chat.invalid',
  port: 8642,
  apiKey: 'synthetic-chat-key',
  dashboardUrl: 'https://server.invalid/MountedHermes',
  dashboardAuthMode: AuthMode.basicAuth,
);

Future<ConnectionManager> _openAdmin(
  WidgetTester tester,
  FutureOr<http.Response> Function(http.Request) featureRequest, {
  bool readOnly = false,
  List<String>? requests,
  FutureOr<List<Map<String, String>>> Function()? roster,
  String profile = 'work',
  bool moveMount = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({});
  final manager = (await tester.runAsync(() async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    await manager.savePairing(
      PairingSave(
        connection: _connection.copyWith(readOnly: readOnly),
        dashboardUsername: 'fixture-owner',
        dashboardPassword: 'fixture-password',
        activate: false,
      ),
    );
    if (moveMount) {
      await manager.upsertConnection(
        _connection.copyWith(dashboardUrl: 'https://server.invalid/OtherMount'),
      );
    }
    return manager;
  }))!;
  addTearDown(manager.dispose);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: Strings.localizationsDelegates,
      supportedLocales: Strings.supportedLocales,
      home: PairedServerAdminScreen(
        connectionId: _connection.id,
        connManager: manager,
        createClient: (connection) => DashboardClient.pairedAdministration(
          connection,
          httpClientOverride: MockClient((request) async {
            requests?.add(
              '${request.method} ${request.url.path}${request.url.hasQuery ? '?${request.url.query}' : ''}',
            );
            expect(request.url.origin, 'https://server.invalid');
            expect(request.followRedirects, isFalse);
            if (request.url.path == '/MountedHermes/auth/password-login') {
              expect(request.method, 'POST');
              expect(request.url.hasQuery, isFalse);
              expect(jsonDecode(request.body), {
                'provider': 'basic',
                'username': 'fixture-owner',
                'password': 'fixture-password',
              });
              return http.Response(
                '{}',
                200,
                headers: {
                  'set-cookie':
                      'hermes_session_at_0123456789abcdef=fixture-access; Path=/MountedHermes; HttpOnly, '
                      'hermes_webapp_signin_0123456789abcdef=fixture-binding; Path=/MountedHermes; HttpOnly',
                },
              );
            }
            expect(request.url.path, startsWith('/MountedHermes/api/'));
            expect(request.headers['Authorization'], isNull);
            expect(request.headers['X-Hermes-Session-Token'], isNull);
            expect(request.headers['X-Hermes-Gateway-Ticket'], isNull);
            expect(
              request.headers['Cookie'],
              'hermes_session_at_0123456789abcdef=fixture-access; '
              'hermes_webapp_signin_0123456789abcdef=fixture-binding',
            );
            final path = request.url.path.substring(
              '/MountedHermes/api/'.length,
            );
            switch (path) {
              case 'auth/me':
                return _json({'user_id': 'owner', 'provider': 'basic'});
              case 'profiles':
                return _json({
                  'profiles': roster == null ? _profiles : await roster(),
                });
            }
            expect(request.url.queryParameters, {'profile': profile});
            if (path == 'admin/v1/model/default') {
              return _json({
                'main': {
                  'provider': 'fixture',
                  'model': 'fixture-model',
                  'revision': '"fixture-revision"',
                },
              });
            }
            return featureRequest(request);
          }),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (moveMount) return manager;
  await tester.tap(find.text('Select a profile'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(profile).last);
  await tester.pumpAndSettle();
  return manager;
}

http.Response _json(Object value, [int status = 200]) =>
    http.Response(jsonEncode(value), status);

Future<void> _show(WidgetTester tester, String title) async {
  final entry = find.text(title).hitTestable();
  expect(entry, findsOneWidget);
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

Future<void> _dialogFrame(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

const _profiles = [
  {'name': 'default', 'path': '/fixture/default'},
  {'name': 'work', 'path': '/fixture/work'},
];

List<String> _featureReads(String family, [String profile = 'work']) => [
  'GET /MountedHermes/api/auth/me',
  'GET /MountedHermes/api/profiles',
  'GET /MountedHermes/api/admin/v1/inventory/$family?profile=$profile',
];

http.Response _jobs([String profile = 'work']) => _json({
  'profile': profile,
  'complete': false,
  'jobs': [
    {
      'id': '112233445566',
      'enabled': true,
      'state': 'scheduled',
      'schedule_kind': 'cron',
      'next_run_at': '2030-01-02T03:04:05+02:00',
      'prompt': 'not for display',
    },
    {
      'id': 'aabbccddeeff',
      'enabled': false,
      'state': 'paused',
      'schedule_kind': 'interval',
      'next_run_at': null,
      'name': 'not for display',
    },
  ],
});

void main() {
  testWidgets('Skills displays the enrolled named profile on the saved mount', (
    tester,
  ) async {
    final requests = <String>[];
    await _openAdmin(
      tester,
      (_) => _json({
        'profile': 'owned',
        'complete': true,
        'skills': [
          {'id': 'local-skill', 'name': 'display-skill'},
        ],
      }),
      requests: requests,
      roster: () => [
        _profiles.first,
        {'name': 'owned', 'path': '/fixture/owned'},
      ],
      profile: 'owned',
      readOnly: true,
    );
    expect(requests.first, 'POST /MountedHermes/auth/password-login');
    requests.clear();
    await _show(tester, 'Skills');
    expect(requests, _featureReads('skills', 'owned'));
    expect(find.text('Profile: owned'), findsOneWidget);
    expect(find.text('display-skill'), findsOneWidget);
    expect(find.text('local-skill'), findsOneWidget);
    expect(find.text('Read-only is on for this device.'), findsOneWidget);
    expect(find.textContaining('Enabled'), findsNothing);
  });

  testWidgets('Skills reports default as unavailable without a fallback', (
    tester,
  ) async {
    final requests = <String>[];
    await _openAdmin(
      tester,
      (_) => _json({
        'detail': 'Profile is not enrolled in the model authority',
      }, 404),
      requests: requests,
      profile: 'default',
    );
    requests.clear();
    await _show(tester, 'Skills');
    expect(requests, _featureReads('skills', 'default'));
    expect(find.text('Profile: default'), findsOneWidget);
    expect(find.textContaining('Inventory is unavailable'), findsOneWidget);
    expect(find.text('Hermes reported no entries.'), findsNothing);
  });

  testWidgets('Skills accepts a partial result at the 256-row peer limit', (
    tester,
  ) async {
    final requests = <String>[];
    await _openAdmin(
      tester,
      (_) => _json({
        'profile': 'work',
        'complete': false,
        'skills': [
          for (var i = 0; i < 256; i++)
            {'id': 'limit-$i', 'name': 'limited-skill-$i'},
        ],
      }),
      requests: requests,
    );
    requests.clear();
    await _show(tester, 'Skills');
    expect(requests, _featureReads('skills'));
    expect(find.text('limited-skill-0'), findsOneWidget);
    expect(find.textContaining('partial'), findsOneWidget);
    expect(find.textContaining('Inventory is unavailable'), findsNothing);
  });

  testWidgets(
    'Scheduled jobs presents only cold metadata and marks partial data',
    (tester) async {
      final requests = <String>[];
      await _openAdmin(tester, (_) => _jobs(), requests: requests);
      requests.clear();
      await _show(tester, 'Scheduled jobs');
      expect(requests, _featureReads('scheduled-jobs'));
      expect(find.text('112233445566'), findsOneWidget);
      expect(find.text('aabbccddeeff'), findsOneWidget);
      expect(find.textContaining('Paused'), findsOneWidget);
      expect(find.textContaining('Interval'), findsOneWidget);
      expect(find.textContaining('2030-01-02T03:04:05+02:00'), findsOneWidget);
      expect(find.textContaining('partial'), findsOneWidget);
      expect(
        find.textContaining('no verified write for this profile'),
        findsOneWidget,
      );
      expect(find.text('Hermes reported no entries.'), findsNothing);
      for (final text in ['not for display', 'Run now', 'Resume', 'Pause']) {
        expect(find.text(text), findsNothing);
      }
    },
  );

  const missingInventory = 'does not expose a verified inventory';
  const deniedInventory = 'Hermes denied access';
  const emptyInventory = 'Hermes reported no entries.';
  for (final (label, status, detail, expected) in [
    ('missing route', 404, 'Not Found', missingInventory),
    (
      'unavailable profile',
      404,
      'Profile is not enrolled in the model authority',
      missingInventory,
    ),
    ('unsupported method', 405, 'Method Not Allowed', missingInventory),
    ('denied', 403, 'Forbidden', deniedInventory),
    ('empty', 200, '', emptyInventory),
  ]) {
    testWidgets('Scheduled jobs reports $label without falling back', (
      tester,
    ) async {
      final requests = <String>[];
      await _openAdmin(
        tester,
        (_) => status == 200
            ? _json({'profile': 'work', 'complete': true, 'jobs': []})
            : _json({'detail': detail}, status),
        requests: requests,
      );
      requests.clear();
      await _show(tester, 'Scheduled jobs');
      expect(requests, _featureReads('scheduled-jobs'));
      expect(
        find.textContaining('no verified write for this profile'),
        findsOneWidget,
      );
      for (final state in [missingInventory, deniedInventory, emptyInventory]) {
        expect(
          find.textContaining(state),
          state == expected ? findsOneWidget : findsNothing,
        );
      }
    });
  }

  for (final (label, status, complete, message) in [
    ('unavailable', 404, true, 'Inventory is unavailable'),
    ('not ready', 503, true, 'Inventory is unavailable'),
    ('size limit', 413, true, 'Inventory is unavailable'),
    ('redirect', 307, true, 'Inventory is unavailable'),
    ('denied', 403, true, 'Hermes denied access'),
    ('signed out', 401, true, 'Hermes did not accept the saved sign-in'),
    ('empty', 200, true, 'Hermes reported no entries.'),
    ('partial empty', 200, false, 'partial'),
  ]) {
    testWidgets('Skills reports $label without retry or fallback', (
      tester,
    ) async {
      final requests = <String>[];
      await _openAdmin(
        tester,
        (_) => status == 307
            ? http.Response(
                '',
                307,
                headers: {'location': 'https://other.invalid/api/skills'},
              )
            : _json({
                'profile': 'work',
                'complete': complete,
                'skills': [],
              }, status),
        requests: requests,
      );
      requests.clear();
      await _show(tester, 'Skills');
      expect(requests, _featureReads('skills'));
      expect(find.textContaining(message), findsOneWidget);
      if (label != 'empty') {
        expect(find.text('Hermes reported no entries.'), findsNothing);
      }
    });
  }

  testWidgets(
    'Scheduled jobs clears old rows and rejects the wrong returned profile',
    (tester) async {
      var owner = 'work';
      final requests = <String>[];
      await _openAdmin(tester, (_) => _jobs(owner), requests: requests);
      await _show(tester, 'Scheduled jobs');
      expect(find.text('112233445566'), findsOneWidget);
      owner = 'default';
      requests.clear();
      await _show(tester, 'Refresh from Hermes');
      expect(requests, _featureReads('scheduled-jobs'));
      expect(find.text('112233445566'), findsNothing);
      expect(find.textContaining('Inventory is unavailable'), findsOneWidget);
    },
  );

  testWidgets(
    'a same-name profile with a different roster path receives no inventory request',
    (tester) async {
      var path = '/fixture/work';
      final requests = <String>[];
      await _openAdmin(
        tester,
        (_) => _jobs(),
        requests: requests,
        roster: () => [
          {'name': 'work', 'path': path},
        ],
      );
      path = '/replacement/work';
      requests.clear();
      await _show(tester, 'Scheduled jobs');
      expect(requests, _featureReads('scheduled-jobs').take(2).toList());
      expect(
        find.textContaining('selected profile is no longer available'),
        findsOneWidget,
      );
      expect(find.text('112233445566'), findsNothing);
    },
  );

  for (final afterDispatch in [false, true]) {
    testWidgets(
      'pairing revocation clears Skills (after dispatch: $afterDispatch)',
      (tester) async {
        final requests = <String>[];
        final response = Completer<http.Response>();
        final rosterReply = Completer<List<Map<String, String>>>();
        var holdRoster = false;
        final manager = await _openAdmin(
          tester,
          (_) => response.future,
          requests: requests,
          roster: () => holdRoster ? rosterReply.future : _profiles,
        );
        holdRoster = !afterDispatch;
        requests.clear();
        await tester.tap(find.text('Skills').hitTestable());
        await _dialogFrame(tester);
        final expected = _featureReads(
          'skills',
        ).take(afterDispatch ? 3 : 2).toList();
        expect(requests, expected);
        await tester.runAsync(
          () => manager.upsertConnection(
            _connection.copyWith(
              dashboardUrl: 'https://server.invalid/OtherMount',
            ),
          ),
        );
        rosterReply.complete(_profiles);
        response.complete(
          _json({
            'profile': 'work',
            'complete': true,
            'skills': [
              {'id': 'late-skill', 'name': 'late-skill'},
            ],
          }),
        );
        await tester.pumpAndSettle();
        expect(requests, expected);
        expect(find.textContaining('This pairing changed'), findsOneWidget);
        expect(find.text('late-skill'), findsNothing);
        expect(find.text('Refresh from Hermes'), findsNothing);
      },
    );
  }

  testWidgets(
    'closing the feature before the roster returns cancels inventory dispatch',
    (tester) async {
      final requests = <String>[];
      final rosterReply = Completer<List<Map<String, String>>>();
      var holdRoster = false;
      await _openAdmin(
        tester,
        (_) => _jobs(),
        requests: requests,
        roster: () => holdRoster ? rosterReply.future : _profiles,
      );
      holdRoster = true;
      requests.clear();
      await tester.tap(find.text('Scheduled jobs').hitTestable());
      await _dialogFrame(tester);
      final expected = _featureReads('scheduled-jobs').take(2).toList();
      expect(requests, expected);
      Navigator.of(tester.element(find.text('Profile: work'))).pop();
      rosterReply.complete(_profiles);
      await tester.pumpAndSettle();
      expect(requests, expected);
      expect(find.text('Server controls'), findsOneWidget);
    },
  );

  testWidgets('moved saved mount cannot send the retained sign-in', (
    tester,
  ) async {
    final requests = <String>[];
    await _openAdmin(
      tester,
      (_) => _jobs(),
      requests: requests,
      moveMount: true,
    );
    expect(requests, isEmpty);
    expect(
      find.textContaining(
        'Re-enter and save the Hermes administration sign-in',
      ),
      findsOneWidget,
    );
    expect(find.text('Skills'), findsNothing);
  });

  for (final readOnly in [false, true]) {
    testWidgets('paired MCP sends no requests (device Read-only: $readOnly)', (
      tester,
    ) async {
      final requests = <String>[];
      await _openAdmin(
        tester,
        (_) => fail('Opening MCP must not call an inventory or mutation route'),
        readOnly: readOnly,
        requests: requests,
      );
      requests.clear();
      await _show(tester, 'MCP servers');
      expect(requests, isEmpty);
      expect(find.text('Disable'), findsNothing);
      expect(
        find.textContaining('MCP inspection is unavailable'),
        findsOneWidget,
      );
      expect(
        find.text('Read-only is on for this device.'),
        readOnly ? findsOneWidget : findsNothing,
      );

      expect(find.text('Refresh from Hermes').hitTestable(), findsNothing);
    });
  }
}
