import 'package:hermes_android/core/models/bot_mention.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:hermes_android/core/models/attachment_draft.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/local_transcript_store.dart';
import 'package:hermes_android/core/services/session_deletion.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = <String, String>{};
  Completer<void>? blockedWriteEntered;
  Completer<void>? releaseBlockedWrite;
  var blockNextOutboxWrite = false;
  String? rejectedOutboxWrite;
  var rejectNextOutboxWrite = false;

  setUp(() {
    secure.clear();
    SharedPreferences.setMockInitialValues({});
    LocalConversationCleanupFence.resetForTesting();
    TurnOutboxStore.resetSerializationForTesting();
    blockedWriteEntered = null;
    releaseBlockedWrite = null;
    blockNextOutboxWrite = false;
    rejectedOutboxWrite = null;
    rejectNextOutboxWrite = false;
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final args =
                (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
            switch (call.method) {
              case 'write':
                if (args['key'] == 'chat_turn_outbox_v1' &&
                    rejectNextOutboxWrite) {
                  rejectNextOutboxWrite = false;
                  rejectedOutboxWrite = args['value'] as String;
                  throw PlatformException(code: 'fixture_write_failed');
                }
                if (args['key'] == 'chat_turn_outbox_v1' &&
                    blockNextOutboxWrite) {
                  blockNextOutboxWrite = false;
                  blockedWriteEntered?.complete();
                  await releaseBlockedWrite?.future;
                }
                secure[args['key'] as String] = args['value'] as String;
              case 'read':
                return secure[args['key'] as String];
              case 'delete':
                secure.remove(args['key'] as String);
              case 'readAll':
                return Map<String, String>.from(secure);
            }
            return null;
          },
        );
  });

  PreparedTurn turn({
    String connection = 'c1',
    String session = 's1',
    String id = 't1',
    String text = 'mensaje privado',
    List<AttachmentDraft> attachments = const [],
    PreparedTurnState state = PreparedTurnState.prepared,
    String profile = '',
    int? updatedAtMs,
    int? queueOrder,
    bool queued = false,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return PreparedTurn(
      connectionId: connection,
      sessionId: session,
      clientTurnId: id,
      createdAtMs: updatedAtMs ?? now,
      updatedAtMs: updatedAtMs ?? now,
      queueOrder: queueOrder,
      text: text,
      attachments: attachments,
      model: 'modelo',
      profile: profile,
      state: state,
      queued: queued,
    );
  }

  const bindingBase = 'https://dashboard.example/CaseSensitive';
  PreparedTurn queuedHead() => turn(
    session: 'canonical',
    profile: 'default',
    queued: true,
    queueOrder: 0,
  ).copyWith(queueDashboardBase: bindingBase);

  ActiveTurnDelivery queueReader(
    PreparedTurn snapshot, [
    TurnOutboxStore? store,
  ]) =>
      ActiveTurnDelivery(prepared: snapshot, store: store ?? TurnOutboxStore());

  test(
    'A stale attachment promotion cannot authorize a replacement slot',
    () async {
      final producer = TurnOutboxStore();
      final reader = TurnOutboxStore();
      final input = turn(
        session: 'canonical',
        profile: 'default',
        queued: true,
        state: PreparedTurnState.pendingQueueAdmission,
      ).copyWith(queueDashboardBase: bindingBase);
      final original = await producer.appendSharedQueue(input);
      await reader.deleteReturningAttachmentsToComposer(original);
      final replacement = await reader.appendSharedQueue(input);
      expect(replacement.storageId, original.storageId);
      expect(replacement.queueOrder, original.queueOrder);
      await expectLater(
        producer.promotePendingSharedQueue(original, canPromote: () => true),
        throwsStateError,
      );
      expect(
        (await reader.readQueueIdentity(replacement))?.toJson(),
        replacement.toJson(),
      );
    },
  );

  test(
    'Attachment rollback cannot erase a second reader staging claim',
    () async {
      final producer = TurnOutboxStore();
      final reader = TurnOutboxStore();
      final pending = await producer.appendSharedQueue(
        turn(
          session: 'canonical',
          profile: 'default',
          queued: true,
          state: PreparedTurnState.pendingQueueAdmission,
        ).copyWith(queueDashboardBase: bindingBase),
      );
      final promoted = await producer.promotePendingSharedQueue(
        pending,
        canPromote: () => true,
      );
      final delivery = queueReader(
        (await reader.readQueueIdentity(promoted))!,
        reader,
      );
      expect(
        await delivery.beginTransport(
          PreparedTurnTransport.desktop,
          stageSharedDocuments: true,
        ),
        isTrue,
      );
      expect(delivery.current.isSharedDocumentStaging, isTrue);
      expect(delivery.current.queuePromotionToken, isNull);
      await expectLater(
        producer.deleteReturningAttachmentsToComposer(promoted),
        throwsStateError,
      );
      expect(
        (await reader.readQueueIdentity(delivery.current))?.toJson(),
        delivery.current.toJson(),
      );
    },
  );

  test(
    'Shared FIFO simultaneous readers cannot both acquire the transport head',
    () async {
      final head = queuedHead();
      await TurnOutboxStore().save(head);
      final first = queueReader(head), second = queueReader(head);
      blockedWriteEntered = Completer<void>();
      releaseBlockedWrite = Completer<void>();
      blockNextOutboxWrite = true;
      final a = first.beginTransport(PreparedTurnTransport.desktop);
      await blockedWriteEntered!.future.timeout(const Duration(seconds: 2));
      final b = second.beginTransport(PreparedTurnTransport.desktop);
      releaseBlockedWrite!.complete();
      expect(await Future.wait([a, b]), [true, false]);
    },
  );

  test(
    'Shared FIFO pre-handoff orphan remains fenced after a fresh read',
    () async {
      final head = queuedHead();
      await TurnOutboxStore().save(head);
      expect(
        await queueReader(head).beginTransport(PreparedTurnTransport.desktop),
        isTrue,
      );
      final reopened = TurnOutboxStore();
      final orphan = (await reopened.loadAllForChat(
        head.connectionId,
        head.sessionId,
        profile: head.profile,
      )).single;
      expect(orphan.state, PreparedTurnState.ambiguous);
      expect(orphan.requiresReceiptToSettle, isTrue);
      await expectLater(reopened.delete(head), throwsStateError);
      expect(
        await reopened.loadAllForChat(
          head.connectionId,
          head.sessionId,
          profile: head.profile,
        ),
        hasLength(1),
      );
    },
  );

  test(
    'Shared FIFO post-handoff orphan retains exact identity and blocks stale delete',
    () async {
      final head = queuedHead();
      await TurnOutboxStore().save(head);
      final writer = queueReader(head);
      expect(
        await writer.beginTransport(PreparedTurnTransport.desktop),
        isTrue,
      );
      final scope = PreparedSharedPrompt(
        dashboardBase: bindingBase,
        sessionId: head.sessionId,
        profileId: 'owner',
        submissionId: head.clientTurnId,
        profileSelector: head.profile,
      );
      expect(await writer.prepareSharedSubmission(scope), isTrue);
      final reopened = TurnOutboxStore();
      final orphan = (await reopened.loadAllForChat(
        head.connectionId,
        head.sessionId,
        profile: head.profile,
      )).single;
      expect(orphan.state, PreparedTurnState.ambiguous);
      expect(orphan.requiresReceiptToSettle, isTrue);
      expect(orphan.sharedPrompt?.toJson(), scope.toJson());
      await expectLater(reopened.delete(head), throwsStateError);
    },
  );

  test(
    'FIFO collision preserves genuine ambiguity and fences scoped claims',
    () async {
      PreparedTurn atHead(String id) => turn(
        session: 'canonical',
        id: id,
        profile: 'default',
        queued: true,
        queueOrder: 0,
      );
      final held = atHead('held').copyWith(legacyQueueUnbound: true);
      final uncertain = atHead(
        'uncertain',
      ).copyWith(legacyQueueUnbound: true, state: PreparedTurnState.ambiguous);
      final scoped = [
        for (final id in ['first', 'second'])
          atHead(id).copyWith(queueDashboardBase: bindingBase),
      ];
      secure[TurnOutboxStore.storageKeyForTesting] = jsonEncode({
        for (final row in [held, uncertain, ...scoped])
          row.storageId: row.toJson(),
      });
      final store = TurnOutboxStore();
      final recovered = {
        for (final row in await store.loadAllForChat(
          'c1',
          'canonical',
          profile: 'default',
        ))
          row.clientTurnId: row,
      };
      expect(recovered['held']!.state, PreparedTurnState.prepared);
      expect(recovered['uncertain']!.state, PreparedTurnState.ambiguous);
      expect(
        await queueReader(recovered['uncertain']!, store).discardPrepared(),
        isFalse,
      );
      for (final row in scoped) {
        expect(recovered[row.clientTurnId]!.state, PreparedTurnState.ambiguous);
        expect(
          await queueReader(
            row,
            store,
          ).beginTransport(PreparedTurnTransport.desktop),
          isFalse,
        );
      }
    },
  );

  test('Shared FIFO stale editor cannot recreate a removed row', () async {
    final head = queuedHead();
    final writer = TurnOutboxStore();
    await writer.save(head);
    final stale = queueReader(head);
    await writer.delete(head);
    expect(await stale.updatePreparedText('stale edit'), isFalse);
    expect(
      await writer.loadAllForChat(
        head.connectionId,
        head.sessionId,
        profile: head.profile,
      ),
      isEmpty,
    );
  });

  test(
    'Shared FIFO preflight rejects a different Dashboard before handoff',
    () async {
      final head = queuedHead();
      await TurnOutboxStore().save(head);
      final writer = queueReader(head);
      expect(
        await writer.beginTransport(PreparedTurnTransport.desktop),
        isTrue,
      );
      expect(
        await writer.prepareSharedSubmission(
          PreparedSharedPrompt(
            dashboardBase: 'https://different.example/CaseSensitive',
            sessionId: head.sessionId,
            profileId: 'owner',
            submissionId: head.clientTurnId,
            profileSelector: head.profile,
          ),
        ),
        isFalse,
      );
      expect(writer.current.sharedPrompt, isNull);
    },
  );

  test(
    'Shared FIFO canonical terminal observer requires exact saved admission',
    () async {
      final head = queuedHead().copyWith(
        transport: PreparedTurnTransport.sharedDesktop,
        state: PreparedTurnState.accepted,
      );
      final scoped = head.copyWith(
        sharedPrompt: PreparedSharedPrompt(
          dashboardBase: bindingBase,
          sessionId: head.sessionId,
          profileId: 'owner',
          submissionId: head.clientTurnId,
          profileSelector: head.profile,
          admissionId: 'ack',
        ),
      );
      final store = TurnOutboxStore();
      final initial = queuedHead();
      await store.save(initial);
      final delivery = queueReader(initial, store);
      expect(
        await delivery.beginTransport(PreparedTurnTransport.desktop),
        isTrue,
      );
      final ack = scoped.sharedPrompt!;
      expect(
        await delivery.prepareSharedSubmission(
          PreparedSharedPrompt(
            dashboardBase: ack.dashboardBase,
            sessionId: ack.sessionId,
            profileId: ack.profileId,
            submissionId: ack.submissionId,
            profileSelector: ack.profileSelector,
          ),
        ),
        isTrue,
      );
      final beforeInvalidReceipt = secure[TurnOutboxStore.storageKeyForTesting];
      await expectLater(
        store.commitSharedTerminal(
          delivery.current.copyWith(
            state: PreparedTurnState.terminal,
            sharedPrompt: ack.admitted('  '),
          ),
          recoverMissingAdmission: true,
        ),
        throwsStateError,
      );
      expect(
        secure[TurnOutboxStore.storageKeyForTesting],
        beforeInvalidReceipt,
      );
      final fromFreshReader = await TurnOutboxStore().loadAllForChat(
        initial.connectionId,
        initial.sessionId,
        profile: initial.profile,
      );
      expect(fromFreshReader.single.clientTurnId, initial.clientTurnId);
      expect(fromFreshReader.single.sharedPrompt?.admissionId, isNull);
      await delivery.markAccepted(sharedPrompt: ack);
      expect(delivery.hasDurableSharedAcceptance, isTrue);
      final terminal = delivery.current.copyWith(
        state: PreparedTurnState.terminal,
      );
      expect(await store.commitSharedTerminal(terminal), isTrue);
      await store.prune();
      expect(await TurnOutboxStore().commitSharedTerminal(terminal), isFalse);
      await expectLater(
        TurnOutboxStore().commitSharedTerminal(
          terminal.copyWith(
            sharedPrompt: terminal.sharedPrompt!.admitted('wrong'),
          ),
        ),
        throwsStateError,
      );
    },
  );

  PreparedTurn acceptedDraft() =>
      turn(session: 'mob-draft', profile: 'default').copyWith(
        transport: PreparedTurnTransport.sharedDesktop,
        state: PreparedTurnState.accepted,
        retryBoundary: const PreparedTurnRetryBoundary.knownMissing()
            .withCreatedSessionId('canonical'),
        sharedPrompt: const PreparedSharedPrompt(
          dashboardBase: bindingBase,
          sessionId: 'canonical',
          profileId: 'owner',
          submissionId: 't1',
          admissionId: 'receipt',
        ),
      );

  for (final lostAck in [false, true]) {
    test('Shared FIFO settles a provisional follower via its exact '
        '${lostAck ? 'lost-ACK' : 'saved-ACK'} handoff once', () async {
      final writer = TurnOutboxStore();
      final reader = TurnOutboxStore();
      final predecessor = acceptedDraft();
      await writer.save(predecessor);
      Future<PreparedTurn> append(String id) => writer.appendSharedQueue(
        turn(
          session: predecessor.sessionId,
          profile: predecessor.profile,
          id: id,
          queued: true,
        ).copyWith(queueDashboardBase: bindingBase),
      );
      final follower = await append('follower');
      final successor = await append('successor');
      final canonical = predecessor.sharedPrompt!.sessionId;
      Future<List<PreparedTurn>> load() => reader.loadAllForChat(
        predecessor.connectionId,
        canonical,
        profile: predecessor.profile,
        storedDashboardBase: bindingBase,
      );
      expect(
        await writer.commitSharedTerminal(
          predecessor.copyWith(state: PreparedTurnState.terminal),
        ),
        isTrue,
      );
      await writer.prune();
      final rows = await load();
      expect(rows.map((row) => row.clientTurnId), ['follower', 'successor']);
      expect(rows.first.sessionId, predecessor.sessionId);
      expect(rows.first.queueProfileId, 'owner');
      expect(rows.first.retryBoundary?.createdSessionId, isNull);

      final delivery = queueReader(rows.first, reader);
      expect(
        await delivery.beginTransport(PreparedTurnTransport.desktop),
        isTrue,
      );
      PreparedSharedPrompt scope({
        String base = bindingBase,
        String session = 'canonical',
        String owner = 'owner',
        String submission = 'follower',
        String? admission,
      }) => PreparedSharedPrompt(
        dashboardBase: base,
        sessionId: session,
        profileId: owner,
        submissionId: submission,
        profileSelector: predecessor.profile,
        admissionId: admission,
      );
      expect(await delivery.prepareSharedSubmission(scope()), isTrue);
      final ack = scope(admission: 'follower-receipt');
      if (!lostAck) {
        await delivery.markAccepted(sharedPrompt: ack);
        expect(delivery.hasDurableSharedAcceptance, isTrue);
      }
      final reopened = TurnOutboxStore();
      final fromDisk = (await reopened.loadAllForChat(
        predecessor.connectionId,
        canonical,
        profile: predecessor.profile,
        storedDashboardBase: bindingBase,
      )).first;
      expect(fromDisk.clientTurnId, follower.clientTurnId);
      final terminal = fromDisk.copyWith(
        state: PreparedTurnState.terminal,
        sharedPrompt: ack,
      );
      const storeKey = TurnOutboxStore.storageKeyForTesting;
      final beforeProof = secure[storeKey]!;
      for (final wrong in [
        scope(
          base: 'https://dashboard.example/casesensitive',
          admission: 'follower-receipt',
        ),
        scope(session: 'different-session', admission: 'follower-receipt'),
        scope(owner: 'different-owner', admission: 'follower-receipt'),
        scope(
          submission: 'different-submission',
          admission: 'follower-receipt',
        ),
        if (!lostAck) scope(admission: 'different-receipt'),
      ]) {
        await expectLater(
          reopened.commitSharedTerminal(
            terminal.copyWith(sharedPrompt: wrong),
            recoverMissingAdmission: lostAck,
          ),
          throwsStateError,
        );
        expect(secure[storeKey], beforeProof);
      }
      final withoutRoute = jsonDecode(beforeProof) as Map<String, dynamic>;
      withoutRoute.removeWhere(
        (_, entry) => entry['record_type'] == 'shared_draft_binding_v1',
      );
      final missingRoute = jsonEncode(withoutRoute);
      secure[storeKey] = missingRoute;
      await expectLater(
        reopened.commitSharedTerminal(
          terminal,
          recoverMissingAdmission: lostAck,
        ),
        throwsStateError,
      );
      expect(secure[storeKey], missingRoute);
      secure[storeKey] = beforeProof;

      rejectNextOutboxWrite = true;
      await expectLater(
        reopened.commitSharedTerminal(
          terminal,
          recoverMissingAdmission: lostAck,
        ),
        throwsA(isA<PlatformException>()),
      );
      expect(secure[storeKey], beforeProof);
      final staleSuccessor = queueReader(rows.last, writer);
      expect(
        await staleSuccessor.beginTransport(PreparedTurnTransport.desktop),
        isFalse,
      );
      expect(
        await reopened.commitSharedTerminal(
          terminal,
          recoverMissingAdmission: lostAck,
        ),
        isTrue,
      );
      await reopened.prune();
      expect(await writer.commitSharedTerminal(terminal), isFalse);
      final next = (await load()).single;
      expect(next.clientTurnId, successor.clientTurnId);
      expect(
        await Future.wait([
          queueReader(
            next,
            writer,
          ).beginTransport(PreparedTurnTransport.desktop),
          queueReader(
            next,
            reader,
          ).beginTransport(PreparedTurnTransport.desktop),
        ]),
        unorderedEquals([true, false]),
      );
    });
  }

  test(
    'Shared terminal cannot commit a provisional alias without its saved receipt',
    () async {
      final stale = acceptedDraft().copyWith(state: PreparedTurnState.terminal);
      await expectLater(TurnOutboxStore().save(stale), throwsStateError);
      expect(secure, isEmpty);
    },
  );

  test(
    'a route-only legacy binding cannot witness a terminal admission',
    () async {
      final store = TurnOutboxStore();
      const kind = 'shared_draft_binding_v1';
      final key =
          '$kind:${jsonEncode(['c1', 'default', 'mob-draft', 'canonical', bindingBase])}';
      final raw = jsonEncode({
        key: {
          'record_type': kind,
          'connection_id': 'c1',
          'profile': 'default',
          'draft_id': 'mob-draft',
          'canonical_id': 'canonical',
          'dashboard_base': bindingBase,
        },
      });
      secure['chat_turn_outbox_v1'] = raw;
      expect(
        await store.loadSharedDraftBindings(
          connectionId: 'c1',
          profile: 'default',
          draftId: 'mob-draft',
          dashboardBase: bindingBase,
        ),
        {'canonical'},
      );
      await expectLater(
        store.commitSharedTerminal(
          acceptedDraft().copyWith(state: PreparedTurnState.terminal),
        ),
        throwsStateError,
      );
      expect(secure['chat_turn_outbox_v1'], raw);
    },
  );

  test('Shared terminal and draft binding are one encrypted write', () async {
    final store = TurnOutboxStore();
    final accepted = acceptedDraft();
    final terminal = accepted.copyWith(state: PreparedTurnState.terminal);
    await store.save(accepted);
    const key = 'chat_turn_outbox_v1';
    final before = secure[key];
    rejectNextOutboxWrite = true;
    await expectLater(store.save(terminal), throwsA(isA<PlatformException>()));
    expect(secure[key], before);
    final attempted = jsonDecode(rejectedOutboxWrite!) as Map;
    expect(attempted[accepted.storageId]['state'], 'terminal');
    expect(
      attempted.values.where(
        (record) => record['record_type'] == 'shared_draft_binding_v1',
      ),
      hasLength(1),
    );
    await store.save(terminal);
    await store
        .prune(); // A cold compactor can win before explicit terminal deletion.
    final reader = TurnOutboxStore();
    final compacted = secure[key];
    expect(await reader.commitSharedTerminal(terminal), isFalse);
    expect(
      secure[key],
      compacted,
      reason: 'an observer must not rewrite the outbox',
    );
    Future<Set<String>> lookup({
      String profile = 'default',
      String base = bindingBase,
    }) => reader.loadSharedDraftBindings(
      connectionId: 'c1',
      profile: profile,
      draftId: 'mob-draft',
      dashboardBase: base,
    );
    expect(await lookup(), {'canonical'});
    expect(await lookup(profile: 'other'), isEmpty);
    expect(
      await lookup(base: 'https://dashboard.example/casesensitive'),
      isEmpty,
    );
    await store.deleteForChat('c1', 'canonical', profile: 'default');
    expect(await lookup(), isEmpty);
  });

  test(
    'Shared receipt cache bounds encoded text without evicting witnesses',
    () async {
      final store = TurnOutboxStore();
      final ordinary = List.filled(4500, '🌿"').join();
      final oversized = List.filled(5500, '🌿"').join();
      final terminals = <PreparedTurn>[];
      for (var index = 0; index <= 10; index++) {
        final id = 'submission-$index';
        final accepted = turn(id: id, session: 'canonical', profile: 'default')
            .copyWith(
              transport: PreparedTurnTransport.sharedDesktop,
              state: PreparedTurnState.accepted,
              sharedPrompt: PreparedSharedPrompt(
                dashboardBase: bindingBase,
                sessionId: 'canonical',
                profileId: 'owner',
                submissionId: id,
                admissionId: 'admission-$index',
              ),
            );
        await store.save(accepted);
        final terminal = accepted.copyWith(state: PreparedTurnState.terminal);
        expect(
          await store.commitSharedTerminal(
            terminal,
            receiptReply: SharedReceiptReply(
              index == 10 ? oversized : '$index$ordinary',
              index + 1,
            ),
          ),
          isTrue,
        );
        terminals.add(terminal);
      }
      await store.prune();
      final fresh = TurnOutboxStore();
      Future<List<({PreparedSharedPrompt scope, SharedReceiptReply reply})>>
      read({
        String profile = 'default',
        String session = 'canonical',
        String base = bindingBase,
      }) => fresh.loadSharedReceiptReplies(
        connectionId: 'c1',
        profile: profile,
        sessionId: session,
        dashboardBase: base,
      );
      final replies = await read();
      expect(replies.map((entry) => entry.scope.submissionId), [
        for (var index = 9; index > 0; index--) 'submission-$index',
      ]);
      expect(replies.first.reply.text, '9$ordinary');
      expect(replies.first.reply.assistantRowId, 10);
      final bytes = replies.fold<int>(
        0,
        (total, entry) =>
            total + utf8.encode(jsonEncode(entry.reply.text)).length,
      );
      expect(bytes, lessThanOrEqualTo(256 * 1024));
      expect(await read(profile: 'other'), isEmpty);
      expect(await read(session: 'different'), isEmpty);
      expect(
        await read(base: 'https://dashboard.example/casesensitive'),
        isEmpty,
      );
      for (final terminal in [terminals.first, terminals.last]) {
        expect(
          await fresh.commitSharedTerminal(
            terminal,
            receiptReply: const SharedReceiptReply('stale', null),
          ),
          isFalse,
        );
      }
      expect(
        (await read()).map((entry) => entry.reply.text),
        replies.map((entry) => entry.reply.text),
      );
    },
  );

  test('Shared scope save rejects a discarded identity', () async {
    final store = TurnOutboxStore();
    final rejected = turn(
      profile: 'default',
      state: PreparedTurnState.failedBeforeAcceptance,
    );
    await store.save(rejected);
    expect(await store.discardFailedBeforeAcceptance(rejected), isTrue);
    final shared = rejected.copyWith(
      transport: PreparedTurnTransport.sharedDesktop,
      state: PreparedTurnState.submitting,
    );
    await expectLater(store.save(shared), throwsStateError);
    expect(await store.loadAllForChat('c1', 's1', profile: 'default'), isEmpty);
  });

  test(
    'denied stale delete cannot invalidate the pending Shared ACK write',
    () async {
      final store = TurnOutboxStore();
      final stale = turn(profile: 'default');
      final preAck = stale.copyWith(
        transport: PreparedTurnTransport.sharedDesktop,
        state: PreparedTurnState.submitting,
      );
      await store.save(preAck);
      blockedWriteEntered = Completer<void>();
      releaseBlockedWrite = Completer<void>();
      blockNextOutboxWrite = true;
      final hold = store.save(turn(id: 'other', session: 'elsewhere'));
      await blockedWriteEntered!.future;
      final ack = store.save(
        preAck.copyWith(state: PreparedTurnState.accepted),
      );
      final staleDelete = expectLater(store.delete(stale), throwsStateError);
      releaseBlockedWrite!.complete();
      await Future.wait([hold, ack, staleDelete]);
      final stored = await TurnOutboxStore().loadAllForChat(
        'c1',
        's1',
        profile: 'default',
      );
      expect(stored.single.state, PreparedTurnState.accepted);
    },
  );

  test(
    'Shared admission marker rejects stale cleanup and allows a queued successor',
    () async {
      final store = TurnOutboxStore();
      final stale = turn(profile: 'default');
      final scoped = stale.copyWith(
        transport: PreparedTurnTransport.sharedDesktop,
        state: PreparedTurnState.submitting,
        sharedPrompt: PreparedSharedPrompt(
          dashboardBase: 'https://dashboard.example/CaseSensitive',
          sessionId: 'stored',
          profileId: 'owner',
          submissionId: stale.clientTurnId,
        ),
      );
      await store.save(scoped);
      await expectLater(store.delete(stale), throwsStateError);
      await expectLater(store.save(stale), throwsStateError);
      final next = turn(
        id: 'successor',
        profile: 'default',
        queued: true,
        queueOrder: 2,
      );
      await store.save(next);
      await expectLater(
        store.save(next.copyWith(state: PreparedTurnState.submitting)),
        throwsStateError,
      );
      final restored = await TurnOutboxStore().loadAllForChat(
        'c1',
        's1',
        profile: 'default',
      );
      expect(
        restored.map((item) => item.clientTurnId),
        containsAll([stale.clientTurnId, next.clientTurnId]),
      );
      final predecessor = restored.singleWhere(
        (item) => item.clientTurnId == stale.clientTurnId,
      );
      expect(predecessor.state, PreparedTurnState.ambiguous);
      expect(
        predecessor.sharedPrompt?.dashboardBase,
        'https://dashboard.example/CaseSensitive',
      );
    },
  );

  test(
    'canonical chat restore finds a Shared marker saved under its draft route',
    () async {
      final store = TurnOutboxStore();
      final marker = turn(profile: 'default').copyWith(
        transport: PreparedTurnTransport.sharedDesktop,
        state: PreparedTurnState.accepted,
        sharedPrompt: const PreparedSharedPrompt(
          dashboardBase: 'https://dashboard.example/CaseSensitive',
          sessionId: 'canonical-s1',
          profileId: 'owner',
          submissionId: 't1',
          admissionId: 'server-id',
        ),
      );
      await store.save(marker);
      final cold = TurnOutboxStore();
      expect(
        (await cold.loadAllForChat(
          'c1',
          'canonical-s1',
          profile: 'default',
        )).single.storageId,
        marker.storageId,
      );
      expect(
        await cold.loadAllForChat('c1', 'canonical-s1', profile: 'other'),
        isEmpty,
      );
      expect(
        await cold.loadAllForChat('other', 'canonical-s1', profile: 'default'),
        isEmpty,
      );
    },
  );

  for (final cold in [false, true]) {
    test(
      'service outbox survives ${cold ? "cold" : "warm"} owner restart',
      () async {
        final route = LocalConversationCleanupFence.beginLifecycle(
          connectionId: 'c1',
          profile: 'default',
          sessionId: 's1',
        );
        expect(LocalConversationCleanupFence.rehydrate(route), isTrue);
        final owner = LocalConversationCleanupFence.beginServiceLifecycle(
          route,
        );
        final store = TurnOutboxStore(lifecycle: owner);
        final pending = turn(queued: true, queueOrder: 0, profile: 'default');
        await store.save(pending);
        LocalConversationCleanupFence.endLifecycle(route);
        final replacement = LocalConversationCleanupFence.beginLifecycle(
          connectionId: 'c1',
          profile: 'default',
          sessionId: 's1',
        );
        expect(LocalConversationCleanupFence.rehydrate(replacement), isTrue);
        await store.save(pending.copyWith(state: PreparedTurnState.submitting));
        LocalConversationCleanupFence.endLifecycle(owner);
        if (cold) {
          LocalConversationCleanupFence.resetForTesting();
          TurnOutboxStore.resetSerializationForTesting();
        }
        final restored = await TurnOutboxStore().loadAllForChat(
          'c1',
          's1',
          profile: 'default',
        );
        expect(restored.single.text, pending.text);
        expect(restored.single.clientTurnId, pending.clientTurnId);
        expect(restored.single.state, PreparedTurnState.ambiguous);
        expect(restored.single.queueOrder, 0);
      },
    );
  }

  test(
    'service producer cannot bypass cleanup or revive a retired route',
    () async {
      final route = LocalConversationCleanupFence.beginLifecycle(
        connectionId: 'c1',
        profile: 'default',
        sessionId: 's1',
      );
      expect(LocalConversationCleanupFence.rehydrate(route), isTrue);
      final owner = LocalConversationCleanupFence.beginServiceLifecycle(route);
      final store = TurnOutboxStore(lifecycle: owner);
      await store.save(turn(profile: 'default'));
      LocalConversationCleanupFence.endLifecycle(route);
      expect(
        () => LocalConversationCleanupFence.beginServiceLifecycle(route),
        throwsA(isA<LocalConversationWriteRejected>()),
      );
      await TurnOutboxStore().deleteForProfile('c1', 'default');
      await expectLater(
        store.save(turn(profile: 'default')),
        throwsA(isA<LocalConversationWriteRejected>()),
      );
      expect(
        await TurnOutboxStore().loadAllForChat('c1', 's1', profile: 'default'),
        isEmpty,
      );
    },
  );

  test(
    'the REST receipt survives a fresh outbox reader and stays owner scoped',
    () async {
      final receipt = PreparedRestRunReceipt.tryCreate(
        runId: 'server-run-a',
        gatewayBase: 'https://gateway.example/Base',
        serverSessionId: 'stored-a',
      )!;
      final accepted = turn(queued: true, queueOrder: 9, profile: 'ops')
          .copyWith(
            state: PreparedTurnState.accepted,
            transport: PreparedTurnTransport.rest,
            restRunReceipt: receipt,
          );
      await TurnOutboxStore().save(accepted);
      TurnOutboxStore.resetSerializationForTesting();
      final reader = TurnOutboxStore();
      expect(
        await reader.loadAllForChat('c1', 's1', profile: 'default'),
        isEmpty,
      );
      final restored = (await reader.loadAllForChat(
        'c1',
        's1',
        profile: 'ops',
      )).single;
      expect(restored.state, PreparedTurnState.accepted);
      expect(restored.queueOrder, 9);
      expect(restored.restRunReceipt?.toJson(), receipt.toJson());
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    },
  );

  test(
    'stale composer cleanup cannot delete an unresolved REST attempt',
    () async {
      final store = TurnOutboxStore();
      final draft = turn();
      final submitting = draft.copyWith(
        transport: PreparedTurnTransport.rest,
        state: PreparedTurnState.submitting,
      );
      await store.save(submitting);
      await expectLater(store.delete(draft), throwsStateError);
      final remaining = (await store.loadAllForChat(
        'c1',
        's1',
        profile: 'default',
      )).single;
      expect(remaining.state, PreparedTurnState.ambiguous);
      final terminal = remaining.copyWith(state: PreparedTurnState.terminal);
      await store.save(terminal);
      await store.delete(terminal);
      expect(
        await store.loadAllForChat('c1', 's1', profile: 'default'),
        isEmpty,
      );
    },
  );

  test(
    'a composer draft cannot hide or replace an unresolved REST attempt',
    () async {
      final store = TurnOutboxStore();
      final started = turn(id: 'a-rest').copyWith(
        transport: PreparedTurnTransport.rest,
        state: PreparedTurnState.submitting,
      );
      final shadowingDraft = turn(id: 'z-existing-draft');
      await store.save(shadowingDraft);
      await store.save(started);
      await expectLater(store.save(turn(id: 'new-draft')), throwsStateError);
      await expectLater(store.save(turn(id: 'a-rest')), throwsStateError);
      await expectLater(
        store.save(
          shadowingDraft.copyWith(
            transport: PreparedTurnTransport.desktop,
            state: PreparedTurnState.submitting,
          ),
        ),
        throwsStateError,
      );
      await store.save(turn(id: 'queued', queued: true, queueOrder: 1));
      await store.save(turn(id: 'other-profile', profile: 'ops'));
      final restored = await store.loadAllForChat(
        'c1',
        's1',
        profile: 'default',
      );
      expect(
        restored.where((turn) => !turn.queued).last.clientTurnId,
        'a-rest',
      );
      expect(
        restored.where((turn) => turn.queued).single.clientTurnId,
        'queued',
      );
    },
  );

  test('guarda cifrado y aísla por conexión y sesión', () async {
    final store = TurnOutboxStore();
    await Future.wait([
      store.save(turn()),
      store.save(turn(connection: 'c2', id: 't2', text: 'otro')),
    ]);

    expect((await store.loadForChat('c1', 's1'))?.clientTurnId, 't1');
    expect((await store.loadForChat('c2', 's1'))?.clientTurnId, 't2');
    expect(secure.keys, ['chat_turn_outbox_v1']);
    expect(secure.values.single, contains('mensaje privado'));
    // El mapa observado pertenece al mock del plugin; en producción el valor
    // completo vive detrás de flutter_secure_storage/Keystore, no en prefs.
  });

  test(
    'mention identities and annotation survive encrypted outbox restore independently of draft text',
    () async {
      const bot = BotMention(
        connectionId: 'remote',
        profile: 'ops',
        handle: 'ops-remote',
        remote: true,
      );
      final note = buildBotMentionAnnotation([bot]);
      final prepared =
          turn(
            text: '@ops-remote',
            profile: 'default',
            queueOrder: 1,
            queued: true,
          ).copyWith(
            fullText: '@ops-remote\nattachment',
            desktopText: '@ops-remote',
            mentionAnnotation: note,
            mentions: const [bot],
          );
      await TurnOutboxStore().save(prepared);
      final restored = (await TurnOutboxStore().loadAllForChat(
        'c1',
        's1',
        profile: 'default',
      )).single;
      expect(restored.mentionAnnotation, note);
      expect(restored.mentions.single.toJson(), bot.toJson());
      expect(restored.text, '@ops-remote');
      expect(restored.fullText, prepared.fullText);
      expect(restored.desktopText, prepared.desktopText);
      expect(restored.clientTurnId, prepared.clientTurnId);
      expect(
        (await SharedPreferences.getInstance()).getKeys(),
        isNot(contains('mentions')),
      );
      await TurnOutboxStore().delete(restored);
      expect(
        await TurnOutboxStore().loadAllForChat('c1', 's1', profile: 'default'),
        isEmpty,
      );
    },
  );

  test('recupera todos los turnos queued del chat en orden FIFO', () async {
    final store = TurnOutboxStore();
    final base = DateTime.now().millisecondsSinceEpoch;
    await store.save(
      turn(
        id: 'q2',
        text: 'segundo',
        updatedAtMs: base,
        queueOrder: 2,
        queued: true,
      ),
    );
    await store.save(
      turn(
        id: 'q1',
        text: 'primero',
        updatedAtMs: base,
        queueOrder: 1,
        queued: true,
      ),
    );
    await store.save(
      turn(
        id: 'ambiguous',
        text: 'incierto',
        updatedAtMs: base,
        queueOrder: 3,
        queued: true,
        state: PreparedTurnState.submitting,
      ),
    );

    final restored = await store.loadAllForChat('c1', 's1', profile: 'default');

    expect(restored.map((item) => item.clientTurnId), [
      'q1',
      'q2',
      'ambiguous',
    ]);
    expect(restored.last.state, PreparedTurnState.ambiguous);
  });

  test('aísla owners que comparten conexión y session id', () async {
    final store = TurnOutboxStore();
    final profileA = turn(profile: 'profile-a', id: 'turn-a', text: 'A');
    final profileB = turn(profile: 'profile-b', id: 'turn-b', text: 'B');
    await store.save(profileA);
    await store.save(profileB);

    expect(
      (await store.loadForChat('c1', 's1', profile: 'profile-a'))?.clientTurnId,
      'turn-a',
    );
    expect(
      (await store.loadForChat('c1', 's1', profile: 'profile-b'))?.clientTurnId,
      'turn-b',
    );
    expect(await store.loadForChat('c1', 's1'), isNull);

    await store.deleteForChat('c1', 's1', profile: 'profile-a');
    expect(await store.loadForChat('c1', 's1', profile: 'profile-a'), isNull);
    expect(
      (await store.loadForChat('c1', 's1', profile: 'profile-b'))?.clientTurnId,
      'turn-b',
    );
  });

  test(
    'REGRESSION_CLEANUP_BARRIER serializa outbox admitida y rechaza callback tardío',
    () async {
      final lifecycle = LocalConversationCleanupFence.beginLifecycle(
        connectionId: 'c1',
        profile: 'profile-a',
        sessionId: 's1',
      );
      expect(LocalConversationCleanupFence.rehydrate(lifecycle), isTrue);
      final store = TurnOutboxStore(lifecycle: lifecycle);
      blockedWriteEntered = Completer<void>();
      releaseBlockedWrite = Completer<void>();
      blockNextOutboxWrite = true;

      final admitted = store.save(turn(id: 'admitted', profile: 'profile-a'));
      await blockedWriteEntered!.future;
      final cleanup = store.deleteForProfile('c1', 'profile-a');
      final late = expectLater(
        store.save(turn(id: 'late', profile: 'profile-a')),
        throwsA(isA<LocalConversationWriteRejected>()),
      );

      releaseBlockedWrite!.complete();
      await admitted;
      expect(await cleanup, 1);
      await late;
      expect(await store.loadForChat('c1', 's1', profile: 'profile-a'), isNull);
    },
  );

  test(
    'cleanup de alcance falla cerrado ante outbox global corrupta',
    () async {
      final store = TurnOutboxStore();
      for (final clearScope in <Future<int> Function()>[
        () => store.deleteForChat('c1', 's1', profile: 'profile-a'),
        () => store.deleteForProfile('c1', 'profile-a'),
        () => store.deleteForConnection('c1'),
      ]) {
        secure['chat_turn_outbox_v1'] = '{not-json';
        await expectLater(clearScope(), throwsA(isA<FormatException>()));
        expect(secure['chat_turn_outbox_v1'], '{not-json');
      }
    },
  );

  test('cleanup de perfil borra su outbox y conserva vecinos', () async {
    final store = TurnOutboxStore();
    await store.save(turn(connection: 'c1', id: 'a1', profile: 'profile-a'));
    await store.save(
      turn(connection: 'c1', session: 's2', id: 'a2', profile: 'profile-a'),
    );
    await store.save(turn(connection: 'c1', id: 'b1', profile: 'profile-b'));
    await store.save(turn(connection: 'c2', id: 'a3', profile: 'profile-a'));

    expect(await store.deleteForProfile('c1', 'profile-a'), 2);

    expect(await store.loadForChat('c1', 's1', profile: 'profile-a'), isNull);
    expect(await store.loadForChat('c1', 's2', profile: 'profile-a'), isNull);
    expect(
      (await store.loadForChat('c1', 's1', profile: 'profile-b'))?.clientTurnId,
      'b1',
    );
    expect(
      (await store.loadForChat('c2', 's1', profile: 'profile-a'))?.clientTurnId,
      'a3',
    );
  });

  test(
    'cleanup outbox normaliza owner default y conserva otros perfiles',
    () async {
      final store = TurnOutboxStore();
      await store.save(turn(id: 'default-turn', profile: ''));
      await store.save(turn(id: 'manager-turn', profile: 'manager'));

      expect(await store.deleteForProfile('c1', ''), 1);

      expect(await store.loadForChat('c1', 's1', profile: 'default'), isNull);
      expect(
        (await store.loadForChat('c1', 's1', profile: 'manager'))?.clientTurnId,
        'manager-turn',
      );
    },
  );

  test(
    'default migra owner vacío y conserva identidad al reintentar',
    () async {
      final store = TurnOutboxStore();
      final legacyDefault = turn(profile: '', id: 'legacy-default');
      secure['chat_turn_outbox_v1'] = jsonEncode({
        legacyDefault.legacyStorageId: legacyDefault.toJson(),
      });

      final restored = await store.loadForChat('c1', 's1', profile: 'default');

      expect(restored?.clientTurnId, 'legacy-default');
      expect(restored?.profile, 'default');
      expect(
        restored?.matchesBatch(
          text: legacyDefault.text,
          attachments: legacyDefault.attachments,
          model: legacyDefault.model,
          profile: 'default',
        ),
        isTrue,
      );

      await store.save(
        restored!.copyWith(
          updatedAtMs: restored.updatedAtMs + 1,
          state: PreparedTurnState.prepared,
        ),
      );
      final persisted = jsonDecode(secure['chat_turn_outbox_v1']!) as Map;
      expect(persisted, hasLength(1));
      expect(persisted.keys.single, restored.storageId);
      expect(
        (persisted.values.single as Map)['client_turn_id'],
        'legacy-default',
      );
      expect((persisted.values.single as Map)['profile'], 'default');

      expect(await store.deleteForChat('c1', 's1', profile: 'default'), 1);
      expect(await store.loadForChat('c1', 's1', profile: 'default'), isNull);
    },
  );

  test('clave ajena a la identidad del payload falla cerrado', () async {
    final payload = turn(id: 'identity-mismatch', profile: 'default');
    secure['chat_turn_outbox_v1'] = jsonEncode({
      'not-the-payload-identity': payload.toJson(),
    });

    await expectLater(
      TurnOutboxStore().loadAllForChat('c1', 's1', profile: 'default'),
      throwsA(isA<StateError>()),
    );
  });

  test('colisión canonical y legacy contradictoria falla cerrado', () async {
    final legacy = turn(id: 'collision', profile: '', text: 'legacy');
    final canonical = turn(
      id: 'collision',
      profile: 'default',
      text: 'canonical-contradictory',
    );
    secure['chat_turn_outbox_v1'] = jsonEncode({
      legacy.legacyStorageId: legacy.toJson(),
      canonical.storageId: canonical.toJson(),
    });

    await expectLater(
      TurnOutboxStore().loadAllForChat('c1', 's1', profile: 'default'),
      throwsA(isA<StateError>()),
    );
  });

  test('conserva el estado ambiguo y elimina el terminal', () async {
    final store = TurnOutboxStore();
    await store.save(turn(state: PreparedTurnState.ambiguous));
    expect(
      (await store.loadForChat('c1', 's1'))?.state,
      PreparedTurnState.ambiguous,
    );

    await store.save(turn(state: PreparedTurnState.terminal));
    expect(await store.loadForChat('c1', 's1'), isNull);
  });

  test('process death durante submitting restaura como ambiguo', () async {
    final store = TurnOutboxStore();
    await store.save(turn(state: PreparedTurnState.submitting));

    final restored = await store.loadForChat('c1', 's1');

    expect(restored?.state, PreparedTurnState.ambiguous);
    expect(restored?.clientTurnId, 't1');
  });

  test('solo reutiliza identidad para el mismo lote y configuración', () {
    final original = turn();

    expect(
      original.matchesBatch(
        text: 'mensaje privado',
        attachments: const [],
        model: 'modelo',
        profile: '',
      ),
      isTrue,
    );
    expect(
      original.matchesBatch(
        text: 'mensaje distinto',
        attachments: const [],
        model: 'modelo',
        profile: '',
      ),
      isFalse,
    );
    expect(
      original.matchesBatch(
        text: 'mensaje privado',
        attachments: const [],
        model: 'otro-modelo',
        profile: '',
      ),
      isFalse,
    );
    expect(
      original.matchesBatch(
        text: 'mensaje privado',
        attachments: const [],
        model: 'modelo',
        profile: 'otro-perfil',
      ),
      isFalse,
    );
  });

  test('conserva adjunto ausente como error sin degradar a texto', () async {
    final store = TurnOutboxStore();
    await store.save(
      turn(
        attachments: const [
          AttachmentDraft(
            type: AttachmentType.image,
            name: 'ausente.png',
            mimeType: 'image/png',
            sizeBytes: 4,
            localPath: '/no/existe/ausente.png',
          ),
        ],
      ),
    );

    final restored = await store.loadForChat('c1', 's1');
    expect(restored?.text, 'mensaje privado');
    expect(restored?.attachments, hasLength(1));
    expect(
      restored?.attachments.single.errorKind,
      AttachmentErrorKind.missingFile,
    );
  });

  test('restaura un adjunto existente', () async {
    final file = File(
      '${Directory.systemTemp.path}/hermes-outbox-${DateTime.now().microsecondsSinceEpoch}.png',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final store = TurnOutboxStore();
    await store.save(
      turn(
        text: '',
        attachments: [
          AttachmentDraft(
            type: AttachmentType.image,
            name: 'ok.png',
            mimeType: 'image/png',
            sizeBytes: 3,
            localPath: file.path,
          ),
        ],
      ),
    );

    expect((await store.loadForChat('c1', 's1'))?.attachments, hasLength(1));
  });

  test('roundtrip conserva FSM, attempt, ref y owner del adjunto', () async {
    final file = File(
      '${Directory.systemTemp.path}/hermes-outbox-fsm-${DateTime.now().microsecondsSinceEpoch}.pdf',
    );
    await file.writeAsBytes([1, 2, 3]);
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final store = TurnOutboxStore();
    await store.save(
      turn(
        attachments: [
          AttachmentDraft(
            localId: 'attachment-fsm',
            type: AttachmentType.document,
            name: 'fsm.pdf',
            mimeType: 'application/pdf',
            sizeBytes: 3,
            localPath: file.path,
            uploadState: AttachmentUploadState.attached,
            attempt: 2,
            remoteRef: '@file:.hermes/fsm.pdf',
            remoteSessionId: 'runtime-a',
            remoteTransport: AttachmentRemoteTransport.desktop,
          ),
        ],
      ),
    );

    final restored = (await store.loadForChat('c1', 's1'))!.attachments.single;
    expect(restored.localId, 'attachment-fsm');
    expect(restored.uploadState, AttachmentUploadState.attached);
    expect(restored.attempt, 2);
    expect(restored.remoteRef, '@file:.hermes/fsm.pdf');
    expect(restored.remoteSessionId, 'runtime-a');
    expect(restored.remoteTransport, AttachmentRemoteTransport.desktop);
  });

  test(
    'attached remoto sobrevive aunque ya no haga falta la copia local',
    () async {
      final store = TurnOutboxStore();
      await store.save(
        turn(
          attachments: const [
            AttachmentDraft(
              localId: 'attached-no-local',
              type: AttachmentType.document,
              name: 'remote.pdf',
              mimeType: 'application/pdf',
              sizeBytes: 3,
              localPath: '/no/existe/remote.pdf',
              uploadState: AttachmentUploadState.attached,
              attempt: 1,
              remoteRef: '@file:.hermes/remote.pdf',
              remoteSessionId: 'runtime-a',
              remoteTransport: AttachmentRemoteTransport.desktop,
            ),
          ],
        ),
      );

      final restored = await store.loadForChat('c1', 's1');
      expect(restored?.attachments.single.localId, 'attached-no-local');
    },
  );

  test('process death convierte uploading en error interrumpido', () async {
    final file = File(
      '${Directory.systemTemp.path}/hermes-outbox-uploading-${DateTime.now().microsecondsSinceEpoch}.pdf',
    );
    await file.writeAsBytes([1]);
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final store = TurnOutboxStore();
    await store.save(
      turn(
        state: PreparedTurnState.submitting,
        attachments: [
          AttachmentDraft(
            localId: 'uploading-a',
            type: AttachmentType.document,
            name: 'uploading.pdf',
            mimeType: 'application/pdf',
            sizeBytes: 1,
            localPath: file.path,
            uploadState: AttachmentUploadState.uploading,
            attempt: 4,
          ),
        ],
      ),
    );

    final restored = await store.loadForChat('c1', 's1');
    final attachment = restored!.attachments.single;
    expect(restored.state, PreparedTurnState.ambiguous);
    expect(attachment.uploadState, AttachmentUploadState.error);
    expect(attachment.attempt, 4);
    expect(attachment.errorKind, AttachmentErrorKind.interrupted);
  });

  test('prune no limpia una copia todavía referenciada por otro turno', () async {
    final cleaned = <String>[];
    final store = TurnOutboxStore(
      deletePrivateCopy: (attachment) async {
        cleaned.add(attachment.localId);
        return true;
      },
    );
    final file = File(
      '${Directory.systemTemp.path}/hermes-outbox-shared-${DateTime.now().microsecondsSinceEpoch}.pdf',
    );
    await file.writeAsBytes([1]);
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final shared = AttachmentDraft(
      localId: 'shared-outbox',
      type: AttachmentType.document,
      name: 'shared.pdf',
      mimeType: 'application/pdf',
      sizeBytes: 1,
      localPath: file.path,
    );
    final old = DateTime.now()
        .subtract(const Duration(days: 31))
        .millisecondsSinceEpoch;
    final current = turn(id: 'current', attachments: [shared]);
    await store.save(
      turn(
        id: 'old',
        updatedAtMs: old,
        attachments: [shared],
        state: PreparedTurnState.terminal,
      ),
    );
    await store.save(current);

    expect(await store.prune(), 1);
    expect(cleaned, isEmpty);
    await store.delete(current);
    expect(cleaned, ['shared-outbox']);
  });

  test('un tombstone removed deja de ser owner de la copia privada', () async {
    final cleaned = <String>[];
    final store = TurnOutboxStore(
      deletePrivateCopy: (attachment) async {
        cleaned.add(attachment.localId);
        return true;
      },
    );
    const pending = AttachmentDraft(
      localId: 'removed-owner',
      type: AttachmentType.document,
      name: 'removed.pdf',
      mimeType: 'application/pdf',
      sizeBytes: 1,
      localPath: '/private/removed.pdf',
    );
    await store.save(turn(attachments: const [pending]));

    await store.save(
      turn(
        attachments: [
          pending.copyWith(uploadState: AttachmentUploadState.removed),
        ],
      ),
    );

    expect(cleaned, ['removed-owner']);
  });

  test(
    'poda conserva activos antiguos y payload corrupto falla cerrado',
    () async {
      final store = TurnOutboxStore();
      final old = DateTime.now()
          .subtract(const Duration(days: 31))
          .millisecondsSinceEpoch;
      await store.save(turn(updatedAtMs: old));
      expect(await store.prune(), 0);
      expect((await store.loadForChat('c1', 's1'))?.clientTurnId, 't1');

      secure['chat_turn_outbox_v1'] = '{no-json';
      await expectLater(
        store.loadForChat('c1', 's1'),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('limpia por sesión y conexión sin tocar otros lotes', () async {
    final store = TurnOutboxStore();
    await store.save(turn(connection: 'c1', session: 's1', id: 't1'));
    await store.save(turn(connection: 'c1', session: 's2', id: 't2'));
    await store.save(turn(connection: 'c2', session: 's1', id: 't3'));

    expect(await store.deleteForChat('c1', 's1'), 1);
    expect(await store.loadForChat('c1', 's1'), isNull);
    expect((await store.loadForChat('c1', 's2'))?.clientTurnId, 't2');
    expect(await store.deleteForConnection('c1'), 1);
    expect(await store.loadForChat('c1', 's2'), isNull);
    expect((await store.loadForChat('c2', 's1'))?.clientTurnId, 't3');
  });

  test(
    'save outbox admitido antes de deleteForChat no resucita turno',
    () async {
      final store = TurnOutboxStore();
      final release = Completer<void>();
      final blocker = LocalConversationCleanupFence.write(
        connectionId: 'other',
        operation: () => release.future,
      );
      final saving = store.save(
        turn(connection: 'ordered', session: 'session', profile: 'profile'),
      );
      await store.deleteForChat('ordered', 'session', profile: 'profile');
      release.complete();
      await blocker;
      await saving;
      expect(
        await store.loadForChat('ordered', 'session', profile: 'profile'),
        isNull,
      );
    },
  );

  test('diferencial outbox conserva orden con IO transcript ajeno', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final args =
                (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
            if (call.method == 'read' &&
                (args['key'] as String).startsWith('hermes.transcript.v3.')) {
              if (!entered.isCompleted) entered.complete();
              await release.future;
            }
            switch (call.method) {
              case 'write':
                secure[args['key'] as String] = args['value'] as String;
                return null;
              case 'read':
                return secure[args['key'] as String];
              case 'delete':
                secure.remove(args['key'] as String);
                return null;
              case 'readAll':
                return Map<String, String>.from(secure);
            }
            return null;
          },
        );
    final store = TurnOutboxStore();
    final transcript = LocalTranscriptStore.saveFromNewestFirst(
      'unrelated',
      'session',
      const [
        {'role': 'assistant', 'content': 'unrelated'},
      ],
    );
    await entered.future;
    final saving = store.save(
      turn(connection: 'ordered', session: 'session', profile: 'profile'),
    );
    await store.deleteForChat('ordered', 'session', profile: 'profile');
    release.complete();
    await transcript;
    await saving;
    expect(
      await store.loadForChat('ordered', 'session', profile: 'profile'),
      isNull,
    );
  });

  test('diagnóstico de outbox solo devuelve contadores y edad', () async {
    final store = TurnOutboxStore();
    final older = DateTime.now()
        .subtract(const Duration(hours: 3))
        .millisecondsSinceEpoch;
    await store.save(
      turn(
        id: 'client-turn-private',
        text: 'prompt privado',
        state: PreparedTurnState.ambiguous,
        updatedAtMs: older,
      ),
    );
    await store.save(
      turn(
        id: 'client-turn-private-2',
        text: 'otra conversación privada',
        state: PreparedTurnState.prepared,
      ),
    );

    final summary = await store.diagnosticSummary();

    expect(summary.counts[PreparedTurnState.ambiguous], 1);
    expect(summary.counts[PreparedTurnState.prepared], 1);
    expect(summary.oldestPendingUpdatedAtMs, older);
    expect(summary.toString(), isNot(contains('prompt privado')));
    expect(summary.toString(), isNot(contains('client-turn-private')));
  });
}
