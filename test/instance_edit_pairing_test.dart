import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Inject platform write failures below SharedPreferences' optimistic cache.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:hermes_android/core/screens/instance_edit_screen.dart';
import 'package:hermes_android/core/services/bridge_client.dart';
import 'package:hermes_android/core/services/connection_diagnostics.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/pairing_link.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

class _FaultingPreferences extends InMemorySharedPreferencesStore {
  _FaultingPreferences() : super.empty();

  String? rejectKey;
  String? rejectRemoval;
  int rejectOnOccurrence = 1;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == rejectKey && --rejectOnOccurrence == 0) {
      rejectKey = null;
      return false;
    }
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) async {
    if (key == rejectRemoval) {
      rejectRemoval = null;
      return false;
    }
    return super.remove(key);
  }
}

class _PairingDiagnostics extends ConnectionDiagnostics {
  _PairingDiagnostics({this.gatewayReady = true, this.dashboardReady = false})
    : super(httpClient: MockClient((_) async => http.Response('', 500)));

  bool gatewayReady;
  bool dashboardReady;
  int gatewayChecks = 0;
  final dashboardAttempts = <DashboardSecrets>[];
  final dashboardTargets = <String>[];

  @override
  Future<(List<ProbeResult>, String?, ServerCapabilities?)> probeGateway(
    SavedConnection conn, {
    String profile = '',
  }) async {
    gatewayChecks++;
    return (
      [
        ProbeResult(
          name: 'health',
          status: gatewayReady ? ProbeStatus.ok : ProbeStatus.timeout,
        ),
        if (gatewayReady)
          const ProbeResult(name: 'sessions', status: ProbeStatus.ok),
      ],
      null,
      null,
    );
  }

  @override
  Future<List<ProbeResult>> probeDashboard(
    SavedConnection conn,
    DashboardSecrets secrets, {
    String profile = '',
    DashboardDiagnosticLease? lease,
  }) async {
    dashboardAttempts.add(secrets);
    dashboardTargets.add(conn.effectiveDashboardUrl);
    return [
      const ProbeResult(name: 'status', status: ProbeStatus.ok),
      ProbeResult(
        name: 'auth',
        status: dashboardReady ? ProbeStatus.ok : ProbeStatus.authInvalid,
      ),
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secureStore = <String, String>{};
  bool failDashboardPassword = false;
  String? rejectSecureKey;
  bool failAfterSecureWrite = false;
  bool rejectCleanup = false;
  late _FaultingPreferences platformPrefs;

  test(
    'the Android bundle does not include the legacy Bridge server',
    () async {
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      expect(
        manifest.listAssets(),
        isNot(contains('assets/bridge/hermes_bridge.py')),
      );
    },
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    platformPrefs = _FaultingPreferences();
    SharedPreferencesStorePlatform.instance = platformPrefs;
    secureStore.clear();
    failDashboardPassword = false;
    rejectSecureKey = null;
    failAfterSecureWrite = false;
    rejectCleanup = false;
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final args =
                (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
            final shouldReject =
                ((call.method == 'write' || call.method == 'delete') &&
                    args['key'] == rejectSecureKey) ||
                (rejectCleanup &&
                    call.method == 'delete' &&
                    args['key'] == SecureStorage.pairingJournalKey);
            if (shouldReject) {
              rejectSecureKey = null;
              rejectCleanup = false;
              if (failAfterSecureWrite) {
                if (call.method == 'write') {
                  secureStore[args['key'] as String] = args['value'] as String;
                } else {
                  secureStore.remove(args['key'] as String);
                }
              }
              throw PlatformException(code: 'fixture-write-failed');
            }
            switch (call.method) {
              case 'write':
                if (failDashboardPassword &&
                    (args['key'] as String).startsWith('dash_pass_')) {
                  failDashboardPassword = false;
                  throw PlatformException(code: 'fixture-write-failed');
                }
                secureStore[args['key'] as String] = args['value'] as String;
                return null;
              case 'read':
                return secureStore[args['key'] as String];
              case 'readAll':
                return Map<String, String>.from(secureStore);
              case 'delete':
                secureStore.remove(args['key'] as String);
                return null;
              case 'deleteAll':
                secureStore.clear();
                return null;
              case 'containsKey':
                return secureStore.containsKey(args['key'] as String);
            }
            return null;
          },
        );
  });

  Future<void> pumpEditor(
    WidgetTester tester,
    ConnectionManager manager, {
    SavedConnection? initial,
    PairingLink? initialLink,
    bool fromDeepLink = false,
    bool legacyBridgeForTesting = false,
    Locale locale = const Locale('es'),
    ConnectionDiagnostics? diagnostics,
    BridgeClientFactory? bridgeClientFactory,
  }) async {
    tester.view.physicalSize = const Size(800, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        home: InstanceEditScreen(
          connManager: manager,
          initial: initial,
          initialLink: initialLink,
          fromDeepLink: fromDeepLink,
          legacyBridgeForTesting: legacyBridgeForTesting,
          diagnostics: diagnostics,
          bridgeClientFactory: bridgeClientFactory,
        ),
      ),
    );
  }

  Future<void> revealAndTapSave(WidgetTester tester) async {
    final save = find.byKey(const ValueKey('instance-save')).last;
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
  }

  for (final (name, secureKey, prefKey, occurrence, afterWrite) in const [
    ('journal discovery marker', null, PairingSaveJournal.markerKey, 1, false),
    ('journal staging', SecureStorage.pairingJournalKey, null, 1, false),
    ('ambiguous staging', SecureStorage.pairingJournalKey, null, 1, true),
    ('Gateway fence', null, 'saved_gateway_binding_v1.target', 1, false),
    ('Gateway key', 'api_key_target', null, 1, false),
    ('Dashboard token', 'dash_token_target', null, 1, false),
    ('Dashboard username', 'dash_user_target', null, 1, false),
    ('Dashboard password', 'dash_pass_target', null, 1, false),
    ('legacy Bridge URL', 'bridge_url_target', null, 1, false),
    ('legacy Bridge token', 'bridge_token_target', null, 1, false),
    ('capabilities', null, 'capabilities_target', 1, false),
    ('metadata', null, 'saved_connections', 1, false),
    ('active selection', null, ConnectionManager.lastConnKey, 1, false),
    (
      'Gateway binding publication',
      null,
      'saved_gateway_binding_v1.target',
      2,
      false,
    ),
    ('journal cleanup', SecureStorage.pairingJournalKey, null, 2, false),
    ('ambiguous cleanup', SecureStorage.pairingJournalKey, null, 2, true),
    ('journal discovery cleanup', null, PairingSaveJournal.markerKey, 0, false),
  ]) {
    test('pairing can restart after $name write failure', () async {
      final prefs = await SharedPreferences.getInstance();
      final manager = await ConnectionManager.create(prefs);
      final intent = PairingSave(
        connection: SavedConnection(
          id: 'target',
          label: 'New',
          host: 'new.example.test',
          port: 443,
          useHttps: true,
          apiKey: 'fixture-new-gateway',
        ),
        dashboardToken: 'fixture-session',
        dashboardUsername: 'fixture-user',
        dashboardPassword: 'fixture-password',
        bridgeUrl: 'https://bridge.example.test',
        bridgeToken: 'fixture-bridge',
        activate: true,
        capabilities: const CapabilityMatrix(
          gatewayAuthValid: CapState.yes,
          checkedAtMs: 456,
        ),
      );
      await manager.upsertConnection(
        SavedConnection(
          id: 'other',
          label: 'Other',
          host: 'other.example.test',
          port: 443,
          useHttps: true,
          apiKey: 'fixture-other-gateway',
        ),
      );
      await manager.setActiveConnection('other');
      if (secureKey != null) {
        if (occurrence == 2) {
          rejectCleanup = true;
        } else {
          rejectSecureKey = secureKey;
        }
        failAfterSecureWrite = afterWrite;
      } else if (occurrence == 0) {
        platformPrefs.rejectRemoval = 'flutter.$prefKey';
      } else {
        platformPrefs.rejectKey = 'flutter.$prefKey';
        platformPrefs.rejectOnOccurrence = occurrence;
      }
      await expectLater(manager.savePairing(intent), throwsA(anything));
      expect(manager.getConnections().map((c) => c.id), ['other']);
      expect(manager.activeConnectionId.value, 'other');
      final unstarted =
          name == 'journal staging' || name == 'journal discovery marker';
      if (unstarted) {
        expect(manager.pendingPairingId, isNull);
      } else {
        expect(manager.pendingPairingId, 'target');
      }
      manager.dispose();

      await prefs.reload();
      final restarted = await ConnectionManager.create(prefs);
      addTearDown(restarted.dispose);
      if (unstarted) {
        expect(restarted.getConnections().map((c) => c.id), ['other']);
        expect(prefs.getString(ConnectionManager.lastConnKey), 'other');
        await restarted.savePairing(intent);
      }
      expect(restarted.pendingPairingId, isNull);
      expect(restarted.getConnections().map((c) => c.id), ['target', 'other']);
      final target = restarted.getConnections().first;
      expect(target.host, 'new.example.test');
      expect(target.apiKey, 'fixture-new-gateway');
      final secrets = await restarted.getDashboardSecrets('target');
      expect(secrets.sessionToken, 'fixture-session');
      expect(secrets.username, 'fixture-user');
      expect(secrets.password, 'fixture-password');
      expect(
        (await restarted.getBridgeConfig('target')).token,
        'fixture-bridge',
      );
      expect(
        (await restarted.getBridgeConfig('target')).url,
        'https://bridge.example.test',
      );
      expect(restarted.loadCapabilities('target').checkedAtMs, 456);
      expect(prefs.getString(ConnectionManager.lastConnKey), 'target');
      expect(prefs.containsKey(PairingSaveJournal.markerKey), isFalse);
      expect(secureStore, isNot(contains(SecureStorage.pairingJournalKey)));
      expect(
        prefs.getKeys().map(prefs.get).join(' '),
        isNot(contains('fixture-password')),
      );
    });
  }

  for (final restart in [false, true]) {
    testWidgets(
      'interrupted local pairing resumes with the same ID (restart: $restart)',
      (tester) async {
        final prefs = await SharedPreferences.getInstance();
        final manager = await ConnectionManager.create(prefs);
        addTearDown(manager.dispose);
        await pumpEditor(
          tester,
          manager,
          initialLink: const PairingLink(
            host: '100.101.102.103',
            port: 8642,
            token: 'fixture-gateway',
            dashboardUrl: 'http://100.101.102.103:9119',
            dashboardUsername: 'fixture-user',
            dashboardPassword: 'fixture-password',
          ),
          fromDeepLink: true,
          locale: const Locale('en'),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Review only'));
        await tester.pumpAndSettle();
        failDashboardPassword = true;
        await revealAndTapSave(tester);
        final writtenId = secureStore.keys
            .singleWhere((key) => key.startsWith('api_key_'))
            .substring('api_key_'.length);
        expect(manager.getConnections(), isEmpty);
        expect(find.text('Resume pending pairing save'), findsOneWidget);
        final restarted = restart
            ? await ConnectionManager.create(prefs)
            : manager;
        if (restart) {
          addTearDown(restarted.dispose);
        } else {
          await revealAndTapSave(tester);
        }
        expect(restarted.getConnections().single.id, writtenId);
        expect(restarted.getConnections().single.apiKey, 'fixture-gateway');
        expect(
          (await restarted.getDashboardSecrets(writtenId)).password,
          'fixture-password',
        );
        expect(prefs.getString(ConnectionManager.lastConnKey), writtenId);
      },
    );
  }

  test(
    'an interrupted edit stays pending after a failed startup replay and can retry',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final manager = await ConnectionManager.create(prefs);
      final old = SavedConnection(
        id: 'edit-target',
        label: 'Old',
        host: 'old.example.test',
        port: 443,
        useHttps: true,
        apiKey: 'fixture-old-key',
      );
      await manager.upsertConnection(old);
      await manager.setDashboardSecrets(
        old.id,
        username: 'old-user',
        password: 'old-password',
      );
      await manager.setActiveConnection(old.id);
      rejectSecureKey = 'dash_pass_${old.id}';
      await expectLater(
        manager.savePairing(
          PairingSave(
            connection: old.copyWith(
              host: 'new.example.test',
              apiKey: 'fixture-new-key',
            ),
            dashboardUsername: 'new-user',
            dashboardPassword: 'new-password',
            activate: false,
            capabilities: const CapabilityMatrix(),
          ),
        ),
        throwsA(isA<PlatformException>()),
      );
      expect(manager.getConnections(), isEmpty);
      manager.dispose();

      rejectSecureKey = 'dash_pass_${old.id}';
      final restarted = await ConnectionManager.create(prefs);
      addTearDown(restarted.dispose);
      expect(restarted.pendingPairingId, old.id);
      expect(restarted.getConnections(), isEmpty);
      await expectLater(
        restarted.getDashboardSecrets(old.id),
        throwsStateError,
      );
      await restarted.resumePairingSave();
      expect(restarted.pendingPairingId, isNull);
      expect(restarted.getConnections().single.id, old.id);
      expect(restarted.getConnections().single.host, 'new.example.test');
      expect(restarted.getConnections().single.apiKey, 'fixture-new-key');
      final secrets = await restarted.getDashboardSecrets(old.id);
      expect(secrets.username, 'new-user');
      expect(secrets.password, 'new-password');
    },
  );

  test(
    'a credential rotation makes a captured pairing revision stale',
    () async {
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final old = SavedConnection(
        id: 'edit-target',
        label: 'Old',
        host: 'old.example.test',
        port: 443,
        useHttps: true,
        apiKey: 'fixture-old-key',
      );
      await manager.upsertConnection(old);
      final revision = manager.connectionRevisionFor(old.id).value;
      await manager.updateApiKey(old.id, 'fixture-rotated-key');
      await expectLater(
        manager.savePairing(
          PairingSave(
            connection: old,
            activate: false,
            capabilities: const CapabilityMatrix(
              gatewayAuthValid: CapState.yes,
              checkedAtMs: 7,
            ),
          ),
          expectedRevision: revision,
        ),
        throwsStateError,
      );
      expect(manager.pendingPairingId, isNull);
      expect(manager.getConnections().single.apiKey, 'fixture-rotated-key');
      expect(manager.loadCapabilities(old.id).checkedAtMs, isNull);
    },
  );

  const verificationLink = PairingLink(
    host: '100.101.102.103',
    port: 8642,
    token: 'fixture-gateway',
    dashboardUrl: 'http://100.101.102.103:9119',
    dashboardUsername: 'fixture-user',
    dashboardPassword: 'fixture-password',
  );

  testWidgets(
    'Gateway-only pairing does not certify rejected Dashboard access',
    (tester) async {
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      await pumpEditor(
        tester,
        manager,
        initialLink: verificationLink,
        diagnostics: _PairingDiagnostics(),
        locale: const Locale('en'),
      );
      await tester.pumpAndSettle();
      await revealAndTapSave(tester);
      final matrix = manager.loadCapabilities(
        manager.getConnections().single.id,
      );
      expect(matrix.gatewayAuthValid, CapState.yes);
      expect(matrix.dashboardAuthValid, isNot(CapState.yes));
    },
  );

  testWidgets('an edited Gateway token cannot inherit earlier verification', (
    tester,
  ) async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    await pumpEditor(
      tester,
      manager,
      initialLink: verificationLink,
      diagnostics: _PairingDiagnostics(dashboardReady: true),
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('instance-gateway-token')),
      'changed-after-probe',
    );
    await revealAndTapSave(tester);
    final saved = manager.getConnections().single;
    expect(saved.lastHealthCheckMs, isNull);
    expect(manager.loadCapabilities(saved.id).checkedAtMs, isNull);
  });

  testWidgets(
    'checking again after late network readiness verifies the same draft',
    (tester) async {
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final diagnostics = _PairingDiagnostics(gatewayReady: false);
      await pumpEditor(
        tester,
        manager,
        initialLink: verificationLink,
        diagnostics: diagnostics,
        locale: const Locale('en'),
      );
      await tester.pumpAndSettle();
      expect(diagnostics.gatewayChecks, 1);
      final entry = find.text('Check connection');
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      diagnostics.gatewayReady = true;
      diagnostics.dashboardReady = true;
      final again = find.text('Check again');
      await tester.ensureVisible(again);
      await tester.tap(again);
      await tester.pumpAndSettle();
      expect(diagnostics.gatewayChecks, 2);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await revealAndTapSave(tester);
      final saved = manager.getConnections().single;
      final matrix = manager.loadCapabilities(saved.id);
      expect(saved.lastHealthCheckMs, isNotNull);
      expect(matrix.gatewayAuthValid, CapState.yes);
      expect(matrix.dashboardAuthValid, CapState.yes);
    },
  );

  testWidgets(
    'blank secret fields preserve rotations made while editor is open',
    (tester) async {
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      await manager.upsertConnection(
        SavedConnection(
          id: 'edit-rotation',
          label: 'Example',
          host: 'example.invalid',
          port: 443,
          useHttps: true,
          apiKey: 'original-test-key',
        ),
      );
      await manager.setDashboardSecrets(
        'edit-rotation',
        username: 'old-user',
        password: 'old-test-pass',
      );
      await pumpEditor(
        tester,
        manager,
        initial: manager.getConnections().single,
      );
      await tester.pumpAndSettle();
      await manager.updateApiKey('edit-rotation', 'rotated-test-key');
      await manager.setDashboardSecrets(
        'edit-rotation',
        username: 'new-user',
        password: 'new-test-pass',
      );
      await revealAndTapSave(tester);
      expect(manager.getConnections().single.apiKey, 'rotated-test-key');
      final secrets = await manager.getDashboardSecrets('edit-rotation');
      expect(secrets.username, 'new-user');
      expect(secrets.password, 'new-test-pass');
    },
  );

  testWidgets('editing a Dashboard mount does not reuse its saved password', (
    tester,
  ) async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    final saved = SavedConnection(
      id: 'editor-admin-scope',
      label: 'Lab',
      host: 'example.invalid',
      port: 443,
      useHttps: true,
      apiKey: 'fixture-chat-key',
      dashboardUrl: 'https://example.invalid/Original',
      dashboardAuthMode: AuthMode.basicAuth,
    );
    await manager.savePairing(
      PairingSave(
        connection: saved,
        activate: false,
        dashboardUsername: 'fixture-owner',
        dashboardPassword: 'fixture-password',
      ),
    );
    final diagnostics = _PairingDiagnostics(dashboardReady: true);
    await pumpEditor(
      tester,
      manager,
      initial: saved,
      diagnostics: diagnostics,
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
    final endpoint = find.widgetWithText(
      TextField,
      'Dashboard/Admin URL (optional)',
    );
    await tester.ensureVisible(endpoint);
    await tester.enterText(endpoint, 'https://example.invalid/Other');
    await tester.tap(find.text('Check connection'));
    await tester.pumpAndSettle();
    expect(diagnostics.dashboardAttempts, isEmpty);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await revealAndTapSave(tester);
    expect(manager.getConnections().single.dashboardUrl, saved.dashboardUrl);
    expect(
      find.text(
        'Re-enter your Hermes sign-in to save a different administration URL.',
      ),
      findsOneWidget,
    );
    final credentials = find.text('User · Password');
    await tester.ensureVisible(credentials);
    await tester.tap(credentials.hitTestable());
    await tester.pumpAndSettle();
    final user = find.widgetWithText(TextField, 'User');
    expect(tester.widget<TextField>(user).controller!.text, 'fixture-owner');
    await tester.enterText(
      find.widgetWithText(TextField, 'Password (empty = no change)'),
      'fixture-new-password',
    );
    final secureBefore = Map<String, String>.of(secureStore);
    await revealAndTapSave(tester);
    expect(manager.getConnections().single.dashboardUrl, saved.dashboardUrl);
    expect(secureStore, secureBefore);

    await tester.enterText(user, '');
    await tester.enterText(user, 'fixture-owner');
    await revealAndTapSave(tester);
    final moved = manager.getConnections().single;
    expect(moved.dashboardUrl, 'https://example.invalid/Other');
    expect(
      (await manager.getDashboardSecrets(
        moved.id,
        boundTo: moved,
      )).hasBasicAuth,
      isTrue,
    );
  });

  for (final scenario in [
    'draft edit',
    'saved mount edit',
    'saved rotation',
    'login in flight',
  ]) {
    testWidgets('full check revokes Dashboard credential on $scenario', (
      tester,
    ) async {
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final saved = SavedConnection(
        id: 'diagnostic-lease-$scenario',
        label: 'Lab',
        host: 'gateway.example.invalid',
        port: 443,
        useHttps: true,
        apiKey: 'fixture-chat-key',
        dashboardUrl: 'https://admin.example.invalid/Hermes',
        dashboardAuthMode: AuthMode.basicAuth,
      );
      await manager.savePairing(
        PairingSave(
          connection: saved,
          dashboardUsername: 'fixture-owner',
          dashboardPassword: 'fixture-password',
          activate: true,
        ),
      );
      final held = Completer<http.Response>();
      final requests = <http.Request>[];
      final diagnostics = ConnectionDiagnostics(
        httpClient: MockClient((request) async {
          requests.add(request);
          return switch (request.url.path) {
            '/health' when scenario != 'login in flight' && !held.isCompleted =>
              held.future,
            '/Hermes/auth/password-login' when !held.isCompleted => held.future,
            '/v1/capabilities' => http.Response(
              '{"object":"hermes.api_server.capabilities","features":{"chat_completions":true},"endpoints":{}}',
              200,
            ),
            '/Hermes/api/auth/me' => http.Response(
              '{"user_id":"fixture","provider":"basic"}',
              200,
            ),
            _ => http.Response('{}', 200),
          };
        }),
      );
      await pumpEditor(
        tester,
        manager,
        initial: saved,
        diagnostics: diagnostics,
        locale: const Locale('en'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Check connection').hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final inLogin = scenario == 'login in flight';
      final lastPath = inLogin ? '/Hermes/auth/password-login' : '/health';
      expect(requests.last.url.path, lastPath);
      if (scenario == 'saved rotation' || inLogin) {
        await manager.setDashboardSecrets(
          saved.id,
          password: 'fixture-rotated',
        );
      } else if (scenario == 'saved mount edit') {
        await manager.upsertConnection(
          saved.copyWith(dashboardUrl: 'https://admin.example.invalid/Other'),
        );
      } else {
        await tester.pageBack();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        final endpoint = find.widgetWithText(
          TextField,
          'Dashboard/Admin URL (optional)',
        );
        await tester.ensureVisible(endpoint);
        await tester.enterText(endpoint, 'https://admin.example.invalid/Other');
        // Returning to the same URL must not revive the old authorization.
        await tester.enterText(endpoint, saved.dashboardUrl!);
      }
      held.complete(
        http.Response(
          '{}',
          200,
          headers: {
            if (inLogin)
              'set-cookie':
                  'hermes_session_at=fixture-session; Path=/; HttpOnly',
          },
        ),
      );
      await tester.pumpAndSettle();

      expect(
        requests
            .where((r) => r.url.host == 'admin.example.invalid')
            .map((r) => r.url.path),
        inLogin
            ? ['/Hermes/api/status', '/Hermes/auth/password-login']
            : isEmpty,
      );
      expect(
        requests.any(
          (r) =>
              r.url.path == '/api/sessions' &&
              r.headers['Authorization'] == 'Bearer fixture-chat-key',
        ),
        isTrue,
      );
      expect(manager.getConnections().single.apiKey, 'fixture-chat-key');
      expect(manager.activeConnectionId.value, saved.id);
      if (scenario != 'draft edit') {
        expect(find.text('GATEWAY'), findsOneWidget);
        expect(find.text('AVAILABLE'), findsOneWidget);
        expect(find.text('Not tested yet'), findsOneWidget);
        expect(find.textContaining('Dashboard check stopped'), findsOneWidget);
      }
    });
  }

  testWidgets('diagnostics reject credentials after saved mount moved elsewhere', (
    tester,
  ) async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    final saved = SavedConnection(
      id: 'moved-admin-mount',
      label: 'Lab',
      host: 'example.invalid',
      port: 443,
      useHttps: true,
      apiKey: 'fixture-chat-key',
      dashboardUrl: 'https://example.invalid/Original',
      dashboardAuthMode: AuthMode.basicAuth,
    );
    await manager.savePairing(
      PairingSave(
        connection: saved,
        activate: true,
        dashboardUsername: 'fixture-owner',
        dashboardPassword: 'fixture-password',
      ),
    );
    final moved = saved.copyWith(dashboardUrl: 'https://example.invalid/Other');
    await manager.upsertConnection(moved);
    final secureBeforeCheck = Map<String, String>.of(secureStore);
    final diagnostics = _PairingDiagnostics(dashboardReady: true);
    await pumpEditor(
      tester,
      manager,
      initial: manager.getConnections().single,
      diagnostics: diagnostics,
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
    final check = find.text('Check connection');
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();

    expect(diagnostics.dashboardAttempts, isEmpty);
    expect(diagnostics.gatewayChecks, 1);
    expect(
      find.text(
        'Re-enter your Hermes username and password to check this administration URL.',
      ),
      findsOneWidget,
    );
    expect(manager.getConnections().single.dashboardUrl, moved.dashboardUrl);
    expect(manager.getConnections().single.apiKey, 'fixture-chat-key');
    expect(manager.activeConnectionId.value, saved.id);
    expect(secureStore, secureBeforeCheck);

    await tester.tap(find.text('Technical details').hitTestable());
    await tester.pumpAndSettle();
    final dashboardCheck = find.byKey(
      const ValueKey('diagnostics-run-dashboard'),
    );
    await tester.ensureVisible(dashboardCheck);
    await tester.tap(dashboardCheck.hitTestable());
    await tester.pumpAndSettle();
    expect(diagnostics.dashboardAttempts, isEmpty);
    expect(diagnostics.gatewayChecks, 1);

    // Re-enter the current sign-in without changing any saved credential.
    await tester.pageBack();
    await tester.pumpAndSettle();
    final credentials = find.text('User · Password');
    await tester.ensureVisible(credentials);
    await tester.tap(credentials.hitTestable());
    await tester.pumpAndSettle();
    final username = find.widgetWithText(TextField, 'User');
    await tester.enterText(
      find.widgetWithText(TextField, 'Password (empty = no change)'),
      'fixture-password',
    );
    await revealAndTapSave(tester);
    expect(
      find.text(
        'Re-enter your Hermes sign-in to save a different administration URL.',
      ),
      findsOneWidget,
    );
    expect(secureStore, secureBeforeCheck);
    await tester.enterText(username, '');
    await tester.enterText(username, 'fixture-owner');
    await tester.enterText(
      find.widgetWithText(TextField, 'Password (empty = no change)'),
      'fixture-password',
    );
    await tester.ensureVisible(check);
    await tester.tap(check.hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('diagnostics-run-all')).hitTestable(),
    );
    await tester.pumpAndSettle();
    expect(diagnostics.dashboardTargets, [moved.dashboardUrl]);
    expect(diagnostics.dashboardAttempts.single.hasBasicAuth, isTrue);
    expect(secureStore, secureBeforeCheck);
  });

  testWidgets('diagnostics reuse the exact bound Dashboard credential', (
    tester,
  ) async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    final saved = SavedConnection(
      id: 'exact-admin-mount',
      label: 'Lab',
      host: 'example.invalid',
      port: 443,
      useHttps: true,
      apiKey: 'fixture-chat-key',
      dashboardUrl: 'https://example.invalid/Original',
      dashboardAuthMode: AuthMode.basicAuth,
    );
    await manager.savePairing(
      PairingSave(
        connection: saved,
        activate: true,
        dashboardUsername: 'fixture-owner',
        dashboardPassword: 'fixture-password',
        dashboardToken: 'unused-test-token',
      ),
    );
    final secureBeforeCheck = Map<String, String>.of(secureStore);
    final requests = <http.Request>[];
    final diagnostics = ConnectionDiagnostics(
      httpClient: MockClient((r) async {
        requests.add(r);
        return switch (r.url.path) {
          '/Original/auth/password-login' => http.Response(
            '{}',
            200,
            headers: {
              'set-cookie':
                  'hermes_session_at_0123456789abcdef=fixture-session; Path=/; HttpOnly',
            },
          ),
          '/Original/api/auth/me' => http.Response(
            '{"user_id":"fixture","provider":"basic"}',
            200,
          ),
          '/Original/api/profiles/active' => http.Response(
            '{"active":"default","current":"default"}',
            200,
          ),
          '/v1/capabilities' => http.Response(
            '{"object":"hermes.api_server.capabilities","features":{"chat_completions":true}}',
            200,
          ),
          _ => http.Response('{}', 200),
        };
      }),
    );
    await pumpEditor(
      tester,
      manager,
      initial: manager.getConnections().single,
      diagnostics: diagnostics,
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    final check = find.text('Check connection');
    await tester.ensureVisible(check);
    await tester.tap(check.hitTestable());
    await tester.pumpAndSettle();

    final admin = requests
        .where((r) => r.url.path.startsWith('/Original/'))
        .toList();
    expect(admin.map((r) => (r.method, r.url.path)), [
      ('GET', '/Original/api/status'),
      ('POST', '/Original/auth/password-login'),
      ('GET', '/Original/api/auth/me'),
      ('GET', '/Original/api/profiles/active'),
    ]);
    expect(
      admin.every((r) => r.url.host == 'example.invalid' && !r.followRedirects),
      isTrue,
    );
    expect(jsonDecode(admin[1].body), {
      'provider': 'basic',
      'username': 'fixture-owner',
      'password': 'fixture-password',
    });
    expect(
      admin[2].headers['Cookie'],
      'hermes_session_at_0123456789abcdef=fixture-session',
    );
    expect(
      admin.every((r) => !r.headers.containsKey('X-Hermes-Session-Token')),
      isTrue,
    );
    expect(manager.loadCapabilities(saved.id).dashboardAuthValid, CapState.yes);
    expect(manager.loadCapabilities(saved.id).gatewayAuthValid, CapState.yes);
    expect(manager.loadCapabilities(saved.id).chatSupported, CapState.yes);
    expect(manager.loadCapabilities(saved.id).modelsWrite, CapState.unknown);
    expect(secureStore, secureBeforeCheck);
  });

  test('scopev1 binds the stored Dashboard credential and auth mode', () async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    final saved = SavedConnection(
      id: 'admin-credential-binding',
      label: 'Lab',
      host: 'example.invalid',
      port: 443,
      useHttps: true,
      apiKey: 'fixture-chat-key',
      dashboardUrl: 'https://example.invalid/Admin',
      dashboardAuthMode: AuthMode.basicAuth,
    );
    await manager.upsertConnection(saved);
    await manager.setDashboardSecrets(
      saved.id,
      username: 'fixture-owner',
      password: 'fixture-password',
    );
    Future<bool> authorized(SavedConnection target) async =>
        (await manager.getDashboardSecrets(
          target.id,
          boundTo: target,
        )).hasBasicAuth;

    expect(await authorized(saved), isFalse); // Legacy: no scopev1.
    await manager.savePairing(
      PairingSave(
        connection: saved,
        activate: false,
        dashboardUsername: 'fixture-owner',
        dashboardPassword: 'fixture-password',
      ),
    );
    expect(await authorized(saved), isTrue);

    final modeChanged = saved.copyWith(
      dashboardAuthMode: AuthMode.cookieSession,
    );
    await manager.upsertConnection(modeChanged);
    expect(await authorized(modeChanged), isFalse);
    expect(await authorized(saved), isFalse);
    await manager.upsertConnection(saved);
    await manager.setDashboardSecrets(saved.id, password: 'fixture-rotated');
    expect(await authorized(saved), isFalse);
    expect(
      (await manager.getDashboardSecrets(saved.id)).password,
      'fixture-rotated',
    );
  });

  testWidgets('wizard pairing saves Dashboard Basic Auth in secure storage', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    addTearDown(manager.dispose);
    final link = PairingLink.tryParse(
      'hermes://pair?host=100.101.102.103&port=8642&token=test-gateway'
      '&dashboard=http%3A%2F%2F100.101.102.103%3A9119'
      '&dashboard_user=hconsole&dashboard_password=test%2Bpassword',
    );
    expect(link, isNotNull);
    await pumpEditor(tester, manager, initialLink: link);
    await tester.pumpAndSettle();
    await revealAndTapSave(tester);
    final connection = manager.getConnections().single;
    expect(connection.dashboardUrl, 'http://100.101.102.103:9119');
    final secrets = await manager.getDashboardSecrets(connection.id);
    expect(secrets.username, 'hconsole');
    expect(secrets.password, 'test+password');
    expect(
      prefs.getKeys().any(
        (key) => prefs.get(key).toString().contains('test+password'),
      ),
      isFalse,
    );
  });

  testWidgets('direct pairing ignores Bridge details in an old link', (
    tester,
  ) async {
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    addTearDown(manager.dispose);
    const link = PairingLink(
      host: '100.101.102.103',
      port: 8642,
      token: 'test-gateway',
      bridgeUrl: 'http://100.101.102.103:9131',
      bridgeToken: 'old-bridge-secret',
    );
    await pumpEditor(tester, manager, initialLink: link);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('instance-bridge-token')), findsNothing);
    await revealAndTapSave(tester);
    final connection = manager.getConnections().single;
    expect(connection.apiKey, 'test-gateway');
    expect(secureStore.values, isNot(contains('old-bridge-secret')));
  });

  testWidgets('deep link externo pide permiso antes de automatizar', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    const link = PairingLink(
      host: 'hermes.example.test',
      port: 8642,
      token: 'test-token',
      useHttps: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        home: InstanceEditScreen(
          connManager: manager,
          initialLink: link,
          fromDeepLink: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Autoconfigurar esta instancia'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('hermes.example.test'),
      ),
      findsOneWidget,
    );
    expect(find.text('Solo revisar'), findsOneWidget);
    expect(find.text('Continuar automáticamente'), findsOneWidget);

    await tester.tap(find.text('Solo revisar'));
    await tester.pump();
    expect(find.text('Autoconfigurar esta instancia'), findsNothing);
    expect(find.text('https://hermes.example.test:8642'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('un QR repetido avisa y permite actualizar sin duplicar', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    await manager.upsertConnection(
      SavedConnection(
        id: 'demo',
        label: 'Server',
        host: 'hermes.example.test',
        port: 443,
        apiKey: 'old-token',
        useHttps: true,
      ),
    );
    const link = PairingLink(
      host: 'HERMES.EXAMPLE.TEST',
      port: 443,
      token: 'rotated-token',
      useHttps: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        home: InstanceEditScreen(connManager: manager, initialLink: link),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Esta instancia ya está configurada'), findsOneWidget);
    expect(find.textContaining('Server'), findsOneWidget);
    expect(find.textContaining('hermes.example.test:443'), findsOneWidget);
    expect(find.text('Abrir existente'), findsOneWidget);
    expect(find.text('Actualizar datos'), findsOneWidget);
    expect(manager.getConnections(), hasLength(1));

    await tester.tap(find.text('Actualizar datos'));
    await tester.pumpAndSettle();

    expect(find.text('Esta instancia ya está configurada'), findsNothing);
    expect(find.text('Editar instancia'), findsOneWidget);
    expect(manager.getConnections(), hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('deep link externo mantiene todo el flujo en inglés', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    const link = PairingLink(
      host: 'hermes.example.test',
      port: 8642,
      token: 'test-token',
      useHttps: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        home: InstanceEditScreen(
          connManager: manager,
          initialLink: link,
          fromDeepLink: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Automatically configure this instance'), findsOneWidget);
    expect(find.text('Review only'), findsOneWidget);
    expect(find.text('Autoconfigurar esta instancia'), findsNothing);

    await tester.tap(find.text('Review only'));
    await tester.pump();

    expect(find.text('New instance'), findsOneWidget);
    expect(
      find.textContaining('Details pre-filled from an external link'),
      findsOneWidget,
    );
    expect(find.textContaining('Datos rellenados'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('QR guarda API key y token del Bridge en Keystore', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    const link = PairingLink(
      host: '100.90.80.70',
      port: 8642,
      token: 'shared-setup-token',
      bridgeUrl: 'http://100.90.80.70:19131',
      bridgeToken: 'dedicated-bridge-token',
    );

    // El deep link y el escáner convergen en el mismo _applyLink. Usamos el
    // consentimiento "solo revisar" para mantener esta prueba 100 % sin red.
    await pumpEditor(
      tester,
      manager,
      initialLink: link,
      fromDeepLink: true,
      legacyBridgeForTesting: true,
    );
    await tester.pump();
    await tester.tap(find.text('Solo revisar'));
    await tester.pump();

    await tester.ensureVisible(
      find.byKey(const ValueKey('instance-bridge-token')),
    );
    final bridgeField = tester.widget<TextField>(
      find.byKey(const ValueKey('instance-bridge-token')),
    );
    expect(bridgeField.controller?.text, 'dedicated-bridge-token');

    await revealAndTapSave(tester);

    final saved = manager.getConnections().single;
    final bridge = await manager.getBridgeConfig(saved.id);
    expect(saved.apiKey, 'shared-setup-token');
    expect(bridge.token, 'dedicated-bridge-token');
    expect(bridge.url, 'http://100.90.80.70:19131');
    expect(secureStore['api_key_${saved.id}'], 'shared-setup-token');
    expect(secureStore['bridge_token_${saved.id}'], 'dedicated-bridge-token');
    expect(secureStore['bridge_url_${saved.id}'], 'http://100.90.80.70:19131');
  });

  testWidgets(
    'QR y reapertura no cambian credenciales Dashboard automáticamente',
    (tester) async {
      var dashboardCredentialWrites = 0;
      Future<http.Response> bridgeResponder(http.Request request) async {
        switch ((request.method, request.url.path)) {
          case ('GET', '/bridge/health'):
            return http.Response(
              jsonEncode(<String, Object?>{
                'status': 'ok',
                'version': '1.18.0',
              }),
              200,
            );
          case ('GET', '/bridge/capabilities'):
            return http.Response(
              jsonEncode(<String, Object?>{
                'object': 'hermes.bridge.capabilities',
                'version': '1.18.0',
                'scopes': <String>['read', 'config'],
                'operations': <String, Object?>{'self_update': true},
              }),
              200,
            );
          case ('GET', '/bridge/dashboard/credentials'):
            return http.Response(
              jsonEncode(<String, Object?>{
                'ok': true,
                'username': 'admin',
                'password_set': true,
                'public_url': '',
              }),
              200,
            );
          case ('POST', '/bridge/dashboard/credentials'):
            dashboardCredentialWrites++;
            return http.Response(
              jsonEncode(<String, Object?>{'ok': true, 'username': 'admin'}),
              200,
            );
          default:
            return http.Response('{}', 404);
        }
      }

      final diagnostics = ConnectionDiagnostics(
        httpClient: MockClient((request) async {
          if (request.url.path == '/v1/chat/completions') {
            return http.Response('{"error":"empty messages"}', 400);
          }
          if (request.url.path == '/v1/capabilities') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'object': 'hermes.api_server.capabilities',
                'features': <String, Object?>{},
                'endpoints': <String, Object?>{},
              }),
              200,
            );
          }
          if (request.url.path == '/health') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'status': 'ok',
                'platform': 'hermes-agent',
                'version': '0.9.0',
              }),
              200,
            );
          }
          return http.Response('{"ok":true}', 200);
        }),
      );

      final prefs = await SharedPreferences.getInstance();
      final manager = await ConnectionManager.create(prefs);
      const base = 'http://127.0.0.1:19131';
      const link = PairingLink(
        host: '127.0.0.1',
        port: 18642,
        token: 'gateway-token',
        bridgeUrl: base,
        bridgeToken: 'bridge-token',
      );

      await pumpEditor(
        tester,
        manager,
        initialLink: link,
        diagnostics: diagnostics,
        legacyBridgeForTesting: true,
        bridgeClientFactory: ({required baseUrl, required token}) =>
            BridgeClient(
              baseUrl: baseUrl,
              token: token,
              httpClient: MockClient(bridgeResponder),
            ),
      );
      await tester.pumpAndSettle();

      expect(dashboardCredentialWrites, 0);
      final blockedAction = find.text(
        'No se puede cambiar la contraseña del Dashboard',
      );
      expect(blockedAction, findsOneWidget);
      await tester.ensureVisible(blockedAction);
      await tester.tap(blockedAction);
      await tester.pump();
      expect(dashboardCredentialWrites, 0);
      expect(
        find.textContaining('Por seguridad, hconsole no puede'),
        findsWidgets,
      );

      await pumpEditor(
        tester,
        manager,
        initialLink: link,
        diagnostics: diagnostics,
        legacyBridgeForTesting: true,
        bridgeClientFactory: ({required baseUrl, required token}) =>
            BridgeClient(
              baseUrl: baseUrl,
              token: token,
              httpClient: MockClient(bridgeResponder),
            ),
      );
      await tester.pumpAndSettle();

      expect(dashboardCredentialWrites, 0);
    },
  );

  testWidgets('Instancias permite guardar token y URL manuales del Bridge', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    await pumpEditor(tester, manager, legacyBridgeForTesting: true);

    await tester.enterText(
      find.byKey(const ValueKey('instance-gateway-url')),
      'http://100.90.80.70:8642',
    );
    await tester.enterText(
      find.byKey(const ValueKey('instance-gateway-token')),
      'gateway-key',
    );
    await tester.ensureVisible(
      find.byKey(const ValueKey('instance-bridge-token')),
    );
    await tester.enterText(
      find.byKey(const ValueKey('instance-bridge-token')),
      'manual-bridge-token',
    );
    await tester.enterText(
      find.byKey(const ValueKey('instance-bridge-url')),
      'http://100.90.80.70:19131',
    );

    await revealAndTapSave(tester);

    final saved = manager.getConnections().single;
    final bridge = await manager.getBridgeConfig(saved.id);
    expect(bridge.token, 'manual-bridge-token');
    expect(bridge.url, 'http://100.90.80.70:19131');
  });

  testWidgets('editar con token Bridge vacío conserva el secreto anterior', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    await manager.upsertConnection(
      SavedConnection(
        id: 'existing',
        label: 'Existing',
        host: '100.90.80.70',
        port: 8642,
        apiKey: 'gateway-key',
      ),
    );
    await manager.setBridgeConfig(
      'existing',
      token: 'keep-this-token',
      url: 'http://100.90.80.70:19131',
    );

    await pumpEditor(
      tester,
      manager,
      initial: manager.getConnections().single,
      legacyBridgeForTesting: true,
    );
    await tester.pump();
    // El bridge manual vive detrás de un disclosure colapsado por defecto en
    // una instancia ya guardada (configuración excepcional, no de todos los
    // días): hay que abrirlo antes de poder ver/tocar sus campos.
    await tester.ensureVisible(find.text('mobile bridge'));
    await tester.tap(find.text('mobile bridge'));
    await tester.pump();
    await tester.ensureVisible(
      find.byKey(const ValueKey('instance-bridge-token')),
    );

    final tokenField = tester.widget<TextField>(
      find.byKey(const ValueKey('instance-bridge-token')),
    );
    final urlField = tester.widget<TextField>(
      find.byKey(const ValueKey('instance-bridge-url')),
    );
    expect(tokenField.controller?.text, isEmpty);
    expect(urlField.controller?.text, 'http://100.90.80.70:19131');

    await revealAndTapSave(tester);

    final bridge = await manager.getBridgeConfig('existing');
    expect(bridge.token, 'keep-this-token');
    expect(bridge.url, 'http://100.90.80.70:19131');
  });

  testWidgets('QR repetido rota Gateway y Bridge sin duplicar instancia', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final manager = await ConnectionManager.create(prefs);
    await manager.upsertConnection(
      SavedConnection(
        id: 'existing',
        label: 'Existing',
        host: '100.90.80.70',
        port: 8642,
        apiKey: 'old-token',
      ),
    );
    await manager.setBridgeConfig('existing', token: 'old-token');
    const link = PairingLink(
      host: '100.90.80.70',
      port: 8642,
      token: 'rotated-token',
    );

    await pumpEditor(
      tester,
      manager,
      initialLink: link,
      fromDeepLink: true,
      legacyBridgeForTesting: true,
    );
    await tester.pump();
    await tester.tap(find.text('Actualizar datos'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Solo revisar'));
    await tester.pumpAndSettle();

    await revealAndTapSave(tester);

    expect(manager.getConnections(), hasLength(1));
    expect(manager.getConnections().single.apiKey, 'rotated-token');
    expect((await manager.getBridgeConfig('existing')).token, 'rotated-token');
  });
}
