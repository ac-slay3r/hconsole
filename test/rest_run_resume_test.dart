import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';

import 'support/in_memory_compression_restore_storage.dart';

// Bypass the widget-test binding's fake HTTP 400 for the loopback fixture.
class _RealHttpOverrides extends HttpOverrides {}

http.Response _sse(String frames) => http.Response(
  frames,
  200,
  headers: {'content-type': 'text/event-stream; charset=utf-8'},
);

String _header(http.BaseRequest request, String name) => request.headers.entries
    .where((entry) => entry.key.toLowerCase() == name.toLowerCase())
    .map((entry) => entry.value)
    .join();

ActiveChat _chat(
  http.Client client,
  void Function() onTerminal, {
  int port = 8642,
}) => ActiveChat(
  compressionRestoreStore: testCompressionRestoreStore(),
  connection: SavedConnection(
    id: 'rest-resume',
    label: 'REST',
    host: '127.0.0.1',
    port: port,
    kind: InstanceKind.homelab,
    apiKey: 'test-key',
  ),
  sessionId: 'sess-rest',
  sessionTitle: 'REST',
  notifications: null,
  onTerminal: onTerminal,
  api: ApiClient(
    baseUrl: 'http://127.0.0.1:$port',
    apiKey: 'test-key',
    httpClient: client,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test('resumes the accepted run at sequence zero without replaying text', () async {
    final events = <String>[];
    var posts = 0;
    var polls = 0;
    final done = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final response = request.response;
      switch ((request.method, request.uri.path)) {
        case ('POST', '/v1/runs'):
          posts++;
          await request.drain<void>();
          response.write('{"run_id":"run_1"}');
        case ('GET', '/v1/runs/run_1/events'):
          events.add(request.headers.value('Last-Event-ID') ?? '');
          response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          if (events.length == 1) {
            response.write(
              'id: 0\ndata: {"event":"message.delta","seq":0,"delta":"A"}\n\n',
            );
          } else {
            response.write(
              'id: 0\ndata: {"event":"message.delta","seq":0,"delta":"DUPLICATE"}\n\n'
              'id: 1\ndata: {"event":"message.delta","seq":1,"delta":"B"}\n\n'
              'id: 2\ndata: {"event":"run.completed","seq":2}\n\n'
              'id: 3\ndata: {"event":"message.delta","seq":3,"delta":"LATE"}\n\n',
            );
          }
        case ('GET', '/v1/runs/run_1'):
          polls++;
          response.write(
            '{"run_id":"run_1","status":"completed","output":"receipt"}',
          );
        default:
          response.statusCode = 404;
      }
      await response.close();
    });
    final client = IOClient(
      _RealHttpOverrides().createHttpClient(null)..findProxy = (_) => 'DIRECT',
    );
    addTearDown(client.close);
    final chat = _chat(client, done.complete, port: server.port);
    addTearDown(chat.dispose);
    await chat.send(fullText: 'prompt', model: 'm', history: const []);
    await done.future.timeout(const Duration(seconds: 5));
    expect(events, ['', '0']);
    expect(posts, 1);
    expect(polls, 0);
    expect(chat.isStreaming, isFalse);
    expect(chat.awaitingDurableTurnRecovery, isFalse);
    expect(chat.messages.first['content'], 'AB');
    expect(chat.restRunActivityGap, isFalse);
  });

  test('advancing replay stays attached beyond its initial budget', () async {
    final cursors = <String>[];
    var submissions = 0;
    var receipts = 0;
    final done = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final response = request.response;
      void frame(Map<String, Object> fields) {
        response.write('data: ${jsonEncode(fields)}\n\n');
      }

      try {
        switch ((request.method, request.uri.path)) {
          case ('POST', '/v1/runs'):
            submissions++;
            await request.drain<void>();
            response.write('{"run_id":"run_1"}');
          case ('GET', '/v1/runs/run_1/events'):
            cursors.add(request.headers.value('Last-Event-ID') ?? '');
            response.headers.contentType = ContentType('text', 'event-stream');
            response.bufferOutput = false;
            if (cursors.length == 1) {
              frame({'event': 'message.delta', 'seq': 0, 'delta': 'A'});
            } else if (cursors.length == 2) {
              for (var seq = 1; seq <= 3; seq++) {
                frame({'event': 'message.delta', 'seq': seq, 'delta': 'B'});
                await response.flush();
                await Future<void>.delayed(const Duration(seconds: 2));
              }
              frame({'event': 'run.completed', 'seq': 4});
            }
          case ('GET', '/v1/runs/run_1'):
            receipts++;
            response.write(
              '{"run_id":"run_1","status":"completed","output":"receipt"}',
            );
          default:
            response.statusCode = 404;
        }
        await response.close();
      } on IOException {
        // The old deadline can close the replay socket before its terminal.
      } on StateError {
        // A connection already closed by the client cannot flush more frames.
      }
    });
    final client = IOClient(
      _RealHttpOverrides().createHttpClient(null)..findProxy = (_) => 'DIRECT',
    );
    addTearDown(client.close);
    final chat = _chat(client, done.complete, port: server.port);
    addTearDown(chat.dispose);
    await chat.send(fullText: 'prompt', model: 'm', history: const []);
    await done.future.timeout(const Duration(seconds: 12));
    expect(cursors, ['', '0']);
    expect(submissions, 1);
    expect(receipts, 0);
    expect(chat.messages.first['content'], 'ABBB');
    expect(chat.restRunActivityGap, isFalse);
  });

  test(
    'partial replay with keepalives and duplicates still reaches the receipt',
    () async {
      final headers = <String>[];
      final heartbeats = <Timer>[];
      final receiptRequested = Completer<void>();
      final releaseReceipt = Completer<void>();
      final done = Completer<void>();
      var posts = 0;
      var polls = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final timer in heartbeats) {
          timer.cancel();
        }
        if (!releaseReceipt.isCompleted) releaseReceipt.complete();
        await server.close(force: true);
      });
      server.listen((request) async {
        final response = request.response;
        switch ((request.method, request.uri.path)) {
          case ('POST', '/v1/runs'):
            posts++;
            await request.drain<void>();
            response.write('{"run_id":"run_1"}');
          case ('GET', '/v1/runs/run_1/events'):
            headers.add(request.headers.value('Last-Event-ID') ?? '');
            response.headers.contentType = ContentType(
              'text',
              'event-stream',
              charset: 'utf-8',
            );
            if (headers.length == 1) {
              response.write(
                'data: {"event":"message.delta","seq":0,"delta":"A"}\n\n',
              );
            } else {
              response.bufferOutput = false;
              if (headers.length == 2) {
                response.write(
                  'data: {"event":"message.delta","seq":1,"delta":"B"}\n\n',
                );
              }
              const heartbeat =
                  ': keepalive\n\n'
                  'data: {"event":"message.delta","seq":1,"delta":"DUPLICATE"}\n\n';
              response.write(heartbeat);
              heartbeats.add(
                Timer.periodic(const Duration(milliseconds: 100), (
                  timer,
                ) async {
                  try {
                    response.write(heartbeat);
                    await response.flush();
                  } catch (_) {
                    timer.cancel();
                  }
                }),
              );
              // No EOF and no stream terminal: only the client can leave.
              return;
            }
          case ('GET', '/v1/runs/run_1'):
            polls++;
            receiptRequested.complete();
            await releaseReceipt.future;
            response.write(
              '{"run_id":"run_1","status":"completed","output":"receipt"}',
            );
          default:
            response.statusCode = 404;
        }
        await response.close();
      });
      final client = IOClient(
        _RealHttpOverrides().createHttpClient(null)
          ..findProxy = (_) => 'DIRECT',
      );
      addTearDown(client.close);
      final chat = _chat(client, done.complete, port: server.port);
      addTearDown(chat.dispose);
      await chat.send(fullText: 'prompt', model: 'm', history: const []);
      await receiptRequested.future.timeout(
        const Duration(seconds: 14),
        onTimeout: () => fail('No receipt read after partial replay: $headers'),
      );
      expect(headers, ['', '0', '1']);
      expect(chat.messages.first['content'], 'AB');
      expect(done.isCompleted, isFalse);
      expect(chat.isStreaming, isTrue);
      expect(chat.restRunActivityGap, isTrue);
      releaseReceipt.complete();
      await done.future.timeout(const Duration(seconds: 5));
      expect(posts, 1);
      expect(polls, 1);
      expect(chat.messages.first['content'], 'receipt');
      expect(chat.isStreaming, isFalse);
      expect(chat.awaitingDurableTurnRecovery, isFalse);
      expect(chat.restRunActivityGap, isTrue);
    },
  );

  test(
    'bounded replay uses the last accepted sequence then reads the receipt',
    () async {
      final headers = <String>[];
      var posts = 0;
      var polls = 0;
      final done = Completer<void>();
      final receiptRequested = Completer<void>();
      final receipt = Completer<http.Response>();
      final client = MockClient((request) async {
        switch ((request.method, request.url.path)) {
          case ('POST', '/v1/runs'):
            posts++;
            return http.Response('{"run_id":"run_1"}', 200);
          case ('GET', '/v1/runs/run_1/events'):
            headers.add(_header(request, 'Last-Event-ID'));
            if (headers.length == 1) {
              return _sse(
                'data: {"event":"message.delta","seq":0,"delta":"A"}\n\n',
              );
            }
            if (headers.length == 2) {
              return _sse(
                'data: {"event":"message.delta","seq":1,"delta":"B"}\n\n'
                'data: {"event":"run.completed","run_id":"another-run","seq":999}\n\n'
                'data: {"event":"run.completed","seq":"2","output":"UNVALIDATED"}\n\n',
              );
            }
            return _sse(
              'data: {"event":"run.completed","output":"LEGACY REPLAY"}\n\n',
            );
          case ('GET', '/v1/runs/run_1'):
            polls++;
            receiptRequested.complete();
            return receipt.future;
          default:
            return http.Response('', 404);
        }
      });
      final chat = _chat(client, done.complete);
      addTearDown(chat.dispose);
      await chat.send(fullText: 'prompt', model: 'm', history: const []);
      await receiptRequested.future.timeout(const Duration(seconds: 4));
      expect(headers, ['', '0', '1']);
      expect(posts, 1);
      expect(chat.isStreaming, isTrue);
      expect(done.isCompleted, isFalse);
      receipt.complete(
        http.Response(
          '{"run_id":"run_1","status":"completed","output":"receipt"}',
          200,
        ),
      );
      await done.future.timeout(const Duration(seconds: 5));
      expect(polls, 1);
      expect(chat.messages.first['content'], 'receipt');
    },
  );

  test('legacy unsequenced EOF goes directly to the matching receipt', () async {
    final headers = <String>[];
    var posts = 0;
    var polls = 0;
    final done = Completer<void>();
    final client = MockClient((request) async {
      switch ((request.method, request.url.path)) {
        case ('POST', '/v1/runs'):
          posts++;
          return http.Response('{"run_id":"run_1"}', 200);
        case ('GET', '/v1/runs/run_1/events'):
          headers.add(_header(request, 'Last-Event-ID'));
          // A generic SSE ID alone is not a Hermes sequence cursor.
          return _sse(
            'id: 8\ndata: {"event":"message.delta","delta":"partial"}\n\n',
          );
        case ('GET', '/v1/runs/run_1'):
          polls++;
          return http.Response(
            '{"run_id":"run_1","status":"completed","output":"legacy receipt"}',
            200,
          );
        default:
          return http.Response('', 404);
      }
    });
    final chat = _chat(client, done.complete);
    addTearDown(chat.dispose);
    await chat.send(fullText: 'prompt', model: 'm', history: const []);
    await done.future.timeout(const Duration(seconds: 5));
    expect(headers, ['']);
    expect(posts, 1);
    expect(polls, 1);
    expect(chat.messages.first['content'], 'legacy receipt');
  });

  test(
    'truncated replay reports an activity gap without changing terminal authority',
    () async {
      final headers = <String>[];
      final done = Completer<void>();
      late ActiveChat chat;
      bool? gapBeforeRetainedRecord;
      final client = MockClient((request) async {
        switch ((request.method, request.url.path)) {
          case ('POST', '/v1/runs'):
            return http.Response('{"run_id":"run_1"}', 200);
          case ('GET', '/v1/runs/run_1/events'):
            headers.add(_header(request, 'Last-Event-ID'));
            if (headers.length == 1) {
              return _sse(
                'data: {"event":"message.delta","seq":0,"delta":"A"}\n\n',
              );
            }
            if (headers.length == 2) {
              return _sse(
                'data: {"event":"replay.truncated","run_id":"run_1","requested_seq":0,"oldest_retained_seq":7}\n\n',
              );
            }
            gapBeforeRetainedRecord = chat.restRunActivityGap;
            return _sse(
              'data: {"event":"run.completed","seq":7,"output":"full reply"}\n\n',
            );
          default:
            return http.Response('', 404);
        }
      });
      chat = _chat(client, done.complete);
      addTearDown(chat.dispose);
      await chat.send(fullText: 'prompt', model: 'm', history: const []);
      await done.future.timeout(const Duration(seconds: 5));
      expect(headers, ['', '0', '0']);
      expect(gapBeforeRetainedRecord, isTrue);
      expect(chat.restRunActivityGap, isTrue);
      expect(chat.messages.first['content'], 'full reply');
    },
  );

  test(
    'aborts the redirected stream as soon as the replay has its terminal event',
    () async {
      final done = Completer<void>();
      final subscribed = Completer<Future<void>?>();
      final body = StreamController<List<int>>();
      var gets = 0;
      var polls = 0;
      final client = MockClient.streaming((request, _) async {
        switch ((request.method, request.url.path)) {
          case ('POST', '/v1/runs'):
            return http.StreamedResponse(
              Stream.value(utf8.encode('{"run_id":"run_1"}')),
              200,
            );
          case ('GET', '/v1/runs/run_1/events'):
            if (++gets == 1) {
              return http.StreamedResponse(
                Stream.value(
                  utf8.encode(
                    'data: {"event":"message.delta","seq":0,"delta":"start"}\n\n',
                  ),
                ),
                200,
              );
            }
            return http.StreamedResponse(
              const Stream.empty(),
              307,
              headers: {'location': '/redirected/run_1/events'},
            );
          case ('GET', '/redirected/run_1/events'):
            expect(_header(request, 'Last-Event-ID'), '0');
            subscribed.complete(
              request is http.AbortableRequest ? request.abortTrigger : null,
            );
            return http.StreamedResponse(body.stream, 200);
          case ('GET', '/v1/runs/run_1'):
            polls++;
            return http.StreamedResponse(const Stream.empty(), 404);
          default:
            return http.StreamedResponse(const Stream.empty(), 404);
        }
      });
      final chat = _chat(client, done.complete);
      addTearDown(() {
        unawaited(body.close());
        chat.dispose();
      });
      await chat.send(fullText: 'prompt', model: 'm', history: const []);
      final abort = await subscribed.future.timeout(const Duration(seconds: 3));
      expect(abort, isNotNull);
      body.add(
        utf8.encode(
          'data: {"event":"run.completed","seq":1,"output":"final"}\n\n',
        ),
      );
      await abort!.timeout(const Duration(seconds: 2));
      // MockClient.streaming does not implement cancellation itself.
      await body.close();
      await done.future.timeout(const Duration(seconds: 5));
      expect(gets, 2);
      expect(polls, 0);
    },
  );
}
