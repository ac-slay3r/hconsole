import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:hermes_android/core/services/compression_dispatcher.dart';
import 'package:hermes_android/core/models/desktop_compression_outcome.dart';
import 'package:hermes_android/core/models/desktop_session_config.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/models/attachment_draft.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/attachment_uploader.dart';
import 'package:hermes_android/core/services/session_deletion.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/rpc_frame_helpers.dart';
import 'support/in_memory_compression_restore_storage.dart';

class _RecordingOutbox implements TurnOutboxPersistence {
  final writes = <PreparedTurn>[];
  final deletes = <PreparedTurn>[];
  Completer<void>? enteredTerminal;
  Completer<void>? releaseTerminal;
  bool failAcceptance = false;
  Completer<void>? enteredAcceptance;
  Completer<void>? releaseAcceptance;
  bool failPreflight = false;
  Completer<void>? enteredPreflight;
  Completer<void>? releasePreflight;
  @override
  Future<void> save(PreparedTurn turn) async {
    if (failPreflight &&
        turn.isUnsettledSharedDelivery &&
        turn.state == PreparedTurnState.submitting) {
      throw StateError('secure preflight write failed');
    }
    if (turn.isUnsettledSharedDelivery &&
        turn.state == PreparedTurnState.submitting &&
        enteredPreflight != null) {
      enteredPreflight!.complete();
      await releasePreflight!.future;
    }
    if (turn.state == PreparedTurnState.accepted && enteredAcceptance != null) {
      enteredAcceptance!.complete();
      await releaseAcceptance!.future;
    }
    if (failAcceptance && turn.state == PreparedTurnState.accepted) {
      throw StateError('secure acceptance write failed');
    }
    if (turn.state == PreparedTurnState.terminal && enteredTerminal != null) {
      enteredTerminal!.complete();
      await releaseTerminal!.future;
    }
    writes.add(turn);
  }

  @override
  Future<void> delete(PreparedTurn turn) async => deletes.add(turn);
}

class _CapabilityDashboardClient extends DashboardClient {
  _CapabilityDashboardClient([int port = 1])
    : super(host: '127.0.0.1', port: port, manualToken: 'unused');

  @override
  Future<DashboardWebSocketAuth> webSocketAuth() async =>
      const DashboardWebSocketAuth(
        queryName: 'ticket',
        credential: 'capability-test-ticket',
      );
}

SavedConnection _connectionFor(int port) => SavedConnection(
  id: 'capability-test',
  label: 'Capability test',
  host: '127.0.0.1',
  port: 8642,
  apiKey: String.fromCharCodes(const [113, 97]),
  dashboardUrl: 'http://127.0.0.1:$port',
);

class _DocumentCapabilityClient extends TuiGatewayClient {
  _DocumentCapabilityClient(super.connection, this.stage)
    : super(
        dashboard: _CapabilityDashboardClient(
          Uri.parse(connection.dashboardUrl!).port,
        ),
      );

  final Future<DesktopAttachmentResult> Function(
    String,
    AttachmentDraft,
    bool Function(),
  )
  stage;

  @override
  Future<bool> canSubmitSharedDocuments() async => true;

  @override
  Future<DesktopAttachmentResult> attachSharedDocument(
    String runtimeSessionId,
    AttachmentDraft attachment, {
    required bool Function() canDispatch,
  }) => stage(runtimeSessionId, attachment, canDispatch);
}

class _HoldPromotionCommit extends FlutterSecureStorage {
  _HoldPromotionCommit({this.persistBeforeRelease = false});

  final bool persistBeforeRelease;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final hold =
        !entered.isCompleted &&
        key == TurnOutboxStore.storageKeyForTesting &&
        (value?.contains('"state":"prepared"') == true ||
            value?.contains('"queue_promotion_token":"promoting:') == true);
    if (!hold || persistBeforeRelease) {
      await super.write(key: key, value: value);
    }
    if (!hold) return;
    entered.complete();
    await release.future;
    if (!persistBeforeRelease) {
      await super.write(key: key, value: value);
    }
  }
}

class _HeldAttachmentAppend extends TurnOutboxStore {
  _HeldAttachmentAppend({this.holdPromotion = false, super.secureStorage})
    : super(
        deletePrivateCopy: (attachment) async {
          await File(attachment.localPath).delete();
          return true;
        },
      );

  final bool holdPromotion;
  final committed = Completer<PreparedTurn>();
  final release = Completer<void>();
  final promotionEntered = Completer<void>();
  final releasePromotion = Completer<void>();

  @override
  Future<PreparedTurn> promotePendingSharedQueue(
    PreparedTurn pending, {
    required bool Function() canPromote,
    SharedAttachmentEnqueueCancellation? cancellation,
  }) async {
    if (holdPromotion) {
      promotionEntered.complete();
      await releasePromotion.future;
    }
    return super.promotePendingSharedQueue(
      pending,
      canPromote: canPromote,
      cancellation: cancellation,
    );
  }

  @override
  Future<PreparedTurn> appendSharedQueue(PreparedTurn turn) async {
    final saved = await super.appendSharedQueue(turn);
    committed.complete(saved);
    await release.future;
    return saved;
  }
}

class _ReconnectDuringAttachmentAdmission extends TuiGatewayClient {
  _ReconnectDuringAttachmentAdmission(super.connection, int port)
    : super(dashboard: _CapabilityDashboardClient(port));
  Future<void> Function()? beforeNextConnect;
  @override
  Future<void> connect() async {
    final before = beforeNextConnect;
    beforeNextConnect = null;
    if (before != null) await before();
    await super.connect();
  }
}

class _ScheduledReceiptGateway extends TuiGatewayClient {
  _ScheduledReceiptGateway(super.connection)
    : super(dashboard: _CapabilityDashboardClient());

  final reads = <PreparedSharedPrompt>[];
  Completer<void>? holdRead;

  @override
  Future<ScopedSharedPromptReceipt?> readPersistedSharedPromptReceipt(
    PreparedSharedPrompt scope,
  ) async {
    reads.add(scope);
    await holdRead?.future;
    return (
      admissionId: scope.admissionId!,
      status: 'started',
      outcome: null,
      reply: null,
      authorityGeneration: 0,
    );
  }
}

class _AuditHeldClaim extends TurnOutboxStore {
  _AuditHeldClaim({this.holdHandoff = false, super.lifecycle});

  final bool holdHandoff;
  final committed = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> claimSharedHead(
    PreparedTurn snapshot,
    PreparedTurn submitting,
  ) async {
    await super.claimSharedHead(snapshot, submitting);
    if (!holdHandoff) await _hold();
  }

  @override
  Future<void> prepareSharedHandoff(
    PreparedTurn snapshot,
    PreparedTurn next,
  ) async {
    await super.prepareSharedHandoff(snapshot, next);
    if (holdHandoff) await _hold();
  }

  Future<void> _hold() async {
    if (committed.isCompleted) return;
    committed.complete();
    await resume.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SharedPreferences.setMockInitialValues({});
  for (final scenario in [
    'Stop',
    'route change',
    'route change with resume error',
    'current route',
    'failed resume',
    'failed resume in same chat',
    'exhausted bind retry reconnect',
    'disconnect after binding during claim',
    'remount after binding during claim',
    'disconnect after scoped handoff',
    'remount after scoped handoff',
    'deletion during scoped handoff',
    'Stop during pre-wire claim',
    'lost ACK after prompt write',
    'resume socket loss',
    'edit while binding',
  ]) {
    final resumeSocketLoss = scenario == 'resume socket loss';
    final sameChat = scenario == 'failed resume in same chat';
    final exhaustedBind = scenario == 'exhausted bind retry reconnect';
    final failedResume =
        scenario == 'failed resume' ||
        resumeSocketLoss ||
        sameChat ||
        exhaustedBind;
    final editWhileBinding = scenario == 'edit while binding';
    final coldClaim = scenario == 'remount after binding during claim';
    final coldHandoff = scenario == 'remount after scoped handoff';
    final deletedHandoff = scenario == 'deletion during scoped handoff';
    final handoffCut =
        coldHandoff ||
        deletedHandoff ||
        scenario == 'disconnect after scoped handoff';
    final stopBeforeWire = scenario == 'Stop during pre-wire claim';
    final lostPromptAck = scenario == 'lost ACK after prompt write';
    final claimSocketLoss =
        coldClaim ||
        handoffCut ||
        stopBeforeWire ||
        scenario == 'disconnect after binding during claim';
    final sharedQueue =
        failedResume || editWhileBinding || claimSocketLoss || lostPromptAck;
    final staleResumeError = scenario == 'route change with resume error';
    final routeChanged = scenario == 'route change' || staleResumeError;
    final stale = scenario == 'Stop' || routeChanged;
    test(
      editWhileBinding
          ? 'Shared text binding preserves its head payload while a follower is editable'
          : resumeSocketLoss
          ? 'Shared text queue can reopen after a pre-submit resume disconnect'
          : sameChat
          ? 'Shared text queue retries a transient bind failure without a tap'
          : exhaustedBind
          ? 'Shared text queue rearms exhausted pre-wire retries on a verified replacement socket'
          : lostPromptAck
          ? 'Shared text keeps the predecessor fence after the exact prompt write loses its ACK'
          : deletedHandoff
          ? 'Confirmed deletion prevents a late Shared handoff rollback from committing'
          : claimSocketLoss
          ? (stopBeforeWire
                ? 'Shared text Stop before the prompt write stays local'
                : 'Shared text recovers from pre-wire $scenario without a tap')
          : failedResume
          ? 'Shared text queue can reopen after a pre-submit resume error'
          : stale
          ? 'late Shared text binding after $scenario cannot update the chat'
          : 'current Shared text binding resumes and submits to the same session',
      () async {
        final session = deletedHandoff
            ? 'confirmed-deleted-session'
            : 'exact-shared-session';
        const replyTitle = 'Title from binding';
        const timeout = Duration(seconds: 3);
        final entered = Completer<Map<String, dynamic>>();
        final release = Completer<void>();
        final prompts = <Map<String, dynamic>>[];
        final methods = <String>[];
        final drained = Completer<void>();
        final lostAckOnWire = Completer<void>();
        final firstSocket = Completer<WebSocket>();
        final faultClosedSockets = <WebSocket>{};
        var refusedBinds = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          final socket = await WebSocketTransformer.upgrade(request);
          if (!firstSocket.isCompleted) firstSocket.complete(socket);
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
          socket.listen((raw) async {
            final frame = jsonDecode(raw as String) as Map<String, dynamic>;
            final params = frame['params'] as Map<String, dynamic>;
            final method = frame['method'] as String;
            methods.add(method);
            if (faultClosedSockets.contains(socket) &&
                method != 'prompt.submit') {
              return;
            }
            final firstResume =
                method == 'session.resume' && !entered.isCompleted;
            final exhaustedBindError =
                exhaustedBind &&
                method == 'session.resume' &&
                identical(await firstSocket.future, socket);
            if (exhaustedBindError) refusedBinds++;
            if (firstResume) {
              entered.complete(params);
              await release.future;
              if (resumeSocketLoss) {
                await socket.close(WebSocketStatus.goingAway);
                return;
              }
            }
            if (method == 'prompt.submit') {
              prompts.add(params);
              if (lostPromptAck && prompts.length == 1) {
                lostAckOnWire.complete();
                await socket.close(WebSocketStatus.goingAway);
                return;
              }
              if (sharedQueue) {
                socket.add(
                  jsonEncode({
                    'jsonrpc': '2.0',
                    'method': 'event',
                    'params': {
                      'type': 'message.complete',
                      'session_id': session,
                      'seq': prompts.length,
                      'payload': {
                        'admission_id': 'binding-admission-${prompts.length}',
                        'text': 'Done',
                      },
                    },
                  }),
                );
                if (prompts.length == 2) drained.complete();
              }
            }
            socket.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': frame['id'],
                if (((failedResume || staleResumeError) && firstResume) ||
                    exhaustedBindError)
                  'error': {'code': -32603, 'message': 'Temporary bind failure'}
                else
                  'result': switch (method) {
                    'gateway.capabilities' => {
                      'per_session_exclusive_submit': true,
                    },
                    'runtime.describe' => {
                      'profile_id': 'owner',
                      'capabilities': ['durable-admission-v1'],
                    },
                    'session.resume' => {
                      'session_id': session,
                      'stored_session_id': session,
                      'info': {
                        'profile_id': 'owner',
                        'title': replyTitle,
                        'model': 'binding-model',
                      },
                      'messages': [],
                    },
                    'session.info' => {'profile_id': 'owner'},
                    'session.active_list' => {'sessions': []},
                    'prompt.submit' => {
                      'status': 'queued',
                      'admission_id': sharedQueue
                          ? 'binding-admission-${prompts.length}'
                          : 'binding-admission',
                      'ref': {'session_id': session, 'profile_id': 'owner'},
                    },
                    _ => <String, dynamic>{},
                  },
              }),
            );
          });
        });
        final connection = _connectionFor(server.port);
        final handoffLifecycle = coldHandoff || deletedHandoff
            ? LocalConversationCleanupFence.beginLifecycle(
                connectionId: connection.id,
                profile: 'default',
                sessionId: session,
              )
            : null;
        if (handoffLifecycle != null) {
          addTearDown(
            () => LocalConversationCleanupFence.endLifecycle(handoffLifecycle),
          );
        }
        TuiGatewayClient openClient() => TuiGatewayClient(
          connection,
          dashboard: _CapabilityDashboardClient(),
          heartbeatInterval: Duration.zero,
        );
        final client = openClient();
        addTearDown(client.close);
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        ActiveChat openChat(TuiGatewayClient gateway) => ActiveChat(
          compressionRestoreStore: testCompressionRestoreStore(),
          connection: connection,
          sessionId: session,
          initialStoredSessionId: session,
          sessionProfile: 'default',
          sessionTitle: 'Original title',
          notifications: null,
          onTerminal: () {},
          desktopGateway: gateway,
          storedMessageLoader: (_, _) async => const [],
          attachDesktopRuntimeOnLoad: exhaustedBind,
        )..messagesLoaded = exhaustedBind;
        final chat = openChat(client);
        addTearDown(chat.dispose);
        if (sharedQueue) {
          FlutterSecureStorage.setMockInitialValues({});
          final held = claimSocketLoss
              ? _AuditHeldClaim(
                  holdHandoff: handoffCut,
                  lifecycle: handoffLifecycle,
                )
              : null;
          if (held != null) {
            addTearDown(() {
              if (!held.resume.isCompleted) held.resume.complete();
            });
          }
          final writer = held ?? TurnOutboxStore();
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final id in ['queue-head', 'queue-follower']) {
            await writer.appendSharedQueue(
              PreparedTurn(
                connectionId: connection.id,
                sessionId: session,
                clientTurnId: id,
                createdAtMs: now,
                updatedAtMs: now,
                text: id,
                model: '',
                profile: 'default',
                attachments: const [],
                queued: true,
                queueDashboardBase: 'http://127.0.0.1:${server.port}',
                queueProfileId: 'owner',
                retryBoundary: editWhileBinding
                    ? const PreparedTurnRetryBoundary.unknown()
                    : null,
              ),
            );
          }
          final before = await chat.loadPreparedTurnsForRecovery(
            writer,
            profile: 'default',
            provisional: false,
          );
          await chat.restoreQueuedTurns(before, writer, scheduleDrain: false);
          chat.resumeQueueDrainAfterComposerTurnResolved();
          final resume = await entered.future.timeout(timeout);
          expect(resume['session_id'], session);
          expect(prompts, isEmpty);
          final reader = TurnOutboxStore();
          if (exhaustedBind) {
            release.complete();
            final exhaustedDeadline = DateTime.now().add(
              const Duration(seconds: 5),
            );
            while (!chat.queuedRetriesExhausted.contains('queue-head') &&
                DateTime.now().isBefore(exhaustedDeadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(chat.queuedRetriesExhausted, contains('queue-head'));
            expect(refusedBinds, 4);
            expect(prompts, isEmpty);
            expect(chat.deliveryBlocksDispatch, isFalse);
            final faultSocket = await firstSocket.future;
            faultClosedSockets.add(faultSocket);
            await faultSocket.close(WebSocketStatus.goingAway);
            await drained.future.timeout(const Duration(seconds: 8));
            expect(prompts.map((p) => (p['submission_id'], p['text'])), [
              ('queue-head', 'queue-head'),
              ('queue-follower', 'queue-follower'),
            ]);
            expect(methods, isNot(contains('session.interrupt')));
            return;
          }
          if (lostPromptAck) {
            release.complete();
            await lostAckOnWire.future.timeout(timeout);
            final deadline = DateTime.now().add(timeout);
            while ((await reader.readQueueIdentity(before.first))?.state !=
                    PreparedTurnState.ambiguous &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            final row = await reader.readQueueIdentity(before.first);
            expect(row?.state, PreparedTurnState.ambiguous);
            expect(row?.sharedPrompt?.submissionId, 'queue-head');
            expect(row?.sharedPrompt?.admissionId, isNull);
            chat.dispose();
            await client.close();
            final replacement = openClient();
            addTearDown(replacement.close);
            await replacement.connect();
            final reopened = openChat(replacement);
            addTearDown(reopened.dispose);
            final rows = await reopened.loadPreparedTurnsForRecovery(
              reader,
              profile: 'default',
              provisional: false,
            );
            await reopened.restoreQueuedTurns(rows, reader);
            expect(reopened.deliveryBlocksDispatch, isTrue);
            await reopened.checkUnconfirmedSharedDelivery();
            expect(prompts.map((p) => p['submission_id']), ['queue-head']);
            expect(methods, isNot(contains('session.interrupt')));
            return;
          }
          if (held != null) {
            release.complete();
            await held.committed.future.timeout(timeout);
            expect(client.sharedReplyAuthorityGeneration, isNotNull);
            final claimed = await reader.readQueueIdentity(before.first);
            expect(
              claimed?.state,
              handoffCut
                  ? PreparedTurnState.submitting
                  : PreparedTurnState.prepared,
            );
            expect(
              claimed?.transport,
              handoffCut
                  ? PreparedTurnTransport.sharedDesktop
                  : PreparedTurnTransport.desktop,
            );
            expect(
              claimed?.sharedPrompt?.submissionId,
              handoffCut ? 'queue-head' : null,
            );
            expect(prompts, isEmpty);
            if (stopBeforeWire) {
              chat.cancel();
              held.resume.complete();
              await Future<void>.delayed(const Duration(milliseconds: 100));
              expect(chat.queueParked, isTrue);
              expect(prompts, isEmpty);
              expect(methods, isNot(contains('session.interrupt')));
              return;
            }
            final faultSocket = await firstSocket.future;
            faultClosedSockets.add(faultSocket);
            await faultSocket.close(WebSocketStatus.goingAway);
            final deadline = DateTime.now().add(timeout);
            while (client.sharedReplyAuthorityGeneration != null &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(client.sharedReplyAuthorityGeneration, isNull);
            expect(prompts, isEmpty);
            if (deletedHandoff) {
              final declines = <String>[];
              final changes = TurnOutboxStore.declinedSharedHandoffs.listen(
                declines.add,
              );
              addTearDown(changes.cancel);
              LocalConversationCleanupFence.revokeDeletedSession(
                connectionId: connection.id,
                profile: 'default',
                sessionId: session,
              );
              chat.dispose();
              held.resume.complete();
              await Future<void>.delayed(const Duration(milliseconds: 100));
              expect(declines, isEmpty);
              expect(
                (await reader.readQueueIdentity(before.first))?.state,
                PreparedTurnState.submitting,
              );
              expect(prompts, isEmpty);
              return;
            }
            if (coldClaim || coldHandoff) {
              final replacement = openClient();
              addTearDown(replacement.close);
              await replacement.connect();
              expect(replacement.usesSharedSessionAuthority, isTrue);
              final reopened = openChat(replacement);
              addTearDown(reopened.dispose);
              final rows = await reopened.loadPreparedTurnsForRecovery(
                reader,
                profile: 'default',
                provisional: false,
              );
              expect(
                rows.first.state,
                coldHandoff
                    ? PreparedTurnState.ambiguous
                    : PreparedTurnState.prepared,
              );
              expect(
                rows.first.sharedPrompt?.submissionId,
                coldHandoff ? 'queue-head' : null,
              );
              await reopened.restoreQueuedTurns(rows, reader);
              expect(reopened.deliveryBlocksDispatch, coldHandoff);
              if (coldHandoff) {
                expect(prompts, isEmpty);
                LocalConversationCleanupFence.endLifecycle(handoffLifecycle!);
                chat.dispose();
                held.resume.complete();
              }
            } else {
              held.resume.complete();
            }
            await drained.future.timeout(timeout);
            if (!held.resume.isCompleted) held.resume.complete();
            Future<List<PreparedTurn>> read() => reader.loadAllForChat(
              connection.id,
              session,
              profile: 'default',
            );
            final retireDeadline = DateTime.now().add(timeout);
            while ((await read()).isNotEmpty &&
                DateTime.now().isBefore(retireDeadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(await read(), isEmpty);
            await Future<void>.delayed(const Duration(milliseconds: 50));
            expect(prompts.map((p) => (p['submission_id'], p['text'])), [
              ('queue-head', 'queue-head'),
              ('queue-follower', 'queue-follower'),
            ]);
            expect(methods, isNot(contains('prompt.receipt')));
            expect(methods, isNot(contains('session.create')));
            expect(methods, isNot(contains('session.interrupt')));
            return;
          }
          if (editWhileBinding) {
            expect(
              (await reader.readQueueIdentity(before.first))?.state,
              PreparedTurnState.prepared,
            );
            expect(
              await chat.editQueuedTurn('prepared:queue-head', 'Stale edit'),
              isFalse,
            );
            expect(
              (await reader.readQueueIdentity(before.first))?.text,
              'queue-head',
            );
            expect(
              await chat.editQueuedTurn(
                'prepared:queue-follower',
                'Updated follower',
              ),
              isTrue,
            );
            expect(
              (await reader.readQueueIdentity(before.last))?.text,
              'Updated follower',
            );
            release.complete();
            await drained.future.timeout(timeout);
            final deadline = DateTime.now().add(timeout);
            while ((await reader.readQueueIdentity(before.last)) != null &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(await reader.readQueueIdentity(before.first), isNull);
            expect(await reader.readQueueIdentity(before.last), isNull);
            expect(
              prompts.map(
                (params) => (params['submission_id'], params['text']),
              ),
              [
                ('queue-head', 'queue-head'),
                ('queue-follower', 'Updated follower'),
              ],
            );
            return;
          }
          final replacement = openClient();
          addTearDown(replacement.close);
          final reopened = openChat(replacement);
          addTearDown(reopened.dispose);
          final during = await reopened.loadPreparedTurnsForRecovery(
            reader,
            profile: 'default',
            provisional: false,
          );
          await reopened.restoreQueuedTurns(
            during,
            reader,
            scheduleDrain: false,
          );
          expect(reopened.deliveryBlocksDispatch, isFalse);
          expect(
            (await reader.readQueueIdentity(before.first))?.state,
            PreparedTurnState.prepared,
          );
          final failed = chat.changes.firstWhere(
            (event) =>
                event == ActiveChatEvent.queueChanged && !chat.isStreaming,
          );
          release.complete();
          await failed.timeout(timeout);

          Future<List<PreparedTurn>> read() =>
              reader.loadAllForChat(connection.id, session, profile: 'default');
          final after = await read();
          expect(prompts, isEmpty);
          expect(
            after.map((turn) => (turn.clientTurnId, turn.queueOrder)),
            before.map((turn) => (turn.clientTurnId, turn.queueOrder)),
          );
          expect(after.first.sharedPrompt, isNull);
          expect(after.map((turn) => turn.state), [
            PreparedTurnState.prepared,
            PreparedTurnState.prepared,
          ]);
          if (sameChat) {
            expect(chat.deliveryBlocksDispatch, isFalse);
            expect(methods.where((m) => m == 'session.resume'), hasLength(1));
            expect(prompts, isEmpty);
            await drained.future.timeout(timeout);
            final deadline = DateTime.now().add(timeout);
            while ((await read()).isNotEmpty &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(await read(), isEmpty);
            expect(prompts.map((p) => (p['submission_id'], p['text'])), [
              ('queue-head', 'queue-head'),
              ('queue-follower', 'queue-follower'),
            ]);
            expect(methods, isNot(contains('session.create')));
            expect(methods, isNot(contains('session.interrupt')));
            return;
          }
          chat.dispose();
          await client.close();
          expect(reopened.deliveryBlocksDispatch, isFalse);
          reopened.resumeQueueDrainAfterComposerTurnResolved();
          await drained.future.timeout(timeout);
          final deadline = DateTime.now().add(timeout);
          var remaining = await read();
          while (remaining.isNotEmpty && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            remaining = await read();
          }
          expect(remaining, isEmpty);
          reopened.resumeQueueDrainAfterComposerTurnResolved();
          expect(prompts.map((params) => params['submission_id']), [
            'queue-head',
            'queue-follower',
          ]);
          expect(prompts.map((params) => params['text']), [
            'queue-head',
            'queue-follower',
          ]);
          expect(methods, isNot(contains('session.create')));
          expect(methods, isNot(contains('session.interrupt')));
          return;
        }
        final submitting = chat.send(
          fullText: 'Hello',
          profile: 'default',
          model: '',
          history: const [],
          delivery: ActiveTurnDelivery(
            prepared: PreparedTurn(
              connectionId: connection.id,
              sessionId: session,
              clientTurnId: 'binding-turn',
              createdAtMs: 1,
              updatedAtMs: 1,
              text: 'Hello',
              model: '',
              profile: 'default',
              attachments: const [],
            ),
            store: _RecordingOutbox(),
          ),
        );
        final resume = await entered.future.timeout(timeout);
        expect(resume['session_id'], session);
        expect(resume['profile'], 'default');
        expect(prompts, isEmpty);
        if (scenario == 'Stop') await chat.cancel().timeout(timeout);
        if (routeChanged) {
          chat.adoptDesktopRuntimeForTesting('new-runtime');
        }
        final previousRuntime = chat.desktopRuntimeSessionId;
        final previousInfo = chat.desktopRuntimeInfo;
        release.complete();
        final accepted = await submitting.timeout(timeout);
        expect(methods, isNot(contains('session.create')));
        expect(methods, isNot(contains('session.interrupt')));
        expect(chat.serverSessionId, session);
        if (stale) {
          expect(chat.desktopRuntimeSessionId, previousRuntime);
          expect(chat.desktopRuntimeInfo, previousInfo);
          expect(chat.sessionTitle, 'Original title');
          expect(prompts, isEmpty);
          expect(accepted, isFalse);
        } else {
          expect(accepted, isTrue);
          expect(prompts.single['session_id'], session);
          expect(prompts.single['submission_id'], 'binding-turn');
          expect(chat.desktopRuntimeSessionId, session);
          expect(chat.desktopRuntimeInfo.model, 'binding-model');
          expect(chat.sessionTitle, replyTitle);
        }
      },
    );
  }

  testWidgets('passive session invalidation leaves the receipt budget alone', (
    tester,
  ) async {
    final connection = _connectionFor(1);
    final gateway = _ScheduledReceiptGateway(connection);
    final service = ActiveChatService(
      compressionRestoreStore: testCompressionRestoreStore(),
    );
    addTearDown(service.dispose);
    final chat = service.attach(
      connection: connection,
      sessionId: 'fixture-session',
      sessionTitle: 'Fixture',
      desktopGateway: gateway,
      storedMessageLoader: (_, _) async => const [],
      disableForegroundKeepAlive: true,
    );
    final scope = PreparedSharedPrompt(
      dashboardBase: gateway.sharedDashboardBase!,
      sessionId: 'fixture-session',
      profileId: 'owner',
      submissionId: 'saved-turn',
      admissionId: 'saved-admission',
    );
    final store = _RecordingOutbox();
    await chat.reconcileAmbiguousTurn(
      PreparedTurn(
        connectionId: connection.id,
        sessionId: scope.sessionId,
        clientTurnId: scope.submissionId,
        createdAtMs: 1,
        updatedAtMs: 1,
        text: 'saved turn',
        attachments: const [],
        model: '',
        profile: '',
        transport: PreparedTurnTransport.sharedDesktop,
        state: PreparedTurnState.accepted,
        sharedPrompt: scope,
      ),
      store,
    );
    Future<bool> invalidate() => service.invalidateDurableSession(
      connectionId: connection.id,
      profile: '',
      sessionId: scope.sessionId,
    );

    expect(gateway.reads, [scope]);
    await tester.pump(const Duration(milliseconds: 250));
    expect(await invalidate(), isFalse);
    expect(gateway.reads, hasLength(1));
    await tester.pump(const Duration(milliseconds: 250));
    expect(gateway.reads, hasLength(2), reason: 'original timer still fires');

    for (final seconds in [1, 2, 4, 8, 8, 8]) {
      await tester.pump(Duration(seconds: seconds));
    }
    expect(gateway.reads, hasLength(8));
    expect(await invalidate(), isFalse);
    await tester.pump(const Duration(minutes: 1));
    expect(gateway.reads, hasLength(8), reason: 'budget stays exhausted');

    final read = gateway.holdRead = Completer<void>();
    final resume = service.reconcileAfterResume();
    await tester.pump();
    expect(gateway.reads, hasLength(9), reason: 'app resume starts a new read');
    final concurrentCheck = chat.checkUnconfirmedSharedDelivery();
    expect(await invalidate(), isFalse);
    await tester.pump();
    expect(gateway.reads, hasLength(9), reason: 'only one read is in flight');
    read.complete();
    await resume;
    await concurrentCheck;

    await tester.pump(const Duration(milliseconds: 499));
    expect(gateway.reads, hasLength(9));
    await tester.pump(const Duration(milliseconds: 1));
    expect(gateway.reads, List.filled(10, scope));
    expect(chat.deliveryBlocksDispatch, isTrue);
    expect(store.deletes, isEmpty);
    service.dispose();
  });
  for (final scenario in [
    'new',
    'existing',
    'invalid reference',
    'lost ACK',
    'cold existing during upload',
    'cold existing with Stop on started',
    'cold new during upload',
    'cold lost create reply',
    'Stop while staging',
    'Stop at durable handoff',
    'socket replaced while staging',
    'takeover while creating',
    'JPG only',
    'mixed batch',
    'mixed batch existing',
    'mixed batch invalid image stage',
    'mixed batch Stop during upload',
    'mixed batch Stop at durable handoff',
    'mixed batch Stop before 401 retry',
    'mixed batch lost ACK',
    'cross owner existing',
    'cross same-route socket existing',
    'cross during durable append existing',
    'cross same route restore during durable append existing',
    'cross healthy promotion with two readers existing',
    'cross owner replaced before promotion write existing',
    'cross Stop during durable append existing',
    'cross Stop before promotion write existing',
    'cross Stop during promotion commit existing',
    'cross Stop after promotion persisted before return existing',
    'cross cold orphan pending existing',
    'cross cold promoted awaiting claim existing',
    'cross cold scoped existing',
    'cross cold unscoped existing',
  ]) {
    test('Shared document dispatch: $scenario', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final methods = <String>[];
      final prompts = <Map<String, dynamic>>[];
      final staged = <(String, String)>[];
      final uploaded = <String>[];
      final crossing = scenario.startsWith('cross ');
      final healthyPromotion =
          scenario == 'cross healthy promotion with two readers existing';
      final stopAppend =
          scenario == 'cross Stop during durable append existing';
      final stopPromotion =
          scenario == 'cross Stop before promotion write existing';
      final stopAfterPersist =
          scenario ==
          'cross Stop after promotion persisted before return existing';
      final commitBarrier =
          stopAfterPersist ||
              scenario == 'cross Stop during promotion commit existing'
          ? _HoldPromotionCommit(persistBeforeRelease: stopAfterPersist)
          : null;
      final duringPromotion =
          stopPromotion ||
          scenario == 'cross owner replaced before promotion write existing';
      final coldPromoted =
          scenario == 'cross cold promoted awaiting claim existing';
      final coldOrphan =
          coldPromoted || scenario == 'cross cold orphan pending existing';
      final concurrentRestore =
          healthyPromotion ||
          duringPromotion ||
          scenario == 'cross same route restore during durable append existing';
      final sameRoute =
          concurrentRestore ||
          stopAppend ||
          scenario == 'cross same-route socket existing';
      final heldAppend =
          concurrentRestore ||
          stopAppend ||
          commitBarrier != null ||
          scenario == 'cross during durable append existing';
      final coldScoped = scenario == 'cross cold scoped existing';
      final coldUnscoped = scenario == 'cross cold unscoped existing';
      var sharedOwner = !(coldScoped || coldUnscoped);
      final legacyUploaded = <String>[];
      final imageOnly = scenario == 'JPG only';
      final mixed = scenario.startsWith('mixed batch');
      final hasImage = mixed || imageOnly;
      final invalidImage = scenario.endsWith('invalid image stage');
      final cancel401 = scenario.endsWith('401 retry');
      final stopImageUpload =
          scenario.endsWith('Stop during upload') || cancel401;
      final lostAck = scenario.endsWith('lost ACK');
      final jpeg = [255, 216, 255, 224, 0, 16, 74, 70, 73, 70];
      final uploadedImages = <List<int>>[];
      final stopOnColdStart = scenario == 'cold existing with Stop on started';
      final recoverUpload =
          scenario.startsWith('cold ') &&
          (scenario.endsWith('during upload') || stopOnColdStart);
      final lostCreate = scenario == 'cold lost create reply';
      final realDocumentTransport =
          scenario == 'new' ||
          scenario == 'existing' ||
          recoverUpload ||
          hasImage;
      final uploadEntered = Completer<void>();
      final releaseUpload = Completer<void>();
      final createEntered = Completer<void>();
      final releaseCreate = Completer<void>();
      final originalSocket = Completer<WebSocket>();
      server.listen((request) async {
        if (request.uri.path == '/api/chat/image-upload') {
          expect(request.uri.queryParameters, {'profile': 'default'});
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          expect(body['filename'], 'second.JPG');
          final data = body['data_url'] as String;
          expect(data, startsWith('data:image/jpeg;base64,'));
          uploadedImages.add(base64Decode(data.split(',').last));
          if (stopImageUpload && !uploadEntered.isCompleted) {
            uploadEntered.complete();
            await releaseUpload.future;
          }
          if (cancel401) request.response.statusCode = 401;
          request.response.write(
            jsonEncode({
              'ok': true,
              'path': invalidImage
                  ? '/other/cache/images/dashboard_second.jpg'
                  : '/owner/cache/images/dashboard_second.jpg',
              'name': 'dashboard_second.jpg',
              'bytes': jpeg.length,
              'mime_type': 'image/jpeg',
            }),
          );
          await request.response.close();
          return;
        }
        if (request.uri.path == '/api/chat/file-upload') {
          final body = await latin1.decoder.bind(request).join();
          final match = RegExp(
            r'filename="(first|second)\.(txt|unusual|JPG|apk)"',
          ).firstMatch(body)!;
          final id = match.group(1)!;
          final expected = id == 'second' && mixed ? latin1.decode(jpeg) : id;
          expect(body, contains('\r\n\r\n$expected\r\n'));
          uploaded.add(id);
          if (recoverUpload && !uploadEntered.isCompleted) {
            uploadEntered.complete();
            await releaseUpload.future;
          }
          request.response.write(
            jsonEncode({
              'ok': true,
              'staged_upload': {
                'install_id': 'fixture-install',
                'profile_home': hasImage ? '/owner' : 'owner',
                'path': '/owner/uploads/$id.${match.group(2)}',
              },
            }),
          );
          await request.response.close();
          return;
        }
        final socket = await WebSocketTransformer.upgrade(request);
        if (!originalSocket.isCompleted) originalSocket.complete(socket);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {
                'session_authority': sharedOwner,
                'replay_epoch': 'fixture',
              },
            },
          }),
        );
        socket.listen((raw) async {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final params = frame['params'] as Map<String, dynamic>;
          final method = frame['method'] as String;
          methods.add(method);
          if (method == 'file.attach' && crossing && !sharedOwner) {
            expect(params['data_url'], isA<String>());
            legacyUploaded.add(params['name'] as String);
          } else if (method == 'file.attach') {
            final desc = params['staged_upload'] as Map<String, dynamic>;
            final filename = params['name'] as String;
            expect(params['session_id'], 'fixture-session');
            expect(params.containsKey('data_url'), isFalse);
            expect(params.containsKey('path'), isFalse);
            expect(desc['install_id'], 'fixture-install');
            expect(desc['profile_home'], hasImage ? '/owner' : 'owner');
            expect(desc['path'], '/owner/uploads/$filename');
            staged.add(('fixture-session', filename.split('.').first));
          }
          if (method == 'session.create' &&
              scenario == 'takeover while creating') {
            if (!createEntered.isCompleted) createEntered.complete();
            await releaseCreate.future;
          }
          if (method == 'session.create' && lostCreate) {
            if (!createEntered.isCompleted) createEntered.complete();
            await socket.close();
            return;
          }
          if (method == 'prompt.submit') {
            prompts.add(params);
            if (lostAck) {
              await socket.close();
              return;
            }
          }
          final result = switch (method) {
            'gateway.capabilities' => {'per_session_exclusive_submit': true},
            'runtime.describe' => {
              'profile_id': hasImage ? '/owner' : 'owner',
              'capabilities': ['durable-admission-v1'],
              'session_create': {
                'sources': ['gui'],
              },
            },
            'session.create' || 'session.resume' => {
              'session_id': 'fixture-session',
              'stored_session_id': 'fixture-session',
              'info': {'profile_id': hasImage ? '/owner' : 'owner'},
              'messages': [],
            },
            'session.info' => {'profile_id': hasImage ? '/owner' : 'owner'},
            'prompt.submit' => {
              'status': 'queued',
              'admission_id': 'document-admission',
              'ref': {
                'session_id': 'fixture-session',
                'profile_id': hasImage ? '/owner' : 'owner',
              },
            },
            'file.attach' => {
              'attached': true,
              'ref_text': '@file:fixture/${params['name']}',
            },
            _ => <String, dynamic>{},
          };
          if (socket.readyState != WebSocket.open) return;
          socket.add(
            jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}),
          );
        });
      });
      final connection = _connectionFor(server.port);
      final stageEntered = Completer<void>();
      final releaseStage = Completer<void>();
      final client = crossing
          ? _ReconnectDuringAttachmentAdmission(connection, server.port)
          : realDocumentTransport
          ? TuiGatewayClient(
              connection,
              dashboard: _CapabilityDashboardClient(server.port),
            )
          : _DocumentCapabilityClient(connection, (
              runtime,
              attachment,
              canDispatch,
            ) async {
              expect(canDispatch(), isTrue);
              staged.add((
                runtime,
                await File(attachment.localPath).readAsString(),
              ));
              if (scenario == 'Stop while staging' ||
                  scenario == 'socket replaced while staging') {
                stageEntered.complete();
                await releaseStage.future;
                expect(canDispatch(), isFalse);
              }
              return DesktopAttachmentResult(
                refText:
                    scenario == 'invalid reference' &&
                        attachment.localId == 'second'
                    ? null
                    : '@file:fixture/${attachment.name}',
              );
            });
      addTearDown(client.close);
      final isExisting =
          scenario.endsWith('existing') ||
          scenario == 'cold existing during upload' ||
          stopOnColdStart;
      final route = isExisting ? 'fixture-session' : 'mob-documents';
      ActiveChat openChat(
        TuiGatewayClient gateway, {
        void Function(ActiveChatEvent)? onEvent,
      }) => ActiveChat(
        compressionRestoreStore: testCompressionRestoreStore(),
        connection: connection,
        sessionId: route,
        initialStoredSessionId: isExisting ? route : null,
        sessionTitle: 'Document fixture',
        notifications: null,
        onTerminal: () {},
        desktopGateway: gateway,
        storedMessageLoader: (_, _) async => const [],
        onEvent: onEvent,
      );
      final stoppedAtHandoff = scenario.endsWith('Stop at durable handoff');
      final stopAtHandoff = Completer<void>();
      late final ActiveTurnDelivery delivery;
      late final ActiveChat chat;
      var stopStarted = false;
      chat = openChat(
        client,
        onEvent: (event) {
          if (stoppedAtHandoff &&
              !stopStarted &&
              event == ActiveChatEvent.queueChanged &&
              delivery.current.isUnsettledSharedDelivery) {
            stopStarted = true;
            stopAtHandoff.complete(chat.cancel());
          }
        },
      );
      addTearDown(chat.dispose);
      final scratch = await Directory.systemTemp.createTemp(
        'shared-document-test',
      );
      addTearDown(() => scratch.delete(recursive: true));
      final attachments = <AttachmentDraft>[];
      for (final id in [if (!imageOnly) 'first', 'second']) {
        final native = hasImage && id == 'second';
        final name = crossing && id == 'second'
            ? 'second.apk'
            : native
            ? 'second.JPG'
            : '$id.${mixed ? 'unusual' : 'txt'}';
        final file = await File(
          '${scratch.path}/$name',
        ).writeAsBytes(native ? jpeg : utf8.encode(id));
        attachments.add(
          AttachmentDraft(
            localId: id,
            type: AttachmentType.document,
            name: name,
            mimeType: native ? 'application/octet-stream' : 'text/plain',
            sizeBytes: native ? jpeg.length : id.length,
            localPath: file.path,
          ),
        );
      }
      final store = heldAppend
          ? commitBarrier != null
                ? _HeldAttachmentAppend(secureStorage: commitBarrier)
                : _HeldAttachmentAppend(holdPromotion: duringPromotion)
          : TurnOutboxStore();
      final now = DateTime.now().millisecondsSinceEpoch;
      delivery = ActiveTurnDelivery(
        prepared: PreparedTurn(
          connectionId: connection.id,
          sessionId: route,
          clientTurnId: 'doc-turn',
          createdAtMs: now,
          updatedAtMs: now,
          text: 'Read both',
          attachments: attachments,
          model: '',
          profile: 'default',
          queued: true,
        ),
        store: store,
      );
      await client.connect();
      if (coldOrphan) {
        var pending = await store.appendSharedQueue(
          delivery.current.copyWith(
            queueDashboardBase: client.sharedDashboardBase,
            queueProfileId: 'owner',
            state: PreparedTurnState.pendingQueueAdmission,
          ),
        );
        if (coldPromoted) {
          pending = await store.promotePendingSharedQueue(
            pending,
            canPromote: () => true,
          );
          // Model restarting with only the persisted snapshot, not the grant.
          TurnOutboxStore.resetSerializationForTesting();
        }
        final follower = await store.appendSharedQueue(
          PreparedTurn(
            connectionId: connection.id,
            sessionId: route,
            clientTurnId: 'follower',
            createdAtMs: now,
            updatedAtMs: now,
            text: 'Do not overtake the pending head',
            attachments: const [],
            model: '',
            profile: 'default',
            queued: true,
            queueDashboardBase: client.sharedDashboardBase,
            queueProfileId: 'owner',
          ),
        );
        final reader = TurnOutboxStore();
        final rows = await chat.loadPreparedTurnsForRecovery(
          reader,
          profile: 'default',
          provisional: false,
        );
        expect(rows.map((row) => row.clientTurnId), ['doc-turn', 'follower']);
        expect(rows.first.state, PreparedTurnState.pendingQueueAdmission);
        expect(rows.first.requiresReceiptToSettle, isFalse);
        expect(
          (await reader.loadForChat(
            connection.id,
            route,
            profile: 'default',
          ))?.clientTurnId,
          isNot(pending.clientTurnId),
        );
        await expectLater(
          reader.mutateExisting(
            pending,
            pending.copyWith(
              state: PreparedTurnState.prepared,
              clearQueuePromotionToken: true,
            ),
          ),
          throwsStateError,
        );
        await expectLater(
          reader.claimSharedHead(
            pending,
            pending.copyWith(
              state: PreparedTurnState.submitting,
              clearQueuePromotionToken: true,
            ),
          ),
          throwsStateError,
        );
        await expectLater(
          reader.claimSharedHead(
            follower,
            follower.copyWith(state: PreparedTurnState.submitting),
          ),
          throwsStateError,
        );
        await chat.restoreQueuedTurns(rows, reader, scheduleDrain: false);
        chat.resumeQueueDrainAfterComposerTurnResolved();
        await chat.sendQueuedNow('prepared:follower');
        await chat.sendQueuedNow('prepared:doc-turn');
        expect(chat.queuedEntries.first.pendingAdmission, isTrue);
        expect(uploaded, isEmpty);
        expect(staged, isEmpty);
        expect(prompts, isEmpty);
        expect(await chat.cancelQueuedByIdentity('prepared:doc-turn'), isTrue);
        await expectLater(
          store.promotePendingSharedQueue(pending, canPromote: () => true),
          throwsStateError,
        );
        expect(await reader.readQueueIdentity(pending), isNull);
        for (final attachment in attachments) {
          expect(await File(attachment.localPath).exists(), isTrue);
        }
        return;
      }
      if (coldScoped || coldUnscoped) {
        var row = delivery.current;
        if (coldScoped) {
          row = await store.appendSharedQueue(
            row.copyWith(
              queueDashboardBase: client.sharedDashboardBase,
              queueProfileId: 'owner',
            ),
          );
        } else {
          await store.save(row.copyWith(queueOrder: 0));
        }
        final reader = TurnOutboxStore();
        final rows = await chat.loadPreparedTurnsForRecovery(
          reader,
          profile: 'default',
          provisional: false,
        );
        expect(rows.single.activeAttachments, hasLength(2));
        await chat.restoreQueuedTurns(rows, reader, scheduleDrain: false);
        chat.resumeQueueDrainAfterComposerTurnResolved();
        expect(await chat.sendQueuedNow('prepared:doc-turn'), isTrue);
        // A pinned owner mismatch holds the FIFO before the send pipeline.
        // The unscoped legacy attachment path still rejects during preflight.
        expect(
          chat.state,
          coldScoped ? ChatPipelineState.idle : ChatPipelineState.failed,
        );
        expect(chat.queuedEntries, hasLength(1));
        expect(
          (await reader.loadAllForChat(
            connection.id,
            route,
            profile: 'default',
          )).single.activeAttachments,
          hasLength(2),
        );
        expect(legacyUploaded, isEmpty);
        expect(uploaded, isEmpty);
        expect(prompts, isEmpty);
        return;
      }
      if (crossing) {
        final proof = await chat.prepareAttachmentBatch(attachments);
        expect(proof?.isShared, isTrue);
        expect(chat.usesSharedQueueForComposer, isTrue);
        expect(
          await AttachmentUploader.validateBatch(
            attachments,
            forSharedGateway: true,
          ),
          isTrue,
        );
        expect(await AttachmentUploader.validateBatch(attachments), isFalse);
        Future<void> replaceOwner() async {
          sharedOwner = sameRoute;
          final socket = await originalSocket.future;
          unawaited(socket.close());
          final until = DateTime.now().add(const Duration(seconds: 3));
          while (client.isConnected && DateTime.now().isBefore(until)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(client.isConnected, isFalse);
        }

        final preparedDelivery = ActiveTurnDelivery(
          prepared: delivery.current,
          store: store,
          attachmentRoute: proof,
        );
        if (store is _HeldAttachmentAppend) {
          addTearDown(() {
            if (!store.release.isCompleted) store.release.complete();
            if (!store.releasePromotion.isCompleted) {
              store.releasePromotion.complete();
            }
          });
          final enqueue = chat.enqueuePreparedTurn(preparedDelivery);
          final committed = await store.committed.future.timeout(
            const Duration(seconds: 3),
          );
          expect(committed.queueDashboardBase, client.sharedDashboardBase);
          expect(committed.activeAttachments, hasLength(2));
          if (commitBarrier != null) {
            addTearDown(() {
              if (!commitBarrier.release.isCompleted) {
                commitBarrier.release.complete();
              }
            });
            store.release.complete();
            await commitBarrier.entered.future.timeout(
              const Duration(seconds: 3),
            );
            await chat.cancel();
            expect(prompts, isEmpty);
            expect(methods, isNot(contains('session.interrupt')));
            final reader = TurnOutboxStore();
            final secondClient = TuiGatewayClient(
              connection,
              dashboard: _CapabilityDashboardClient(server.port),
            );
            addTearDown(secondClient.close);
            final reopened = openChat(secondClient);
            addTearDown(reopened.dispose);
            // Queue this independent reader before the producer can roll back.
            final racingRead = reopened.loadPreparedTurnsForRecovery(
              reader,
              profile: 'default',
              provisional: false,
            );
            commitBarrier.release.complete();
            final observed = await racingRead;
            await reopened.restoreQueuedTurns(
              observed,
              reader,
              scheduleDrain: false,
            );
            // Exercise the stale projection as a consumer in its own right.
            reopened.resumeQueueDrainAfterComposerTurnResolved();
            await reopened.sendQueuedNow('prepared:doc-turn');
            final accepted = await enqueue;
            final rows = await reopened.loadPreparedTurnsForRecovery(
              reader,
              profile: 'default',
              provisional: false,
            );
            expect(accepted, isFalse);
            expect(
              observed.single.state,
              PreparedTurnState.pendingQueueAdmission,
            );
            expect(rows, isEmpty);
            expect(uploaded, isEmpty);
            expect(staged, isEmpty);
            expect(prompts, isEmpty);
            for (final attachment in attachments) {
              expect(await File(attachment.localPath).exists(), isTrue);
            }
            return;
          }
          if (duringPromotion) {
            store.release.complete();
            await store.promotionEntered.future.timeout(
              const Duration(seconds: 3),
            );
          }
          if (stopAppend || stopPromotion) {
            await chat.cancel();
            expect(methods, isNot(contains('session.interrupt')));
          } else if (!healthyPromotion) {
            await replaceOwner();
            await client.connect();
          }
          if (concurrentRestore) {
            final secondClient = TuiGatewayClient(
              connection,
              dashboard: _CapabilityDashboardClient(server.port),
            );
            addTearDown(secondClient.close);
            final reopened = openChat(secondClient);
            addTearDown(reopened.dispose);
            final reader = TurnOutboxStore();
            final rows = await reopened.loadPreparedTurnsForRecovery(
              reader,
              profile: 'default',
              provisional: false,
            );
            expect(rows.single.storageId, committed.storageId);
            expect(rows.single.state, PreparedTurnState.pendingQueueAdmission);
            expect(rows.single.requiresReceiptToSettle, isFalse);
            await reopened.restoreQueuedTurns(
              rows,
              reader,
              scheduleDrain: false,
            );
            reopened.resumeQueueDrainAfterComposerTurnResolved();
            await reopened.sendQueuedNow('prepared:doc-turn');
            expect(uploaded, isEmpty);
            expect(staged, isEmpty);
            expect(prompts, isEmpty);
            if (duringPromotion) {
              store.releasePromotion.complete();
            } else {
              store.release.complete();
            }
            expect(await enqueue, healthyPromotion);
            if (healthyPromotion) {
              // Both readers are eligible after publication, but the exact
              // durable claim must grant staging to only one of them.
              await reopened.sendQueuedNow('prepared:doc-turn');
              final until = DateTime.now().add(const Duration(seconds: 3));
              List<PreparedTurn> saved;
              do {
                await Future<void>.delayed(const Duration(milliseconds: 10));
                saved = await reader.loadAllForChat(
                  connection.id,
                  route,
                  profile: 'default',
                );
              } while (saved.single.sharedPrompt?.admissionId == null &&
                  DateTime.now().isBefore(until));
              expect(saved.single.queueOrder, committed.queueOrder);
              expect(
                saved.single.sharedPrompt?.admissionId,
                'document-admission',
              );
              await reopened.sendQueuedNow('prepared:doc-turn');
              expect(uploaded, ['first', 'second']);
              expect(staged.map((entry) => entry.$2), ['first', 'second']);
              expect(prompts.single['submission_id'], 'doc-turn');
            } else {
              await reopened.sendQueuedNow('prepared:doc-turn');
              final saved = await reader.loadAllForChat(
                connection.id,
                route,
                profile: 'default',
              );
              expect(saved, isEmpty);
              expect(uploaded, isEmpty);
              expect(staged, isEmpty);
              expect(prompts, isEmpty);
              for (final attachment in attachments) {
                expect(await File(attachment.localPath).exists(), isTrue);
              }
            }
            return;
          }
          store.release.complete();
          expect(await enqueue, isFalse);
          for (final attachment in attachments) {
            expect(await File(attachment.localPath).exists(), isTrue);
          }
        } else {
          (client as _ReconnectDuringAttachmentAdmission).beforeNextConnect =
              replaceOwner;
          expect(await chat.enqueuePreparedTurn(preparedDelivery), isFalse);
        }
        expect(client.usesSharedSessionAuthority, sameRoute);
        expect(chat.queuedEntries, isEmpty);
        expect(
          await store.loadAllForChat(connection.id, route, profile: 'default'),
          isEmpty,
        );
        expect(legacyUploaded, isEmpty);
        expect(uploaded, isEmpty);
        expect(prompts, isEmpty);
        return;
      }
      final queued = await chat.enqueuePreparedTurn(delivery);
      expect(queued, isTrue);
      if (stopImageUpload) {
        addTearDown(() {
          if (!releaseUpload.isCompleted) releaseUpload.complete();
        });
        await uploadEntered.future.timeout(const Duration(seconds: 3));
        await chat.cancel().timeout(const Duration(seconds: 3));
        releaseUpload.complete();
      }
      if (recoverUpload || lostCreate) {
        if (recoverUpload) {
          addTearDown(() {
            if (!releaseUpload.isCompleted) releaseUpload.complete();
          });
          await uploadEntered.future.timeout(const Duration(seconds: 3));
        } else {
          await createEntered.future.timeout(const Duration(seconds: 3));
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (chat.isStreaming && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(chat.isStreaming, isFalse);
        }
        final reader = TurnOutboxStore();
        final secondClient = TuiGatewayClient(
          connection,
          dashboard: _CapabilityDashboardClient(server.port),
        );
        addTearDown(secondClient.close);
        await secondClient.connect();
        final cancelledOnStart = Completer<void>();
        late final ActiveChat reopened;
        reopened = openChat(
          secondClient,
          onEvent: (event) {
            if (stopOnColdStart &&
                event == ActiveChatEvent.started &&
                !cancelledOnStart.isCompleted) {
              cancelledOnStart.complete(reopened.cancel());
            }
          },
        );
        addTearDown(reopened.dispose);
        final rows = await reopened.loadPreparedTurnsForRecovery(
          reader,
          profile: 'default',
          provisional: !isExisting,
        );
        expect(
          rows.single.state,
          lostCreate ? PreparedTurnState.ambiguous : PreparedTurnState.prepared,
        );
        if (recoverUpload && !isExisting) {
          expect(
            rows.single.retryBoundary?.createdSessionId,
            'fixture-session',
          );
        }
        await reopened.restoreQueuedTurns(rows, reader, scheduleDrain: false);
        if (lostCreate) {
          expect(reopened.deliveryBlocksDispatch, isTrue);
          expect(await reopened.sendQueuedNow('prepared:doc-turn'), isFalse);
          expect(
            await reopened.enqueuePreparedTurn(
              ActiveTurnDelivery(
                prepared: PreparedTurn(
                  connectionId: connection.id,
                  sessionId: route,
                  clientTurnId: 'doc-follower',
                  createdAtMs: now,
                  updatedAtMs: now,
                  text: 'Follow-up after unresolved create',
                  attachments: const [],
                  model: '',
                  profile: 'default',
                  queued: true,
                ),
                store: reader,
              ),
            ),
            isTrue,
          );
          reopened.resumeQueueDrainAfterComposerTurnResolved();
          expect(
            await reopened.sendQueuedNow('prepared:doc-follower'),
            isFalse,
          );
          final pending = await reader.loadAllForChat(
            connection.id,
            route,
            profile: 'default',
          );
          expect(pending.map((row) => row.state), [
            PreparedTurnState.ambiguous,
            PreparedTurnState.prepared,
          ]);
          expect(prompts, isEmpty);
          expect(staged, isEmpty);
          expect(methods, isNot(contains('prompt.receipt')));
        } else if (stopOnColdStart) {
          expect(
            await reopened.ensureDesktopRuntime(acquireForExplicitAction: true),
            isTrue,
          );
          reopened.resumeQueueDrainAfterComposerTurnResolved();
          await cancelledOnStart.future.timeout(const Duration(seconds: 3));
          expect(methods, isNot(contains('session.interrupt')));
          expect(prompts, isEmpty);
          expect(staged, isEmpty);
          await client.close();
          releaseUpload.complete();
        } else {
          reopened.resumeQueueDrainAfterComposerTurnResolved();
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (prompts.isEmpty && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(prompts, hasLength(1));
          expect(staged, [
            ('fixture-session', 'first'),
            ('fixture-session', 'second'),
          ]);
          releaseUpload.complete();
          while (chat.isStreaming && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(chat.isStreaming, isFalse);
          expect(prompts, hasLength(1));
          final winner = (await reader.loadAllForChat(
            connection.id,
            route,
            profile: 'default',
          )).single;
          expect(winner.sharedPrompt?.admissionId, 'document-admission');
        }
        expect(
          methods.where((method) => method == 'session.create'),
          hasLength(isExisting ? 0 : 1),
        );
        return;
      }
      if (scenario == 'takeover while creating') {
        await createEntered.future.timeout(const Duration(seconds: 3));
        final observer = _DocumentCapabilityClient(
          connection,
          (_, _, _) async => throw StateError('Second reader must not stage'),
        );
        addTearDown(observer.close);
        final secondChat = openChat(observer);
        addTearDown(secondChat.dispose);
        final reader = TurnOutboxStore();
        final rows = await secondChat.loadPreparedTurnsForRecovery(
          reader,
          profile: 'default',
          provisional: true,
        );
        await secondChat.restoreQueuedTurns(rows, reader);
        expect(await secondChat.sendQueuedNow('prepared:doc-turn'), isFalse);
        releaseCreate.complete();
      }
      final stoppedStage = scenario == 'Stop while staging';
      final replacedWhileStaging = scenario == 'socket replaced while staging';
      if (stoppedStage || replacedWhileStaging) {
        await stageEntered.future.timeout(const Duration(seconds: 3));
        if (stoppedStage) {
          await chat.cancel().timeout(const Duration(seconds: 3));
        } else {
          final socket = await originalSocket.future;
          await socket.close();
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (client.isConnected && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(client.isConnected, isFalse);
          await client.connect();
        }
        releaseStage.complete();
      }
      if (stoppedAtHandoff) {
        await stopAtHandoff.future.timeout(const Duration(seconds: 3));
        expect(prompts, isEmpty);
        expect(methods, isNot(contains('session.interrupt')));
      }
      final failure =
          scenario == 'invalid reference' ||
          stoppedAtHandoff ||
          stoppedStage ||
          replacedWhileStaging ||
          invalidImage ||
          stopImageUpload;
      final expected = failure
          ? PreparedTurnState.failedBeforeAcceptance
          : lostAck
          ? PreparedTurnState.ambiguous
          : PreparedTurnState.running;
      final until = DateTime.now().add(const Duration(seconds: 3));
      var rows = <PreparedTurn>[];
      do {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        rows = await store.loadAllForChat(
          connection.id,
          route,
          profile: 'default',
        );
      } while ((!rows.any(
                (row) =>
                    row.state == expected &&
                    (!lostAck || row.sharedPrompt != null),
              ) ||
              (lostAck && prompts.isEmpty)) &&
          DateTime.now().isBefore(until));
      final saved = rows.single;
      expect(saved.state, expected);
      expect(saved.text, 'Read both');
      expect(saved.attachments.map((item) => item.localId), [
        if (!imageOnly) 'first',
        'second',
      ]);
      expect(saved.attachments.map((item) => item.remoteRef), [
        if (!imageOnly) null,
        null,
      ]);
      expect(
        methods.where((item) => item == 'session.create'),
        hasLength(isExisting ? 0 : 1),
      );
      if (isExisting) expect(methods, contains('session.resume'));
      expect(methods, isNot(contains('session.interrupt')));
      expect(staged, [
        if (!imageOnly) ('fixture-session', 'first'),
        if (!hasImage && !stoppedStage && !replacedWhileStaging)
          ('fixture-session', 'second'),
      ]);
      if (realDocumentTransport) {
        expect(uploaded, [if (!imageOnly) 'first', if (!hasImage) 'second']);
      }
      if (hasImage) expect(uploadedImages, [jpeg]);
      if (failure) {
        expect(prompts, isEmpty);
        expect(saved.isUnsettledSharedDelivery, isFalse);
        if (stoppedAtHandoff) {
          expect(saved.sharedPrompt?.admissionId, isNull);
        } else {
          expect(saved.sharedPrompt, isNull);
        }
        expect(saved.retryBoundary?.createdSessionId, 'fixture-session');
        if (scenario == 'invalid reference') {
          final canonicalRows = await TurnOutboxStore().loadAllForChat(
            connection.id,
            'fixture-session',
            profile: 'default',
            storedDashboardBase: 'http://127.0.0.1:${server.port}',
          );
          expect(canonicalRows.map((row) => row.clientTurnId), ['doc-turn']);
          final retryClient = _DocumentCapabilityClient(connection, (
            runtime,
            attachment,
            canDispatch,
          ) async {
            expect(canDispatch(), isTrue);
            expect(runtime, 'fixture-session');
            return DesktopAttachmentResult(
              refText: '@file:retry/${attachment.name}',
            );
          });
          addTearDown(retryClient.close);
          final retryChat = openChat(retryClient);
          addTearDown(retryChat.dispose);
          final reader = TurnOutboxStore();
          final retryRows = await retryChat.loadPreparedTurnsForRecovery(
            reader,
            profile: 'default',
            provisional: true,
          );
          await retryChat.restoreQueuedTurns(retryRows, reader);
          expect(await retryChat.sendQueuedNow('prepared:doc-turn'), isTrue);
          final retryDeadline = DateTime.now().add(const Duration(seconds: 3));
          while (prompts.isEmpty && DateTime.now().isBefore(retryDeadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(
            methods.where((method) => method == 'session.create'),
            hasLength(1),
          );
          expect(methods, contains('session.resume'));
          expect(
            prompts.single['text'],
            'Read both\n\n@file:retry/first.txt\n@file:retry/second.txt',
          );
        }
      } else {
        expect(
          prompts.single['text'],
          imageOnly
              ? 'Read both'
              : mixed
              ? 'Read both\n\n@file:fixture/first.unusual'
              : 'Read both\n\n@file:fixture/first.txt\n@file:fixture/second.txt',
        );
        if (hasImage) {
          expect(prompts.single['attachments'], [
            {
              'path': '/owner/cache/images/dashboard_second.jpg',
              'mime': 'image/jpeg',
            },
          ]);
        } else {
          expect(prompts.single.containsKey('attachments'), isFalse);
        }
        expect(prompts.single['submission_id'], 'doc-turn');
        expect(
          saved.sharedPrompt?.admissionId,
          lostAck ? null : 'document-admission',
        );
        if (mixed && lostAck) {
          chat.dispose();
          final reconnected = TuiGatewayClient(
            connection,
            dashboard: _CapabilityDashboardClient(server.port),
          );
          addTearDown(reconnected.close);
          final reopened = openChat(reconnected);
          addTearDown(reopened.dispose);
          final reader = TurnOutboxStore();
          final restored = await reopened.loadPreparedTurnsForRecovery(
            reader,
            profile: 'default',
            provisional: true,
          );
          await reopened.restoreQueuedTurns(
            restored,
            reader,
            scheduleDrain: false,
          );
          expect(reopened.deliveryBlocksDispatch, isTrue);
          expect(
            await reopened.enqueuePreparedTurn(
              ActiveTurnDelivery(
                prepared: PreparedTurn(
                  connectionId: connection.id,
                  sessionId: route,
                  clientTurnId: 'lost-ack-follower',
                  createdAtMs: now,
                  updatedAtMs: now,
                  text: 'Unsent follower',
                  attachments: const [],
                  model: '',
                  profile: 'default',
                  queued: true,
                ),
                store: reader,
              ),
            ),
            isTrue,
          );
          reopened.resumeQueueDrainAfterComposerTurnResolved();
          expect(
            await reopened.sendQueuedNow('prepared:lost-ack-follower'),
            isFalse,
          );
          final pending = await reader.loadAllForChat(
            connection.id,
            route,
            profile: 'default',
          );
          expect(pending.map((row) => row.state), [
            PreparedTurnState.ambiguous,
            PreparedTurnState.prepared,
          ]);
          expect(prompts, hasLength(1));
          expect(uploadedImages, [jpeg]);
          expect(uploaded, ['first']);
        }
      }
    });
  }
  for (final scenario in [
    'unadvertised',
    'wrong receipt',
    'shared 4001',
    'accepted',
    'durable Shared receipt is saved before early terminal cleanup',
    'cold recovery requires exact terminal receipt without resubmitting',
    'cold recovery binds a provisional route and drains FIFO after a lost submit ACK',
    'cold recovery rejects a terminal receipt with the wrong submission ID after a lost submit ACK',
    'cold recovery rejects a terminal receipt with a whitespace admission ID after a lost submit ACK',
    'cold recovery rejects a terminal receipt with a control character in the admission ID after a lost submit ACK',
    'cold recovery holds a lost submit ACK on an older owner without a lookup RPC',
    'cold recovery drains FIFO only after a nonterminal receipt becomes terminal',
    'cold recovery drains FIFO after one transient receipt RPC error',
    'cold recovery drains FIFO after the receipt owner finishes starting',
    'cold recovery drains FIFO after the receipt socket drops',
    'cold recovery drains FIFO after one transient authority probe error',
    'cold recovery drains FIFO after one transient queue owner probe error',
    'cold recovery drains FIFO after the queue owner probe socket drops',
    'cold recovery binds a provisional route and drains FIFO from its canonical outbox',
    'cold recovery reopens the provisional route after predecessor retirement before FIFO dispatch',
    'cold recovery stale reader settles the exact compacted admission without draining twice',
    'cold recovery stale reader cannot settle a different admission after compaction',
    'cold recovery stale reader never sends a removed imported unbound queue row',
    'cold recovery stale reader can remove colliding imported unbound queue rows before the next scoped send',
    'cold recovery stale reader and provisional writer allocate distinct FIFO positions',
    'cold recovery does not query a provisional route with a conflicting saved binding',
    'cold recovery fences old Shared records that have no stored admission ID',
    'cold recovery fences old Shared records even after editing to standalone',
    'failed Shared receipt save retains the pre-ACK marker and fences sends',
    'remount consumer never sees a held then failed ACK as durable',
    'failed Shared preflight save admits no prompt without fencing the chat',
    'Stop during the Shared scope save prevents wire dispatch',
    'Stop after Shared wire dispatch retains the missing-ACK fence',
  ]) {
    test('shared admission: $scenario', () async {
      final cold = scenario.startsWith('cold recovery');
      final lostSubmitAck = scenario.contains('lost submit ACK');
      final wrongSubmission = scenario.contains('wrong submission ID');
      final malformedReceipt = scenario.contains('whitespace admission ID')
          ? '  '
          : scenario.contains('control character in the admission ID')
          ? 'current\u0000'
          : null;
      final olderReceiptOwner = scenario.contains('older owner');
      final oldShared = scenario.contains('old Shared records');
      final editedToStandalone = scenario.contains('editing to standalone');
      final heldAck = scenario.startsWith('remount consumer');
      final failAcceptance =
          heldAck || scenario.startsWith('failed Shared receipt');
      final failPreflight = scenario.startsWith('failed Shared preflight');
      final stopDuringSave = scenario.startsWith('Stop during');
      final stopAfterWire = scenario.startsWith('Stop after');
      final promptOnWire = Completer<WebSocket>();
      final durable =
          stopDuringSave ||
          stopAfterWire ||
          failPreflight ||
          failAcceptance ||
          scenario.startsWith('durable Shared receipt');
      var receiptReads = 0;
      final staleReader = scenario.contains('stale reader');
      final wrongAdmission = scenario.contains('different admission');
      final provisional = staleReader || scenario.contains('provisional route');
      final conflictingBinding = scenario.contains('conflicting saved binding');
      final retiresBeforeDrain =
          staleReader || scenario.contains('retirement before FIFO');
      final fifo = retiresBeforeDrain || scenario.contains('drains FIFO');
      final transientReceipt = scenario.contains('transient receipt RPC error');
      final startingReceiptOwner = scenario.contains('owner finishes starting');
      final receiptSocketDrops = scenario.contains('receipt socket drops');
      final transientAuthority = scenario.contains(
        'transient authority probe error',
      );
      final transientQueueOwner = scenario.contains('transient queue owner');
      final queueOwnerSocketDrops = scenario.contains(
        'queue owner probe socket drops',
      );
      var authorityReads = 0;
      var queueOwnerReads = 0;
      var matchingReceipt = fifo || wrongSubmission || malformedReceipt != null;
      final drained = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final sends = <Map<String, dynamic>>[];
      var socketsOpened = 0;
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socketsOpened++;
        void event(String type, Map<String, dynamic> payload, [int? seq]) {
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'method': 'event',
              'params': {
                'type': type,
                if (seq != null) 'session_id': 'fixture-session',
                'seq': ?seq,
                'payload': payload,
              },
            }),
          );
        }

        event('gateway.ready', {
          'session_authority': !editedToStandalone,
          'replay_epoch': 'fixture-epoch',
        });
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final params = frame['params'] as Map<String, dynamic>;
          final method = frame['method'];
          if (method == 'runtime.describe') authorityReads++;
          final queueOwnerProbe =
              method == 'session.info' && params['profile'] != null;
          if (queueOwnerProbe) {
            queueOwnerReads++;
            expect(params['session_id'], 'fixture-session');
            if (queueOwnerSocketDrops && queueOwnerReads == 1) {
              expect(sends, isEmpty);
              await socket.close();
              break;
            }
          }
          final supportedCreate = scenario == 'accepted'
              ? const {
                  'source': 'gui',
                  'model': 'fixture-model',
                  'provider': 'fixture-provider',
                  'reasoning': 'high',
                  'service_tier': 'normal',
                }
              : const {'source': 'gui'};
          final invalidCreateFields = method == 'session.create' && !durable
              ? params.keys.toSet().difference(supportedCreate.keys.toSet())
              : <String>{};
          if (method == 'session.create' &&
              invalidCreateFields.isEmpty &&
              !durable) {
            expect(params, supportedCreate);
          }
          if (method == 'prompt.receipt') {
            receiptReads++;
            expect(params, {
              'session_id': 'fixture-session',
              if (lostSubmitAck) 'submission_id': 'outbox-id',
              if (!lostSubmitAck)
                'admission_id': wrongAdmission && receiptReads == 2
                    ? 'other-admission'
                    : 'current',
              'include_result': true,
              'profile': 'default',
            });
            if (receiptSocketDrops && receiptReads == 1) {
              await socket.close();
              break;
            }
          }
          if (method == 'prompt.submit') {
            sends.add(params);
            if (stopAfterWire) {
              promptOnWire.complete(socket);
              continue;
            }
            if (fifo) {
              event('message.complete', {
                'admission_id': 'successor-${sends.length}',
                'text': 'done',
              }, sends.length);
              if (sends.length == 2) drained.complete();
            } else {
              event('message.complete', {'admission_id': 'prior'}, 1);
              event('message.complete', {
                'admission_id': 'current',
                'text': 'done',
              }, 2);
            }
          }
          final result = switch (method) {
            'gateway.capabilities' => {'per_session_exclusive_submit': true},
            'runtime.describe' => {
              'profile_id': 'owner',
              'capabilities': [
                if (scenario != 'unadvertised') 'durable-admission-v1',
                if (lostSubmitAck && !olderReceiptOwner)
                  'submission-receipt-v1',
              ],
              'session_create': {
                'sources': ['gui'],
              },
            },
            'session.create' => {
              'session_id': 'fixture-session',
              'stored_session_id': 'fixture-session',
              if (durable) 'info': {'profile_id': 'owner'},
            },
            'session.resume' => {
              'session_id': 'fixture-session',
              'stored_session_id': 'fixture-session',
              'info': {'profile_id': 'owner'},
              'messages': [],
            },
            'session.info' => {'profile_id': 'owner'},
            'prompt.receipt' => {
              'status': fifo && !retiresBeforeDrain && receiptReads == 1
                  ? 'started'
                  : 'terminal',
              if (!fifo || retiresBeforeDrain || receiptReads != 1)
                'outcome': 'completed',
              'admission_id': lostSubmitAck
                  ? malformedReceipt ?? 'current'
                  : params['admission_id'],
              if (lostSubmitAck)
                'submission_id': wrongSubmission ? 'other-send' : 'outbox-id',
              'ref': {
                'session_id': 'fixture-session',
                'profile_id': matchingReceipt ? 'owner' : 'other-owner',
              },
            },
            'prompt.submit' => {
              'status': 'queued',
              'admission_id': fifo ? 'successor-${sends.length}' : 'current',
              'ref': {
                'session_id': 'fixture-session',
                'profile_id': scenario == 'wrong receipt' ? 'wrong' : 'owner',
              },
            },
            _ => <String, dynamic>{},
          };
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': frame['id'],
              if ((stopDuringSave || stopAfterWire) &&
                  method == 'session.interrupt')
                'error': {'code': 4007, 'message': 'not running'}
              else if (transientReceipt &&
                  method == 'prompt.receipt' &&
                  receiptReads == 1)
                'error': {'code': -32603, 'message': 'temporary fixture error'}
              else if (startingReceiptOwner &&
                  method == 'prompt.receipt' &&
                  receiptReads == 1)
                'error': {
                  'code': 4001,
                  'message': 'runtime_draining',
                  'data': {'reason': 'runtime_draining', 'field': 'profile'},
                }
              else if (transientAuthority &&
                  method == 'runtime.describe' &&
                  authorityReads == 1)
                'error': {'code': -32603, 'message': 'temporary fixture error'}
              else if (transientQueueOwner &&
                  queueOwnerProbe &&
                  queueOwnerReads == 1)
                'error': {
                  'code': -32603,
                  'message': 'temporary queue owner read error',
                }
              else if (invalidCreateFields.isNotEmpty ||
                  (method == 'prompt.submit' && scenario == 'shared 4001'))
                'error': {
                  'code': 4001,
                  'message': 'invalid_params',
                  if (invalidCreateFields.isNotEmpty)
                    'data': {'fields': invalidCreateFields.toList()},
                }
              else
                'result': result,
            }),
          );
        }
      });
      final client = TuiGatewayClient(
        _connectionFor(server.port),
        dashboard: _CapabilityDashboardClient(),
      );
      addTearDown(client.close);
      final terminals = <TuiGatewayEvent>[];
      if (cold) {
        final connection = _connectionFor(server.port);
        final chat = ActiveChat(
          compressionRestoreStore: testCompressionRestoreStore(),
          connection: connection,
          sessionId: oldShared || provisional
              ? 'mob-fixture'
              : 'fixture-session',
          initialStoredSessionId: provisional ? null : 'fixture-session',
          sessionTitle: 'Fixture',
          notifications: null,
          onTerminal: () {},
          desktopGateway: client,
          storedMessageLoader: (_, _) async => const [],
        );
        addTearDown(chat.dispose);
        final persisted = PreparedTurn.fromJson({
          ...PreparedTurn(
            connectionId: connection.id,
            sessionId: 'mob-fixture',
            clientTurnId: 'outbox-id',
            createdAtMs: 1,
            updatedAtMs: 1,
            text: 'previous',
            attachments: const [],
            model: '',
            profile: '',
            state: lostSubmitAck
                ? PreparedTurnState.submitting
                : PreparedTurnState.accepted,
          ).toJson(),
          'transport': oldShared ? 'desktop' : 'sharedDesktop',
          if (provisional)
            'retry_boundary': {
              'kind': 'knownMissing',
              'created_session_id': conflictingBinding
                  ? 'other-session'
                  : 'fixture-session',
            },
          if (!oldShared)
            'shared_prompt': {
              'dashboard_base': 'http://127.0.0.1:${server.port}',
              'session_id': 'fixture-session',
              'profile_id': 'owner',
              'profile_selector': 'default',
              'submission_id': 'outbox-id',
              if (!lostSubmitAck) 'admission_id': 'current',
            },
        });
        if (provisional) {
          FlutterSecureStorage.setMockInitialValues({});
          final store = TurnOutboxStore();
          await store.save(persisted);
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final (index, id) in ['p-first', 'p-second'].indexed) {
            await store.save(
              PreparedTurn(
                connectionId: connection.id,
                sessionId: 'fixture-session',
                clientTurnId: id,
                createdAtMs: now,
                updatedAtMs: now,
                text: id,
                model: '',
                profile: 'default',
                attachments: const [],
                queued: true,
                queueOrder: index,
                queueDashboardBase: 'http://127.0.0.1:${server.port}',
              ),
            );
          }
          // A fresh reader recovers the provisional marker and the separately
          // keyed canonical FIFO before permitting authoritative receipt reads.
          final reader = TurnOutboxStore();
          final restored = await chat.loadPreparedTurnsForRecovery(
            reader,
            profile: 'default',
            provisional: true,
          );
          if (conflictingBinding) {
            expect(chat.serverSessionId, 'mob-fixture');
            final unresolved = await chat.reconcileAmbiguousTurn(
              restored.single,
              reader,
            );
            expect(unresolved.state, PreparedTurnState.accepted);
            expect(chat.deliveryBlocksDispatch, isTrue);
            expect(receiptReads, 0);
            expect(sends, isEmpty);
            return;
          }
          expect(chat.serverSessionId, 'fixture-session');
          final predecessor = restored.singleWhere((turn) => !turn.queued);
          expect(chat.registerSharedRecovery(predecessor, reader), isNotNull);
          if (staleReader) {
            final canonicalClient = TuiGatewayClient(
              connection,
              dashboard: _CapabilityDashboardClient(),
            );
            final canonical = ActiveChat(
              compressionRestoreStore: testCompressionRestoreStore(),
              connection: connection,
              sessionId: 'fixture-session',
              sessionTitle: 'Fixture',
              notifications: null,
              onTerminal: () {},
              desktopGateway: canonicalClient,
              storedMessageLoader: (_, _) async => const [],
            );
            addTearDown(canonical.dispose);
            final secondReader = TurnOutboxStore();
            final secondSnapshot = await canonical.loadPreparedTurnsForRecovery(
              secondReader,
              profile: 'default',
              provisional: false,
            );
            final exact = secondSnapshot.singleWhere((turn) => !turn.queued);
            final stale = wrongAdmission
                ? exact.copyWith(
                    sharedPrompt: exact.sharedPrompt!.admitted(
                      'other-admission',
                    ),
                  )
                : exact;
            expect(
              canonical.registerSharedRecovery(stale, secondReader),
              isNotNull,
            );
            await canonical.restoreQueuedTurns(
              secondSnapshot.where((turn) => turn.queued),
              secondReader,
            );
            if (scenario.contains('distinct FIFO positions')) {
              ActiveTurnDelivery append(String id, TurnOutboxStore store) {
                final now = DateTime.now().millisecondsSinceEpoch;
                return ActiveTurnDelivery(
                  prepared: PreparedTurn(
                    connectionId: connection.id,
                    sessionId: 'fixture-session',
                    clientTurnId: id,
                    createdAtMs: now,
                    updatedAtMs: now,
                    text: id,
                    model: '',
                    profile: 'default',
                    attachments: const [],
                    queued: true,
                  ),
                  store: store,
                );
              }

              await chat.restoreQueuedTurns(
                restored.where((turn) => turn.queued),
                reader,
              );
              final producerA = append('append-a', reader);
              final producerB = append('append-b', secondReader);
              expect(
                await Future.wait([
                  chat.enqueuePreparedTurn(producerA),
                  canonical.enqueuePreparedTurn(producerB),
                ]),
                [true, true],
              );
              final after = await secondReader.loadAllForChat(
                connection.id,
                'fixture-session',
                profile: 'default',
              );
              final appended = after.where(
                (turn) => turn.clientTurnId.startsWith('append-'),
              );
              expect(sends, isEmpty);
              expect(appended.map((turn) => turn.queueOrder), [2, 3]);
              expect(
                appended.map((turn) => turn.state),
                everyElement(PreparedTurnState.prepared),
              );
              return;
            }
            expect(
              (await chat.reconcileAmbiguousTurn(predecessor, reader)).state,
              PreparedTurnState.terminal,
            );
            expect(
              (await secondReader.loadAllForChat(
                connection.id,
                'fixture-session',
                profile: 'default',
              )).every((turn) => turn.queued),
              isTrue,
            );
            final second = await canonical.reconcileAmbiguousTurn(
              stale,
              secondReader,
            );
            expect(receiptReads, 2);
            expect(
              second.state,
              wrongAdmission
                  ? PreparedTurnState.accepted
                  : PreparedTurnState.terminal,
            );
            expect(canonical.deliveryBlocksDispatch, wrongAdmission);
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(
              sends,
              isEmpty,
              reason: 'the losing settlement must not wake its duplicate FIFO',
            );
            await chat.restoreQueuedTurns(
              restored.where((turn) => turn.queued),
              reader,
            );
            await drained.future.timeout(const Duration(seconds: 3));
            expect(sends.map((wire) => wire['submission_id']), [
              'p-first',
              'p-second',
            ]);
            if (!wrongAdmission) {
              Future<List<PreparedTurn>> durableRows() =>
                  secondReader.loadAllForChat(
                    connection.id,
                    'fixture-session',
                    profile: 'default',
                  );
              final deadline = DateTime.now().add(const Duration(seconds: 3));
              while ((await durableRows()).isNotEmpty &&
                  DateTime.now().isBefore(deadline)) {
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
              expect(
                await durableRows(),
                isEmpty,
                reason:
                    'winner must retire both followers before the second wakeup',
              );
              final now = DateTime.now().millisecondsSinceEpoch;
              final collidingImports = scenario.contains('colliding imported');
              if (scenario.contains('imported unbound')) {
                final legacy = PreparedTurn(
                  connectionId: connection.id,
                  sessionId: 'fixture-session',
                  clientTurnId: 'legacy-removed',
                  createdAtMs: now,
                  updatedAtMs: now,
                  text: 'Removed legacy payload',
                  model: '',
                  profile: 'default',
                  attachments: const [],
                  queued: true,
                  queueOrder: 0,
                );
                const secure = FlutterSecureStorage();
                const key = TurnOutboxStore.storageKeyForTesting;
                final raw = jsonDecode((await secure.read(key: key))!) as Map;
                raw[legacy.storageId] = {
                  ...legacy.toJson(),
                  'legacy_queue_unbound': true,
                };
                if (collidingImports) {
                  raw[jsonEncode([
                    connection.id,
                    'default',
                    'fixture-session',
                    'legacy-second',
                  ])] = {
                    ...legacy.toJson(),
                    'client_turn_id': 'legacy-second',
                    'text': 'Second held payload',
                    'full_text': 'Second held payload',
                    'legacy_queue_unbound': true,
                  };
                }
                await secure.write(key: key, value: jsonEncode(raw));
                final imported = await durableRows();
                expect(imported, hasLength(collidingImports ? 2 : 1));
                await canonical.restoreQueuedTurns(
                  imported,
                  secondReader,
                  scheduleDrain: false,
                );
                expect(
                  canonical.queuedMessages,
                  contains('Removed legacy payload'),
                );
                for (final turn in imported) {
                  final entry = canonical.queuedEntries.singleWhere(
                    (row) => row.id == 'prepared:${turn.clientTurnId}',
                  );
                  expect(entry.legacyUnbound, isTrue);
                  expect(entry.isSteerable, isFalse);
                  expect(await canonical.sendQueuedNow(entry.id), isFalse);
                }
                if (!collidingImports) {
                  await reader.delete(imported.single);
                  expect(await durableRows(), isEmpty);
                  canonical.resumeQueueDrainAfterComposerTurnResolved();
                  await Future<void>.delayed(const Duration(milliseconds: 500));
                  expect(sends.map((wire) => wire['submission_id']), [
                    'p-first',
                    'p-second',
                  ]);
                  expect(
                    await durableRows(),
                    isEmpty,
                    reason: 'stale wake must not re-create the row',
                  );
                }
              }
              expect(
                await canonical.enqueuePreparedTurn(
                  ActiveTurnDelivery(
                    prepared: PreparedTurn(
                      connectionId: connection.id,
                      sessionId: 'fixture-session',
                      clientTurnId: 'p-new',
                      createdAtMs: now,
                      updatedAtMs: now,
                      text: 'new payload',
                      model: '',
                      profile: 'default',
                      attachments: const [],
                      queued: true,
                    ),
                    store: secondReader,
                  ),
                ),
                isTrue,
              );
              if (collidingImports) {
                canonical.resumeQueueDrainAfterComposerTurnResolved();
                await Future<void>.delayed(const Duration(milliseconds: 200));
                expect(sends.map((wire) => wire['submission_id']), [
                  'p-first',
                  'p-second',
                ]);
                expect(
                  await canonical.cancelQueuedByIdentity(
                    'prepared:legacy-removed',
                  ),
                  isTrue,
                );
                expect(
                  await canonical.cancelQueuedByIdentity(
                    'prepared:legacy-second',
                  ),
                  isTrue,
                );
              }
              final wakeDeadline = DateTime.now().add(
                const Duration(seconds: 3),
              );
              while (sends.length < 3 &&
                  DateTime.now().isBefore(wakeDeadline)) {
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
              expect(sends.map((wire) => wire['submission_id']), [
                'p-first',
                'p-second',
                'p-new',
              ]);
              expect(sends.last['text'], 'new payload');
              while ((await durableRows()).isNotEmpty &&
                  DateTime.now().isBefore(wakeDeadline)) {
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
              expect(await durableRows(), isEmpty);
              expect(sends.map((wire) => wire['text']), [
                'p-first',
                'p-second',
                'new payload',
              ]);
            }
            return;
          }
          if (retiresBeforeDrain) {
            final settled = await chat.reconcileAmbiguousTurn(
              predecessor,
              reader,
            );
            expect(settled.state, PreparedTurnState.terminal);
            expect(sends, isEmpty);
            expect(receiptReads, 1);
            // A previous pairing may share the local profile and canonical ID.
            await store.save(
              PreparedTurn(
                connectionId: connection.id,
                sessionId: 'fixture-session',
                clientTurnId: 'foreign',
                createdAtMs: now,
                updatedAtMs: now,
                text: 'foreign',
                model: '',
                profile: 'default',
                attachments: const [],
                queued: true,
                queueOrder: 8,
                queueDashboardBase: 'https://different-dashboard.example',
              ),
            );
            // Simulate death after retirement, before any queue is restored or sent.
            chat.dispose();
            await client.close();
            final replacement = TuiGatewayClient(
              connection,
              dashboard: _CapabilityDashboardClient(),
            );
            final reopened = ActiveChat(
              compressionRestoreStore: testCompressionRestoreStore(),
              connection: connection,
              sessionId: 'mob-fixture',
              sessionTitle: 'Fixture',
              notifications: null,
              onTerminal: () {},
              desktopGateway: replacement,
              storedMessageLoader: (_, _) async => const [],
            );
            addTearDown(reopened.dispose);
            final coldReader = TurnOutboxStore();
            final afterDeath = await reopened.loadPreparedTurnsForRecovery(
              coldReader,
              profile: 'default',
              provisional: true,
            );
            expect(afterDeath.map((turn) => turn.clientTurnId), [
              'p-first',
              'p-second',
            ]);
            expect(reopened.serverSessionId, 'fixture-session');
            expect(sends, isEmpty);
            await reopened.restoreQueuedTurns(afterDeath, coldReader);
            await drained.future.timeout(const Duration(seconds: 3));
            expect(sends.map((wire) => wire['submission_id']), [
              'p-first',
              'p-second',
            ]);
            return;
          }
          await chat.restoreQueuedTurns(
            restored.where((turn) => turn.queued),
            reader,
          );
          final first = await chat.reconcileAmbiguousTurn(predecessor, reader);
          expect(first.state, predecessor.state);
          expect(receiptReads, 1);
          expect(sends, isEmpty);
          expect(chat.queuedMessages, ['p-first', 'p-second']);
          await drained.future.timeout(const Duration(seconds: 3));
          expect(sends.map((wire) => wire['submission_id']), [
            'p-first',
            'p-second',
          ]);
          return;
        }
        final store = _RecordingOutbox();
        final recovery = chat.reconcileAmbiguousTurn(persisted, store);
        expect(chat.awaitingDurableTurnRecovery, isTrue);
        expect(
          await chat.send(fullText: 'next', model: '', history: const []),
          isFalse,
        );
        expect((await recovery).state, persisted.state);
        if (wrongSubmission || olderReceiptOwner || malformedReceipt != null) {
          expect(receiptReads, olderReceiptOwner ? 0 : 1);
          expect(chat.deliveryBlocksDispatch, isTrue);
          expect(store.deletes, isEmpty);
          expect(sends, isEmpty);
          return;
        }
        if (oldShared) {
          expect(
            await chat.composerTurnDeliveredPerTranscript(persisted),
            isFalse,
          );
          await chat.reconcileAfterResume();
          expect(receiptReads, 0);
          expect(store.deletes, isEmpty);
          expect(chat.awaitingDurableTurnRecovery, isTrue);
          expect(sends, isEmpty);
          return;
        }
        expect(receiptReads, transientAuthority ? 0 : 1);
        if (provisional) expect(chat.serverSessionId, 'fixture-session');
        expect(store.deletes, isEmpty);
        expect(chat.awaitingDurableTurnRecovery, isTrue);
        if (fifo) {
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final id in ['first-follow-up', 'second-follow-up']) {
            expect(
              await chat.enqueuePreparedTurn(
                ActiveTurnDelivery(
                  prepared: PreparedTurn(
                    connectionId: connection.id,
                    sessionId: 'fixture-session',
                    clientTurnId: id,
                    createdAtMs: now,
                    updatedAtMs: now,
                    text: id,
                    attachments: const [],
                    model: '',
                    profile: 'default',
                    queued: true,
                  ),
                  store: store,
                ),
              ),
              isTrue,
            );
          }
          expect(sends, isEmpty);
          expect(chat.queuedMessages, ['first-follow-up', 'second-follow-up']);
          expect(
            store.writes
                .where((turn) => turn.queued)
                .map((turn) => turn.toJson()['queue_dashboard_base']),
            everyElement('http://127.0.0.1:${server.port}'),
          );
          await drained.future.timeout(
            Duration(
              seconds: receiptSocketDrops || queueOwnerSocketDrops ? 8 : 3,
            ),
          );
          if (transientReceipt || startingReceiptOwner || receiptSocketDrops) {
            expect(receiptReads, 2);
          }
          if (transientAuthority) {
            expect(authorityReads, 2);
            expect(queueOwnerReads, 2);
          }
          if (receiptSocketDrops) expect(socketsOpened, 2);
          if (transientQueueOwner || queueOwnerSocketDrops) {
            expect(queueOwnerReads, 3);
          }
          if (queueOwnerSocketDrops) expect(socketsOpened, 2);
          expect(sends.map((wire) => wire['submission_id']), [
            'first-follow-up',
            'second-follow-up',
          ]);
          expect(store.deletes.first.clientTurnId, 'outbox-id');
          return;
        }
        const statusText =
            'Delivery unconfirmed. Follow-ups stay on this device.';
        chat.internalMessagesForTesting = [
          {'role': 'assistant', 'content': 'Recovered original reply'},
          {
            'role': 'assistant_error',
            'content': statusText,
            '_clientTurnId': 'outbox-id',
          },
          {
            'role': 'assistant_error',
            'content': statusText,
            '_clientTurnId': 'another-turn',
          },
          {
            'role': 'assistant_error',
            'content': 'Ordinary send error',
            '_clientTurnId': 'outbox-id',
          },
        ];
        final visible = chat.messages
            .where(ActiveChat.isSharedDeliveryWarning)
            .toList();
        expect(visible, hasLength(2));
        final check = chat.sharedWarningStatusAction(visible.first);
        expect(check, isNotNull);
        expect(chat.sharedWarningStatusAction(visible.last), isNull);
        store.enteredTerminal = Completer<void>();
        store.releaseTerminal = Completer<void>();
        addTearDown(() {
          if (!store.releaseTerminal!.isCompleted) {
            store.releaseTerminal!.complete();
          }
        });
        final published = <ActiveChatEvent>[];
        final subscription = chat.changes.listen(published.add);
        addTearDown(subscription.cancel);
        matchingReceipt = true;
        final checked = check!();
        await store.enteredTerminal!.future.timeout(const Duration(seconds: 2));
        final repeated = check();
        expect(chat.deliveryBlocksDispatch, isTrue);
        expect(
          chat.messages.where(ActiveChat.isSharedDeliveryWarning),
          hasLength(2),
        );
        expect(sends, isEmpty);
        store.releaseTerminal!.complete();
        await Future.wait([checked, repeated]);
        await check(); // A callback captured before settlement is a no-op.
        await Future<void>.delayed(Duration.zero);
        expect(
          published,
          isNot(contains(ActiveChatEvent.messagesHydrated)),
          reason: 'a receipt cannot replace a cached transcript preview',
        );
        expect(published, contains(ActiveChatEvent.queueChanged));
        expect(chat.internalMessagesForTesting.map((row) => row['content']), [
          'Recovered original reply',
          statusText,
          'Ordinary send error',
        ]);
        expect(
          chat.internalMessagesForTesting[1]['_clientTurnId'],
          'another-turn',
        );
        expect(receiptReads, 2);
        expect(store.deletes.single.state, PreparedTurnState.terminal);
        expect(chat.awaitingDurableTurnRecovery, isFalse);
        expect(sends, isEmpty);
        return;
      }
      if (durable) {
        final connection = _connectionFor(server.port);
        final store = _RecordingOutbox()
          ..failAcceptance = failAcceptance
          ..failPreflight = failPreflight;
        if (heldAck) {
          store.enteredAcceptance = Completer<void>();
          store.releaseAcceptance = Completer<void>();
        }
        if (stopDuringSave) {
          store.enteredPreflight = Completer<void>();
          store.releasePreflight = Completer<void>();
        }
        final chat = ActiveChat(
          compressionRestoreStore: testCompressionRestoreStore(),
          connection: connection,
          sessionId: 'mob-fixture',
          sessionTitle: 'Fixture',
          notifications: null,
          onTerminal: () {},
          desktopGateway: client,
          storedMessageLoader: (_, _) async => const [],
        );
        addTearDown(chat.dispose);
        final delivery = ActiveTurnDelivery(
          prepared: PreparedTurn(
            connectionId: connection.id,
            sessionId: 'mob-fixture',
            clientTurnId: 'outbox-id',
            createdAtMs: 1,
            updatedAtMs: 1,
            text: 'hello',
            attachments: const [],
            model: '',
            profile: '',
          ),
          store: store,
        );
        final submitting = chat.send(
          fullText: 'hello',
          model: '',
          history: const [],
          delivery: delivery,
        );
        if (stopDuringSave) {
          await store.enteredPreflight!.future.timeout(
            const Duration(seconds: 3),
          );
          await chat.cancel().timeout(const Duration(seconds: 3));
          store.releasePreflight!.complete();
          expect(await submitting, isFalse);
          expect(sends, isEmpty);
          expect(
            store.writes.last.state,
            PreparedTurnState.failedBeforeAcceptance,
          );
          expect(chat.deliveryBlocksDispatch, isFalse);
          return;
        }
        if (stopAfterWire) {
          final socket = await promptOnWire.future.timeout(
            const Duration(seconds: 3),
          );
          final fencedAtWire = chat.deliveryBlocksDispatch;
          await chat.cancel().timeout(const Duration(seconds: 3));
          await socket.close();
          expect(await submitting, isFalse);
          expect(fencedAtWire, isTrue);
          expect(chat.deliveryBlocksDispatch, isTrue);
          expect(
            await chat.send(fullText: 'later', model: '', history: const []),
            isFalse,
          );
          expect(sends, hasLength(1));
          expect(store.writes.last.isUnsettledSharedDelivery, isTrue);
          return;
        }
        if (heldAck) {
          await store.enteredAcceptance!.future.timeout(
            const Duration(seconds: 3),
          );
          final remountSeesDurableAck =
              chat.activeTurnDelivery!.hasDurableSharedAcceptance;
          store.releaseAcceptance!.complete();
          expect(await submitting, isTrue);
          expect(remountSeesDurableAck, isFalse);
          expect(chat.activeTurnDelivery!.hasDurableSharedAcceptance, isFalse);
          expect(store.writes.last.state, PreparedTurnState.submitting);
          return;
        }
        final accepted = await submitting;
        if (failPreflight) {
          expect(accepted, isFalse);
          expect(sends, isEmpty);
          expect(chat.awaitingDurableTurnRecovery, isFalse);
          expect(
            store.writes.last.state,
            PreparedTurnState.failedBeforeAcceptance,
          );
          return;
        }
        expect(accepted, isTrue);
        expect(sends, hasLength(1));
        if (failAcceptance) {
          await Future<void>.delayed(Duration.zero);
          expect(store.deletes, isEmpty);
          expect(store.writes.last.state, PreparedTurnState.submitting);
          expect(chat.awaitingDurableTurnRecovery, isTrue);
          expect(
            await chat.send(fullText: 'next', model: '', history: const []),
            isFalse,
          );
          expect(sends, hasLength(1));
          store.failAcceptance = false;
          matchingReceipt = true;
          // The app is still open: do not require resume or a status tap to
          // recover a transient receipt write failure after the reply arrives.
          for (
            var attempt = 0;
            attempt < 200 && chat.deliveryBlocksDispatch;
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(chat.deliveryBlocksDispatch, isFalse);
          expect(receiptReads, 1);
          expect(sends, hasLength(1));
          expect(
            store.writes.where(
              (turn) => turn.state == PreparedTurnState.accepted,
            ),
            hasLength(1),
          );
          expect(store.deletes.single.state, PreparedTurnState.terminal);
          expect(chat.awaitingDurableTurnRecovery, isFalse);
          return;
        }
        final acceptedRecord = store.writes
            .where((turn) => turn.state == PreparedTurnState.accepted)
            .single;
        expect(
          PreparedTurn.fromJson(
            acceptedRecord.toJson(),
          ).toJson()['shared_prompt'],
          {
            'dashboard_base': 'http://127.0.0.1:${server.port}',
            'session_id': 'fixture-session',
            'profile_id': 'owner',
            'profile_selector': 'default',
            'submission_id': 'outbox-id',
            'admission_id': 'current',
          },
        );
        final preflight = store.writes
            .where((turn) => turn.state == PreparedTurnState.submitting)
            .last;
        expect(
          (preflight.toJson()['shared_prompt'] as Map)['submission_id'],
          'outbox-id',
        );
        expect(
          (preflight.toJson()['shared_prompt'] as Map).containsKey(
            'admission_id',
          ),
          isFalse,
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          store.deletes.single.toJson()['shared_prompt'],
          acceptedRecord.toJson()['shared_prompt'],
        );
        return;
      }
      final firstTerminal = Completer<void>();
      final events = client.events
          .where((e) => e.type == 'message.complete')
          .listen((event) {
            terminals.add(event);
            if (!firstTerminal.isCompleted) firstTerminal.complete();
          });
      addTearDown(events.cancel);
      if (scenario == 'unadvertised') {
        await expectLater(
          client.createForFirstSubmit(),
          throwsA(isA<TuiGatewayRpcError>()),
        );
        expect(sends, isEmpty);
        return;
      }
      final session = scenario == 'accepted'
          ? await client.createForFirstSubmitConfigured(
              config: DesktopSessionCreateConfig(
                model: DesktopModelSelection(
                  modelId: 'fixture-model',
                  providerSlug: 'fixture-provider',
                ),
                reasoningEffort: DesktopReasoningEffort.high,
                fastMode: DesktopFastMode.normal,
              ),
            )
          : await client.createForFirstSubmit();
      await expectLater(
        client.submitPromptIdempotent(
          session.runtimeSessionId,
          'hello',
          'legacy',
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      expect(sends, isEmpty);
      final submission = TuiGatewayClient.withSharedSubmissionIdentity(
        'outbox-id',
        () => client.submitPrompt(session.runtimeSessionId, 'hello'),
      );
      if (scenario == 'accepted') {
        await submission;
        await firstTerminal.future.timeout(const Duration(seconds: 2));
        expect(terminals.map((e) => e.payload['admission_id']), ['current']);
        expect(
          client.matchesSharedSubmissionTerminal(terminals.single, 'outbox-id'),
          isTrue,
        );
      } else {
        await expectLater(
          submission,
          throwsA(
            isA<TuiGatewayRpcError>().having(
              (e) => e.code,
              'legacy retry code',
              isNull,
            ),
          ),
        );
        expect(terminals, isEmpty);
        await expectLater(
          client.submitPrompt(session.runtimeSessionId, 'follow-up'),
          throwsA(isA<TuiGatewayRpcError>()),
        );
      }
      expect(sends, [
        {
          'session_id': 'fixture-session',
          'text': 'hello',
          'submission_id': 'outbox-id',
        },
      ]);
    });
  }

  test(
    'REGRESSION_COMP_PREFLIGHT revalidates after asynchronous admission',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final entered = Completer<void>(), release = Completer<void>();
      final methods = <String>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
          }),
        );
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          if (!isClientCapabilitiesFrame(frame)) {
            methods.add(frame['method'] as String);
          }
          if (frame['method'] == 'gateway.capabilities') {
            entered.complete();
            await release.future;
          }
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': frame['id'],
              'result': frame['method'] == 'gateway.capabilities'
                  ? {'per_session_exclusive_submit': true}
                  : {'status': 'lock_held'},
            }),
          );
        }
      });
      final client = TuiGatewayClient(
        _connectionFor(server.port),
        dashboard: _CapabilityDashboardClient(),
      );
      addTearDown(client.close);
      var current = true;
      final running = CompressionDispatcher(client).dispatch(
        'runtime-1',
        focusTopic: '',
        connectionEpoch: 1,
        sessionEpoch: 1,
        stillValid: () => current,
        matchesRoot: (_) => true,
      );
      await entered.future;
      current = false;
      release.complete();
      final result = await running;
      expect(methods, ['gateway.capabilities']);
      expect(result.evidence.outcome, DesktopCompressionOutcome.notDispatched);
    },
  );
  test('literal false capability blocks prompt before the wire', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) methods.add(method);
        final result = switch (method) {
          'gateway.capabilities' => {'per_session_exclusive_submit': false},
          'prompt.submit' => {'status': 'ok'},
          _ => <String, dynamic>{'status': 'ok'},
        };
        socket.add(
          jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    await expectLater(
      client.submitPrompt('runtime-1', 'hola'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    await expectLater(
      client.compressSession('runtime-1'),
      throwsA(
        isA<TuiGatewayRpcError>()
            .having((e) => e.method, 'method', 'session.compress')
            .having(
              (e) => e.origin,
              'origin',
              CompressionFailureOrigin.localPreflight,
            )
            .having(
              (e) => e.compressionReason,
              'compressionReason',
              CompressionFailureReason.exclusiveSubmitCapabilityDenied,
            ),
      ),
    );
    expect(methods, ['gateway.capabilities']);
  });

  test('capability RPC failures become a safe local denial', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        if (!isClientCapabilitiesFrame(frame)) {
          methods.add(frame['method'] as String);
        }
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': frame['id'],
            'error': {
              'code': -32601,
              'message': 'private session=secret-session pid=2658179',
              'data': {'reasoning': 'never expose this'},
            },
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    TuiGatewayRpcError? denial;
    try {
      await client.submitPrompt('runtime-1', 'hola');
    } on TuiGatewayRpcError catch (error) {
      denial = error;
    }
    expect(denial, isNotNull);
    expect(denial!.method, 'prompt.submit');
    expect(denial.code, isNull);
    expect(denial.data, {'reason': 'EXCLUSIVE_SUBMIT_CAPABILITY_DENIED'});
    expect(
      denial.compressionReason,
      CompressionFailureReason.exclusiveSubmitCapabilityDenied,
    );
    expect(denial.message, 'Hermes Agent cannot safely accept this message');
    expect(denial.toString(), isNot(contains('secret-session')));
    expect(denial.toString(), isNot(contains('2658179')));
    expect(methods, ['gateway.capabilities']);
  });

  test(
    'recovery preserves an unknown capability RPC as a remote terminal error',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final methods = <String>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
          }),
        );
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          if (!isClientCapabilitiesFrame(frame)) {
            methods.add(frame['method'] as String);
          }
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': frame['id'],
              'error': {
                'code': 712345,
                'message': 'private remote capability failure',
              },
            }),
          );
        }
      });

      final client = TuiGatewayClient(
        _connectionFor(server.port),
        dashboard: _CapabilityDashboardClient(),
      );
      addTearDown(client.close);

      await expectLater(
        client.resumeExistingForRecovery('stored-chat'),
        throwsA(
          isA<TuiGatewayRpcError>()
              .having((error) => error.method, 'method', 'gateway.capabilities')
              .having((error) => error.code, 'code', 712345)
              .having(
                (error) => error.origin,
                'origin',
                CompressionFailureOrigin.remoteRpc,
              ),
        ),
      );
      expect(methods, ['gateway.capabilities']);
    },
  );

  test('malformed capability envelope cannot authorize a prompt', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) methods.add(method);
        socket.add(
          jsonEncode({
            'jsonrpc': method == 'gateway.capabilities' ? '1.0' : '2.0',
            'id': frame['id'],
            'result': method == 'gateway.capabilities'
                ? {'per_session_exclusive_submit': true}
                : {'status': 'ok'},
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    await expectLater(
      client.submitPrompt('runtime-1', 'hola'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(methods, ['gateway.capabilities']);
  });

  test(
    'steer and redirect require a literal exclusive capability before wire',
    () async {
      for (final capability in <Map<String, dynamic>>[
        {'per_session_exclusive_submit': false},
        const <String, dynamic>{},
        {'per_session_exclusive_submit': 'true'},
      ]) {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final methods = <String>[];
        server.listen((request) async {
          final socket = await WebSocketTransformer.upgrade(request);
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'method': 'event',
              'params': {
                'type': 'gateway.ready',
                'payload': <String, dynamic>{},
              },
            }),
          );
          await for (final raw in socket) {
            final frame = jsonDecode(raw as String) as Map<String, dynamic>;
            final method = frame['method'] as String;
            if (!isClientCapabilitiesFrame(frame)) methods.add(method);
            final result = switch (method) {
              'gateway.capabilities' => capability,
              'session.steer' => {'status': 'queued'},
              'session.redirect' => {'status': 'redirected'},
              _ => <String, dynamic>{'status': 'ok'},
            };
            socket.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': frame['id'],
                'result': result,
              }),
            );
          }
        });

        final client = TuiGatewayClient(
          _connectionFor(server.port),
          dashboard: _CapabilityDashboardClient(),
        );
        try {
          await expectLater(
            client.steer('runtime-1', 'corrige'),
            throwsA(isA<TuiGatewayRpcError>()),
          );
          await expectLater(
            client.redirect('runtime-1', 'corrige'),
            throwsA(isA<TuiGatewayRpcError>()),
          );
          expect(methods, ['gateway.capabilities']);
        } finally {
          await client.close();
          await server.close(force: true);
        }
      }
    },
  );

  test(
    'runtime creation and prompt-adjacent mutations share the fence',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final methods = <String>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
          }),
        );
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final method = frame['method'] as String;
          if (!isClientCapabilitiesFrame(frame)) methods.add(method);
          final result = method == 'gateway.capabilities'
              ? <String, dynamic>{'per_session_exclusive_submit': false}
              : <String, dynamic>{
                  'session_id': 'runtime-1',
                  'session_key': 'stored-chat',
                  'messages': <Object>[],
                };
          socket.add(
            jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}),
          );
        }
      });

      final client = TuiGatewayClient(
        _connectionFor(server.port),
        dashboard: _CapabilityDashboardClient(),
      );
      addTearDown(client.close);

      await expectLater(
        client.resumeExisting('stored-chat'),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(
        client.createForFirstSubmit(),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(
        client.resumeExistingForRecovery('stored-chat'),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      final activation = await client.activateSession(
        'runtime-1',
        storedSessionId: 'stored-chat',
      );
      expect(activation.runtimeSessionId, 'runtime-1');
      await expectLater(
        client.compressSession('runtime-1'),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(
        client.attachImageBytes(
          'runtime-1',
          filename: 'image.png',
          contentBase64: 'aW1hZ2U=',
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(
        client.attachFileBytes(
          'runtime-1',
          filename: 'note.txt',
          mimeType: 'text/plain',
          contentBase64: 'dGV4dA==',
        ),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      await expectLater(
        client.detachImage('runtime-1', '/tmp/image.png'),
        throwsA(isA<TuiGatewayRpcError>()),
      );
      expect(methods, ['gateway.capabilities', 'session.activate']);
    },
  );

  test('idempotent prompt is fenced before the wire', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) methods.add(method);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': frame['id'],
            'result': method == 'gateway.capabilities'
                ? {'per_session_exclusive_submit': false}
                : {
                    'accepted': true,
                    'client_turn_id': 'request-1',
                    'status': 'accepted',
                  },
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    await expectLater(
      client.submitPromptIdempotent('runtime-1', 'hola', 'request-1'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(methods, ['gateway.capabilities']);
  });

  test('all prompt-submit variants use the same fence', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) methods.add(method);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': frame['id'],
            'result': method == 'gateway.capabilities'
                ? {'per_session_exclusive_submit': false}
                : {'status': 'ok', 'row_id': 1},
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    await expectLater(
      client.submitInterruptedPrompt('runtime-1', 'continúa'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    await expectLater(
      client.submitRewindPrompt('runtime-1', 'corrige', 1),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    await expectLater(
      client.submitDurableRewindPrompt(
        'runtime-1',
        'corrige durable',
        1,
        truncateBeforeRowId: 7,
      ),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(methods, ['gateway.capabilities']);
  });

  test('reconnect invalidates the capability decision', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methodsByConnection = <List<String>>[];
    final sockets = <WebSocket>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      final connectionIndex = methodsByConnection.length;
      methodsByConnection.add(<String>[]);
      sockets.add(socket);
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) {
          methodsByConnection[connectionIndex].add(method);
        }
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': frame['id'],
            'result': method == 'gateway.capabilities'
                ? {'per_session_exclusive_submit': connectionIndex == 0}
                : {'status': 'ok'},
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    await client.submitPrompt('runtime-1', 'primero');
    await sockets.single.close();
    final disconnectDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (client.isConnected && DateTime.now().isBefore(disconnectDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(client.isConnected, isFalse);
    // Lazy RPC dials honour the owner's reconnect backoff (fail fast); the
    // owner reconnects explicitly, then the capability is re-proved.
    await client.connect();

    await expectLater(
      client.steer('runtime-1', 'segundo'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    await expectLater(
      client.redirect('runtime-1', 'tercero'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(methodsByConnection, [
      ['gateway.capabilities', 'prompt.submit'],
      ['gateway.capabilities'],
    ]);
  });

  test('slash and command dispatch are fenced before the wire', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) methods.add(method);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': frame['id'],
            'result': method == 'gateway.capabilities'
                ? {'per_session_exclusive_submit': false}
                : {'type': 'exec', 'status': 'accepted', 'output': 'unsafe'},
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    await expectLater(
      client.slashExec('runtime-1', 'help'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    await expectLater(
      client.commandDispatch('runtime-1', name: 'help'),
      throwsA(isA<TuiGatewayRpcError>()),
    );
    expect(methods, ['gateway.capabilities']);
  });

  test('concurrent prompts share one capability probe', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final methods = <String>[];
    final firstCapabilitySeen = Completer<void>();
    final releaseCapability = Completer<void>();
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, dynamic>{}},
        }),
      );
      await for (final raw in socket) {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final method = frame['method'] as String;
        if (!isClientCapabilitiesFrame(frame)) methods.add(method);
        if (method == 'gateway.capabilities') {
          if (!firstCapabilitySeen.isCompleted) firstCapabilitySeen.complete();
          unawaited(() async {
            await releaseCapability.future;
            socket.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': frame['id'],
                'result': {'per_session_exclusive_submit': true},
              }),
            );
          }());
          continue;
        }
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': frame['id'],
            'result': {'status': 'ok'},
          }),
        );
      }
    });

    final client = TuiGatewayClient(
      _connectionFor(server.port),
      dashboard: _CapabilityDashboardClient(),
    );
    addTearDown(client.close);

    final first = client.submitPrompt('runtime-1', 'uno');
    await firstCapabilitySeen.future.timeout(const Duration(seconds: 2));
    final second = client.submitPrompt('runtime-1', 'dos');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    releaseCapability.complete();
    await Future.wait([first, second]);

    expect(
      methods.where((method) => method == 'gateway.capabilities').length,
      1,
    );
    expect(methods.where((method) => method == 'prompt.submit').length, 2);
  });

  test(
    'roster-bound resume keeps active-list and resume on one socket',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final methods = <String>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {'replay_epoch': 'lease-A'},
            },
          }),
        );
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final method = frame['method'] as String;
          if (!isClientCapabilitiesFrame(frame)) methods.add(method);
          final result = switch (method) {
            'session.active_list' => {
              'sessions': [
                {'id': 'runtime-advertised', 'session_key': 'stored-chat'},
              ],
            },
            'gateway.capabilities' => {'per_session_exclusive_submit': true},
            'session.resume' => {
              'session_id': 'runtime-advertised',
              'session_key': 'stored-chat',
              'messages': <Object>[],
              'messages_omitted': true,
            },
            _ => <String, dynamic>{'status': 'ok'},
          };
          socket.add(
            jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}),
          );
        }
      });

      final client = TuiGatewayClient(
        _connectionFor(server.port),
        dashboard: _CapabilityDashboardClient(),
      );
      addTearDown(client.close);

      final recovery = await client.resumeAdvertisedExistingForRecovery(
        'stored-chat',
      );
      final snapshot = recovery.snapshot;
      expect(snapshot.runtimeSessionId, 'runtime-advertised');
      expect(snapshot.storedSessionId, 'stored-chat');
      expect(client.consumeRosterBoundRecovery(recovery), isTrue);
      expect(client.consumeRosterBoundRecovery(recovery), isFalse);
      expect(methods, [
        'session.active_list',
        'gateway.capabilities',
        'session.resume',
      ]);
    },
  );

  test(
    'roster-bound resume never crosses rotation after active-list',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final methodsByConnection = <List<String>>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        final connectionIndex = methodsByConnection.length;
        methodsByConnection.add(<String>[]);
        socket.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {'replay_epoch': 'lease-$connectionIndex'},
            },
          }),
        );
        await for (final raw in socket) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final method = frame['method'] as String;
          if (!isClientCapabilitiesFrame(frame)) {
            methodsByConnection[connectionIndex].add(method);
          }
          if (method == 'session.active_list') {
            socket.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': frame['id'],
                'result': {
                  'sessions': [
                    {
                      'id': 'runtime-from-retired-socket',
                      'session_key': 'stored-chat',
                    },
                  ],
                },
              }),
            );
            await socket.close();
            continue;
          }
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': frame['id'],
              'result': method == 'gateway.capabilities'
                  ? {'per_session_exclusive_submit': true}
                  : {
                      'session_id': 'runtime-must-not-bind',
                      'session_key': 'stored-chat',
                      'messages': <Object>[],
                    },
            }),
          );
        }
      });

      final client = TuiGatewayClient(
        _connectionFor(server.port),
        dashboard: _CapabilityDashboardClient(),
      );
      addTearDown(client.close);

      await expectLater(
        client.resumeAdvertisedExistingForRecovery('stored-chat'),
        throwsA(
          isA<TuiGatewayRpcError>().having(
            (error) => error.failureKind,
            'failureKind',
            TuiGatewayRpcFailureKind.connectionLost,
          ),
        ),
      );
      expect(methodsByConnection, [
        ['session.active_list'],
      ]);
    },
  );

  for (final feature in [true, false]) {
    test(
      'reply language metadata is scoped to supported prompt submits ($feature)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final submissions = <Map<String, dynamic>>[];
        server.listen((request) async {
          final socket = await WebSocketTransformer.upgrade(request);
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'method': 'event',
              'params': {
                'type': 'gateway.ready',
                'payload': <String, dynamic>{},
              },
            }),
          );
          await for (final raw in socket) {
            final frame = jsonDecode(raw as String) as Map<String, dynamic>;
            if (frame['method'] == 'prompt.submit') {
              submissions.add(frame['params'] as Map<String, dynamic>);
            }
            socket.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': frame['id'],
                'result': frame['method'] == 'gateway.capabilities'
                    ? {
                        'per_session_exclusive_submit': true,
                        'prompt_reply_language': feature,
                      }
                    : frame['params'] is Map &&
                          (frame['params'] as Map).containsKey('client_turn_id')
                    ? {
                        'accepted': true,
                        'client_turn_id':
                            (frame['params'] as Map)['client_turn_id'],
                        'server_turn_id': 'server-1',
                        'state': 'accepted',
                        'duplicate': false,
                      }
                    : <String, dynamic>{'status': 'ok'},
              }),
            );
          }
        });
        final client = TuiGatewayClient(
          _connectionFor(server.port),
          dashboard: _CapabilityDashboardClient(),
        );
        addTearDown(client.close);
        const text = '  ¿Qué tal?\n[image:abc]  ';
        await TuiGatewayClient.withReplyLanguage('es', () async {
          await client.submitPrompt('runtime-1', text);
          await client.submitQueuedPrompt('runtime-1', text);
          await client.submitInterruptedPrompt('runtime-1', text);
          await client.submitPromptIdempotent('runtime-1', text, 'turn-1');
          await client.submitQueuedPromptIdempotent(
            'runtime-1',
            text,
            'turn-2',
          );
          await client.submitRewindPrompt('runtime-1', text, 1);
        });
        await client.submitPrompt('runtime-1', text);
        await TuiGatewayClient.withReplyLanguage(
          'fr',
          () => client.submitPrompt('runtime-1', text),
        );
        expect(submissions, hasLength(8));
        for (final params in submissions) {
          expect(params['text'], text);
          expect(params['session_id'], 'runtime-1');
        }
        for (final params in submissions.take(6)) {
          expect(params['reply_language'], feature ? 'es' : isNull);
        }
        expect(submissions[1]['queued'], true);
        expect(submissions[2]['interrupted'], true);
        expect(submissions[4]['queued'], true);
        expect(submissions[5]['truncate_before_user_ordinal'], 1);
        expect(submissions[6].containsKey('reply_language'), isFalse);
        expect(submissions[7].containsKey('reply_language'), isFalse);
      },
    );
  }
}
