import 'dart:async';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:hermes_android/core/services/shared_gateway_pool.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

SavedConnection _conn(String id, {String apiKey = 'k'}) => SavedConnection(
  id: id,
  label: id,
  host: '10.0.0.1',
  port: 8642,
  apiKey: apiKey,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Dashboard token rotation retires active and lingering leases',
    () async {
      final releaseWrite = Completer<void>();
      final wroteToken = Completer<void>();
      SharedPreferences.setMockInitialValues({});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const storage = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final values = <String, String>{};
      messenger.setMockMethodCallHandler(storage, (call) async {
        final key = call.arguments['key'] as String?;
        if (call.method == 'read') return values[key];
        if (call.method == 'write') {
          values[key!] = call.arguments['value'] as String;
          if (key == 'dash_token_pool-rotation') {
            wroteToken.complete();
            await releaseWrite.future;
          }
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final connection = _conn(
        'pool-rotation',
      ).copyWith(dashboardAuthMode: AuthMode.sessionToken);
      await manager.upsertConnection(connection);
      final activePool = SharedGatewayPool.forTesting();
      final idlePool = SharedGatewayPool.forTesting();
      addTearDown(activePool.closeAll);
      addTearDown(idlePool.closeAll);
      final active = activePool.acquire(connection);
      final idle = idlePool.acquire(connection)..release();
      final rotation = manager.setDashboardSecrets(
        connection.id,
        sessionToken: 'new-token',
      );
      try {
        await wroteToken.future;
        expect(active.client.isClosed, isTrue);
        expect(idle.client.isClosed, isTrue);
        expect(() => activePool.acquire(connection), throwsStateError);
      } finally {
        releaseWrite.complete();
        await rotation;
      }
      final next = activePool.acquire(connection);
      expect(next.client, isNot(same(active.client)));
      active.release();
      expect(next.client.isClosed, isFalse);
      next.release();
    },
  );

  test(
    'a Dashboard credential read cannot dispatch after pairing switches paths',
    () async {
      SharedPreferences.setMockInitialValues({});
      final readStarted = Completer<void>();
      final releaseRead = Completer<void>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const storage = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final values = <String, String>{'dash_token_pool-read-race': 'old-token'};
      var gateRead = true;
      messenger.setMockMethodCallHandler(storage, (call) async {
        final key = call.arguments['key'] as String?;
        switch (call.method) {
          case 'read':
            if (key == 'dash_token_pool-read-race' && gateRead) {
              gateRead = false;
              readStarted.complete();
              await releaseRead.future;
            }
            return values[key];
          case 'write':
            values[key!] = call.arguments['value'] as String;
          case 'delete':
            values.remove(key);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final connection = _conn('pool-read-race').copyWith(
        dashboardUrl: 'https://dashboard.example/First',
        dashboardAuthMode: AuthMode.sessionToken,
      );
      await manager.upsertConnection(connection);
      final pool = SharedGatewayPool.forTesting();
      addTearDown(pool.closeAll);
      final lease = pool.acquire(connection);
      final requests = <(String, String?)>[];
      final transport = MockClient((request) async {
        requests.add((
          request.url.path,
          request.headers['x-hermes-session-token'],
        ));
        return http.Response('{"ticket":"new-ticket"}', 200);
      });
      DashboardClient clientFor(SavedConnection value) => DashboardClient.lazy(
        value,
        poolRevision: DashboardPoolRevision.capture(value),
        httpClientOverride: transport,
      );
      final stale = clientFor(connection);
      addTearDown(stale.close);
      final staleAuth = expectLater(
        stale.webSocketAuth(),
        throwsA(isA<DashboardWebSocketAuthException>()),
      );
      final updated = connection.copyWith(
        dashboardUrl: 'https://dashboard.example/Second',
      );
      try {
        await readStarted.future;
        await manager.savePairing(
          PairingSave(
            connection: updated,
            dashboardToken: 'new-token',
            activate: false,
          ),
        );
        expect(lease.client.isClosed, isTrue);
        expect(() => pool.acquire(connection), throwsStateError);
      } finally {
        releaseRead.complete();
        await staleAuth;
      }
      expect(requests, isEmpty);
      final current = clientFor(updated);
      addTearDown(current.close);
      expect((await current.webSocketAuth()).credential, 'new-ticket');
      expect(requests, [('/Second/api/auth/ws-ticket', 'new-token')]);
      lease.release();
    },
  );

  test(
    'saved endpoint-only and auth-mode-only edits retire the current lease',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final pool = SharedGatewayPool.forTesting();
      addTearDown(pool.closeAll);
      final initial = _conn(
        'pool-metadata',
      ).copyWith(dashboardUrl: 'https://dashboard.example/Admin');
      await manager.upsertConnection(initial);
      final original = pool.acquire(initial);
      final renamed = initial.copyWith(label: 'Renamed');
      await manager.upsertConnection(renamed);
      final sameRevision = pool.acquire(renamed);
      expect(sameRevision.client, same(original.client));
      sameRevision.release();
      final endpoint = renamed.copyWith(
        dashboardUrl: 'https://dashboard.example/admin',
      );
      await manager.upsertConnection(endpoint);
      expect(original.client.isClosed, isTrue);
      expect(() => pool.acquire(initial), throwsStateError);
      final atEndpoint = pool.acquire(endpoint);
      final authenticated = endpoint.copyWith(
        dashboardAuthMode: AuthMode.sessionToken,
      );
      await manager.upsertConnection(authenticated);
      expect(atEndpoint.client.isClosed, isTrue);
      expect(() => pool.acquire(endpoint), throwsStateError);
      final current = pool.acquire(authenticated);
      original.release();
      atEndpoint.release();
      expect(current.client.isClosed, isFalse);
      current.release();
    },
  );

  test(
    'Dashboard REST, ticket and socket paths use the same mount point',
    () async {
      final connection = _conn('dashboard-path').copyWith(
        dashboardUrl: 'https://dashboard.example/Mixed/Console/',
        dashboardAuthMode: AuthMode.sessionToken,
      );
      final paths = <String>[];
      final dashboard = DashboardClient.forConnection(
        connection,
        secrets: const DashboardSecrets(sessionToken: 'test-token'),
        httpClientOverride: MockClient((request) async {
          paths.add(request.url.path);
          expect(request.headers['x-hermes-session-token'], 'test-token');
          return http.Response('{"ticket":"test-ticket"}', 200);
        }),
      );
      addTearDown(dashboard.close);
      Uri? socketUri;
      final stopBeforeUpgrade = StateError('test intercepted the socket');
      final gateway = TuiGatewayClient(
        connection,
        dashboard: dashboard,
        channelFactory: (uri, _) {
          socketUri = uri;
          throw stopBeforeUpgrade;
        },
      );
      addTearDown(gateway.close);
      await expectLater(gateway.connect(), throwsA(same(stopBeforeUpgrade)));
      expect(socketUri?.scheme, 'wss');
      expect(socketUri?.path, '/Mixed/Console/api/ws');
      expect(socketUri?.queryParameters, {'ticket': 'test-ticket'});
      await dashboard.apiGet('status');
      expect(paths, [
        '/Mixed/Console/api/auth/ws-ticket',
        '/Mixed/Console/api/status',
      ]);
    },
  );

  test(
    'password sessions share within one revision but not across saves',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final connection = _conn('pool-cookie-revision');
      await manager.upsertConnection(connection);
      Future<void> savePassword() => manager.setDashboardSecrets(
        connection.id,
        username: 'test-user',
        password: 'test-password',
      );
      var loginCount = 0;
      DashboardClient client() {
        final value = DashboardClient.lazy(
          connection,
          poolRevision: DashboardPoolRevision.capture(connection),
          httpClientOverride: MockClient((request) async {
            expect(request.url.path, '/auth/password-login');
            loginCount++;
            return http.Response(
              '{}',
              200,
              headers: {
                'set-cookie': 'hermes_session_at=cookie-$loginCount; Path=/',
              },
            );
          }),
        );
        addTearDown(value.close);
        return value;
      }

      await savePassword();
      expect(
        (await client().authHeadersForDiagnostics())['Cookie'],
        'hermes_session_at=cookie-1',
      );
      expect(
        (await client().authHeadersForDiagnostics())['Cookie'],
        'hermes_session_at=cookie-1',
      );
      await savePassword();
      expect(
        (await client().authHeadersForDiagnostics())['Cookie'],
        'hermes_session_at=cookie-2',
      );
      expect(loginCount, 2);
    },
  );

  test(
    'Dashboard case-sensitive path and auth mode retire old leases',
    () async {
      final pool = SharedGatewayPool.forTesting();
      addTearDown(pool.closeAll);
      final original = _conn(
        'pool-dashboard',
      ).copyWith(dashboardUrl: 'https://dashboard.example/Admin');
      final first = pool.acquire(original);
      final second = pool.acquire(
        original.copyWith(dashboardUrl: 'https://dashboard.example/admin/'),
      );
      expect(first.client.isClosed, isTrue);
      expect(second.client.isClosed, isFalse);
      final third = pool.acquire(
        original.copyWith(
          dashboardUrl: 'https://dashboard.example/admin',
          dashboardAuthMode: AuthMode.sessionToken,
        ),
      );
      expect(second.client.isClosed, isTrue);
      first.release();
      second.release();
      expect(third.client.isClosed, isFalse);
      third.release();
    },
  );

  test('observers of the same connection share one gateway socket', () {
    final pool = SharedGatewayPool.forTesting();
    final before = pool.liveClientCount;
    final a = pool.acquire(_conn('pool-a'));
    final b = pool.acquire(_conn('pool-a'));
    expect(identical(a.client, b.client), isTrue);
    expect(pool.liveClientCount, before + 1);

    a.release();
    expect(a.client.isClosed, isFalse, reason: 'b still holds the lease');
    a.release(); // idempotent: must not steal b's reference
    expect(b.client.isClosed, isFalse);

    b.release();
    expect(
      b.client.isClosed,
      isFalse,
      reason: 'the last release lingers instead of closing',
    );
    pool.disconnectIdle();
    expect(b.client.isClosed, isTrue);
    expect(pool.liveClientCount, before);
  });

  test('different connections or credentials never share a socket', () {
    final pool = SharedGatewayPool.instance;
    final a = pool.acquire(_conn('pool-b'));
    final other = pool.acquire(_conn('pool-c'));
    final rotated = pool.acquire(_conn('pool-b', apiKey: 'rotated'));
    expect(identical(a.client, other.client), isFalse);
    expect(identical(a.client, rotated.client), isFalse);
    for (final lease in [a, other, rotated]) {
      lease.release();
    }
  });

  test('a closed shared client is replaced on next acquire', () async {
    final pool = SharedGatewayPool.instance;
    final a = pool.acquire(_conn('pool-d'));
    final first = a.client;
    await first.close();
    final b = pool.acquire(_conn('pool-d'));
    expect(identical(b.client, first), isFalse);
    expect(b.client, isA<TuiGatewayClient>());
    a.release();
    expect(b.client.isClosed, isFalse);
    b.release();
  });

  group('idle linger', () {
    test('release then re-acquire within the linger reuses the client', () {
      fakeAsync((async) {
        final pool = SharedGatewayPool.forTesting();
        final a = pool.acquire(_conn('linger-a'));
        final first = a.client;
        a.release();
        async.elapse(const Duration(seconds: 1));
        expect(first.isClosed, isFalse, reason: 'socket lingers after release');
        final b = pool.acquire(_conn('linger-a'));
        expect(identical(b.client, first), isTrue);
        b.release();
        async.elapse(SharedGatewayPool.idleLinger - const Duration(seconds: 1));
        expect(first.isClosed, isFalse, reason: 're-acquire restarted linger');
        async.elapse(const Duration(seconds: 2));
        expect(first.isClosed, isTrue, reason: 'closed after the linger');
        expect(pool.liveClientCount, 0);
      });
    });

    test('disconnectIdle closes only unleased lingering clients', () {
      fakeAsync((async) {
        final pool = SharedGatewayPool.forTesting();
        final held = pool.acquire(_conn('idle-held'));
        final idle = pool.acquire(_conn('idle-free'));
        final idleClient = idle.client;
        idle.release();
        pool.disconnectIdle();
        async.flushMicrotasks();
        expect(idleClient.isClosed, isTrue);
        expect(held.client.isClosed, isFalse);
        expect(pool.liveClientCount, 1);
        held.release();
        async.elapse(SharedGatewayPool.idleLinger + const Duration(seconds: 1));
      });
    });
  });
}
