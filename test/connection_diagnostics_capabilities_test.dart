import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hermes_android/core/services/connection_diagnostics.dart';
import 'package:hermes_android/core/services/connection_manager.dart';

final _connection = SavedConnection(
  id: 'diagnostics-test',
  label: 'Diagnostics test',
  host: '127.0.0.1',
  port: 8642,
  apiKey: 'test-key',
  onDeviceLoopback: true,
);

String _caps({bool? toggle, bool? plugins, Object? endpoint}) {
  final features = <String, Object?>{};
  if (toggle != null) features['skills_toggle'] = toggle;
  if (plugins != null) features['plugins_api'] = plugins;
  return jsonEncode({
    'object': 'hermes.api_server.capabilities',
    'features': features,
    'endpoints': {'plugins': ?endpoint},
  });
}

Future<({CapabilityMatrix matrix, List<http.Request> requests})> _run(
  int status,
  String body, {
  List<(int, String)>? responses,
  bool dashboardSkills = false,
}) async {
  final requests = <http.Request>[];
  final diagnostics = ConnectionDiagnostics(
    httpClient: MockClient((request) async {
      requests.add(request);
      if (request.url.path == '/health') {
        return http.Response('{"version":"0.20.4"}', 200);
      }
      if (request.url.path == '/v1/capabilities') {
        final response = (responses ?? [(status, body)]).removeAt(0);
        return http.Response(response.$2, response.$1);
      }
      return http.Response('{}', 200);
    }),
  );
  final (gateway, version, serverCaps) = await diagnostics.probeGateway(
    _connection,
  );
  final matrix = diagnostics.buildMatrix(
    gateway,
    dashboardSkills
        ? const [
            ProbeResult(name: 'status', status: ProbeStatus.ok),
            ProbeResult(name: 'auth', status: ProbeStatus.ok),
            ProbeResult(name: 'skills', status: ProbeStatus.ok),
          ]
        : const [],
    version,
    serverCaps: serverCaps,
  );
  diagnostics.close();
  return (matrix: matrix, requests: requests);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (loginCode, identityCode, body, expected) in const [
    (404, 200, '{}', CapState.unknown),
    (302, 200, '{}', CapState.unknown),
    (401, 200, '{}', CapState.no),
    (429, 200, '{}', CapState.unknown),
    (200, 404, '{}', CapState.unknown),
    (200, 401, '{}', CapState.no),
    (200, 200, '<html>unrelated service</html>', CapState.unknown),
  ]) {
    test(
      'Dashboard verifies identity without fallback ($loginCode/$identityCode/$body)',
      () async {
        final paths = <String>[];
        final diagnostics = ConnectionDiagnostics(
          httpClient: MockClient((r) async {
            expect(r.followRedirects, isFalse);
            paths.add(r.url.path);
            return switch (r.url.path) {
              '/Hermes/api/status' => http.Response('{}', 200),
              '/Hermes/auth/password-login' => http.Response(
                '{}',
                loginCode,
                headers: {
                  'location': '/Different/',
                  'set-cookie':
                      'hermes_session_at_0123456789abcdef=fixture; Path=/; HttpOnly',
                },
              ),
              '/Hermes/api/auth/me' => http.Response(body, identityCode),
              _ => throw StateError('Unexpected diagnostics path'),
            };
          }),
        );
        addTearDown(diagnostics.close);
        final probes = await diagnostics.probeDashboard(
          _connection.copyWith(
            dashboardUrl: 'https://dashboard.example.invalid/Hermes',
            dashboardAuthMode: AuthMode.basicAuth,
          ),
          const DashboardSecrets(username: 'fixture', password: 'fixture'),
        );
        expect(paths, [
          '/Hermes/api/status',
          '/Hermes/auth/password-login',
          if (loginCode == 200) '/Hermes/api/auth/me',
        ]);
        expect(
          diagnostics.buildMatrix([], probes, null).dashboardAuthValid,
          expected,
        );
        expect(probes.last.detail, isNot(contains('unrelated service')));
      },
    );
  }

  test(
    'Gateway DNS failure has an English detail and a typed status',
    () async {
      final diagnostics = ConnectionDiagnostics(
        httpClient: MockClient((request) async {
          throw const SocketException('Failed host lookup');
        }),
      );
      addTearDown(diagnostics.close);

      final (probes, _, _) = await diagnostics.probeGateway(_connection);
      expect(probes.single.status, ProbeStatus.dnsError);
      expect(probes.single.detail, 'Could not resolve the host');
    },
  );

  test(
    'authenticated Dashboard skills beats a false Gateway toggle flag',
    () async {
      final result = await _run(200, _caps(toggle: false));
      final both = await _run(200, _caps(toggle: false), dashboardSkills: true);
      expect(result.matrix.skillsToggle, CapState.no);
      expect(both.matrix.skillsToggle, CapState.yes);
    },
  );

  test(
    'Dashboard check uses only status, protected identity and active profile reads',
    () async {
      for (final profile in ['ops-2_alpha', 'default', '']) {
        final requests = <http.Request>[];
        final diagnostics = ConnectionDiagnostics(
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(switch (request.url.path) {
              '/api/auth/me' => '{"user_id":"fixture","provider":"basic"}',
              '/api/profiles/active' =>
                '{"active":"default","current":"default"}',
              _ => '{}',
            }, 200);
          }),
        );
        await diagnostics.probeDashboard(
          _connection.copyWith(dashboardAuthMode: AuthMode.sessionToken),
          const DashboardSecrets(sessionToken: 'session'),
          profile: profile,
        );
        diagnostics.close();
        expect(requests.map((r) => (r.method, r.url.path)), [
          ('GET', '/api/status'),
          ('GET', '/api/auth/me'),
          ('GET', '/api/profiles/active'),
        ]);
        expect(requests.every((r) => !r.followRedirects), isTrue);
        expect(requests[0].headers['X-Hermes-Session-Token'], isNull);
        expect(requests[1].headers['X-Hermes-Session-Token'], 'session');
        expect(requests.every((r) => r.url.query.isEmpty), isTrue);
      }
    },
  );

  test(
    'profile-scoped gateway diagnostics never probe unscoped routes',
    () async {
      for (final (profile, prefix) in const [
        ('android', '/p/android'),
        ('', ''),
        ('default', ''),
      ]) {
        final requests = <http.Request>[];
        final diagnostics = ConnectionDiagnostics(
          httpClient: MockClient((request) async {
            requests.add(request);
            if (request.url.path == '/health') {
              return http.Response('{"version":"0.20.4"}', 200);
            }
            return http.Response('{}', 200);
          }),
        );

        await diagnostics.probeGateway(_connection, profile: profile);
        diagnostics.close();

        final paths = requests.map((request) => request.url.path).toSet();
        expect(paths, contains('/health'), reason: 'health stays public');
        for (final route in const [
          '/api/sessions',
          '/v1/models',
          '/v1/capabilities',
          '/v1/skills',
          '/v1/toolsets',
          '/v1/plugins',
        ]) {
          expect(paths, contains('$prefix$route'), reason: 'profile=$profile');
        }
        if (prefix.isNotEmpty) {
          expect(
            paths.where((p) => p != '/health'),
            everyElement(startsWith(prefix)),
          );
        }
      }
    },
  );

  test('declared capabilities are authoritative', () async {
    for (final declared in [true, false]) {
      final result = await _run(
        200,
        _caps(toggle: declared, plugins: declared),
      );
      final expected = declared ? CapState.yes : CapState.no;
      expect(
        [result.matrix.skillsToggle, result.matrix.pluginsSupported],
        [expected, expected],
      );
      expect(
        [
          result.matrix.isServerSourced('skillsToggle'),
          result.matrix.skillsInstall,
          result.requests.map((r) => r.method).toSet(),
        ],
        [
          true,
          CapState.unknown,
          {'GET'},
        ],
      );
    }
  });

  test('invalid capabilities fall back safely', () async {
    for (final response in [
      (200, _caps()),
      (404, '{}'),
      (200, '{not-json'),
      (200, '{"object":"other","features":{"skills_toggle":true}}'),
    ]) {
      final result = await _run(response.$1, response.$2);
      expect(
        [result.matrix.skillsToggle, result.matrix.pluginsSupported],
        [CapState.unknown, CapState.yes],
      );
      expect(
        result.requests.where((r) => r.url.path == '/v1/plugins'),
        hasLength(1),
      );
    }
  });

  test(
    'malformed capabilities never expose response content in logs',
    () async {
      const marker = 'CAPABILITY_SECRET_MARKER_7f31';
      final output = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) output.add(message);
      };

      try {
        await _run(200, '{"token":"$marker",oops');
      } finally {
        debugPrint = previousDebugPrint;
      }

      expect(output.join('\n'), isNot(contains(marker)));
    },
  );

  test(
    'an endpoint inventory without plugins is authoritative: no probe, no failure',
    () async {
      // Shape of a real hermes-agent 0.22 document: endpoints are enumerated,
      // plugins is absent, and plugins_api is not declared either way.
      final body = jsonEncode({
        'object': 'hermes.api_server.capabilities',
        'features': {'skills_api': true},
        'endpoints': {
          'skills': {'method': 'GET', 'path': '/v1/skills'},
          'toolsets': {'method': 'GET', 'path': '/v1/toolsets'},
        },
      });
      for (final (profile, prefix) in const [
        ('', ''),
        ('android', '/p/android'),
      ]) {
        final requests = <http.Request>[];
        final diagnostics = ConnectionDiagnostics(
          httpClient: MockClient((request) async {
            requests.add(request);
            if (request.url.path == '/health') {
              return http.Response('{"version":"0.22.5"}', 200);
            }
            if (request.url.path == '$prefix/v1/capabilities') {
              return http.Response(body, 200);
            }
            if (request.url.path.endsWith('/plugins')) {
              return http.Response('{}', 404);
            }
            return http.Response('{}', 200);
          }),
        );
        final (gateway, version, serverCaps) = await diagnostics.probeGateway(
          _connection,
          profile: profile,
        );
        final matrix = diagnostics.buildMatrix(
          gateway,
          const [],
          version,
          serverCaps: serverCaps,
        );
        diagnostics.close();

        expect(
          requests.map((r) => r.url.path).where((p) => p.contains('plugins')),
          isEmpty,
          reason: 'profile=$profile: undeclared plugins must not be probed',
        );
        expect(gateway.map((r) => r.name), isNot(contains('plugins')));
        expect(
          gateway.where((r) => r.name != 'health').map((r) => r.status),
          everyElement(ProbeStatus.ok),
          reason: 'a healthy server must not show a failing check',
        );
        expect(matrix.pluginsSupported, CapState.no);
        expect(matrix.isServerSourced('pluginsSupported'), isTrue);
      }
    },
  );

  test(
    'a declared plugins_api flag wins over the inventory without probing',
    () async {
      for (final declared in [true, false]) {
        final body = jsonEncode({
          'object': 'hermes.api_server.capabilities',
          'features': {'plugins_api': declared},
          'endpoints': {
            'skills': {'method': 'GET', 'path': '/v1/skills'},
          },
        });
        final result = await _run(200, body);
        expect(
          result.requests
              .map((r) => r.url.path)
              .where((p) => p.contains('plugins')),
          isEmpty,
          reason: 'plugins_api=$declared',
        );
        expect(
          result.matrix.pluginsSupported,
          declared ? CapState.yes : CapState.no,
          reason: 'plugins_api=$declared',
        );
        expect(result.matrix.isServerSourced('pluginsSupported'), isTrue);
      }
    },
  );

  test('plugin metadata is restricted to safe GET', () async {
    const valid = '/v9/server-declared/plugins';
    final accepted = await _run(
      200,
      _caps(plugins: true, endpoint: {'method': 'GET', 'path': valid}),
    );
    final request = accepted.requests.singleWhere((r) => r.url.path == valid);
    expect(request.followRedirects, isFalse);
    expect(
      accepted.requests.map((r) => r.url.path),
      isNot(contains('/v1/plugins')),
    );

    for (final endpoint in [
      {'method': 'PUT', 'path': '/v1/plugins'},
      {'method': 'GET', 'path': 'https://evil.example/v1/plugins'},
      {'method': 'GET', 'path': '/v1/plugins/install'},
    ]) {
      final rejected = await _run(
        200,
        _caps(plugins: true, endpoint: endpoint),
      );
      expect(
        rejected.requests.map((r) => r.url.host),
        everyElement('127.0.0.1'),
      );
      expect(
        rejected.requests.map((r) => r.url.path),
        isNot(contains(endpoint['path'])),
      );
    }
  });

  test('capabilities status and body come from one response', () async {
    for (final laterStatus in [401, 500, 302]) {
      final body = _caps(toggle: false, plugins: false);
      final result = await _run(
        200,
        body,
        responses: [(200, body), (laterStatus, '{not-json')],
      );
      expect(
        [result.matrix.skillsToggle, result.matrix.pluginsSupported],
        [CapState.no, CapState.no],
      );
      expect(
        result.requests.where((r) => r.url.path == '/v1/capabilities'),
        hasLength(1),
      );
    }
    final result = await _run(302, _caps(toggle: true, plugins: true));
    final request = result.requests.singleWhere(
      (r) => r.url.path == '/v1/capabilities',
    );
    expect(request.followRedirects, isFalse);
    expect(result.matrix.skillsToggle, CapState.unknown);
    expect(result.matrix.isServerSourced('skillsToggle'), isFalse);
  });
}
