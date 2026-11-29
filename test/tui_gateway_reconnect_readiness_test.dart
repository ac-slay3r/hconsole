import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/connection.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';

class _FixtureDashboard extends DashboardClient {
  _FixtureDashboard()
    : super(host: '127.0.0.1', port: 1, manualToken: 'unused');

  @override
  Future<DashboardWebSocketAuth> webSocketAuth() async =>
      const DashboardWebSocketAuth(
        queryName: 'ticket',
        credential: 'fixture',
        headers: {},
      );
}

String _event(Map<String, Object?> params) =>
    jsonEncode({'jsonrpc': '2.0', 'method': 'event', 'params': params});

void main() {
  test(
    'concurrent connect callers wait for the replacement socket replay',
    () async {
      const deadline = Duration(seconds: 3);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final receivedInitialEvent = Completer<void>();
      final socketLost = Completer<void>();
      final replayRequested = Completer<void>();
      final releaseReplay = Completer<void>();
      var dials = 0;
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(
          _event({
            'type': 'gateway.ready',
            'payload': {'replay_epoch': 'epoch-a'},
          }),
        );
        if (++dials == 1) {
          socket.add(
            _event({
              'type': 'message.delta',
              'session_id': 'runtime-1',
              'seq': 1,
              'payload': {'replay_epoch': 'epoch-a'},
            }),
          );
          await receivedInitialEvent.future;
          await socket.close();
          return;
        }
        await for (final raw in socket) {
          final request = jsonDecode(raw as String) as Map<String, dynamic>;
          if (request['method'] != 'session.events.since') continue;
          if (!replayRequested.isCompleted) replayRequested.complete();
          await releaseReplay.future;
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': request['id'],
              'result': {'epoch': 'epoch-a', 'truncated': false, 'events': []},
            }),
          );
        }
      });

      final client = TuiGatewayClient(
        SavedConnection(
          id: 'reconnect-readiness',
          label: 'Reconnect readiness',
          host: '127.0.0.1',
          port: 8642,
          apiKey: 'fixture',
          dashboardUrl: 'http://127.0.0.1:${server.port}',
        ),
        dashboard: _FixtureDashboard(),
      );
      addTearDown(client.close);
      final subscription = client.events.listen(
        (event) {
          if (event.sessionId == 'runtime-1' &&
              !receivedInitialEvent.isCompleted) {
            receivedInitialEvent.complete();
          }
        },
        onError: (Object _) {
          if (!socketLost.isCompleted) socketLost.complete();
        },
      );
      addTearDown(subscription.cancel);
      addTearDown(() {
        if (!receivedInitialEvent.isCompleted) receivedInitialEvent.complete();
        if (!releaseReplay.isCompleted) releaseReplay.complete();
      });

      await client.connect().timeout(deadline);
      await socketLost.future.timeout(deadline);
      var completed = 0;
      final first = client.connect().then<void>((_) => completed++);
      await replayRequested.future.timeout(deadline);
      final second = client.connect().then<void>((_) => completed++);
      await Future<void>.delayed(Duration.zero);
      final completedBeforeReplay = completed;
      releaseReplay.complete();
      await Future.wait([first, second]).timeout(deadline);

      expect(completedBeforeReplay, 0);
      expect(completed, 2);
      expect(dials, 2);
    },
  );
}
