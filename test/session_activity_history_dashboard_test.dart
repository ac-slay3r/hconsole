import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/session_activity_history.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Session _route(String? profile) => Session(
  id: 'mobile-route',
  title: 'Activity fixture',
  model: '',
  source: 'mobile',
  messageCount: 1,
  isActive: false,
  preview: '',
  startedAt: 0,
  profile: profile,
);

void main() {
  test(
    'paired REST chat uses only its exact Dashboard profile and stored ID',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final methods = <String>[];
      final historyParams = <Object?>[];
      server.listen((request) async {
        if (request.uri.path != '/api/ws') {
          // Native Dashboard does not expose Webapp ticket minting. Legacy
          // token-mode auth can still prove the socket's authenticated profile.
          request.response.statusCode = 404;
          await request.response.close();
          return;
        }
        if (request.uri.queryParameters['token'] != 'fixture-dashboard-token' ||
            request.uri.queryParameters.containsKey('profile')) {
          request.response.statusCode = 401;
          await request.response.close();
          return;
        }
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
          final rpc = jsonDecode(raw as String) as Map<String, dynamic>;
          final method = rpc['method'] as String;
          methods.add(method);
          if (method == 'session.activity.history') {
            historyParams.add(rpc['params']);
          }
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': rpc['id'],
              'result': switch (method) {
                'runtime.describe' => {'profile_id': '/owner'},
                'profiles.list' => {
                  'profiles': [
                    {'name': 'default', 'path': '/owner'},
                    {'name': 'other', 'path': '/other'},
                  ],
                },
                'session.activity.history' => {
                  'events': [],
                  'has_more': false,
                  'truncated': false,
                  'coverage': 'never_recorded',
                },
                _ => throw StateError('Unexpected RPC'),
              },
            }),
          );
        }
      });
      final dashboard = DashboardClient(
        host: '127.0.0.1',
        port: server.port,
        manualToken: 'fixture-dashboard-token',
      );
      addTearDown(dashboard.close);
      final connection = SavedConnection(
        id: 'history',
        label: 'History',
        host: '127.0.0.1',
        port: 8642,
        apiKey: 'fixture-rest-key',
        dashboardUrl: 'http://127.0.0.1:${server.port}',
      );
      final client = TuiGatewayClient(connection, dashboard: dashboard);
      addTearDown(client.close);
      final restHistory = <Uri>[];
      final api = ApiClient(
        baseUrl: connection.baseUrl,
        apiKey: 'fixture-rest-key',
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/activity')) {
            restHistory.add(request.url);
          }
          return http.Response('', 404);
        }),
      );
      addTearDown(api.close);
      final chats = ActiveChatService();
      addTearDown(chats.dispose);
      ActiveChat restChat(Session session) => chats.attach(
        connection: connection,
        sessionId: session.id,
        sessionTitle: session.title,
        sessionSnapshot: session,
        initialStoredSessionId: 'same-id',
        api: api,
        desktopGateway: client,
        disableForegroundKeepAlive: true,
      );
      final wrongRoute = _route('other');
      final wrong = await restChat(
        wrongRoute,
      ).activityHistoryReader(wrongRoute, () => true)(null);
      expect(wrong.coverage, ActivityHistoryCoverage.unavailable);
      expect(methods, ['runtime.describe', 'profiles.list']);
      expect(historyParams, isEmpty);
      expect(restHistory, isEmpty);
      methods.clear();
      final rightRoute = _route('default');
      final rightChat = restChat(rightRoute);
      final unscoped = _route(null);
      final missingOwner = await rightChat.activityHistoryReader(
        unscoped,
        () => true,
      )(null);
      expect(missingOwner.coverage, ActivityHistoryCoverage.unavailable);
      final unbound = rightRoute.copyWith(id: 'unbound');
      final wrongSession = await rightChat.activityHistoryReader(
        unbound,
        () => true,
      )(null);
      expect(wrongSession.coverage, ActivityHistoryCoverage.unavailable);
      expect(methods, isEmpty);
      final right = await rightChat.activityHistoryReader(
        rightRoute,
        () => true,
      )('opaque +/=');
      expect(right.coverage, ActivityHistoryCoverage.neverRecorded);
      expect(methods, [
        'runtime.describe',
        'profiles.list',
        'session.activity.history',
      ]);
      expect(historyParams.single, {
        'session_id': 'same-id',
        'limit': 50,
        'cursor': 'opaque +/=',
      });
      expect(restHistory, isEmpty);
      expect(client.isConnected, isFalse);
    },
  );

  test(
    'profile-bound Dashboard ticket scopes history with no profile in the RPC',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <Map<String, dynamic>>[];
      final mintProfiles = <String?>[];
      final tickets = <String, String>{};
      final scopes = <String>[];
      server.listen((request) async {
        if (request.uri.path != '/api/ws') {
          final profile = request.uri.queryParameters['profile'];
          if (request.method != 'POST' ||
              request.uri.path != '/api/webapp/socket-ticket' ||
              request.uri.queryParameters['socket'] != 'gateway' ||
              profile == null ||
              request.headers.value('X-Hermes-Session-Token') !=
                  'fixture-dashboard-token') {
            request.response.statusCode = 404;
          } else {
            mintProfiles.add(profile);
            final ticket = 'one-use-${mintProfiles.length}';
            tickets[ticket] = profile;
            request.response.write(jsonEncode({'ticket': ticket}));
          }
          await request.response.close();
          return;
        }
        final query = request.uri.queryParameters;
        final scope = tickets.remove(query['ticket']);
        if (scope == null ||
            scope != query['profile'] ||
            query['native_dial'] != 'browser') {
          request.response.statusCode = 401;
          await request.response.close();
          return;
        }
        scopes.add(scope);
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
          final rpc = jsonDecode(raw as String) as Map<String, dynamic>;
          requests.add(rpc);
          socket.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': rpc['id'],
              if (scope == 'builder')
                'result': {
                  'events': [],
                  'has_more': false,
                  'truncated': false,
                  'coverage': 'never_recorded',
                }
              else
                'error': {'code': -32601, 'message': 'No such method'},
            }),
          );
        }
      });
      final dashboard = DashboardClient(
        host: '127.0.0.1',
        port: server.port,
        manualToken: 'fixture-dashboard-token',
      );
      addTearDown(dashboard.close);
      final client = TuiGatewayClient(
        SavedConnection(
          id: 'history',
          label: 'History',
          host: '127.0.0.1',
          port: 8642,
          apiKey: 'fixture-key',
          dashboardUrl: 'http://127.0.0.1:${server.port}',
        ),
        dashboard: dashboard,
      );
      addTearDown(client.close);
      final page = await client.readSessionActivityHistory(
        sessionId: 'stored-id',
        profile: 'builder',
        cursor: 'opaque',
      );
      expect(page.coverage, ActivityHistoryCoverage.neverRecorded);
      expect(requests.single['method'], 'session.activity.history');
      expect(requests.single['params'], {
        'session_id': 'stored-id',
        'cursor': 'opaque',
        'limit': 50,
      });
      final legacy = await client.readSessionActivityHistory(
        sessionId: 'stored-id',
        profile: 'default',
      );
      expect(legacy.coverage, ActivityHistoryCoverage.unavailable);
      expect(scopes, ['builder', 'default']);
      expect(mintProfiles, scopes);
      expect(tickets, isEmpty);
      expect(
        requests.map((r) => r['method']),
        everyElement('session.activity.history'),
      );
      expect(client.isConnected, isFalse);
    },
  );
}
