import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/attachment_draft.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hermes_compatibility_smoke_test.dart'
    show fixtureCredential, fixturePort, host;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('Mounted owner: durable mixed attachment turn completes', () async {
    final port = fixturePort('HCONSOLE_QA_DASHBOARD_PORT');
    final url = 'http://$host:$port';
    final dashboard = DashboardClient(
      host: host,
      port: port,
      basicUser: 'fixture-owner',
      basicPass: fixtureCredential('HCONSOLE_QA_DASHBOARD_PASSWORD'),
    );
    final connection = SavedConnection(
      id: 'mounted-attachment-fixture',
      label: 'Fixture',
      host: host,
      port: port,
      apiKey: 'fixture-unused',
      dashboardUrl: url,
      onDeviceLoopback: true,
    );
    final client = TuiGatewayClient(connection, dashboard: dashboard);
    addTearDown(dashboard.close);
    addTearDown(client.close);
    // ignore: invalid_use_of_visible_for_testing_member
    FlutterSecureStorage.setMockInitialValues({});
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    final chat = ActiveChat(
      connection: connection,
      sessionId: 'mob-mounted-attachment-fixture',
      sessionTitle: 'Attachment fixture',
      notifications: null,
      onTerminal: () {},
      desktopGateway: client,
      storedMessageLoader: (_, _) async => const [],
    );
    addTearDown(chat.dispose);
    final attachments = <AttachmentDraft>[];
    for (final filename in ['fixture.bin', 'fixture.JPG', 'fixture.avif']) {
      final local = File(
        '${Platform.environment['HCONSOLE_QA_ATTACHMENT_DIR']}/$filename',
      );
      attachments.add(
        AttachmentDraft(
          localId: filename,
          type: filename.endsWith('.avif')
              ? AttachmentType.image
              : AttachmentType.document,
          name: filename,
          mimeType: 'application/octet-stream',
          sizeBytes: await local.length(),
          localPath: local.path,
        ),
      );
    }
    await client.connect();
    expect(client.usesSharedSessionAuthority, isTrue);
    final store = TurnOutboxStore();
    final now = DateTime.now().millisecondsSinceEpoch;
    final delivery = ActiveTurnDelivery(
      prepared: PreparedTurn(
        connectionId: connection.id,
        sessionId: 'mob-mounted-attachment-fixture',
        clientTurnId: 'hconsole-mounted-mixed-attachments',
        createdAtMs: now,
        updatedAtMs: now,
        text: 'Answer the mixed fixture.',
        model: '',
        profile: 'default',
        attachments: attachments,
        queued: true,
      ),
      store: store,
    );
    expect(await chat.enqueuePreparedTurn(delivery), isTrue);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (delivery.current.state != PreparedTurnState.terminal &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(delivery.current.state, PreparedTurnState.terminal);
    expect(delivery.current.sharedPrompt?.admissionId, isNotEmpty);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
