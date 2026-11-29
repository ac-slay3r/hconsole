import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/pairing_link.dart';
import 'package:hermes_android/core/services/server_setup_generator.dart';
import 'package:hermes_android/core/services/server_setup_payload.g.dart';

void main() {
  test('every Linux mode carries the reviewed script without a download', () {
    for (final (command, name) in [
      (ServerSetupGenerator.setupCommand, 'hermes-mobile-setup.sh'),
      (ServerSetupGenerator.guideCommand, 'hermes-mobile-setup.sh'),
      (ServerSetupGenerator.pairCommand, 'hermes-pair.sh'),
      (ServerSetupGenerator.pairWithLinkCommand, 'hermes-pair.sh'),
    ]) {
      final source = File('scripts/$name').readAsStringSync();
      expect(command, contains(source));
      expect(command, isNot(contains('raw.githubusercontent.com')));
      expect(
        command.indexOf('sha256sum -c -'),
        lessThan(command.lastIndexOf('&& sh ')),
      );
      expect(command, contains("<<'HCONSOLE_SCRIPT_PAYLOAD'"));
    }
  });

  test('only automatic setup asks the helper to change settings', () {
    expect(
      ServerSetupGenerator.setupCommand,
      endsWith(' --setup --show-link\n)'),
    );
    expect(ServerSetupGenerator.guideCommand, endsWith(' --guide\n)'));
    expect(ServerSetupGenerator.pairCommand, endsWith('&& sh "\$file"\n)'));
    expect(
      ServerSetupGenerator.pairWithLinkCommand,
      endsWith(' --show-link\n)'),
    );
  });

  test('the embedded SHA-256 pins cover the exact bundled shell payloads', () {
    expect(
      sha256.convert(utf8.encode(setupPayload)).toString(),
      ServerSetupGenerator.setupScriptSha256,
    );
    expect(
      sha256.convert(File('scripts/hermes-pair.sh').readAsBytesSync()).toString(),
      ServerSetupGenerator.pairScriptSha256,
    );
  });

  test('a changed bundled payload cannot run', () async {
    final fixture = await Directory.systemTemp.createTemp('hconsole-tamper-');
    addTearDown(() => fixture.delete(recursive: true));
    final marker = File('${fixture.path}/executed');
    final command = ServerSetupGenerator.guideCommand.replaceFirst(
      '#!/bin/sh\n',
      '#!/bin/sh\ntouch "\$HCONSOLE_TAMPER_MARKER"\n',
    );
    final result = await Process.run(
      'sh',
      ['-c', command],
      environment: {
        ...Platform.environment,
        'HCONSOLE_TAMPER_MARKER': marker.path,
      },
    );
    expect(result.exitCode, isNonZero);
    expect(marker.existsSync(), isFalse);
    expect(result.stdout, contains('FAILED'));
  });

  test('the copied guide works without fetching the helper', () async {
    final result = await Process.run('sh', [
      '-c',
      ServerSetupGenerator.guideCommand,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('OK'));
    expect(result.stderr, contains('API_SERVER_KEY'));
    expect(
      '${result.stdout}${result.stderr}',
      isNot(contains('hermes://pair?')),
    );
  });

  test('pair-only script is Linux-only and contains no service mutation', () {
    final source = File('scripts/hermes-pair.sh').readAsStringSync();
    expect(
      source,
      contains('systemctl --user is-active --quiet hermes-gateway.service'),
    );
    expect(source, contains('loopback and 0.0.0.0 are not reachable'));
    expect(source, isNot(contains('daemon-reload')));
    expect(source, isNot(contains('enable ')));
    expect(source, isNot(contains('restart ')));
  });

  test('buildPairingLink round-trips the REST Gateway and Dashboard', () {
    final link = ServerSetupGenerator.buildPairingLink(
      host: '100.77.1.2',
      port: 8642,
      token: 'pair-token',
      dashboardUrl: 'http://100.77.1.2:9119',
    );
    final parsed = PairingLink.tryParse(
      '$link&dashboard_user=daeroh&dashboard_password=test-password',
    );
    expect(parsed, isNotNull);
    expect(parsed!.host, '100.77.1.2');
    expect(parsed.port, 8642);
    expect(parsed.token, 'pair-token');
    expect(parsed.dashboardUrl, 'http://100.77.1.2:9119');
    expect(parsed.dashboardUsername, 'daeroh');
    expect(parsed.dashboardPassword, 'test-password');
  });

  test('pairing guidance remains short and refuses server secrets', () {
    final prompt = ServerSetupGenerator.agentPrompt;
    expect(prompt.length, lessThan(2000));
    expect(prompt, contains('Do not retrieve links, QR codes, tokens, keys'));
    expect(prompt, contains('Never ask the owner to paste them into chat'));
    expect(prompt, isNot(contains('API_SERVER_KEY=')));
    expect(prompt.toLowerCase(), isNot(contains('-----begin')));
  });
}
