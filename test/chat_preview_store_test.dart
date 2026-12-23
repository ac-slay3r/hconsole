import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/chat_preview_store.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final secure = <String, String>{};
  String? delayedWriteKey;
  Completer<void>? heldWrite;
  Completer<void>? writeStarted;
  Completer<void>? heldDelete;
  Completer<void>? deleteStarted;
  Completer<void>? heldRead;
  Completer<void>? readStarted;
  var writes = 0;
  var failReads = false;
  var failWrites = false;
  var failDeletes = false;

  setUp(() {
    ChatPreviewStore.resetForTesting();
    secure.clear();
    delayedWriteKey = null;
    heldWrite = null;
    writeStarted = null;
    heldDelete = null;
    deleteStarted = null;
    heldRead = null;
    readStarted = null;
    writes = 0;
    failReads = false;
    failWrites = false;
    failDeletes = false;
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final args =
                (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
            final key = args['key'] as String?;
            switch (call.method) {
              case 'write':
                writes++;
                if (failWrites) throw PlatformException(code: 'write-failed');
                final writeGate = heldWrite;
                heldWrite = null;
                if (writeGate != null) {
                  writeStarted?.complete();
                  await writeGate.future;
                }
                if (key == delayedWriteKey) {
                  await Future<void>.delayed(const Duration(milliseconds: 20));
                }
                secure[key!] = args['value'] as String;
                return null;
              case 'read':
                if (failReads) throw PlatformException(code: 'read-failed');
                final value = secure[key];
                final gate = heldRead;
                heldRead = null;
                if (gate != null) {
                  readStarted?.complete();
                  await gate.future;
                }
                return value;
              case 'readAll':
                return Map<String, String>.from(secure);
              case 'delete':
                if (failDeletes) {
                  throw PlatformException(code: 'delete-failed');
                }
                final deleteGate = heldDelete;
                heldDelete = null;
                if (deleteGate != null) {
                  deleteStarted?.complete();
                  await deleteGate.future;
                }
                secure.remove(key);
                return null;
            }
            return null;
          },
        );
  });

  const scope = ChatPreviewScope(
    connectionId: 'conn-a',
    profile: 'profile-a',
    sessionId: 'session-a',
  );

  Map<String, dynamic> row(int id, {String text = 'message'}) => {
    'role': id.isEven ? 'assistant' : 'user',
    'content': '$text $id',
    'message_id': 'm-$id',
    'timestamp': id,
    'tool_calls': const ['must-not-persist'],
    'attachment': {'url': 'https://token@example.invalid'},
  };

  test(
    'writes bounded encrypted render previews and reads them back',
    () async {
      await ChatPreviewStore.save(
        scope,
        List.generate(101, (index) => row(index)),
      );

      expect(secure.keys, hasLength(1));
      final raw = secure.values.single;
      final envelope = jsonDecode(raw) as Map<String, dynamic>;
      expect(utf8.encode(raw).length, lessThanOrEqualTo(96 * 1024));
      expect(envelope['version'], 1);
      expect(envelope['messages'], isA<List>());
      expect(raw, isNot(contains('must-not-persist')));
      expect(raw, isNot(contains('token@example.invalid')));

      final saved = await ChatPreviewStore.load(scope);
      expect(saved.messages, hasLength(100));
      expect(saved.messages.first['message_id'], 'm-1');
      expect(saved.messages.last['message_id'], 'm-100');
    },
  );

  test(
    'complete near-cap envelope remains within the encrypted session bound',
    () async {
      final rows = <Map<String, dynamic>>[
        for (var i = 0; i < 23; i++)
          {
            'role': 'assistant',
            'content': 'x' * 4096,
            'message_id': 'boundary-$i',
          },
        {'role': 'assistant', 'content': '', 'message_id': 'boundary-last'},
      ];
      final remaining = 96 * 1024 - 16 - utf8.encode(jsonEncode(rows)).length;
      expect(remaining, inInclusiveRange(1, 4096));
      rows.last['content'] = 'y' * remaining;
      expect(utf8.encode(jsonEncode(rows)).length, 98288);
      await ChatPreviewStore.save(scope, rows);

      final raw = secure[ChatPreviewStore.debugKeyFor(scope)]!;
      final bytes = utf8.encode(raw).length;
      expect(bytes, greaterThan(80 * 1024));
      expect(bytes, lessThanOrEqualTo(96 * 1024));
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded['messages'], isNotEmpty);
      expect(decoded['messages'], isA<List>());
      expect((await ChatPreviewStore.load(scope)).messages, isNotEmpty);
    },
  );

  test(
    'escaped Unicode keeps the maximal suffix at the exact envelope cap',
    () async {
      final rows = [
        for (var i = 0; i < 12; i++)
          {
            'role': 'assistant',
            'content': '😀漢"\\\n' * 610,
            'message_id': '边界-$i',
          },
        {'role': 'assistant', 'content': '', 'message_id': 'last'},
      ];
      final emptyTail = jsonEncode({
        'version': 1,
        'saved_at_ms': DateTime.now().millisecondsSinceEpoch,
        'messages': rows,
      });
      final remaining = 96 * 1024 - utf8.encode(emptyTail).length;
      expect(remaining, inInclusiveRange(1, 4095));
      rows.last['content'] = 'x' * remaining;
      await ChatPreviewStore.save(scope, rows);
      expect(utf8.encode(secure.values.single), hasLength(96 * 1024));
      expect((await ChatPreviewStore.load(scope)).messages, rows);

      rows.last['content'] = 'x' * (remaining + 1);
      await ChatPreviewStore.save(scope, rows);
      expect(
        jsonDecode(secure.values.single)['messages'],
        rows.skip(1).toList(),
      );
      expect(
        (await ChatPreviewStore.load(scope)).messages,
        rows.skip(1).toList(),
      );
    },
  );

  test('clipping at a UTF-16 boundary never splits a surrogate pair', () async {
    final prefix = 'x' * 4095;
    await ChatPreviewStore.save(scope, [
      {...row(1), 'content': '$prefix😀tail'},
      {...row(2), 'content': '${'x' * 4094}😀tail'},
    ]);
    final messages = (await ChatPreviewStore.load(scope)).messages;
    expect(messages.first['content'], '$prefix…');
    expect(messages.last['content'], '${'x' * 4094}😀…');
  });

  ChatPreviewScope other(int i) => ChatPreviewScope(
    connectionId: scope.connectionId,
    profile: scope.profile,
    sessionId: 'other-$i',
  );

  final largeRows = [for (var i = 0; i < 23; i++) row(i, text: 'x' * 4096)];

  Future<void> fillPreviewCache() async {
    await ChatPreviewStore.save(scope, largeRows);
    final oldest = ChatPreviewStore.debugKeyFor(scope);
    final raw = secure[oldest]!;
    secure[oldest] = jsonEncode({...jsonDecode(raw) as Map, 'saved_at_ms': 1});
    // Other engines have filled the remaining space with valid previews.
    for (var i = 1; i < 10; i++) {
      secure[ChatPreviewStore.debugKeyFor(other(i))] = raw;
    }
  }

  test('an unchanged save retries failed oldest-first eviction', () async {
    await fillPreviewCache();
    failDeletes = true;
    await ChatPreviewStore.save(other(10), largeRows);
    expect(secure, hasLength(11));
    failDeletes = false;
    await ChatPreviewStore.save(other(10), largeRows);
    expect(secure, hasLength(10));
    expect(secure.containsKey(ChatPreviewStore.debugKeyFor(scope)), isFalse);
    expect(writes, 2);
  });

  test('eviction cannot cancel a queued first save after restart', () async {
    await fillPreviewCache();
    ChatPreviewStore.resetForTesting();
    final filling = ChatPreviewStore.save(other(10), largeRows);
    final pending = ChatPreviewStore.save(scope, [row(100)]);
    await Future.wait([filling, pending]);
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-100',
    );
  });

  test(
    'global bound evicts the oldest saved preview without touching the newest',
    () async {
      final largeText = List<String>.filled(4096, 'x').join();
      final scopes = <ChatPreviewScope>[];
      for (var index = 0; index < 12; index++) {
        final candidate = ChatPreviewScope(
          connectionId: 'global-conn-$index',
          profile: 'profile-a',
          sessionId: 'global-session-$index',
        );
        scopes.add(candidate);
        await ChatPreviewStore.save(candidate, [
          for (var message = 0; message < 100; message++)
            {
              'role': 'assistant',
              'content': '$largeText-$index-$message',
              'message_id': 'global-$index-$message',
            },
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }

      final storedBytes = secure.entries
          .where((entry) => entry.key.startsWith('hermes.chat-preview.v1.'))
          .fold<int>(0, (sum, entry) => sum + utf8.encode(entry.value).length);
      expect(storedBytes, lessThanOrEqualTo(1024 * 1024));
      expect((await ChatPreviewStore.load(scopes.first)).isEmpty, isTrue);
      expect((await ChatPreviewStore.load(scopes.last)).isEmpty, isFalse);
    },
  );

  test(
    'dedupes canonical identity and accepts newer render metadata',
    () async {
      await ChatPreviewStore.save(scope, [
        row(1, text: 'old'),
        {...row(1, text: 'new'), 'display_kind': 'process_complete'},
      ]);

      final saved = await ChatPreviewStore.load(scope);
      expect(saved.messages, hasLength(1));
      expect(saved.messages.single['content'], 'new 1');
      expect(saved.messages.single['display_kind'], 'process_complete');
    },
  );

  test(
    'only skips an exact persisted projection, ignoring save time',
    () async {
      final key = ChatPreviewStore.debugKeyFor(scope);
      await ChatPreviewStore.save(scope, [row(1), row(2), row(1, text: 'new')]);
      final original = secure[key]!;
      final envelope = jsonDecode(original) as Map<String, dynamic>;
      expect(envelope.keys, ['version', 'saved_at_ms', 'messages']);
      expect(envelope['saved_at_ms'], isA<int>());
      expect((envelope['messages'] as List).map((r) => r['content']), [
        'new 1',
        'message 2',
      ]);
      // Another engine saved identical rows at a different time.
      final persisted = jsonEncode({...envelope, 'saved_at_ms': 1234567890123});
      secure[key] = persisted;
      final rows = [row(1, text: 'new'), row(2)..remove('attachment')];
      await ChatPreviewStore.save(scope, rows);
      expect(writes, 1);
      expect(secure[key], persisted);

      rows.last['display_kind'] = 'process_complete';
      await ChatPreviewStore.save(scope, rows);
      expect(writes, 2);
      final updated = secure[key]!;
      expect(updated, contains('process_complete'));
      // A stale in-memory match cannot hide external replacement or removal.
      secure[key] = original;
      await ChatPreviewStore.save(scope, rows);
      expect(secure[key], contains('process_complete'));
      secure.remove(key);
      await ChatPreviewStore.save(scope, rows);
      expect(secure[key], contains('process_complete'));
      expect(writes, 4);
    },
  );

  test('a failed comparison still writes and failed writes retry', () async {
    await ChatPreviewStore.save(scope, [row(1)]);
    failReads = true;
    await ChatPreviewStore.save(scope, [row(2)]);
    failReads = false;
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-2',
    );
    failWrites = true;
    await ChatPreviewStore.save(scope, [row(3)]);
    failWrites = false;
    await ChatPreviewStore.save(scope, [row(3)]);
    expect(writes, 4);
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-3',
    );
    await ChatPreviewStore.save(scope, [row(3)]);
    expect(writes, 4);
  });

  test('cleanup during a comparison prevents a stale write', () async {
    await ChatPreviewStore.save(scope, [row(1)]);
    final snapshot = await ChatPreviewStore.load(scope);
    final release = heldRead = Completer<void>();
    readStarted = Completer<void>();
    final pending = ChatPreviewStore.save(scope, [row(2)]);
    await readStarted!.future;
    final cleanup = ChatPreviewStore.deleteForSession(scope.sessionId);
    expect(ChatPreviewStore.isCurrent(scope, snapshot), isFalse);
    release.complete();
    await Future.wait([pending, cleanup]);
    expect(writes, 1);
    expect(secure, isEmpty);
    await ChatPreviewStore.save(scope, [row(1)]);
    expect(writes, 2);
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-1',
    );
  });

  test('a lazy older projection cannot supersede a newer save', () async {
    late Future<void> newer;
    Iterable<Map<String, dynamic>> older() sync* {
      newer = ChatPreviewStore.save(scope, [row(2)]);
      yield row(1);
    }

    await ChatPreviewStore.save(scope, older());
    await newer;
    expect(writes, 1);
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-2',
    );
  });

  test('an unencodable preview does not poison the next save', () async {
    await ChatPreviewStore.save(scope, [row(1)]);
    await ChatPreviewStore.save(scope, [
      {...row(2), 'timestamp': double.nan},
    ]);
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-1',
    );
    await ChatPreviewStore.save(scope, [row(2)]);
    expect(
      (await ChatPreviewStore.load(scope)).messages.single['message_id'],
      'm-2',
    );
  });

  test(
    'oversized text is clipped and a storage failure stays non-fatal',
    () async {
      await ChatPreviewStore.save(scope, [
        {...row(1), 'content': List.filled(200000, 'x').join()},
      ]);
      final saved = await ChatPreviewStore.load(scope);
      expect(saved.messages.single['content'].length, lessThan(200000));

      failWrites = true;
      await expectLater(ChatPreviewStore.save(scope, [row(2)]), completes);
    },
  );

  test(
    'delete fences a late save so a removed scope cannot resurrect',
    () async {
      delayedWriteKey = ChatPreviewStore.debugKeyFor(scope);
      final lateSave = ChatPreviewStore.save(scope, [row(1)]);
      await Future<void>.delayed(Duration.zero);
      await ChatPreviewStore.clear(scope);
      await lateSave;

      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
    },
  );

  test(
    'rejects rows without canonical identity or private render state',
    () async {
      await ChatPreviewStore.save(scope, [
        {'role': 'assistant', 'content': 'anonymous'},
        {...row(1), '_pipeline': true},
        row(2),
      ]);

      final saved = await ChatPreviewStore.load(scope);
      expect(saved.messages.map((message) => message['message_id']), ['m-2']);
    },
  );

  test(
    'empty accepted projection retires the prior encrypted preview',
    () async {
      await ChatPreviewStore.save(scope, [row(1)]);
      await ChatPreviewStore.save(scope, const []);

      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
    },
  );

  test(
    'profile cleanup fences a first write not yet visible to readAll',
    () async {
      delayedWriteKey = ChatPreviewStore.debugKeyFor(scope);
      final pending = ChatPreviewStore.save(scope, [row(1)]);
      await Future<void>.delayed(Duration.zero);

      await ChatPreviewStore.deleteForProfile('conn-a', 'profile-a');
      await pending;

      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
    },
  );

  test('scope clear fences a held secure read before it can publish', () async {
    await ChatPreviewStore.save(scope, [row(1)]);
    heldRead = Completer<void>();
    readStarted = Completer<void>();
    final release = heldRead!;
    final pending = ChatPreviewStore.load(scope);
    await readStarted!.future;

    var clearFinished = false;
    final clear = ChatPreviewStore.clear(
      scope,
    ).whenComplete(() => clearFinished = true);
    await Future<void>.delayed(Duration.zero);
    expect(clearFinished, isFalse);
    release.complete();

    await clear;

    expect((await pending).isEmpty, isTrue);
  });

  test(
    'newer publication wins when an older secure write finishes last',
    () async {
      delayedWriteKey = ChatPreviewStore.debugKeyFor(scope);
      final older = ChatPreviewStore.save(scope, [row(1, text: 'old')]);
      await Future<void>.delayed(Duration.zero);
      await ChatPreviewStore.save(scope, [row(1, text: 'new')]);
      await older;

      expect(
        (await ChatPreviewStore.load(scope)).messages.single['content'],
        'new 1',
      );
    },
  );

  test(
    'keeps integer canonical row identities through a safe round trip',
    () async {
      await ChatPreviewStore.save(scope, [
        {'row_id': 1, 'role': 'user', 'content': 'one'},
        {'row_id': 2, 'role': 'assistant', 'content': 'two'},
      ]);

      final saved = await ChatPreviewStore.load(scope);
      expect(saved.messages.map((row) => row['row_id']), [1, 2]);
    },
  );

  test('keeps desktop canonical aliases through a safe round trip', () async {
    await ChatPreviewStore.save(scope, [
      {
        '_desktopMessageId': 'desktop-message-1',
        '_desktopRowId': 7,
        'role': 'assistant',
        'content': 'alias-only',
      },
    ]);

    final saved = await ChatPreviewStore.load(scope);
    expect(saved.messages, hasLength(1));
    expect(saved.messages.single['_desktopMessageId'], 'desktop-message-1');
    expect(saved.messages.single['_desktopRowId'], 7);
  });

  test('confirmed profile deletion removes matching preview owners', () async {
    await ChatPreviewStore.save(scope, [row(1)]);
    final dashboard = DashboardClient(
      host: 'fixture.invalid',
      useHttps: true,
      manualToken: 'fixture',
      connectionId: scope.connectionId,
      httpClientOverride: MockClient((_) async => http.Response('', 204)),
    );

    await dashboard.deleteProfile('profile-a');

    expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
  });

  test(
    'remote session deletion clears preview after draft cleanup fails',
    () async {
      await ChatPreviewStore.save(scope, [row(1)]);
      SharedPreferences.setMockInitialValues({});
      TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (call) async {
              final args =
                  (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
              final key = args['key'] as String?;
              if (call.method == 'read' &&
                  key?.startsWith('chat_draft_v3.') == true) {
                throw PlatformException(code: 'draft-read-failed');
              }
              switch (call.method) {
                case 'read':
                  return secure[key];
                case 'readAll':
                  return Map<String, String>.from(secure);
                case 'write':
                  secure[key!] = args['value'] as String;
                  return null;
                case 'delete':
                  secure.remove(key);
                  return null;
              }
              return null;
            },
          );
      final api = ApiClient(
        baseUrl: 'https://fixture.invalid',
        apiKey: 'fixture',
        connectionId: scope.connectionId,
        httpClient: MockClient(
          (_) async => http.Response('{"deleted":true}', 200),
        ),
      );

      expect(
        await api.deleteSession('session-a', profile: 'profile-a'),
        isTrue,
      );
      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
    },
  );

  test('completed cleanup never exposes a stale held write', () async {
    heldWrite = Completer<void>();
    writeStarted = Completer<void>();
    final releaseWrite = heldWrite!;
    final staleSave = ChatPreviewStore.save(scope, [row(1, text: 'private')]);
    await writeStarted!.future;

    final cleanup = ChatPreviewStore.deleteForProfile(
      scope.connectionId,
      scope.profile,
    );
    await Future<void>.delayed(Duration.zero);
    releaseWrite.complete();
    await Future.wait([staleSave, cleanup]);

    final snapshot = await ChatPreviewStore.load(scope);
    expect(snapshot.messages, isEmpty);
  });

  test('a queued empty delete cannot erase a later accepted preview', () async {
    await ChatPreviewStore.save(scope, [row(1, text: 'seed')]);
    heldDelete = Completer<void>();
    deleteStarted = Completer<void>();
    final releaseDelete = heldDelete!;
    final staleEmpty = ChatPreviewStore.save(scope, const []);
    await deleteStarted!.future;

    final validLater = ChatPreviewStore.save(scope, [
      row(1, text: 'valid-later'),
    ]);
    releaseDelete.complete();
    await Future.wait([staleEmpty, validLater]);

    expect(
      (await ChatPreviewStore.load(scope)).messages.single['content'],
      'valid-later 1',
    );
  });

  test(
    'profile cleanup waits for a held native write then deletes raw storage',
    () async {
      heldWrite = Completer<void>();
      writeStarted = Completer<void>();
      final releaseWrite = heldWrite!;
      final pendingSave = ChatPreviewStore.save(scope, [
        row(1, text: 'private'),
      ]);
      await writeStarted!.future;

      var cleanupFinished = false;
      final cleanup = ChatPreviewStore.deleteForProfile(
        scope.connectionId,
        scope.profile,
      ).whenComplete(() => cleanupFinished = true);
      await Future<void>.delayed(Duration.zero);
      expect(cleanupFinished, isFalse);

      releaseWrite.complete();
      await Future.wait([pendingSave, cleanup]);
      expect(secure.containsKey(ChatPreviewStore.debugKeyFor(scope)), isFalse);
      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
    },
  );

  test(
    'profile cleanup preserves a preview admitted after its cleanup barrier',
    () async {
      heldWrite = Completer<void>();
      writeStarted = Completer<void>();
      final releaseWrite = heldWrite!;
      final oldSave = ChatPreviewStore.save(scope, [
        row(1, text: 'old-private'),
      ]);
      await writeStarted!.future;

      final cleanup = ChatPreviewStore.deleteForProfile(
        scope.connectionId,
        scope.profile,
      );
      final validLater = ChatPreviewStore.save(scope, [
        row(2, text: 'later-valid'),
      ]);
      releaseWrite.complete();

      await Future.wait([oldSave, cleanup, validLater]);
      expect(
        (await ChatPreviewStore.load(scope)).messages.single['content'],
        'later-valid 2',
      );
    },
  );

  test(
    'scope cleanup preserves a preview admitted after its cleanup barrier',
    () async {
      heldWrite = Completer<void>();
      writeStarted = Completer<void>();
      final releaseWrite = heldWrite!;
      final oldSave = ChatPreviewStore.save(scope, [
        row(1, text: 'old-private'),
      ]);
      await writeStarted!.future;

      final cleanup = ChatPreviewStore.clear(scope);
      final validLater = ChatPreviewStore.save(scope, [
        row(2, text: 'later-valid'),
      ]);
      releaseWrite.complete();

      await Future.wait([oldSave, cleanup, validLater]);
      expect(
        (await ChatPreviewStore.load(scope)).messages.single['content'],
        'later-valid 2',
      );
    },
  );

  test(
    'connection cleanup preserves a preview admitted after its cleanup barrier',
    () async {
      heldWrite = Completer<void>();
      writeStarted = Completer<void>();
      final releaseWrite = heldWrite!;
      final oldSave = ChatPreviewStore.save(scope, [
        row(1, text: 'old-private'),
      ]);
      await writeStarted!.future;

      final cleanup = ChatPreviewStore.deleteForConnection(scope.connectionId);
      final validLater = ChatPreviewStore.save(scope, [
        row(2, text: 'later-valid'),
      ]);
      releaseWrite.complete();

      await Future.wait([oldSave, cleanup, validLater]);
      expect(
        (await ChatPreviewStore.load(scope)).messages.single['content'],
        'later-valid 2',
      );
    },
  );

  test(
    'session cleanup preserves a preview admitted after its cleanup barrier',
    () async {
      heldWrite = Completer<void>();
      writeStarted = Completer<void>();
      final releaseWrite = heldWrite!;
      final oldSave = ChatPreviewStore.save(scope, [
        row(1, text: 'old-private'),
      ]);
      await writeStarted!.future;

      final cleanup = ChatPreviewStore.deleteForSession(scope.sessionId);
      final validLater = ChatPreviewStore.save(scope, [
        row(2, text: 'later-valid'),
      ]);
      releaseWrite.complete();

      await Future.wait([oldSave, cleanup, validLater]);
      expect(
        (await ChatPreviewStore.load(scope)).messages.single['content'],
        'later-valid 2',
      );
    },
  );

  test(
    'profile cleanup keeps the same profile on a neighboring connection',
    () async {
      const neighboring = ChatPreviewScope(
        connectionId: 'conn-b',
        profile: 'profile-a',
        sessionId: 'session-b',
      );
      await ChatPreviewStore.save(scope, [row(1, text: 'remove')]);
      await ChatPreviewStore.save(neighboring, [row(2, text: 'keep')]);

      await ChatPreviewStore.deleteForProfile(
        scope.connectionId,
        scope.profile,
      );
      ChatPreviewStore.resetForTesting(); // Simulated process recreation.

      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
      expect(
        (await ChatPreviewStore.load(neighboring)).messages.single['content'],
        'keep 2',
      );
    },
  );

  test(
    'failed physical profile cleanup is reported and does not poison FIFO',
    () async {
      await ChatPreviewStore.save(scope, [row(1, text: 'private')]);
      final key = ChatPreviewStore.debugKeyFor(scope);
      failDeletes = true;

      await expectLater(
        ChatPreviewStore.deleteForProfile(scope.connectionId, scope.profile),
        throwsA(isA<PlatformException>()),
      );
      expect(secure.containsKey(key), isTrue);
      expect((await ChatPreviewStore.load(scope)).messages, isNotEmpty);

      failDeletes = false;
      await ChatPreviewStore.deleteForProfile(
        scope.connectionId,
        scope.profile,
      );
      expect(secure.containsKey(key), isFalse);
      expect((await ChatPreviewStore.load(scope)).isEmpty, isTrue);
    },
  );
}
