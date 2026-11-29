import 'dart:async';

// Provided by the pinned flutter_test SDK.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/notifications/background_listener.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/utils/private_http_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _a = 'a.example';
const _b = 'b.example';
const _token = 'fixture-token-1';
const _rotated = 'fixture-token-2';

class _StalledRunsClient extends http.BaseClient {
  int requests = 0;
  int aborts = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests++;
    final body = StreamController<List<int>>();
    final abort = (request as http.AbortableRequest).abortTrigger!;
    unawaited(
      abort.then((_) {
        aborts++;
        body.addError(http.RequestAbortedException(request.url));
        unawaited(body.close());
      }),
    );
    return http.StreamedResponse(body.stream, 200);
  }
}

SavedConnection _connection(String host) => SavedConnection(
  id: 'saved',
  label: 'Test gateway',
  host: host,
  port: 443,
  useHttps: true,
  apiKey: '',
);

WatchedRun _watch(String host) => WatchedRun(
  connId: 'saved',
  base: 'https://$host',
  runId: 'run-1',
  prompt: '',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ConnectionManager manager;
  late List<http.Request> requests;
  late MockClient client;
  late int reads;
  late Map<String, String> secureValues;
  Future<void> Function()? afterKeyWrite;
  const secureChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    secureValues = {};
    afterKeyWrite = null;
    messenger.setMockMethodCallHandler(secureChannel, (call) async {
      final args = (call.arguments as Map).cast<String, dynamic>();
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return secureValues[key];
        case 'write':
          secureValues[key!] = args['value'] as String;
          if (key == 'api_key_saved') await afterKeyWrite?.call();
        case 'delete':
          secureValues.remove(key);
      }
      return null;
    });
    manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    await manager.upsertConnection(_connection(_a).copyWith(apiKey: _token));
    reads = 0;
    requests = [];
    client = MockClient((request) async {
      requests.add(request);
      return http.Response('{"status":"running"}', 200);
    });
  });
  tearDown(() {
    client.close();
    manager.dispose();
    messenger.setMockMethodCallHandler(secureChannel, null);
  });

  Future<http.Response?> poll({
    String host = _a,
    Future<String?> Function()? afterRead,
  }) => pollBackgroundRunStatus(
    _watch(host),
    client: client,
    readApiKey: (id) {
      reads++;
      if (afterRead != null) return afterRead();
      return SecureStorage().readApiKey(id);
    },
  );

  test(
    'replaced endpoint retires a watch before reading any credential',
    () async {
      await manager.upsertConnection(
        _connection(_b).copyWith(apiKey: _rotated),
      );
      expect(await poll(), isNull);
      expect(reads, 0);
      expect(requests, isEmpty);
    },
  );

  test(
    'deleted endpoint retires a watch without reading any credential',
    () async {
      await manager.deleteConnection('saved');
      expect(await poll(), isNull);
      expect(reads, 0);
      expect(requests, isEmpty);
    },
  );

  test(
    'a 20-watch backlog makes four GETs per pass without starvation',
    () async {
      final lane = BackgroundRunPollLane();
      final runs = [
        for (var i = 0; i < 20; i++)
          WatchedRun(
            connId: 'saved',
            base: 'https://$_a',
            runId: 'run-$i',
            prompt: '',
          ),
      ];
      for (var i = 0; i < 5; i++) {
        final batch = await lane
            .poll(runs, client: client, readApiKey: (_) async => _token)
            .toList();
        expect(batch, hasLength(4));
        expect(batch.every((item) => item.response?.statusCode == 200), isTrue);
        expect(requests, hasLength(4 * (i + 1)));
      }
      expect(
        requests.map((r) => r.url.pathSegments.last),
        runs.map((r) => r.runId),
      );
    },
  );

  test('four stalled response bodies yield at 16 seconds and abort', () {
    fakeAsync((clock) {
      final stalled = _StalledRunsClient();
      final lane = BackgroundRunPollLane();
      final runs = [
        for (var i = 0; i < 5; i++)
          WatchedRun(
            connId: 'saved',
            base: 'https://$_a',
            runId: 'stall-$i',
            prompt: '',
          ),
      ];
      int? completed;
      lane
          .poll(runs, client: stalled, readApiKey: (_) async => _token)
          .toList()
          .then((batch) {
            completed = batch.length;
            expect(batch.every((item) => item.retry), isTrue);
          });
      clock.elapse(const Duration(seconds: 15, milliseconds: 999));
      expect(stalled.requests, 4);
      expect(stalled.aborts, 3);
      expect(completed, isNull);
      clock.elapse(const Duration(milliseconds: 1));
      expect(stalled.aborts, 4);
      expect(completed, 4);
    });
  });

  test('a credential read resolving after the deadline cannot dispatch', () {
    fakeAsync((clock) {
      final key = Completer<String>();
      var finished = false;
      BackgroundRunPollLane()
          .poll(
            [_watch(_a)],
            client: client,
            readApiKey: (_) {
              reads++;
              return key.future;
            },
          )
          .toList()
          .then((batch) {
            finished = true;
            expect(batch.single.retry, isTrue);
          });
      clock.elapse(const Duration(seconds: 4));
      expect(finished, isTrue);
      expect(reads, 1);
      key.complete(_token);
      clock.flushMicrotasks();
      expect(requests, isEmpty);
    });
  });

  test(
    'stopping during a run read drops the result and later requests',
    () async {
      final fence = ForegroundTaskStopFence();
      final started = Completer<void>();
      final finish = Completer<http.Response>();
      final held = MockClient((request) {
        requests.add(request);
        if (!started.isCompleted) started.complete();
        return finish.future;
      });
      addTearDown(held.close);
      final batch = BackgroundRunPollLane()
          .poll(
            [
              _watch(_a),
              const WatchedRun(
                connId: 'saved',
                base: 'https://$_a',
                runId: 'second',
                prompt: '',
              ),
            ],
            client: held,
            readApiKey: (_) async => _token,
            canContinue: () => fence.allowsUpdate,
          )
          .toList();
      await started.future;
      fence.requestStop();
      finish.complete(http.Response('{"status":"completed"}', 200));
      expect(await batch, isEmpty);
      expect(requests, hasLength(1));
    },
  );

  test('same-backend rotation uses the replacement credential', () async {
    await manager.updateApiKey('saved', _rotated);
    expect((await poll())?.statusCode, 200);
    expect(reads, 1);
    expect(requests.single.url, Uri.parse('https://a.example/v1/runs/run-1'));
    expect(requests.single.headers['Authorization'], 'Bearer $_rotated');
  });

  test('endpoint-only edit cannot reassign the retained credential', () async {
    await manager.upsertConnection(_connection(_b));
    expect(await poll(host: _b), isNull);
    expect(reads, 0);
    expect(requests, isEmpty);
  });

  test(
    'pending write blocks the old endpoint before reading the new key',
    () async {
      final replaced = Completer<void>();
      final resumeEdit = Completer<void>();
      afterKeyWrite = () async {
        replaced.complete();
        await resumeEdit.future;
      };
      final edit = manager.upsertConnection(
        _connection(_b).copyWith(apiKey: _rotated),
      );
      await replaced.future;
      try {
        expect(manager.getConnections().single.host, _a);
        expect(secureValues['api_key_saved'], _rotated);
        await expectLater(poll(), throwsA(isA<Exception>()));
        expect(reads, 0);
        expect(requests, isEmpty);
      } finally {
        resumeEdit.complete();
        await edit;
      }
      expect(await poll(), isNull);
    },
  );

  test(
    'rotation during credential load defers the poll until the next tick',
    () async {
      await expectLater(
        poll(
          afterRead: () async {
            await manager.updateApiKey('saved', _rotated);
            return _token;
          },
        ),
        throwsA(isA<Exception>()),
      );
      expect(requests, isEmpty);
      expect((await poll())?.statusCode, 200);
      expect(requests.single.headers['Authorization'], 'Bearer $_rotated');
    },
  );

  test(
    'an interrupted edit remains fenced after reopening the manager',
    () async {
      afterKeyWrite = () async => throw PlatformException(code: 'interrupted');
      await expectLater(
        manager.upsertConnection(_connection(_b).copyWith(apiKey: _rotated)),
        throwsA(isA<PlatformException>()),
      );
      manager.dispose();
      manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      expect(manager.getConnections().single.host, _a);
      await expectLater(poll(), throwsA(isA<Exception>()));
      expect(reads, 0);
      expect(requests, isEmpty);

      // Re-entering the correct key for the still-saved backend repairs the fence.
      afterKeyWrite = null;
      await manager.updateApiKey('saved', _token);
      expect((await poll())?.statusCode, 200);
      expect(requests.single.headers['Authorization'], 'Bearer $_token');
    },
  );

  test('a watch cannot add a different base path on the same origin', () async {
    expect(await poll(host: '$_a/Other'), isNull);
    expect(reads, 0);
    expect(requests, isEmpty);
  });

  test(
    'a run-status redirect cannot send the credential to another path',
    () async {
      final redirecting = PrivateHttpClient(
        MockClient((request) async {
          requests.add(request);
          if (requests.length == 1) {
            return http.Response(
              '',
              302,
              headers: {'location': '/other-gateway'},
            );
          }
          return http.Response('', 200);
        }),
      );
      addTearDown(redirecting.close);
      final result = await pollBackgroundRunStatus(
        _watch(_a),
        client: redirecting,
        readApiKey: SecureStorage().readApiKey,
      );
      expect(result?.statusCode, 302);
      expect(requests, hasLength(1));
    },
  );

  test(
    'endpoint edit during credential load cannot dispatch a request',
    () async {
      expect(
        await poll(
          afterRead: () async {
            await manager.upsertConnection(
              _connection(_b).copyWith(apiKey: _rotated),
            );
            return _rotated;
          },
        ),
        isNull,
      );
      expect(reads, 1);
      expect(requests, isEmpty);
    },
  );

  test(
    'a retired poll cannot remove a replacement watch with the same run ID',
    () {
      final original = _watch(_a);
      final replacement = _watch(_b);
      expect(
        BackgroundWatch.mergeForTest(
          latest: [replacement],
          snapshot: [original],
          keep: [],
        ),
        [replacement],
      );
    },
  );
}
