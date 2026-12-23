import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:hermes_android/core/services/notifications/notification_service.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';

class _NoopOutbox implements TurnOutboxPersistence {
  @override
  Future<void> save(PreparedTurn turn) async {}
  @override
  Future<void> delete(PreparedTurn turn) async {}
}

class _ApprovalNotifications extends NotificationService {
  _ApprovalNotifications(super.prefs);
  final shown = <(String?, List<String>?)>[];
  final cancelled = <String?>[];

  @override
  Future<void> approvalPending({
    required String tool,
    String? instance,
    String? connId,
    String? sessionId,
    String? sessionTitle,
    String? runId,
    String? approvalId,
    String? base,
    NotificationChatSurface surface = NotificationChatSurface.normal,
    String? profile,
    String? roomId,
    List<String>? approvalChoices,
  }) async {
    shown.add((approvalId, approvalChoices));
  }

  @override
  Future<void> cancelApproval({
    String? connId,
    String? profile,
    String? runId,
    String? approvalId,
    bool terminal = false,
  }) async {
    cancelled.add(approvalId);
  }
}

class _LoopbackHttp extends HttpOverrides {}

class _TicketClient extends DashboardClient {
  _TicketClient() : super(host: '127.0.0.1', port: 1, manualToken: 'unused');

  @override
  Future<DashboardWebSocketAuth> webSocketAuth() async =>
      const DashboardWebSocketAuth(queryName: 'ticket', credential: 'fixture');
}

class _ApprovalPeer {
  _ApprovalPeer({required this.shared, this.sequenced = false});

  final bool shared;
  final bool sequenced;
  final _sequences = <String, int>{};
  final approvals = <Map<String, dynamic>>[];
  late WebSocket socket;
  Map<String, dynamic> approvalResult = const {'resolved': 1};
  String ownerId = 'default';
  Map<String, dynamic> snapshot = const {};
  Map<String, dynamic> receipt = const {};
  void Function(Object?, Map<String, dynamic>)? handleResume;
  void Function()? beforeResumeReply;
  int resumes = 0;
  int submits = 0;
  int receiptReads = 0;
  int connections = 0;

  Future<void> accept(HttpRequest request) async {
    connections++;
    socket = await WebSocketTransformer.upgrade(request);
    event('gateway.ready', {
      'session_authority': shared,
      if (sequenced) 'replay_epoch': 'fixture-epoch',
    }, sessionId: null);
    await for (final raw in socket) {
      final frame = jsonDecode(raw as String) as Map<String, dynamic>;
      final method = frame['method'];
      if (method == 'session.resume') {
        resumes++;
        beforeResumeReply?.call();
        final handler = handleResume;
        if (handler != null) {
          handler(frame['id'], frame['params'] as Map<String, dynamic>);
          continue;
        }
      }
      if (method == 'prompt.submit') submits++;
      if (method == 'prompt.receipt') receiptReads++;
      if (method == 'approval.respond') {
        approvals.add(frame['params'] as Map<String, dynamic>);
      }
      final result = switch (method) {
        'approval.respond' => approvalResult,
        'gateway.capabilities' => {'per_session_exclusive_submit': true},
        'runtime.describe' => {
          'capabilities': ['durable-admission-v1'],
          'profile_id': ownerId,
        },
        'session.resume' => snapshot,
        'prompt.receipt' => receipt,
        'prompt.submit' => {
          'status': 'queued',
          'admission_id': 'admission-a',
          'ref': {'session_id': 'session-1', 'profile_id': 'default'},
        },
        _ => <String, dynamic>{},
      };
      socket.add(
        jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}),
      );
    }
  }

  void resumeReply(
    Object? id, {
    String? rejection,
    int code = 4001,
    Map<String, dynamic>? captured,
  }) {
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        if (rejection == null)
          'result': captured ?? snapshot
        else
          'error': {
            'code': code,
            'message': rejection,
            'data': {'reason': rejection},
          },
      }),
    );
  }

  void event(
    String type,
    Map<String, dynamic> payload, {
    String? sessionId = 'session-1',
  }) {
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'event',
        'params': {
          'type': type,
          'session_id': ?sessionId,
          'payload': payload,
          if (sequenced && sessionId != null)
            'seq': _sequences.update(
              sessionId,
              (value) => value + 1,
              ifAbsent: () => 1,
            ),
        },
      }),
    );
  }
}

Future<(_ApprovalPeer, TuiGatewayClient, SavedConnection)> _connect({
  required bool shared,
  bool sequenced = false,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final peer = _ApprovalPeer(shared: shared, sequenced: sequenced);
  server.listen(peer.accept);
  addTearDown(() => server.close(force: true));
  final connection = SavedConnection(
    id: 'approval-wire',
    label: 'Approval fixture',
    host: '127.0.0.1',
    port: 8642,
    apiKey: 'fixture',
    dashboardUrl: 'http://127.0.0.1:${server.port}',
  );
  final http = _LoopbackHttp().createHttpClient(null);
  addTearDown(() => http.close(force: true));
  final client = TuiGatewayClient(
    connection,
    dashboard: _TicketClient(),
    channelFactory: (uri, headers) =>
        IOWebSocketChannel.connect(uri, headers: headers, customClient: http),
  );
  addTearDown(client.close);
  await client.connect();
  return (peer, client, connection);
}

const _prompt = <String, dynamic>{
  'kind': 'approval',
  'prompt_id': 'prompt-a',
  'execution_generation': 7,
  'choices': ['once', 'deny'],
  'command': 'fixture command',
};

Future<TuiGatewayEvent> _event(
  _ApprovalPeer peer,
  TuiGatewayClient client,
  String type,
  Map<String, dynamic> payload,
) {
  final delivered = client.events.firstWhere((event) => event.type == type);
  peer.event(type, payload);
  return delivered.timeout(const Duration(seconds: 2));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Shared chat clears only the pending session, prompt and generation',
    () async {
      SharedPreferences.setMockInitialValues({});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const storage = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      messenger.setMockMethodCallHandler(
        storage,
        (call) async => switch (call.method) {
          'readAll' => <String, String>{},
          'containsKey' => false,
          _ => null,
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
      final (peer, client, connection) = await _connect(
        shared: true,
        sequenced: true,
      );
      peer.snapshot = {
        'session_id': 'session-1',
        'stored_session_id': 'session-1',
        'running': false,
        'execution_generation': 6,
        'last_sequence': 0,
        'prompts': [],
        'messages': [],
        'info': {'profile_id': 'default'},
      };
      final notifications = _ApprovalNotifications(
        await SharedPreferences.getInstance(),
      );
      final chat = ActiveChat(
        connection: connection,
        sessionId: 'session-1',
        sessionTitle: 'Approval fixture',
        desktopGateway: client,
        notifications: notifications,
        onTerminal: () {},
        api: ApiClient(
          baseUrl: connection.baseUrl,
          apiKey: 'fixture',
          httpClient: MockClient((_) async => http.Response('not found', 404)),
        ),
      );
      addTearDown(chat.dispose);
      expect(
        await chat.send(
          fullText: 'fixture',
          model: 'hermes-agent',
          history: const [],
          delivery: ActiveTurnDelivery(
            prepared: PreparedTurn(
              connectionId: connection.id,
              sessionId: 'session-1',
              clientTurnId: 'fixture-settlement-submission',
              createdAtMs: 1,
              updatedAtMs: 1,
              text: 'fixture',
              attachments: const [],
              model: 'hermes-agent',
              profile: 'default',
            ),
            store: _NoopOutbox(),
          ),
        ),
        isTrue,
      );
      expect(chat.desktopRuntimeSessionId, 'session-1');
      await _event(peer, client, 'approval.request', _prompt);
      expect(chat.pendingApproval?['request_id'], 'prompt-a');
      expect(chat.pendingApproval?['choices'], ['once', 'deny']);
      await expectLater(chat.resolveApproval('session'), throwsStateError);
      final otherSession = client.events.firstWhere(
        (event) => event.sessionId == 'session-2',
      );
      peer.event('approval.settled', {
        'prompt_id': 'prompt-a',
        'execution_generation': 7,
      }, sessionId: 'session-2');
      await otherSession.timeout(const Duration(seconds: 2));
      expect(chat.pendingApproval?['request_id'], 'prompt-a');
      for (final payload in [
        {'prompt_id': 'prompt-c', 'execution_generation': 7},
        {'prompt_id': 'prompt-a', 'execution_generation': 6},
      ]) {
        await _event(peer, client, 'approval.settled', payload);
        expect(chat.pendingApproval?['request_id'], 'prompt-a');
      }
      await _event(peer, client, 'approval.request', {
        ..._prompt,
        'prompt_id': 'prompt-b',
      });
      await _event(peer, client, 'approval.request', _prompt);
      expect(notifications.shown.map((entry) => entry.$1), ['prompt-a']);
      expect(chat.pendingApproval?['request_id'], 'prompt-a');
      await _event(peer, client, 'approval.settled', {
        'prompt_id': 'prompt-a',
        'execution_generation': 7,
      });
      expect(chat.pendingApproval?['request_id'], 'prompt-b');
      expect(peer.approvals, isEmpty);
      peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-b'};
      await chat.resolveApproval('deny');
      expect(chat.pendingApproval, isNull);
      expect(peer.approvals.single, {
        'session_id': 'session-1',
        'prompt_id': 'prompt-b',
        'execution_generation': 7,
        'choice': 'deny',
        'profile': 'default',
      });
      expect(notifications.shown.map((entry) => entry.$1), [
        'prompt-a',
        'prompt-b',
      ]);
      expect(notifications.shown.every((entry) => entry.$2!.isEmpty), isTrue);
      expect(notifications.cancelled, ['prompt-a', 'prompt-b']);
      expect(chat.isStreaming, isTrue);
    },
  );
  test(
    'Shared approval is normalized and answers only the exact offered tuple',
    () async {
      final (peer, client, _) = await _connect(shared: true);
      final request = await _event(peer, client, 'approval.request', _prompt);
      expect(request.payload['request_id'], 'prompt-a');
      expect(request.payload['choices'], ['once', 'deny']);

      Future<DesktopApprovalResult> respond(String choice, int generation) =>
          client.resolveSharedApproval(
            'session-1',
            choice,
            promptId: 'prompt-a',
            executionGeneration: generation,
          );
      await expectLater(
        respond('always', 7),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(respond('once', 6), throwsA(isA<TuiGatewayRpcError>()));
      await _event(peer, client, 'approval.settled', {
        'prompt_id': 'prompt-a',
        'execution_generation': 6,
      });
      await _event(peer, client, 'approval.settled', {
        'prompt_id': 'prompt-b',
        'execution_generation': 7,
      });
      expect(peer.approvals, isEmpty);

      peer.approvalResult = {'status': 'resolved', 'prompt_id': 'wrong-prompt'};
      await expectLater(respond('once', 7), throwsA(isA<TuiGatewayRpcError>()));
      peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-a'};
      expect((await respond('once', 7)).resolved, 1);
      expect(
        peer.approvals,
        List.filled(2, {
          'session_id': 'session-1',
          'prompt_id': 'prompt-a',
          'execution_generation': 7,
          'choice': 'once',
        }),
      );
      await expectLater(respond('once', 7), throwsA(isA<TuiGatewayRpcError>()));
      expect(peer.approvals, hasLength(2));
    },
  );

  test(
    'Shared reconnect does not reuse a binding; resume proves the generation',
    () async {
      final (peer, client, _) = await _connect(shared: true);
      await _event(peer, client, 'approval.request', _prompt);
      Future<DesktopApprovalResult> respond() => client.resolveSharedApproval(
        'session-1',
        'deny',
        promptId: 'prompt-a',
        executionGeneration: 7,
      );
      await client.disconnectIdle();
      await client.connect();
      await expectLater(respond(), throwsA(isA<TuiGatewayRpcError>()));
      peer.snapshot = {
        'session_id': 'session-1',
        'stored_session_id': 'session-1',
        'running': true,
        'execution_generation': 7,
        'last_sequence': 4,
        'prompts': [
          {..._prompt, 'execution_generation': 6},
        ],
      };
      expect(
        (await client.resumeExistingForRecovery('session-1')).pendingApproval,
        isNull,
      );
      await expectLater(respond(), throwsA(isA<TuiGatewayRpcError>()));
      expect(peer.approvals, isEmpty);

      peer.snapshot = {
        ...peer.snapshot,
        'prompts': [_prompt],
      };
      final snapshot = await client.resumeExistingForRecovery('session-1');
      expect(snapshot.pendingApproval?['request_id'], 'prompt-a');
      peer.approvalResult = {
        'status': 'already_resolved',
        'prompt_id': 'prompt-a',
      };
      expect((await respond()).resolved, 0);
      expect(peer.approvals, [
        {
          'session_id': 'session-1',
          'prompt_id': 'prompt-a',
          'execution_generation': 7,
          'choice': 'deny',
        },
      ]);
    },
  );

  test(
    'settlement before a stale resume reply cannot restore the prompt',
    () async {
      final (peer, client, _) = await _connect(shared: true, sequenced: true);
      peer.snapshot = {
        'session_id': 'session-1',
        'stored_session_id': 'session-1',
        'running': true,
        'execution_generation': 7,
        'last_sequence': 0,
        'prompts': [_prompt],
      };
      peer.beforeResumeReply = () => peer.event('approval.settled', {
        'prompt_id': 'prompt-a',
        'execution_generation': 7,
      });
      expect(
        (await client.resumeExistingForRecovery('session-1')).pendingApproval,
        isNull,
      );
      await expectLater(
        client.resolveSharedApproval(
          'session-1',
          'deny',
          promptId: 'prompt-a',
          executionGeneration: 7,
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      expect(peer.approvals, isEmpty);
    },
  );

  test(
    'Shared approval response routes to the selected sibling profile',
    () async {
      final (peer, client, _) = await _connect(shared: true);
      peer.snapshot = {
        'session_id': 'session-1',
        'stored_session_id': 'session-1',
        'running': true,
        'execution_generation': 7,
        'last_sequence': 0,
        'info': {'profile_id': 'sibling'},
        'prompts': [_prompt],
      };
      await client.resumeExistingForRecovery('session-1', profile: 'sibling');
      await expectLater(
        client.resolveSharedApproval(
          'session-1',
          'deny',
          promptId: 'prompt-a',
          executionGeneration: 7,
          profile: 'default',
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(
        client.resumeExistingForRecovery('session-1', profile: 'other'),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      expect(peer.approvals, isEmpty);
      expect(peer.resumes, 1);
      peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-a'};
      await client.resolveSharedApproval(
        'session-1',
        'deny',
        promptId: 'prompt-a',
        executionGeneration: 7,
        profile: 'sibling',
      );
      expect(peer.approvals.single['profile'], 'sibling');
    },
  );

  for (final (name, id, attaches) in <(String, String?, bool)>[
    ('default', '/disposable/home', true),
    ('other', '/disposable/home', false),
    ('default', null, false),
    ('other', 'default', false),
  ]) {
    test('Shared explicit default: name=$name owner=$id', () async {
      final (peer, client, _) = await _connect(shared: true);
      peer.snapshot = {
        'session_id': 'session-1',
        'stored_session_id': 'session-1',
        'running': true,
        'execution_generation': 7,
        'last_sequence': 0,
        'info': {'profile_name': name, 'profile_id': ?id},
        'prompts': [_prompt],
      };
      final resume = client.resumeExisting('session-1', profile: 'default');
      if (!attaches) {
        await expectLater(resume, throwsA(isA<TuiGatewayRpcError>()));
        expect(
          client.currentSharedApproval('session-1', profile: 'default'),
          isNull,
        );
        expect(peer.approvals, isEmpty);
        return;
      }
      await resume;
      expect(
        client.currentSharedApproval(
          'session-1',
          profile: 'default',
        )?['prompt_id'],
        'prompt-a',
      );
      expect(
        client.currentSharedApproval('session-1', profile: '/disposable/home'),
        isNull,
      );
      expect(
        client.currentSharedApproval('session-1', profile: 'other'),
        isNull,
      );
      peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-a'};
      await client.resolveSharedApproval(
        'session-1',
        'deny',
        promptId: 'prompt-a',
        executionGeneration: 7,
        profile: 'default',
      );
      expect(peer.approvals.single['profile'], 'default');
    });
  }

  test(
    'Opaque default owner without its selector can attach, not approve',
    () async {
      final (peer, client, _) = await _connect(shared: true);
      peer.ownerId = '/disposable/home';
      peer.snapshot = {
        'session_id': 'session-1',
        'stored_session_id': 'session-1',
        'running': true,
        'execution_generation': 7,
        'last_sequence': 0,
        'info': {'profile_id': peer.ownerId},
        'prompts': [_prompt],
      };
      await client.resumeExisting('session-1', profile: 'default');
      expect(client.sharedProfileForSession('session-1'), peer.ownerId);
      expect(
        client.currentSharedApproval('session-1', profile: 'default'),
        isNull,
      );
      await expectLater(
        client.resolveSharedApproval(
          'session-1',
          'deny',
          promptId: 'prompt-a',
          executionGeneration: 7,
          profile: 'default',
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      expect(peer.approvals, isEmpty);
    },
  );

  for (final overlapping in [false, true]) {
    test(
      'Shared rejected selector retries on one socket (overlap: $overlapping)',
      () async {
        final (peer, client, _) = await _connect(shared: true);
        final wrongRequests = StreamController<Object?>();
        addTearDown(wrongRequests.close);
        final requests = StreamIterator(wrongRequests.stream);
        addTearDown(requests.cancel);
        peer.handleResume = (id, params) {
          if (params['profile'] == 'wrong') {
            wrongRequests.add(id);
          } else {
            peer.resumeReply(id);
          }
        };
        const sid = 'session-1';
        await _event(peer, client, 'approval.request', {
          ..._prompt,
          'prompt_id': 'cached',
        });
        final rejected = throwsA(
          isA<TuiGatewayRpcError>().having((e) => e.code, 'code', 4001),
        );
        final first = expectLater(
          client.resumeExisting(sid, profile: 'wrong'),
          rejected,
        );
        expect(await requests.moveNext(), isTrue);
        final firstId = requests.current;
        Future<void>? second;
        Object? secondId;
        if (overlapping) {
          second = expectLater(
            client.resumeExisting(sid, profile: 'wrong'),
            rejected,
          );
          expect(await requests.moveNext(), isTrue);
          secondId = requests.current;
        }
        peer.resumeReply(firstId, rejection: 'profile_mismatch');
        await first;
        if (second != null) {
          await expectLater(
            client.resumeExisting(sid, profile: 'default'),
            throwsA(
              isA<TuiGatewayRpcError>().having((e) => e.code, 'code', isNull),
            ),
          );
          expect(peer.resumes, 2);
          peer.resumeReply(secondId, rejection: 'profile_mismatch');
          await second;
        }
        expect(client.currentSharedApproval(sid, profile: 'default'), isNull);
        peer.event('approval.request', {
          ..._prompt,
          'prompt_id': 'late-rejected',
        });
        await _event(peer, client, 'fixture.barrier', {});
        expect(client.currentSharedApproval(sid, profile: 'default'), isNull);
        peer.snapshot = {
          'session_id': sid,
          'stored_session_id': sid,
          'running': true,
          'execution_generation': 7,
          'last_sequence': 0,
          'info': {'profile_name': 'default', 'profile_id': '/disposable/home'},
          'prompts': [_prompt],
        };
        await client.resumeExisting(sid, profile: 'default');
        expect(
          client.currentSharedApproval(sid, profile: 'default')?['prompt_id'],
          'prompt-a',
        );
        await expectLater(
          client.resumeExisting(sid, profile: 'wrong'),
          throwsA(isA<TuiGatewayRpcError>()),
        );
        expect(peer.resumes, overlapping ? 3 : 2);
        expect(peer.connections, 1);
        peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-a'};
        await client.resolveSharedApproval(
          sid,
          'deny',
          promptId: 'prompt-a',
          executionGeneration: 7,
          profile: 'default',
        );
        expect(peer.approvals.single, {
          'session_id': sid,
          'prompt_id': 'prompt-a',
          'execution_generation': 7,
          'choice': 'deny',
          'profile': 'default',
        });
        expect(client.currentSharedApproval(sid, profile: 'default'), isNull);
      },
    );
  }

  for (final (retryImplicitly, settle) in [
    (false, 'never'),
    (true, 'never'),
    (false, 'before refresh'),
    (false, 'after refresh capture'),
  ]) {
    test(
      'Shared approval in resume reply gap (implicit retry: $retryImplicitly, '
      'settlement: $settle)',
      () async {
        final (peer, client, _) = await _connect(shared: true, sequenced: true);
        const sid = 'session-1';
        final profile = retryImplicitly ? '' : 'default';
        final delivered = <String>[];
        final events = client.events.listen((event) {
          if (event.type == 'approval.request') {
            delivered.add(event.payload['prompt_id'] as String);
          }
        });
        addTearDown(events.cancel);
        if (retryImplicitly) {
          peer.handleResume = (id, params) {
            expect(params['profile'], 'wrong');
            peer.event('approval.request', {..._prompt, 'prompt_id': 'wrong'});
            peer.resumeReply(id, rejection: 'profile_mismatch');
          };
          await expectLater(
            client.resumeExisting(sid, profile: 'wrong'),
            throwsA(isA<TuiGatewayRpcError>()),
          );
        }
        final snapshot = <String, dynamic>{
          'session_id': sid,
          'stored_session_id': sid,
          'running': true,
          'execution_generation': 7,
          'last_sequence': retryImplicitly ? 1 : 0,
          'info': {'profile_name': 'default', 'profile_id': 'default'},
          'prompts': [],
        };
        void settlePrompt() => peer.event('approval.settled', {
          'prompt_id': 'prompt-a',
          'execution_generation': 7,
        });
        var attachmentReads = 0;
        peer.handleResume = (id, params) {
          expect(params['session_id'], sid);
          expect(params['profile'], retryImplicitly ? isNull : 'default');
          final sequence = snapshot['last_sequence'] as int;
          switch (++attachmentReads) {
            case 1:
              final captured = {
                ...snapshot,
                if (settle == 'before refresh') 'prompts': [_prompt],
              };
              // The owner is subscribed, but this RPC already captured state.
              if (retryImplicitly) {
                peer.event('approval.request', {
                  ..._prompt,
                  'prompt_id': 'wrong',
                });
              }
              if (settle == 'before refresh') {
                settlePrompt();
              } else {
                peer.event('approval.request', _prompt);
              }
              peer.resumeReply(id, captured: captured);
            case 2:
              expect(params['omit_messages'], isTrue);
              final captured = {
                ...snapshot,
                'last_sequence': sequence + (retryImplicitly ? 2 : 1),
                'prompts': settle == 'before refresh' ? [] : [_prompt],
              };
              if (settle == 'after refresh capture') settlePrompt();
              peer.resumeReply(id, captured: captured);
            default:
              fail('Approval refresh recursively resumed the session');
          }
        };

        final resumed = await client.resumeExistingForRecovery(
          sid,
          profile: profile,
        );
        final expected = settle == 'never' ? 'prompt-a' : null;
        expect(resumed.pendingApproval?['request_id'], expected);
        expect(
          client.currentSharedApproval(sid, profile: profile)?['request_id'],
          expected,
        );
        expect(delivered, isNot(contains('wrong')));
        await expectLater(
          client.resolveSharedApproval(
            sid,
            'deny',
            promptId: expected == null ? 'prompt-a' : 'wrong',
            executionGeneration: 7,
            profile: profile,
          ),
          throwsA(isA<TuiGatewayRpcError>()),
        );
        expect(peer.approvals, isEmpty);
        if (expected != null) {
          peer.approvalResult = {'status': 'resolved', 'prompt_id': expected};
          await client.resolveSharedApproval(
            sid,
            'deny',
            promptId: expected,
            executionGeneration: 7,
            profile: profile,
          );
          expect(peer.approvals.single, {
            'session_id': sid,
            'prompt_id': expected,
            'execution_generation': 7,
            'choice': 'deny',
            if (!retryImplicitly) 'profile': 'default',
          });
        }
        expect(attachmentReads, 2);
        expect(peer.submits, 0);
        expect(peer.connections, 1);
      },
    );
  }

  test(
    'Shared overlapping attachments share a refresh and ignore older snapshots',
    () async {
      final (peer, client, _) = await _connect(shared: true, sequenced: true);
      const sid = 'session-1';
      final requests = StreamController<Object?>();
      final ids = StreamIterator(requests.stream);
      addTearDown(requests.close);
      addTearDown(ids.cancel);
      peer.handleResume = (id, params) {
        expect(params['profile'], 'default');
        requests.add(id);
      };
      const old = {
        'session_id': sid,
        'stored_session_id': sid,
        'running': true,
        'execution_generation': 7,
        'last_sequence': 0,
        'info': {'profile_name': 'default', 'profile_id': 'default'},
        'prompts': [],
      };
      final first = client.resumeExistingForRecovery(sid, profile: 'default');
      expect(await ids.moveNext(), isTrue);
      final firstId = ids.current;
      final second = client.resumeExistingForRecovery(sid, profile: 'default');
      expect(await ids.moveNext(), isTrue);
      final secondId = ids.current;
      peer.event('approval.request', _prompt);
      peer.resumeReply(firstId, captured: old);
      expect(await ids.moveNext(), isTrue);
      peer.resumeReply(
        ids.current,
        rejection: 'storage_unavailable',
        code: 5001,
      );
      peer.resumeReply(secondId, captured: old);
      expect(await ids.moveNext(), isTrue);
      final refreshId = ids.current;

      // Another verified attachment overtakes the refresh. Its newer snapshot
      // already includes settlement and the next pending approval.
      final newer = client.resumeExistingForRecovery(sid, profile: 'default');
      expect(await ids.moveNext(), isTrue);
      peer.resumeReply(
        ids.current,
        captured: {
          ...old,
          'last_sequence': 3,
          'prompts': [
            {..._prompt, 'prompt_id': 'prompt-b'},
          ],
        },
      );
      expect((await newer).pendingApproval?['request_id'], 'prompt-b');
      peer.resumeReply(
        refreshId,
        captured: {
          ...old,
          'last_sequence': 1,
          'prompts': [_prompt],
        },
      );
      for (final snapshot in await Future.wait([first, second])) {
        expect(snapshot.pendingApproval?['request_id'], 'prompt-b');
      }
      expect(peer.resumes, 5);
      expect(peer.submits, 0);
      expect(peer.approvals, isEmpty);
    },
  );

  test('Shared approval refresh cannot cross a socket replacement', () async {
    final (peer, client, _) = await _connect(shared: true);
    const sid = 'session-1';
    final refreshReceived = Completer<void>();
    const snapshot = {
      'session_id': sid,
      'stored_session_id': sid,
      'running': true,
      'execution_generation': 7,
      'last_sequence': 0,
      'info': {'profile_name': 'default', 'profile_id': 'default'},
      'prompts': [],
    };
    peer.handleResume = (id, params) {
      if (peer.resumes == 1) {
        peer.event('approval.request', _prompt);
        peer.resumeReply(id, captured: snapshot);
      } else if (peer.resumes == 2) {
        peer.resumeReply(id, rejection: 'storage_unavailable', code: 5001);
      } else {
        refreshReceived.complete();
      }
    };
    final interrupted = expectLater(
      client.resumeExistingForRecovery(sid, profile: 'default'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    await refreshReceived.future.timeout(const Duration(seconds: 2));
    await peer.socket.close(WebSocketStatus.goingAway);
    await interrupted;
    peer.handleResume = null;
    peer.snapshot = {
      ...snapshot,
      'info': {'profile_name': 'sibling', 'profile_id': '/test/sibling'},
      'prompts': [
        {..._prompt, 'prompt_id': 'prompt-b'},
      ],
    };
    await client.connect();
    final replacement = await client.resumeExistingForRecovery(
      sid,
      profile: 'sibling',
    );
    expect(replacement.pendingApproval?['request_id'], 'prompt-b');
    expect(client.currentSharedApproval(sid, profile: 'default'), isNull);
    await expectLater(
      client.resolveSharedApproval(
        sid,
        'deny',
        promptId: 'prompt-a',
        executionGeneration: 7,
        profile: 'default',
      ),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(peer.connections, 2);
    expect(peer.resumes, 4);
    expect(peer.approvals, isEmpty);
    expect(peer.submits, 0);
  });

  for (final outcome in [
    'generic rejection',
    'malformed success',
    'stale success',
  ]) {
    test(
      'Shared keeps selector pinned after $outcome and later profile mismatch',
      () async {
        final (peer, client, _) = await _connect(shared: true);
        const sid = 'session-1';
        final rejected = throwsA(isA<TuiGatewayRpcError>());
        var authorized = true;
        peer.snapshot = {
          'session_id': sid,
          'stored_session_id': sid,
          'running': true,
          'execution_generation': 7,
          'last_sequence': 0,
          'prompts': [_prompt],
          'info': {
            'profile_name': outcome == 'malformed success'
                ? 'other'
                : 'sibling',
            'profile_id': '/disposable/sibling',
          },
        };
        peer.handleResume = (id, _) {
          if (outcome == 'stale success') authorized = false;
          peer.resumeReply(
            id,
            rejection: outcome == 'generic rejection' ? 'other_reason' : null,
          );
        };
        await expectLater(
          TuiGatewayClient.withCompressionAuthorization(
            () => authorized,
            () => client.resumeExisting(sid, profile: 'sibling'),
          ),
          rejected,
        );
        expect(client.currentSharedApproval(sid, profile: 'sibling'), isNull);
        peer.handleResume = (id, _) =>
            peer.resumeReply(id, rejection: 'profile_mismatch');
        await expectLater(
          client.resumeExisting(sid, profile: 'sibling'),
          rejected,
        );
        await expectLater(
          client.resumeExisting(sid, profile: 'default'),
          rejected,
        );
        expect(peer.resumes, 2);
        expect(client.currentSharedApproval(sid, profile: 'default'), isNull);
        expect(peer.approvals, isEmpty);
      },
    );
  }

  test('Shared edit proposal cannot be approved on the wire', () async {
    final (peer, client, _) = await _connect(shared: true);
    await _event(peer, client, 'approval.request', {
      ..._prompt,
      'edit': {'diff': '+new'},
    });
    peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-a'};
    await expectLater(
      client.resolveSharedApproval(
        'session-1',
        'once',
        promptId: 'prompt-a',
        executionGeneration: 7,
      ),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(peer.approvals, isEmpty);
  });

  Future<void> recoverChatApproval(int failures, {String? rejected}) async {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const storage = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    messenger.setMockMethodCallHandler(
      storage,
      (call) async => switch (call.method) {
        'readAll' => <String, String>{},
        'containsKey' => false,
        _ => null,
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
    final (peer, client, connection) = await _connect(
      shared: true,
      sequenced: false,
    );
    peer.snapshot = {
      'session_id': 'session-1',
      'stored_session_id': 'session-1',
      'running': false,
      'execution_generation': 6,
      'last_sequence': 0,
      'prompts': [],
      'messages': [],
      'info': {'profile_id': 'default'},
    };
    final chat = ActiveChat(
      connection: connection,
      sessionId: 'session-1',
      sessionTitle: 'Approval fixture',
      desktopGateway: client,
      desktopRecoveryRandom: () => 0,
      notifications: null,
      onTerminal: () {},
      api: ApiClient(
        baseUrl: connection.baseUrl,
        apiKey: 'fixture',
        httpClient: MockClient((_) async => http.Response('not found', 404)),
      ),
    );
    addTearDown(chat.dispose);
    expect(
      await chat.send(
        fullText: 'fixture',
        model: 'hermes-agent',
        history: const [],
        delivery: ActiveTurnDelivery(
          prepared: PreparedTurn(
            connectionId: connection.id,
            sessionId: 'session-1',
            clientTurnId: 'fixture-submission',
            createdAtMs: 1,
            updatedAtMs: 1,
            text: 'fixture',
            attachments: const [],
            model: 'hermes-agent',
            profile: 'default',
          ),
          store: _NoopOutbox(),
        ),
      ),
      isTrue,
    );
    await _event(peer, client, 'approval.request', {
      ..._prompt,
      'prompt_id': 'before-disconnect',
    });
    expect(chat.pendingApproval?['request_id'], 'before-disconnect');
    final seen = <Object?>[];
    final changes = chat.changes.listen((_) {
      seen.add(chat.pendingApproval?['request_id']);
    });
    addTearDown(changes.cancel);
    final resumes = peer.resumes;
    final receiptReads = peer.receiptReads;
    var receiptsAtFirstRefresh = -1;
    var receiptsAtValidSnapshot = -1;
    peer.snapshot = {
      ...peer.snapshot,
      'running': true,
      'execution_generation': 7,
      'last_sequence': 1,
    };
    peer.handleResume = (id, params) {
      expect(params['profile'], 'default');
      final captured = peer.snapshot;
      if (peer.resumes == resumes + 1) {
        peer.event('approval.request', _prompt);
        peer.snapshot = {
          ...captured,
          'last_sequence': 2,
          'prompts': [_prompt],
        };
      }
      if (peer.resumes > resumes + 1) {
        expect(params['omit_messages'], isTrue);
        if (peer.resumes == resumes + 2) {
          receiptsAtFirstRefresh = peer.receiptReads;
        }
        if (peer.resumes <= resumes + 1 + failures) {
          expect(chat.desktopRuntimeSessionId, isNull);
          expect(chat.pendingApproval, isNull);
          peer.resumeReply(id, rejection: 'storage_unavailable', code: 5001);
          return;
        }
        if (peer.resumes == resumes + 2 + failures && rejected != null) {
          peer.snapshot = {...captured, 'last_sequence': 3, 'prompts': []};
          if (rejected == 'wrong socket') {
            unawaited(peer.socket.close(WebSocketStatus.goingAway));
            return;
          }
          if (rejected == 'settled') {
            peer.event('approval.settled', {
              'prompt_id': 'prompt-a',
              'execution_generation': 7,
            });
            receiptsAtValidSnapshot = peer.receiptReads;
          }
          peer.resumeReply(
            id,
            captured: {
              ...captured,
              if (rejected == 'stale') 'last_sequence': 0,
              if (rejected == 'wrong profile')
                'info': {'profile_id': 'sibling', 'profile_name': 'sibling'},
            },
          );
          return;
        }
        receiptsAtValidSnapshot = peer.receiptReads;
      }
      peer.resumeReply(id, captured: captured);
    };
    peer.receipt = {
      'admission_id': 'admission-a',
      'status': 'started',
      'ref': {'session_id': 'session-1', 'profile_id': 'default'},
    };
    await peer.socket.close(WebSocketStatus.goingAway);
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (receiptsAtValidSnapshot < 0 ||
        chat.desktopRuntimeSessionId == null ||
        (rejected == null &&
            chat.pendingApproval?['request_id'] != 'prompt-a')) {
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'No pending approval after ${peer.resumes - resumes} resume reads '
          'and ${peer.submits} total submits',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(peer.submits, 1);
    expect(receiptsAtFirstRefresh, receiptReads + 1);
    final extraReceiptRecheck =
        failures == 3 || (rejected != null && rejected != 'settled');
    expect(
      peer.resumes,
      resumes +
          2 +
          failures +
          (rejected != null && rejected != 'settled' ? 1 : 0),
    );
    expect(
      receiptsAtValidSnapshot,
      receiptsAtFirstRefresh + (extraReceiptRecheck ? 1 : 0),
    );
    expect(peer.connections, rejected == 'wrong socket' ? 3 : 2);
    if (rejected == null) {
      expect(chat.pendingApproval?['request_id'], 'prompt-a');
      peer.approvalResult = {'status': 'resolved', 'prompt_id': 'prompt-a'};
      await chat.resolveApproval('deny');
      expect(peer.approvals.single, {
        'session_id': 'session-1',
        'profile': 'default',
        'prompt_id': 'prompt-a',
        'execution_generation': 7,
        'choice': 'deny',
      });
    } else {
      expect(seen, isNot(contains('prompt-a')));
      expect(chat.pendingApproval, isNull);
      await expectLater(chat.resolveApproval('deny'), throwsStateError);
      expect(peer.approvals, isEmpty);
    }
    expect(chat.isStreaming, isTrue);
  }

  for (final failures in [0, 1, 2, 3]) {
    test(
      'nonterminal Shared receipt recovers approval after $failures refresh '
      'failures without submitting again',
      () => recoverChatApproval(failures),
    );
  }
  for (final rejected in [
    'stale',
    'settled',
    'wrong profile',
    'wrong socket',
  ]) {
    test(
      'Shared retry cannot show a $rejected approval in ActiveChat',
      () => recoverChatApproval(1, rejected: rejected),
    );
  }

  test(
    'Shared owner never sends an unbound legacy approval mutation',
    () async {
      final (peer, client, _) = await _connect(shared: true);
      await expectLater(
        client.resolveApprovalChecked(
          'session-1',
          'once',
          requestId: 'prompt-a',
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      expect(peer.approvals, isEmpty);
    },
  );

  test('standalone approval retains the request_id wire contract', () async {
    final (peer, client, _) = await _connect(shared: false);
    final result = await client.resolveApprovalChecked(
      'session-1',
      'once',
      requestId: 'legacy-a',
    );
    expect(result.resolved, 1);
    expect(peer.approvals, [
      {'session_id': 'session-1', 'request_id': 'legacy-a', 'choice': 'once'},
    ]);
  });
}
