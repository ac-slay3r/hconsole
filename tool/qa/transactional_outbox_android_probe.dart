// Debug QA entrypoint. Do not run against the production application ID.
// Launch once with the QA app's data empty, force-stop it without clearing
// data, then launch again. Check logcat for both named success markers.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/models/desktop_session_config.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hermes_android/core/services/secure_storage_policy.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';

const _connection = 'outbox-native-qa';
const _session = 'outbox-native-session';
const _profile = 'default';
const _base = 'https://outbox-native.example/CaseSensitive';
const _legacyKey = 'chat_turn_outbox_v1';
const _native = MethodChannel('hconsole/transactional_turn_outbox');
const _scenario = String.fromEnvironment(
  'HCONSOLE_OUTBOX_PROBE',
  defaultValue: 'after',
);

PreparedTurn _message(String id) {
  final now = DateTime.now().millisecondsSinceEpoch;
  return PreparedTurn(
    connectionId: _connection,
    sessionId: _session,
    clientTurnId: id,
    createdAtMs: now,
    updatedAtMs: now,
    text: 'native-outbox-probe-$id',
    model: '',
    profile: _profile,
    attachments: const [],
    queued: true,
    queueDashboardBase: _base,
  );
}

void _require(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  if (_scenario == 'migration-crash') {
    try {
      await _migrationCrashProbe();
    } catch (error, stack) {
      debugPrint('OUTBOX_NATIVE_PROBE_FAILED $error\n$stack');
    }
    return;
  }
  if (_scenario == 'wire') {
    try {
      await _mountedWireProbe();
    } catch (error, stack) {
      debugPrint('OUTBOX_NATIVE_PROBE_FAILED $error\n$stack');
    }
    return;
  }
  final store = TurnOutboxStore();
  Future<List<PreparedTurn>> load() =>
      store.loadAllForChat(_connection, _session, profile: _profile);
  try {
    // Only a disposable QA app may run this entrypoint. Seed the legacy path
    // before the native store first sees it; on reopen ignore the old snapshot.
    final initial = await _native.invokeMapMethod<String, Object>('read');
    if (initial == null) {
      final legacy = _message('legacy').copyWith(queueOrder: 0);
      if (_scenario == 'malformed') {
        await sharedSecureStorage.write(
          key: _legacyKey,
          value: '{invalid legacy',
        );
        var refused = false;
        try {
          await load();
        } on FormatException {
          refused = true;
        } on StateError {
          refused = true;
        }
        _require(refused, 'Malformed legacy snapshot was accepted');
        _require(
          await _native.invokeMapMethod<String, Object>('read') == null,
          'native authority initialized despite malformed legacy input',
        );
        debugPrint('OUTBOX_NATIVE_MALFORMED_MIGRATION_REFUSED');
        return;
      }
      await sharedSecureStorage.write(
        key: _legacyKey,
        value: jsonEncode({legacy.storageId: legacy.toJson()}),
      );
      final migrated = (await load()).single;
      _require(
        migrated.clientTurnId == 'legacy',
        'valid legacy migration lost a row',
      );
      await store.delete(migrated);
      // A stale revision must not overwrite the committed migrated state.
      _require(
        await _native.invokeMethod<int>('commit', {
              'revision': 0,
              'payload': '{}',
            }) ==
            null,
        'native CAS accepted stale revision',
      );
      debugPrint('OUTBOX_NATIVE_MIGRATION_CAS_VERIFIED');
    }
    final rows = await load();
    if (rows.isEmpty) {
      final committed = await Future.wait([
        store.appendSharedQueue(_message('head')),
        TurnOutboxStore().appendSharedQueue(_message('tail')),
      ]);
      _require(
        committed[0].queueOrder == 0 && committed[1].queueOrder == 1,
        'wrong FIFO positions',
      );
      if (_scenario == 'before') {
        debugPrint('OUTBOX_NATIVE_BEFORE_CLAIM_READY');
        return;
      }
      final a = ActiveTurnDelivery(prepared: committed[0], store: store);
      final b = ActiveTurnDelivery(
        prepared: committed[0],
        store: TurnOutboxStore(),
      );
      final claims = await Future.wait([
        a.beginTransport(PreparedTurnTransport.desktop),
        b.beginTransport(PreparedTurnTransport.desktop),
      ]);
      _require(claims[0] && !claims[1], 'claim was not exclusive');
      _require(
        await a.prepareSharedSubmission(
          const PreparedSharedPrompt(
            dashboardBase: _base,
            sessionId: _session,
            profileId: 'owner',
            submissionId: 'head',
            profileSelector: _profile,
          ),
        ),
        'pre-wire marker did not commit',
      );
      debugPrint('OUTBOX_NATIVE_POST_HANDOFF_COMMITTED');
      return;
    }
    _require(rows.length == 2, 'rows lost across process death');
    final head = rows[0], tail = rows[1];
    if (_scenario == 'before') {
      _require(
        head.state == PreparedTurnState.prepared &&
            tail.state == PreparedTurnState.prepared,
        'pre-wire rows changed after process death',
      );
      final first = ActiveTurnDelivery(prepared: head, store: store);
      _require(
        await first.beginTransport(PreparedTurnTransport.desktop),
        'head no longer claimable',
      );
      debugPrint('OUTBOX_NATIVE_PRE_CLAIM_REOPEN_VERIFIED');
      return;
    }
    _require(
      head.clientTurnId == 'head' &&
          head.isUnsettledSharedDelivery &&
          head.sharedPrompt?.submissionId == 'head' &&
          head.sharedPrompt?.dashboardBase == _base &&
          head.sharedPrompt?.admissionId == null,
      'no-ACK fence was lost',
    );
    _require(
      tail.clientTurnId == 'tail' && tail.state == PreparedTurnState.prepared,
      'tail was modified',
    );
    final follower = ActiveTurnDelivery(prepared: tail, store: store);
    _require(
      !await follower.beginTransport(PreparedTurnTransport.desktop),
      'follower escaped the orphan',
    );
    debugPrint('OUTBOX_NATIVE_ORPHAN_REOPEN_VERIFIED');
  } catch (error, stack) {
    debugPrint('OUTBOX_NATIVE_PROBE_FAILED $error\n$stack');
  }
}

// Fixture-only credentials are supplied by hermes_compatibility_smoke.py.
Future<void> _mountedWireProbe() async {
  const port = int.fromEnvironment('HCONSOLE_OUTBOX_PORT');
  const password = String.fromEnvironment('HCONSOLE_OUTBOX_TEST_PASSWORD');
  const host = '127.0.0.1';
  const prompt = 'Reply to the native outbox process-death fixture.';
  const headId = 'native-wire-head';
  const tailId = 'native-wire-tail';
  const fixtureSessionKey = 'outbox-native-wire-fixture-session';
  _require(
    port > 1024 && RegExp(r'^fixture-[0-9a-f]{64}$').hasMatch(password),
    'missing synthetic wire fixture',
  );
  final dashboard = DashboardClient(
    host: host,
    port: port,
    basicUser: 'hconsole-smoke',
    basicPass: password,
  );
  final connection = SavedConnection(
    id: _connection,
    label: 'Outbox device probe',
    host: host,
    port: port,
    apiKey: 'unused',
    dashboardUrl: 'http://$host:$port',
    onDeviceLoopback: true,
  );
  final client = TuiGatewayClient(connection, dashboard: dashboard);
  final outbox = TurnOutboxStore();
  final preferences = await SharedPreferences.getInstance();
  final savedSession = preferences.getString(fixtureSessionKey);
  try {
    await client.connect();
    _require(
      client.usesSharedSessionAuthority,
      'fixture is not mounted Shared',
    );
    if (savedSession == null) {
      final session = await client.createForFirstSubmitConfigured(
        profile: _profile,
        config: const DesktopSessionCreateConfig(
          reasoningEffort: DesktopReasoningEffort.high,
        ),
      );
      _require(
        await preferences.setString(fixtureSessionKey, session.storedSessionId),
        'fixture locator not written',
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      Future<PreparedTurn> append(String id, String text) =>
          outbox.appendSharedQueue(
            PreparedTurn(
              connectionId: connection.id,
              sessionId: session.storedSessionId,
              clientTurnId: id,
              createdAtMs: now,
              updatedAtMs: now,
              text: text,
              model: '',
              profile: _profile,
              queued: true,
              attachments: const [],
              queueDashboardBase: client.sharedDashboardBase,
              queueProfileId: client.sharedProfileForSession(
                session.storedSessionId,
              ),
            ),
          );
      final head = await append(headId, prompt);
      await append(tailId, 'This successor must not cross the wire.');
      final owner = ActiveTurnDelivery(prepared: head, store: outbox);
      final stale = ActiveTurnDelivery(
        prepared: head,
        store: TurnOutboxStore(),
      );
      final claims = await Future.wait([
        owner.beginTransport(PreparedTurnTransport.desktop),
        stale.beginTransport(PreparedTurnTransport.desktop),
      ]);
      _require(claims[0] && !claims[1], 'mounted head was not exclusive');
      await TuiGatewayClient.withSharedSubmissionIdentity(
        headId,
        () => client.submitPrompt(session.runtimeSessionId, prompt),
        beforeSubmit: owner.prepareSharedSubmission,
        onAdmission: (scope) async {
          _require(
            scope.admissionId != null,
            'missing authoritative admission',
          );
          debugPrint('OUTBOX_ANDROID_MOUNTED_WIRE_ACCEPTED_ACK_NOT_SAVED');
          await Completer<void>()
              .future; // Host intentionally kills the process here.
        },
      );
      throw StateError('fixture did not stop at the ACK boundary');
    }
    final rows = await outbox.loadAllForChat(
      connection.id,
      savedSession,
      profile: _profile,
    );
    _require(
      rows.length == 2 &&
          rows.first.clientTurnId == headId &&
          rows.first.sharedPrompt?.submissionId == headId &&
          rows.first.isUnsettledSharedDelivery &&
          rows.first.sharedPrompt?.admissionId == null &&
          rows.last.clientTurnId == tailId,
      'mounted orphan was not durable',
    );
    final follower = ActiveTurnDelivery(
      prepared: rows.last,
      store: TurnOutboxStore(),
    );
    _require(
      !await follower.beginTransport(PreparedTurnTransport.desktop),
      'mounted successor acquired orphaned head',
    );
    final reopened = await client.resumeExisting(savedSession);
    final texts = reopened.messages.map((message) => message.text).toList();
    _require(
      texts.where((text) => text == prompt).length == 1 &&
          !texts.contains('This successor must not cross the wire.'),
      'mounted transcript has wrong submission counts',
    );
    debugPrint('OUTBOX_ANDROID_MOUNTED_CRASH_ORPHAN_WIRE_VERIFIED');
  } finally {
    await client.close();
    dashboard.close();
  }
}

Future<void> _migrationCrashProbe() async {
  const phaseKey = 'outbox-migration-crash-phase';
  final prefs = await SharedPreferences.getInstance();
  final phase = prefs.getString(phaseKey);
  final store = TurnOutboxStore();
  Future<List<PreparedTurn>> load() =>
      store.loadAllForChat(_connection, _session, profile: _profile);
  final seed = _message('legacy');
  final legacy = {...seed.toJson(), 'queue_order': 0}
    ..remove('queue_dashboard_base');
  if (phase == null) {
    final payload = jsonEncode({seed.storageId: legacy});
    await sharedSecureStorage.write(key: _legacyKey, value: payload);
    _require(
      await prefs.setString(phaseKey, 'interrupted'),
      'fixture phase not durable',
    );
    await _native.invokeMethod<int>('commit', {
      'revision': 0,
      'payload': payload,
      'qaHoldAfterKey': true,
    });
    throw StateError('QA barrier unexpectedly returned');
  }
  if (phase == 'interrupted') {
    final migrated = (await load()).single;
    _require(
      migrated.clientTurnId == 'legacy' && migrated.legacyQueueUnbound,
      'interrupted import lost the legacy row or its quarantine',
    );
    final stale = ActiveTurnDelivery(prepared: migrated, store: store);
    _require(
      !await stale.beginTransport(PreparedTurnTransport.desktop),
      'imported row acquired transport',
    );
    await store.delete(migrated);
    var recreated = false;
    try {
      await store.save(migrated);
      recreated = true;
    } on StateError {
      // The removed imported identity cannot be re-created by an upsert.
    }
    _require(!recreated, 'stale imported row was re-created');
    _require((await load()).isEmpty, 'fixture row was not durably removed');
    _require(
      await prefs.setString(phaseKey, 'committed'),
      'fixture phase not durable',
    );
    debugPrint('OUTBOX_QA_RESTARTED_INITIAL_MIGRATION');
    return;
  }
  _require(
    await sharedSecureStorage.read(key: _legacyKey) != null,
    'fixture must still have a stale legacy snapshot',
  );
  var refused = false;
  try {
    await load();
  } on PlatformException catch (error) {
    refused = error.code == 'outbox_unavailable';
  }
  _require(refused, 'database loss was mistaken for first migration');
  debugPrint('OUTBOX_QA_COMMITTED_DATABASE_LOSS_REFUSED');
}
