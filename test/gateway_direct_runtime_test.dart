import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/agent_runtime/agent_runtime.dart';
import 'package:hermes_android/core/services/agent_runtime/local_termux_agent_provider.dart';
import 'package:hermes_android/core/services/bridge_client.dart';
import 'package:hermes_android/core/services/bridge_update_service.dart';
import 'package:hermes_android/core/services/connection_diagnostics.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'agent_runtime_test.dart' show FakeAppBridge;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final connection = SavedConnection(
    id: 'old-bridge',
    label: 'Hermes',
    host: 'gateway.example',
    port: 8642,
    apiKey: 'gateway-key',
  );

  test('diagnostics never touch an old configured Bridge endpoint', () async {
    final requests = <Uri>[];
    final diagnostics = ConnectionDiagnostics(
      httpClient: MockClient((request) async {
        requests.add(request.url);
        return http.Response('old service', 200);
      }),
    );
    final results = await diagnostics.probeBridge(
      connection,
      bridgeUrl: 'https://old-bridge.example',
      bridgeToken: 'old-secret',
    );
    expect(results, isEmpty);
    expect(requests, isEmpty);
  });

  test(
    'Bridge provisioning cannot forward the Gateway key in this build',
    () async {
      final requests = <Uri>[];
      final client = MockClient((request) async {
        requests.add(request.url);
        return http.Response('{"token":"old-bridge-token"}', 200);
      });
      expect(
        await BridgeClient.provision(
          'https://old-bridge.example',
          'gateway-key',
          httpClient: client,
        ),
        isNull,
      );
      expect(requests, isEmpty);
    },
  );

  test(
    'cron deletion uses Dashboard even with a saved Bridge endpoint',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      var dashboardCalls = 0;
      var bridgeCalls = 0;
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
        bridgeClientFactory: ({required baseUrl, required token}) {
          bridgeCalls++;
          throw StateError('Attempted to open Bridge client');
        },
        dashboardClientFactory: (_) => DashboardClient(
          host: '127.0.0.1',
          port: 9119,
          manualToken: 'dashboard-key',
          httpClientOverride: MockClient((request) async {
            dashboardCalls++;
            return http.Response('', 204);
          }),
        ),
      );
      await manager.setBridgeConfig(
        connection.id,
        url: 'https://old-bridge.example',
        token: 'old-token',
      );
      // Observe Dashboard request order, not just eventual fallback success.
      await manager.deleteLinkedCronJob(connection, 'job-direct');
      expect(dashboardCalls, 1);
      expect(bridgeCalls, 0);
    },
  );

  test('saved managed Termux chat cannot provision a Bridge', () async {
    var provisions = 0;
    final chat = ActiveChat(
      connection: connection.copyWith(
        host: '127.0.0.1',
        port: 9119,
        kind: InstanceKind.localhost,
        onDeviceLoopback: true,
      ),
      sessionId: 'legacy-device-chat',
      sessionTitle: 'Legacy local chat',
      notifications: null,
      onTerminal: () {},
      bridgeProvisioner: (_, _) async {
        provisions++;
        return null;
      },
    );
    addTearDown(chat.dispose);
    expect(await chat.send(fullText: 'Hello', model: '', history: []), isFalse);
    expect(provisions, 0);
  });

  test('forced maintenance never reaches an installed legacy Bridge', () async {
    var checked = false;
    final result = await BridgeUpdateService.maintainIfEnabled(
      connection,
      force: true,
      enabled: () async => true,
      checker: (_) async {
        checked = true;
        return BridgeUpdateCheck.none;
      },
    );
    expect(result.checked, isFalse);
    expect(checked, isFalse);
  });

  test(
    'managed Termux dispatches no installer or legacy startup command',
    () async {
      final apps = FakeAppBridge(termuxOk: true);
      final provider = LocalTermuxAgentProvider(apps: apps);
      expect(await provider.status(), AgentRuntimeStatus.unavailable);
      expect(await provider.startAgent(), isFalse);
      expect(await provider.restartBridge(), isFalse);
      expect(await provider.runInstallerWithProgress(), isFalse);
      expect(apps.lastTermuxCommand, isNull);
    },
  );

  test(
    'Termux does not treat a legacy Dashboard or Bridge as Gateway ready',
    () async {
      final requests = <Uri>[];
      final provider = LocalTermuxAgentProvider(
        apps: FakeAppBridge(termuxOk: true),
        client: MockClient((request) async {
          requests.add(request.url);
          return http.Response('old local service', 200);
        }),
      );
      expect(await provider.isAgentRunning(), isFalse);
      expect(requests, isEmpty);
    },
  );
}
