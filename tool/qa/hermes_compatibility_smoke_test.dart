// This Flutter test lives under tool/qa so it only runs via the smoke launcher.
// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/attachment_draft.dart';
import 'package:hermes_android/core/models/desktop_session_config.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';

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
const fixturePng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42'
    'mP8/x8AAusB9Wl2nL8AAAAASUVORK5CYII=';

bool get requireSharedImages =>
    Platform.environment['HCONSOLE_QA_REQUIRE_SHARED_IMAGE_ADMISSION'] == '1';

const lostImageId = 'hconsole-app-screenshot-lost-ack';
const heldFollowerId = 'hconsole-app-screenshot-held-follower';

class _ImageUploadCounter extends http.BaseClient {
  final _inner = http.Client();
  final bodies = <Map<String, dynamic>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'POST' &&
        request.url.path == '/api/chat/image-upload') {
      bodies.add(
        jsonDecode((request as http.Request).body) as Map<String, dynamic>,
      );
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

// Only the WebSocket passes through the fault relay. Real Dashboard login,
// ticket minting and image staging still go directly to the mounted server.
class _LostImageAckRelay {
  _LostImageAckRelay(this.listener, this.ownerPort) {
    listener.listen(_accept);
  }

  final HttpServer listener;
  final int ownerPort;
  final sockets = <WebSocket>[];
  final submits = <Map<String, dynamic>>[];
  final droppedAck = Completer<Map<String, dynamic>>();
  int opens = 0;
  int forwardedSubmitAcks = 0;

  Future<void> _accept(HttpRequest request) async {
    final headers = <String, dynamic>{};
    for (final key in ['cookie', 'authorization', 'origin']) {
      final values = request.headers[key];
      if (values != null) headers[key] = values;
    }
    final owner = await WebSocket.connect(
      Uri(
        scheme: 'ws',
        host: host,
        port: ownerPort,
        path: request.uri.path,
        query: request.uri.query,
      ).toString(),
      headers: headers,
    );
    final app = await WebSocketTransformer.upgrade(request);
    sockets.addAll([owner, app]);
    opens++;
    final submitIds = <Object?>{};
    Object? cutAt;
    app.listen((data) {
      final frame = jsonDecode(data as String) as Map<String, dynamic>;
      if (frame['method'] == 'prompt.submit') {
        final params = frame['params'] as Map<String, dynamic>;
        submits.add(params);
        submitIds.add(frame['id']);
        if (params['submission_id'] == lostImageId && !droppedAck.isCompleted) {
          cutAt = frame['id'];
        }
      }
      owner.add(data);
    }, onDone: () => unawaited(owner.close()));
    owner.listen((data) {
      final frame = jsonDecode(data as String) as Map<String, dynamic>;
      if (cutAt != null) {
        // Block all owner evidence on this socket once the target goes out,
        // including an event that might otherwise outrun the ACK.
        if (frame['id'] == cutAt && !droppedAck.isCompleted) {
          droppedAck.complete(frame);
          unawaited(app.close(WebSocketStatus.goingAway, 'fixture lost ACK'));
          unawaited(owner.close());
        }
        return;
      }
      if (submitIds.contains(frame['id'])) forwardedSubmitAcks++;
      app.add(data);
    }, onDone: () => unawaited(app.close()));
  }

  IOWebSocketChannel channel(Uri uri, Map<String, dynamic> headers) =>
      IOWebSocketChannel.connect(
        uri.replace(port: listener.port),
        headers: headers,
      );

  Future<void> close() async {
    for (final socket in sockets) {
      unawaited(socket.close());
    }
    await listener.close(force: true);
  }
}

class _FixtureSocket {
  _FixtureSocket(this.socket) : frames = StreamIterator(socket);

  final WebSocket socket;
  final StreamIterator<dynamic> frames;
  int _id = 0;

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final id = ++_id;
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    while (await frames.moveNext().timeout(const Duration(seconds: 15))) {
      final frame =
          jsonDecode(frames.current as String) as Map<String, dynamic>;
      if (frame['id'] == id) return frame;
    }
    throw StateError('Fixture socket closed during $method');
  }

  Future<Map<String, dynamic>> result(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final response = await call(method, params);
    expect(response['error'], isNull, reason: method);
    return response['result'] as Map<String, dynamic>;
  }

  Future<void> close() async {
    await frames.cancel();
    await socket.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SharedPreferences.setMockInitialValues({});

  test('Dashboard: authenticated app queues a shared screenshot', () async {
    final port = fixturePort('HCONSOLE_QA_DASHBOARD_PORT');
    final dashboard = DashboardClient(
      host: host,
      port: port,
      basicUser: fixtureUser,
      basicPass: fixtureCredential('HCONSOLE_QA_DASHBOARD_PASSWORD'),
    );
    final connection = SavedConnection(
      id: 'fixture-image',
      label: 'Fixture',
      host: host,
      port: port,
      apiKey: 'fixture-not-used-for-dashboard',
      dashboardUrl: 'http://$host:$port',
      onDeviceLoopback: true,
    );
    final client = TuiGatewayClient(connection, dashboard: dashboard);
    addTearDown(dashboard.close);
    addTearDown(client.close);
    await client.connect();
    expect(client.usesSharedSessionAuthority, isTrue);
    final session = await client.createForFirstSubmit(profile: 'default');
    final sid = session.storedSessionId;
    final chat = ActiveChat(
      connection: connection,
      sessionId: sid,
      sessionTitle: 'Fixture',
      initialStoredSessionId: sid,
      notifications: null,
      onTerminal: () {},
      desktopGateway: client,
      storedMessageLoader: (_, _) async => const [],
    );
    addTearDown(chat.dispose);
    final tmp = await Directory.systemTemp.createTemp('hconsole-screenshot');
    addTearDown(() => tmp.delete(recursive: true));
    final bytes = base64Decode(fixturePng);
    final file = await File('${tmp.path}/screenshot.png').writeAsBytes(bytes);
    final second = await File(
      '${tmp.path}/second.png',
    ).writeAsBytes([...bytes, 0]);
    final now = DateTime.now().millisecondsSinceEpoch;
    const submissionId = 'hconsole-real-app-screenshot';
    const prompt = 'Inspect this screenshot from the app.';
    FlutterSecureStorage.setMockInitialValues({});
    final delivery = ActiveTurnDelivery(
      store: TurnOutboxStore(),
      prepared: PreparedTurn(
        connectionId: connection.id,
        sessionId: sid,
        clientTurnId: submissionId,
        createdAtMs: now,
        updatedAtMs: now,
        text: prompt,
        model: '',
        profile: 'default',
        attachments: [
          AttachmentDraft(
            localId: 'fixture',
            type: AttachmentType.image,
            name: 'screenshot.png',
            mimeType: 'image/png',
            sizeBytes: bytes.length,
            localPath: file.path,
          ),
          AttachmentDraft(
            localId: 'second',
            type: AttachmentType.image,
            name: 'second.png',
            mimeType: 'image/png',
            sizeBytes: bytes.length + 1,
            localPath: second.path,
          ),
        ],
        queued: true,
      ),
    );
    final terminal = Completer<TuiGatewayEvent>();
    final listening = client.events.listen((event) {
      if (!terminal.isCompleted &&
          client.matchesSharedSubmissionTerminal(event, submissionId)) {
        terminal.complete(event);
      }
    });
    addTearDown(listening.cancel);
    expect(
      await dashboard.hasChatImageUpload(),
      isTrue,
      reason: 'mounted staging route',
    );
    expect(
      await client.canSubmitSharedImages(),
      isTrue,
      reason: 'mounted durable owner and staging route',
    );
    final unauthenticated = await http.post(
      Uri.parse('http://$host:$port/api/chat/image-upload'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'filename': 'unauth.png',
        'data_url': 'data:image/png;base64,$fixturePng',
      }),
    );
    expect(unauthenticated.statusCode, 401);
    expect(
      await chat.canPrepareAttachmentBatch([
        ...delivery.current.attachments,
        delivery.current.attachments.first.copyWith(
          type: AttachmentType.document,
        ),
      ]),
      isFalse,
    );
    expect(await chat.enqueuePreparedTurn(delivery), isTrue);
    final result = await terminal.future.timeout(const Duration(seconds: 25));
    expect(result.payload['text'], fixtureReply);
  }, skip: !requireSharedImages);

  test(
    'Dashboard: authenticated app holds screenshot follower after lost ACK',
    () async {
      final port = fixturePort('HCONSOLE_QA_DASHBOARD_PORT');
      final relay = _LostImageAckRelay(await HttpServer.bind(host, 0), port);
      addTearDown(relay.close);
      final httpCounter = _ImageUploadCounter();
      final dashboard = DashboardClient(
        host: host,
        port: port,
        basicUser: fixtureUser,
        basicPass: fixtureCredential('HCONSOLE_QA_DASHBOARD_PASSWORD'),
        httpClientOverride: httpCounter,
      );
      addTearDown(dashboard.close);
      final connection = SavedConnection(
        id: 'fixture-lost-image-ack',
        label: 'Fixture',
        host: host,
        port: port,
        apiKey: 'fixture-not-used-for-dashboard',
        dashboardUrl: 'http://$host:$port',
        onDeviceLoopback: true,
      );
      final client = TuiGatewayClient(
        connection,
        dashboard: dashboard,
        channelFactory: relay.channel,
      );
      addTearDown(client.close);
      await client.connect();
      expect(client.usesSharedSessionAuthority, isTrue);
      final sid = (await client.createForFirstSubmit(
        profile: 'default',
      )).storedSessionId;
      final chat = ActiveChat(
        connection: connection,
        sessionId: sid,
        sessionTitle: 'Fixture',
        initialStoredSessionId: sid,
        notifications: null,
        onTerminal: () {},
        desktopGateway: client,
        storedMessageLoader: (_, _) async => const [],
      );
      addTearDown(chat.dispose);
      final tmp = await Directory.systemTemp.createTemp('hconsole-image-ack');
      addTearDown(() => tmp.delete(recursive: true));
      final bytes = base64Decode(fixturePng);
      final file = await File('${tmp.path}/screenshot.png').writeAsBytes(bytes);
      final digest = sha256.convert(bytes).toString();
      FlutterSecureStorage.setMockInitialValues({});
      final store = TurnOutboxStore();
      ActiveTurnDelivery prepare(
        String id,
        String text,
        List<AttachmentDraft> attachments,
      ) {
        final now = DateTime.now().millisecondsSinceEpoch;
        return ActiveTurnDelivery(
          store: store,
          prepared: PreparedTurn(
            connectionId: connection.id,
            sessionId: sid,
            clientTurnId: id,
            createdAtMs: now,
            updatedAtMs: now,
            text: text,
            model: '',
            profile: 'default',
            attachments: attachments,
            queued: true,
          ),
        );
      }

      final image = prepare(lostImageId, 'Inspect this ACK-loss screenshot.', [
        AttachmentDraft(
          localId: 'original',
          type: AttachmentType.image,
          name: 'screenshot.png',
          mimeType: 'image/png',
          sizeBytes: bytes.length,
          localPath: file.path,
        ),
      ]);
      final follower = prepare(
        heldFollowerId,
        'This follower stays on the phone.',
        [],
      );
      expect(await chat.enqueuePreparedTurn(image), isTrue);
      final ack = await relay.droppedAck.future.timeout(
        const Duration(seconds: 15),
      );
      expect(ack['error'], isNull);
      final admission = ack['result'] as Map<String, dynamic>;
      expect(admission['admission_id'], isNotEmpty);
      final initialPosts = httpCounter.bodies.length;
      final uploads = httpCounter.bodies.where((body) => body.isNotEmpty);
      expect(uploads.single, {
        'filename': 'screenshot.png',
        'data_url': 'data:image/png;base64,$fixturePng',
      });
      // The changed local source must neither restage nor change the owner bytes.
      await file.writeAsBytes([...bytes.skip(1), 0]);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while ((!chat.hasUnconfirmedSharedDelivery ||
              client.isConnected ||
              chat.isStreaming) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(chat.hasUnconfirmedSharedDelivery, isTrue);
      expect(client.isConnected, isFalse);
      expect(await chat.enqueuePreparedTurn(follower), isTrue);

      await client.connect();
      expect(relay.opens, greaterThanOrEqualTo(2));
      expect(client.usesSharedSessionAuthority, isTrue);
      await chat.reconcileAfterResume();
      // This is the stock Shared owner: without an admission ID in the app,
      // reconnect alone cannot authorize a resend or successor.
      expect(chat.hasUnconfirmedSharedDelivery, isTrue);
      expect(await chat.sendQueuedNow('prepared:$heldFollowerId'), isFalse);
      final rows = await TurnOutboxStore().loadAllForChat(
        connection.id,
        sid,
        profile: 'default',
        storedSessionId: sid,
        storedDashboardBase: connection.effectiveDashboardUrl,
      );
      final pending = rows.singleWhere(
        (row) => row.clientTurnId == lostImageId,
      );
      expect(pending.sharedPrompt, isNotNull);
      expect(pending.sharedPrompt!.admissionId, isNull);
      expect(pending.attachments.single.contentSha256, digest);
      final held = rows.singleWhere(
        (row) => row.clientTurnId == heldFollowerId,
      );
      expect(held.queued, isTrue);
      expect(held.attachments, isEmpty);
      expect(held.text, follower.current.text);
      expect(
        chat.queuedTurns.map((item) => item.turn.clientTurnId),
        contains(heldFollowerId),
      );
      expect(relay.submits.map((item) => item['submission_id']), [lostImageId]);
      expect(relay.submits.single['attachments'], hasLength(1));
      expect(relay.forwardedSubmitAcks, 0);
      expect(httpCounter.bodies, hasLength(initialPosts));
      final evidencePath =
          Platform.environment['HCONSOLE_QA_LOST_IMAGE_ACK_EVIDENCE'];
      if (evidencePath != null) {
        await File(evidencePath).writeAsString(
          jsonEncode({
            'session_id': sid,
            'admission_id': admission['admission_id'],
          }),
        );
      }
      // Report observed wire counts in the launcher's captured test output.
      // ignore: avoid_print
      print(
        'Lost image ACK: 1 byte-bearing POST ($initialPosts total with preflights), '
        '1 submit, 0 forwarded ACKs, 0 repeat POSTs, 1 held text-only follower',
      );
    },
    skip: !requireSharedImages,
  );

  test(
    'Dashboard: authenticated shared image admission contract',
    () async {
      final port = fixturePort('HCONSOLE_QA_DASHBOARD_PORT');
      final dashboard = DashboardClient(
        host: host,
        port: port,
        basicUser: fixtureUser,
        basicPass: fixtureCredential('HCONSOLE_QA_DASHBOARD_PASSWORD'),
      );
      addTearDown(dashboard.close);
      Future<_FixtureSocket> open() async {
        final ticket = await dashboard.mintWsTicket();
        expect(ticket, isNotNull);
        // Do not put the one-use ticket in a test failure message.
        try {
          return _FixtureSocket(
            await WebSocket.connect(
              Uri(
                scheme: 'ws',
                host: host,
                port: port,
                path: '/api/ws',
                queryParameters: {'ticket': ticket!},
              ).toString(),
            ),
          );
        } on WebSocketException {
          throw StateError('Mounted Dashboard fixture socket upgrade failed');
        }
      }

      const png = fixturePng;
      final owner = await open();
      addTearDown(owner.close);
      final described = await owner.result('runtime.describe');
      expect(described['capabilities'], contains('durable-admission-v1'));
      expect(described['instance_id'], isNotEmpty);
      expect(described['profile_id'], isNotEmpty);
      final session = await owner.result('session.create', {'source': 'gui'});
      final sid = session['session_id'] as String;
      Future<Map<String, Object?>> stage(String bytes) async {
        final image = await owner.result('image.attach_bytes', {
          'session_id': sid,
          'filename': 'screenshot.png',
          'content_base64': bytes,
        });
        expect(image['attached'], isTrue);
        expect(image['path'], isNotEmpty);
        expect(image['mime'], 'image/png');
        expect(image['bytes'], base64Decode(bytes).length);
        return {'path': image['path'], 'mime': image['mime']};
      }

      final image = await stage(png);
      final exactCopy = await stage(png);
      expect(exactCopy['path'], isNot(image['path']));
      final changed = await stage(base64Encode([...base64Decode(png), 0]));
      final request = {
        'session_id': sid,
        'submission_id': 'hconsole-image-contract-fixture',
        'text': 'Inspect the fixture screenshot.',
        'attachments': [image],
      };
      final imageAck = await owner.call('prompt.submit', request);
      if (Platform.environment['HCONSOLE_QA_WITH_LEGACY_IMAGE_CACHE'] == '1') {
        // The WebSocket uploader ignores the legacy cache resolver. The app
        // smoke independently requires the supported HTTP path to work here.
        expect(imageAck['error'], containsPair('message', 'invalid_params'));
        return;
      }
      expect(imageAck['error'], isNull);
      final accepted = imageAck['result'] as Map<String, dynamic>;
      expect(accepted['status'], 'queued');
      final admissionId = accepted['admission_id'] as String;
      expect(admissionId, isNotEmpty);
      // Deliberate replay of a confirmed disposable admission, not an app retry policy.
      final exact = await owner.result('prompt.submit', {
        ...request,
        'attachments': [exactCopy],
      });
      expect(exact['admission_id'], admissionId);
      final conflict = await owner.call('prompt.submit', {
        ...request,
        'attachments': [changed],
      });
      expect(conflict['error'], containsPair('message', 'admission_conflict'));
      final fresh = await open();
      addTearDown(fresh.close);
      final unsubscribed = await fresh.call('image.attach_bytes', {
        'session_id': sid,
        'filename': 'screenshot.png',
        'content_base64': png,
      });
      expect(
        unsubscribed['error'],
        containsPair('message', 'permission_denied'),
      );
      final receipt = await fresh.result('prompt.receipt', {
        'session_id': sid,
        'admission_id': admissionId,
      });
      expect(receipt['admission_id'], admissionId);
      expect(receipt['ref'], accepted['ref']);
      final follower = await owner.result('prompt.submit', {
        'session_id': sid,
        'submission_id': 'hconsole-image-contract-follower',
        'text': 'Text-only follower after unconsumed stages.',
      });
      expect(follower['status'], 'queued');
      expect(follower['admission_id'], isNot(admissionId));
    },
    skip:
        Platform.environment['HCONSOLE_QA_REQUIRE_SHARED_IMAGE_ADMISSION'] !=
        '1',
  );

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
        expect(coldReceipt?.output, fixtureReply);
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
        expect(receipt?.output, fixtureReply);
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
