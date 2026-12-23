import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/desktop_session_config.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:http/http.dart' as http;

// Invoke only through hermes_compatibility_smoke.py, which owns the servers.
int fixturePort(String name) {
  final port = int.tryParse(Platform.environment[name] ?? '');
  if (port == null || port < 1024 || port > 65535) {
    throw StateError('Run the disposable Hermes smoke launcher ($name).');
  }
  return port;
}

String fixtureCredential(String name) {
  final value = Platform.environment[name];
  if (value == null || !RegExp(r'^fixture-[0-9a-f]{64}$').hasMatch(value)) {
    throw StateError('Missing synthetic credential ($name).');
  }
  return value;
}

const host = '127.0.0.1';
const fixtureUser = 'hconsole-smoke';
const fixtureReply = 'Disposable Hermes smoke reply.';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('Gateway only: bearer access, models and session roster', () async {
    final port = fixturePort('HCONSOLE_QA_GATEWAY_PORT');
    final url = 'http://$host:$port';
    final client = ApiClient(
      baseUrl: url,
      apiKey: fixtureCredential('HCONSOLE_QA_GATEWAY_KEY'),
    );
    addTearDown(client.close);
    expect(await client.healthCheck(), isTrue);
    final denied = await http.get(Uri.parse('$url/v1/models'));
    expect(denied.statusCode, 401);
    final models = await client.getModelInfoList();
    expect(
      models.any(
        (model) => model.id == 'hermes-agent' && model.ownedBy == 'hermes',
      ),
      isTrue,
      reason: 'The client fallback has no server model metadata',
    );
    expect(await client.getSessions(), isEmpty);
    final capabilities = await client.apiGet('v1/capabilities');
    expect(capabilities['auth'], containsPair('required', true));
    expect(capabilities['features'], containsPair('run_submission', true));
  });

  test('Gateway run: SSE terminal and receipt after client reconnect', () async {
    final port = fixturePort('HCONSOLE_QA_GATEWAY_PORT');
    final url = 'http://$host:$port';
    final key = fixtureCredential('HCONSOLE_QA_GATEWAY_KEY');
    final client = ApiClient(baseUrl: url, apiKey: key);
    final reconnected = ApiClient(baseUrl: url, apiKey: key);
    addTearDown(reconnected.close);
    addTearDown(client.close);
    final id = await client.startRun(input: 'Reply to the fixture prompt.');
    final events = <Map<String, dynamic>>[];
    var closed = false;
    var error = false;
    await client.streamRunEvents(
      id,
      onEvent: events.add,
      onDone: () => closed = true,
      onError: (_) => error = true,
      idleTimeout: const Duration(seconds: 25),
    );
    expect(error, isFalse, reason: 'Gateway SSE transport error');
    expect(closed, isTrue);
    expect(events.every((event) => event['run_id'] == id), isTrue);
    final terminal = events.where((event) => event['event'] == 'run.completed');
    expect(
      terminal.length,
      1,
      reason:
          'Expected a successful SSE terminal; got ${events.map((event) => event['event']).join(', ')}',
    );
    expect(terminal.single['output'], fixtureReply);
    client.close();
    final receipt = await reconnected.getRun(id);
    expect(receipt['run_id'], id);
    expect(receipt['status'], 'completed');
    expect(receipt['output'], fixtureReply);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test(
    'Dashboard: password cookie protects profiles and native Kanban',
    () async {
      final port = fixturePort('HCONSOLE_QA_DASHBOARD_PORT');
      final url = 'http://$host:$port';
      final anonymous = await http.get(Uri.parse('$url/api/profiles'));
      expect(anonymous.statusCode, 401);
      final anonymousBoard = await http.get(
        Uri.parse('$url/api/plugins/kanban/board'),
      );
      expect(anonymousBoard.statusCode, 401);
      final wrongPassword = DashboardClient(
        host: host,
        port: port,
        basicUser: fixtureUser,
        basicPass: 'fixture-invalid',
      );
      addTearDown(wrongPassword.close);
      await expectLater(
        wrongPassword.getProfiles(),
        throwsA(
          isA<DashboardAuthException>().having(
            (error) => error.statusCode,
            'status',
            401,
          ),
        ),
      );
      final client = DashboardClient(
        host: host,
        port: port,
        basicUser: fixtureUser,
        basicPass: fixtureCredential('HCONSOLE_QA_DASHBOARD_PASSWORD'),
      );
      addTearDown(client.close);
      expect(await client.getProfiles(), isNotEmpty);
      final board = await client.apiGet('plugins/kanban/board');
      final columns = board['columns'];
      expect(columns, isA<List<dynamic>>());
      expect(
        (columns as List<dynamic>).any(
          (column) =>
              column is Map &&
              column['name'] == 'todo' &&
              column['tasks'] is List,
        ),
        isTrue,
      );
    },
  );

  test(
    'Dashboard: authenticated WebSocket turn and transcript after reconnect',
    () async {
      final port = fixturePort('HCONSOLE_QA_DASHBOARD_PORT');
      final url = 'http://$host:$port';
      await expectLater(
        WebSocket.connect('ws://$host:$port/api/ws'),
        throwsA(isA<WebSocketException>()),
      );
      final dashboard = DashboardClient(
        host: host,
        port: port,
        basicUser: fixtureUser,
        basicPass: fixtureCredential('HCONSOLE_QA_DASHBOARD_PASSWORD'),
      );
      final connection = SavedConnection(
        id: 'fixture',
        label: 'Fixture',
        host: host,
        port: port,
        apiKey: 'fixture-not-used-for-dashboard',
        dashboardUrl: url,
        onDeviceLoopback: true,
      );
      final client = TuiGatewayClient(connection, dashboard: dashboard);
      addTearDown(dashboard.close);
      addTearDown(client.close);
      final shared =
          Platform.environment['HCONSOLE_QA_SHARED_DASHBOARD'] == '1';
      await client.connect();
      expect(await client.probeNow(), isTrue);
      expect(client.usesSharedSessionAuthority, shared);
      final session = shared
          ? await client.createForFirstSubmitConfigured(
              profile: 'default',
              config: const DesktopSessionCreateConfig(
                reasoningEffort: DesktopReasoningEffort.high,
                fastMode: DesktopFastMode.normal,
              ),
            )
          : await client.createForFirstSubmit();
      expect(session.storedSessionId, isNotEmpty);
      final terminal = Completer<TuiGatewayEvent>();
      final subscription = client.events.listen((event) {
        if (event.sessionId == session.runtimeSessionId &&
            event.type == 'message.complete' &&
            !terminal.isCompleted) {
          terminal.complete(event);
        }
      });
      addTearDown(subscription.cancel);
      const prompt = 'Reply to the Dashboard fixture prompt.';
      const submissionId = 'hconsole-mount-fixture-turn';
      ActiveTurnDelivery? delivery;
      TurnOutboxStore? outbox;
      if (Platform.environment['HCONSOLE_QA_REQUIRE_IDEMPOTENCY'] == '1') {
        const turn = 'hconsole-compatibility-fixture-turn';
        final ack = await client.submitPromptIdempotent(
          session.runtimeSessionId,
          prompt,
          turn,
        );
        expect(ack.clientTurnId, turn);
        expect(ack.serverTurnId, isNotEmpty);
      } else if (shared) {
        // This fixture is deliberately outside Flutter's test/ directory.
        // ignore: invalid_use_of_visible_for_testing_member
        FlutterSecureStorage.setMockInitialValues({});
        outbox = TurnOutboxStore();
        final now = DateTime.now().millisecondsSinceEpoch;
        final queued = await outbox.appendSharedQueue(
          PreparedTurn(
            connectionId: connection.id,
            sessionId: session.storedSessionId,
            clientTurnId: submissionId,
            createdAtMs: now,
            updatedAtMs: now,
            text: prompt,
            model: '',
            profile: 'default',
            attachments: const [],
            queued: true,
            queueDashboardBase: client.sharedDashboardBase,
            queueProfileId: client.sharedProfileForSession(
              session.storedSessionId,
            ),
          ),
        );
        final owner = delivery = ActiveTurnDelivery(
          prepared: queued,
          store: outbox,
        );
        final stale = ActiveTurnDelivery(
          prepared: queued,
          store: TurnOutboxStore(),
        );
        final claims = await Future.wait([
          owner.beginTransport(PreparedTurnTransport.desktop),
          stale.beginTransport(PreparedTurnTransport.desktop),
        ]);
        expect(claims, [true, false]);
        await TuiGatewayClient.withSharedSubmissionIdentity(
          submissionId,
          () => client.submitPrompt(session.runtimeSessionId, prompt),
          beforeSubmit: owner.prepareSharedSubmission,
          onAdmission: (scope) => owner.markAccepted(sharedPrompt: scope),
        );
        expect(owner.hasDurableSharedAcceptance, isTrue);
      } else {
        await client.submitPrompt(session.runtimeSessionId, prompt);
      }
      final result = await terminal.future.timeout(const Duration(seconds: 25));
      expect(result.payload['status'], 'complete');
      expect(result.payload['text'], fixtureReply);
      if (shared) {
        expect(
          client.matchesSharedSubmissionTerminal(result, submissionId),
          isTrue,
        );
      }
      await client.disconnectIdle();
      expect(client.isConnected, isFalse);
      await client.connect();
      expect(await client.probeNow(), isTrue);
      final resumed = await client.resumeExisting(session.storedSessionId);
      if (shared) {
        final fresh = TuiGatewayClient(connection, dashboard: dashboard);
        addTearDown(fresh.close);
        final restored = (await TurnOutboxStore().loadAllForChat(
          connection.id,
          session.storedSessionId,
          profile: 'default',
        )).single.sharedPrompt!;
        final coldReceipt = await fresh.readPersistedSharedPromptReceipt(
          restored,
        );
        expect(coldReceipt?.status, 'terminal');
        expect(coldReceipt?.reply?.text, fixtureReply);
        if (Platform.environment['HCONSOLE_QA_REQUIRE_SUBMISSION_RECEIPT'] ==
            '1') {
          final preAck = PreparedSharedPrompt(
            dashboardBase: restored.dashboardBase,
            sessionId: restored.sessionId,
            profileId: restored.profileId,
            profileSelector: restored.profileSelector,
            submissionId: restored.submissionId,
          );
          final recovered = await fresh.readUnacknowledgedSharedPromptReceipt(
            preAck,
          );
          expect(recovered?.admissionId, restored.admissionId);
          expect(recovered?.status, 'terminal');
          expect(recovered?.reply?.text, fixtureReply);
          expect(await fresh.verifySharedReplyOwner(restored), isNotNull);
          expect(
            await fresh.verifySharedQueueOwner(
              sessionId: restored.sessionId,
              selector: 'default',
              profileId: restored.profileId,
            ),
            isTrue,
          );
          expect(
            await fresh.verifySharedQueueOwner(
              sessionId: restored.sessionId,
              selector: 'default',
              profileId: 'former-owner',
            ),
            isFalse,
          );
        }
        final settled = delivery!.current.copyWith(
          state: PreparedTurnState.terminal,
        );
        expect(await outbox!.commitSharedTerminal(settled), isTrue);
        await outbox.prune();
        expect(await TurnOutboxStore().commitSharedTerminal(settled), isFalse);
        final receipt = await client.readSharedPromptReceipt(
          session.storedSessionId,
          submissionId,
        );
        expect(receipt?.status, 'terminal');
        expect(receipt?.outcome, 'completed');
        expect(receipt?.reply?.text, fixtureReply);
        if (Platform.environment['HCONSOLE_QA_REQUIRE_ACTIVITY_HISTORY'] ==
            '1') {
          final history = await client.readSessionActivityHistory(
            sessionId: session.storedSessionId,
            profile: 'default',
          );
          expect(
            history.events.map((entry) => entry.label),
            containsAllInOrder(['Turn started', 'Turn settled']),
          );
        }
      }
      expect(resumed.storedSessionId, session.storedSessionId);
      expect(
        resumed.messages.map((message) => message.text),
        containsAllInOrder([prompt, fixtureReply]),
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
