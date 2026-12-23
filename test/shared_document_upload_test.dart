import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late Directory scratch;
  late File document;
  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('hconsole-document-');
    document = await File(
      '${scratch.path}/notes.txt',
    ).writeAsString('file bytes');
  });
  tearDown(() => scratch.delete(recursive: true));

  DashboardClient dashboard(MockClient client) => DashboardClient(
    host: '127.0.0.1',
    port: 1,
    manualToken: 'test-dashboard-auth',
    httpClientOverride: client,
  );

  test(
    'dashboard stages a multipart document for the selected profile',
    () async {
      const descriptor = {
        'install_id': 'test-install',
        'profile_home': '/profiles/example',
        'path': '/profiles/example/uploads/web-abc-notes.txt',
      };
      final client = dashboard(
        MockClient((request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/api/chat/file-upload');
          expect(request.url.queryParameters, {'profile': 'profile #1'});
          expect(
            request.headers['content-type'],
            startsWith('multipart/form-data;'),
          );
          expect(request.body, contains('name="file"; filename="notes.txt"'));
          expect(request.body, contains('file bytes'));
          return http.Response(
            jsonEncode({'ok': true, 'staged_upload': descriptor}),
            200,
          );
        }),
      );
      expect(
        await client.stageChatDocument(
          filePath: document.path,
          filename: 'notes.txt',
          profile: 'profile #1',
          canDispatch: () => true,
        ),
        descriptor,
      );
    },
  );

  test('no upload is dispatched after the attempt is revoked', () async {
    final client = dashboard(
      MockClient((_) async {
        fail('Cancelled document reached the HTTP client');
      }),
    );
    await expectLater(
      client.stageChatDocument(
        filePath: document.path,
        filename: 'notes.txt',
        canDispatch: () => false,
      ),
      throwsStateError,
    );
  });

  test('no server path fallback if the upload receipt is missing', () async {
    final client = dashboard(
      MockClient(
        (_) async => http.Response(
          jsonEncode({'ok': true, 'path': '/uploads/file'}),
          200,
        ),
      ),
    );
    await expectLater(
      client.stageChatDocument(
        filePath: document.path,
        filename: 'notes.txt',
        canDispatch: () => true,
      ),
      throwsFormatException,
    );
  });

  test('no upload is retried after a 401 on a revoked attempt', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    var eligible = true;
    var posts = 0;
    final client = dashboard(
      MockClient((_) async {
        posts++;
        entered.complete();
        await release.future;
        return http.Response('', 401);
      }),
    );
    final result = client.stageChatDocument(
      filePath: document.path,
      filename: 'notes.txt',
      canDispatch: () => eligible,
    );
    final failure = expectLater(result, throwsA(anything));
    await entered.future;
    eligible = false;
    release.complete();
    await failure;
    expect(posts, 1);
  });
}
