import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/attachment_draft.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Dashboard extends DashboardClient {
  _Dashboard(int port, http.Client httpClient)
    : super(host: '127.0.0.1', port: port, httpClientOverride: httpClient);

  @override
  Future<DashboardWebSocketAuth> webSocketAuth() async =>
      const DashboardWebSocketAuth(queryName: 'ticket', credential: 'fixture');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SharedPreferences.setMockInitialValues({});
  test('unknown scoped submitting markers are never treated as staging', () {
    final row = PreparedTurn(
      connectionId: 'fixture',
      sessionId: 'session',
      clientTurnId: 'unknown',
      createdAtMs: 1,
      updatedAtMs: 1,
      text: 'unconfirmed',
      attachments: const [],
      model: '',
      profile: 'default',
      queueDashboardBase: 'http://localhost:1',
      queueOrder: 0,
      queued: true,
      state: PreparedTurnState.submitting,
    );
    final saved = PreparedTurn.fromJson({
      ...row.toJson(),
      'transport': 'old-marker',
    });
    expect(saved.isSharedImageStaging, isFalse);
    expect(saved.requiresReceiptToSettle, isTrue);
  });

  for (final scenario in [
    'denied',
    'held auth',
    'held 401',
    'held retry auth',
    'held handoff',
    'retired dashboard at handoff',
    'success',
    'cold staging takeover',
    'stop staging',
  ]) {
    test('shared image dispatch: $scenario', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final submittedOnWire = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var submits = 0;
      var interrupts = 0;
      var creates = 0;
      var probes = 0;
      var uploads = 0;
      var auth = 0;
      var eligible = true;
      final stopStaging = scenario == 'stop staging';
      final cold = scenario == 'cold staging takeover' || stopStaging;
      final provisional = scenario == 'cold staging takeover';
      final holdHandoff =
          scenario == 'held handoff' ||
          scenario == 'retired dashboard at handoff';
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {'session_authority': true},
            },
          }),
        );
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map;
          final method = frame['method'];
          if (method == 'session.resume' &&
              (frame['params'] as Map)['session_id'] == 'mob-fixture') {
            socket.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': frame['id'],
                'error': {'code': 4007, 'message': 'not found'},
              }),
            );
            continue;
          }
          if (method == 'session.interrupt') interrupts++;
          if (method == 'session.create') creates++;
          if (method == 'prompt.submit') {
            submits++;
            if (!submittedOnWire.isCompleted) submittedOnWire.complete();
            expect((frame['params'] as Map)['attachments'], [
              {
                'path': '/fixture/cache/images/dashboard_fixture.png',
                'mime': 'image/png',
              },
            ]);
          }
          final result = switch (method) {
            'gateway.capabilities' => {
              'per_session_exclusive_submit': scenario != 'denied',
            },
            'runtime.describe' => {
              'profile_id': '/fixture',
              'capabilities': ['durable-admission-v1'],
              'session_create': {
                'sources': ['gui'],
              },
            },
            'session.resume' || 'session.create' => {
              'session_id': 'session',
              'stored_session_id': 'session',
              'info': {'profile_id': '/fixture'},
              'messages': [],
              'created': method == 'session.create',
            },
            'prompt.submit' => {
              'status': 'queued',
              'admission_id': 'admitted',
              'ref': {'session_id': 'session', 'profile_id': '/fixture'},
            },
            _ => <String, dynamic>{},
          };
          socket.add(
            jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}),
          );
        }
      });
      final dashboard = _Dashboard(
        server.port,
        MockClient((request) async {
          if (request.url.path == '/') {
            auth++;
            if (scenario == 'held auth' ||
                (scenario == 'held retry auth' && auth == 2)) {
              entered.complete();
              await release.future;
            }
            return http.Response(
              'window.__HERMES_SESSION_TOKEN__="fixture";',
              200,
            );
          }
          expect(request.url.path, '/api/chat/image-upload');
          if (request.body == '{}') {
            probes++;
            return http.Response(
              '{"detail":[{"loc":["body","data_url"]}]}',
              422,
            );
          }
          uploads++;
          if (cold && uploads == 1) {
            entered.complete();
            await release.future;
          }
          if ((scenario == 'held 401' || scenario == 'held retry auth') &&
              uploads == 1) {
            if (scenario == 'held 401') {
              entered.complete();
              await release.future;
            }
            return http.Response('', 401);
          }
          return http.Response(
            jsonEncode({
              'ok': true,
              'path': '/fixture/cache/images/dashboard_fixture.png',
              'name': 'dashboard_fixture.png',
              'bytes': cold ? 8 : 1,
              'mime_type': 'image/png',
            }),
            200,
          );
        }),
      );
      final client = TuiGatewayClient(
        SavedConnection(
          id: 'fixture',
          label: 'Fixture',
          host: '127.0.0.1',
          port: server.port,
          apiKey: 'fixture',
          dashboardUrl: 'http://127.0.0.1:${server.port}',
        ),
        dashboard: dashboard,
      );
      addTearDown(dashboard.close);
      addTearDown(client.close);
      await client.connect();
      if (cold) {
        FlutterSecureStorage.setMockInitialValues({});
        final scratch = await Directory.systemTemp.createTemp(
          'shared-stage-test',
        );
        addTearDown(() => scratch.delete(recursive: true));
        final image = await File(
          '${scratch.path}/test.png',
        ).writeAsBytes([137, 80, 78, 71, 13, 10, 26, 10]);
        final connection = SavedConnection(
          id: 'fixture',
          label: 'Fixture',
          host: '127.0.0.1',
          port: server.port,
          apiKey: 'fixture',
          dashboardUrl: 'http://127.0.0.1:${server.port}',
        );
        final localId = provisional ? 'mob-fixture' : 'session';
        ActiveChat open(TuiGatewayClient gateway) => ActiveChat(
          connection: connection,
          sessionId: localId,
          initialStoredSessionId: provisional ? null : 'session',
          sessionTitle: 'Fixture',
          notifications: null,
          onTerminal: () {},
          desktopGateway: gateway,
          storedMessageLoader: (_, _) async => const [],
        );
        final first = open(client);
        addTearDown(first.dispose);
        final store = TurnOutboxStore();
        final now = DateTime.now().millisecondsSinceEpoch;
        final turn = PreparedTurn(
          connectionId: connection.id,
          sessionId: localId,
          clientTurnId: 'image-send',
          createdAtMs: now,
          updatedAtMs: now,
          text: 'image',
          model: '',
          profile: 'default',
          queued: true,
          attachments: [
            AttachmentDraft(
              localId: 'image',
              type: AttachmentType.image,
              name: 'test.png',
              mimeType: 'image/png',
              sizeBytes: 8,
              localPath: image.path,
            ),
          ],
        );
        expect(
          await first.enqueuePreparedTurn(
            ActiveTurnDelivery(prepared: turn, store: store),
          ),
          isTrue,
        );
        await entered.future.timeout(const Duration(seconds: 5));
        expect(submits, 0);
        final secondStore = TurnOutboxStore();
        final staging = (await secondStore.loadAllForChat(
          connection.id,
          localId,
          profile: 'default',
        )).single;
        expect(staging.requiresReceiptToSettle, isFalse);
        expect(staging.state, PreparedTurnState.prepared);
        expect(staging.isSharedImageStaging, isTrue);
        expect(staging.queueOrder, 0);
        if (provisional) {
          expect(staging.retryBoundary?.createdSessionId, 'session');
        }
        final secondClient = TuiGatewayClient(connection, dashboard: dashboard);
        addTearDown(secondClient.close);
        final second = open(secondClient);
        addTearDown(second.dispose);
        await secondClient.connect();
        final drained = second.changes.firstWhere(
          (event) =>
              event == ActiveChatEvent.queueChanged &&
              second.queuedEntries.isEmpty,
        );
        // Model a reader whose queue projection predates the durable alias.
        final projectedStaging = provisional
            ? PreparedTurn.fromJson(staging.toJson()..remove('retry_boundary'))
            : staging;
        await second.restoreQueuedTurns([projectedStaging], secondStore);
        await submittedOnWire.future.timeout(const Duration(seconds: 5));
        await drained.timeout(const Duration(seconds: 5));
        expect(submits, 1);
        expect(creates, provisional ? 1 : 0);
        // The losing reader's delayed image response cannot submit a second prompt.
        final firstTerminal = first.changes.firstWhere(
          (event) =>
              event ==
              (stopStaging ? ActiveChatEvent.cancelled : ActiveChatEvent.error),
        );
        if (stopStaging) {
          await first.cancel().timeout(const Duration(seconds: 5));
          expect(interrupts, 0);
        }
        release.complete();
        await firstTerminal.timeout(const Duration(seconds: 5));
        final submitted = (await secondStore.readQueueIdentity(staging))!;
        expect(submitted.sharedPrompt?.admissionId, 'admitted');
        expect(submitted.queueOrder, 0);
      } else if (scenario == 'denied') {
        expect(await client.canSubmitSharedImages(), isFalse);
        expect(probes, 0);
        expect(auth, 0);
      } else {
        await client.resumeExisting('session');
        final attempt = TuiGatewayClient.withSharedSubmissionIdentity(
          'image-send',
          () => client.submitSharedImagePrompt('session', 'image', [
            (filename: 'test.png', mime: 'image/png', bytes: [1]),
          ], canStage: () => eligible),
          beforeSubmit: !holdHandoff
              ? null
              : (_) async {
                  entered.complete();
                  await release.future;
                  return true;
                },
        );
        if (scenario == 'success') {
          await attempt;
        } else {
          final refused = expectLater(
            attempt,
            throwsA(isA<TuiGatewayRpcError>()),
          );
          await entered.future.timeout(const Duration(seconds: 3));
          if (scenario == 'retired dashboard at handoff') {
            dashboard.close();
          } else {
            eligible = false;
          }
          release.complete();
          await refused;
        }
      }
      expect(uploads, switch (scenario) {
        'held 401' ||
        'held retry auth' ||
        'held handoff' ||
        'retired dashboard at handoff' ||
        'success' => 1,
        'cold staging takeover' || 'stop staging' => 2,
        _ => 0,
      });
      expect(submits, (scenario == 'success' || cold) ? 1 : 0);
      if (scenario == 'held auth') expect(probes, 0);
      if (scenario == 'held 401') expect(auth, 1);
    });
  }
}
