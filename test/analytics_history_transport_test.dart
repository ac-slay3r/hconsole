import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/mission_control_repository.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:hermes_android/core/services/shared_gateway_pool.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _mount = 'https://dashboard.invalid/Hermes';
const _path =
    'sessions/s1/messages?profile=work&limit=100&order=latest'
    '&offset=0&inline_images=false&tool_preview_chars=1';
const _token = 'analytics-fixture';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final requests = <http.Request>[];
  setUp(requests.clear);
  tearDown(SharedGatewayPool.instance.closeAll);

  MissionControlRepository repository({
    bool redirect = false,
    String? endpoint = _mount,
    bool hasToken = true,
    bool hasScope = true,
  }) {
    final connection = SavedConnection(
      id: 'analytics',
      label: 'Lab',
      host: 'gateway.invalid',
      port: 8642,
      useHttps: true,
      apiKey: '',
      dashboardUrl: endpoint,
      dashboardAuthMode: AuthMode.sessionToken,
    );
    FlutterSecureStorage.setMockInitialValues({
      if (hasToken) 'dash_token_${connection.id}': _token,
      if (hasScope && endpoint != null)
        'dash_scopev1_${connection.id}': dashboardCredentialScope(
          connection,
          token: _token,
        )!,
    });
    final repo = http.runWithClient(
      () => MissionControlRepository.forConnection(connection),
      () => MockClient((request) async {
        requests.add(request);
        if (redirect && requests.length == 1) {
          return http.Response(
            '',
            302,
            headers: {'location': '/Other/api/$_path'},
          );
        }
        return http.Response('{"messages":[]}', 200);
      }),
    );
    addTearDown(repo.close);
    return repo;
  }

  test(
    'analytics rejects a same-origin redirect without a second GET',
    () async {
      final get = repository(redirect: true).analyticsGet!;
      DashboardHttpException? rejection;
      try {
        await get(_path, () => true);
      } on DashboardHttpException catch (error) {
        rejection = error;
      }
      expect(requests.map((r) => '${r.method} ${r.url}'), [
        'GET $_mount/api/$_path',
      ]);
      expect(rejection?.statusCode, 302);
    },
  );

  test('analytics reads from the paired mount only while open', () async {
    final repo = repository();
    final get = repo.analyticsGet!;
    expect(await get(_path, () => true), {'messages': []});
    final request = requests.single;
    expect(request.method, 'GET');
    expect(request.url.toString(), '$_mount/api/$_path');
    expect(request.headers['x-hermes-session-token'], _token);
    expect(request.followRedirects, isFalse);
    repo.close();
    await expectLater(
      get(_path, () => true),
      throwsA(isA<http.ClientException>()),
    );
    expect(requests, hasLength(1));
  });

  for (final hasToken in [false, true]) {
    test(
      'no discovery with ${hasToken ? 'unbound' : 'missing'} token',
      () async {
        final get = repository(
          hasToken: hasToken,
          hasScope: false,
        ).analyticsGet!;
        await expectLater(
          get(_path, () => true),
          throwsA(isA<DashboardAuthException>()),
        );
        expect(requests, isEmpty);
      },
    );
  }

  test('no analytics fallback without a saved Dashboard endpoint', () {
    expect(repository(endpoint: null).analyticsGet, isNull);
    expect(requests, isEmpty);
  });

  test('analytics rechecks dispatch permission after auth', () async {
    final get = repository().analyticsGet!;
    var valid = true;
    final read = get(_path, () => valid);
    valid = false;
    await expectLater(read, throwsStateError);
    expect(requests, isEmpty);
  });
}
