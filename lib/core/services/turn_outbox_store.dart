import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/attachment_draft.dart';
import '../models/prepared_turn.dart';
import 'attachment_uploader.dart';
import 'saved_gateway_binding.dart';
import 'secure_storage_policy.dart';
import 'session_deletion.dart';

/// Contrato mínimo que consume el lifecycle de un turno activo. Permite probar
/// cada frontera sin Keystore ni red y mantiene la implementación cifrada como
/// detalle de [TurnOutboxStore].
abstract interface class TurnOutboxPersistence {
  Future<void> save(PreparedTurn turn);

  Future<void> delete(PreparedTurn turn);
}

/// Capacidad adicional para retirar un rechazo demostrado antes del ACK.
///
/// Se mantiene separada de [TurnOutboxPersistence] para no convertir un delete
/// genérico de fakes/otros stores en una promesa falsa de tombstone durable.
abstract interface class FailedPreparedTurnDiscardPersistence {
  Future<bool> discardFailedBeforeAcceptance(PreparedTurn turn);
}

final class _FailedPreparedTurnDiscard {
  static const recordType = 'failed_before_acceptance_discard';
  static const schemaVersion = 1;

  final String connectionId;
  final String profile;
  final String sessionId;
  final String clientTurnId;
  final int discardedAtMs;

  const _FailedPreparedTurnDiscard({
    required this.connectionId,
    required this.profile,
    required this.sessionId,
    required this.clientTurnId,
    required this.discardedAtMs,
  });

  String get identity =>
      jsonEncode([connectionId, profile, sessionId, clientTurnId]);

  Map<String, dynamic> toJson() => <String, dynamic>{
    'record_type': recordType,
    'schema_version': schemaVersion,
    'connection_id': connectionId,
    'profile': profile,
    'session_id': sessionId,
    'client_turn_id': clientTurnId,
    'discarded_at_ms': discardedAtMs,
  };

  factory _FailedPreparedTurnDiscard.fromJson(Map<String, dynamic> json) {
    String requiredString(String key) {
      final value = (json[key] ?? '').toString();
      if (value.isEmpty) throw FormatException('Missing $key');
      return value;
    }

    if (json['record_type'] != recordType ||
        json['schema_version'] != schemaVersion) {
      throw const FormatException('Unsupported discard tombstone');
    }
    final discardedAtMs = (json['discarded_at_ms'] as num?)?.toInt() ?? 0;
    if (discardedAtMs <= 0) {
      throw const FormatException('Invalid discard timestamp');
    }
    return _FailedPreparedTurnDiscard(
      connectionId: requiredString('connection_id'),
      profile: requiredString('profile'),
      sessionId: requiredString('session_id'),
      clientTurnId: requiredString('client_turn_id'),
      discardedAtMs: discardedAtMs,
    );
  }
}

/// Routing metadata and, for new settlements, an exact terminal witness.
/// One encrypted commit preserves both across predecessor compaction.
final class _SharedDraftBinding {
  static const type = 'shared_draft_binding_v1';
  final String connectionId, profile, draftId, canonicalId, dashboardBase;
  final PreparedSharedPrompt? settledAdmission;
  final SharedReceiptReply? reply;

  // Count encoded text (including escapes), not UTF-16 code units.
  static const maxReplyBytes = 32 * 1024;
  static const maxTotalReplyBytes = 256 * 1024;
  static int replyBytes(String text) => utf8.encode(jsonEncode(text)).length;

  const _SharedDraftBinding(
    this.connectionId,
    this.profile,
    this.draftId,
    this.canonicalId,
    this.dashboardBase, [
    this.settledAdmission,
    this.reply,
  ]);

  _SharedDraftBinding withReply(SharedReceiptReply? reply) =>
      _SharedDraftBinding(
        connectionId,
        profile,
        draftId,
        canonicalId,
        dashboardBase,
        settledAdmission,
        reply,
      );

  bool get valid =>
      connectionId.isNotEmpty &&
      profile.isNotEmpty &&
      ((draftId.startsWith('mob-') && canonicalId != draftId) ||
          (settledAdmission != null && canonicalId == draftId)) &&
      canonicalId.isNotEmpty &&
      canonicalId == canonicalId.trim() &&
      SavedGatewayBinding.canonicalBase(dashboardBase) == dashboardBase;

  String get key =>
      '$type:${jsonEncode([connectionId, profile, draftId, canonicalId, dashboardBase, if (settledAdmission case final admission?) admission.toJson()])}';

  Map<String, Object> toJson() => {
    'record_type': type,
    'connection_id': connectionId,
    'profile': profile,
    'draft_id': draftId,
    'canonical_id': canonicalId,
    'dashboard_base': dashboardBase,
    if (settledAdmission case final admission?)
      'settled_admission': admission.toJson(),
    if (reply case final saved?)
      'receipt_reply': {
        'text': saved.text,
        'assistant_row_id': ?saved.assistantRowId,
      },
  };

  factory _SharedDraftBinding.fromJson(Map<String, dynamic> value) {
    String field(String key) =>
        value[key] is String ? value[key] as String : '';
    final admission = PreparedSharedPrompt.fromJson(value['settled_admission']);
    if (value.containsKey('settled_admission') &&
        (admission?.admissionId == null ||
            admission!.sessionId != field('canonical_id') ||
            admission.dashboardBase != field('dashboard_base'))) {
      throw const FormatException('Invalid Shared terminal witness');
    }
    final rawReply = value['receipt_reply'];
    final text = rawReply is Map ? rawReply['text'] : null;
    final row = rawReply is Map ? rawReply['assistant_row_id'] : null;
    final result = _SharedDraftBinding(
      field('connection_id'),
      field('profile'),
      field('draft_id'),
      field('canonical_id'),
      field('dashboard_base'),
      admission,
      admission != null && text is String && replyBytes(text) <= maxReplyBytes
          ? SharedReceiptReply(text, row is int && row > 0 ? row : null)
          : null,
    );
    if (!result.valid) {
      throw const FormatException('Invalid Shared draft binding');
    }
    return result;
  }
}

const _outboxChannel = MethodChannel('hconsole/transactional_turn_outbox');

/// Cancels a single composer reservation, not an active Hermes turn.
/// The outbox closes this window when the reservation becomes claimable.
final class SharedAttachmentEnqueueCancellation {
  bool _authorized = false;
  bool _cancelled = false;

  bool get canCancel => !_authorized && !_cancelled;
  bool get cancelled => _cancelled;

  void cancel() {
    if (canCancel) _cancelled = true;
  }
}

Future<({int revision, String payload})?> _readNativeOutbox() async {
  final data = await _outboxChannel.invokeMapMethod<String, Object>('read');
  if (data == null) return null;
  final revision = data['revision'], payload = data['payload'];
  if (revision is! int ||
      revision <= 0 ||
      payload is! String ||
      payload.isEmpty) {
    throw StateError('Invalid encrypted outbox revision');
  }
  return (revision: revision, payload: payload);
}

final class _TurnOutboxState {
  int revision = 0;
  final bindings = <String, _SharedDraftBinding>{};
  void removeBindingsWhere(bool Function(_SharedDraftBinding) matches) {
    final before = bindings.length;
    bindings.removeWhere((_, binding) => matches(binding));
    if (before != bindings.length) dirty = true;
  }

  final Map<String, PreparedTurn> turns;
  final Map<String, _FailedPreparedTurnDiscard> discards;
  final Set<String> retiredDiscardIdentities;
  bool dirty;

  _TurnOutboxState({
    Map<String, PreparedTurn>? turns,
    Map<String, _FailedPreparedTurnDiscard>? discards,
  }) : turns = turns ?? <String, PreparedTurn>{},
       discards = discards ?? <String, _FailedPreparedTurnDiscard>{},
       retiredDiscardIdentities = <String>{},
       dirty = false;
}

/// Única vista permitida para diagnóstico: contadores y edad, nunca IDs,
/// texto, configuración, adjuntos o rutas de la outbox cifrada.
class TurnOutboxDiagnosticSummary {
  final Map<PreparedTurnState, int> counts;
  final int? oldestPendingUpdatedAtMs;

  const TurnOutboxDiagnosticSummary({
    required this.counts,
    required this.oldestPendingUpdatedAtMs,
  });
}

final class _DeferredAttachmentCleanup {
  final AttachmentDraft attachment;
  final Future<void> Function(List<AttachmentDraft>) cleanup;

  const _DeferredAttachmentCleanup(this.attachment, this.cleanup);
}

/// Serializa el inventario compartido de copias privadas. La admisión es
/// síncrona: un save de outbox ya invocado precede a una limpieza posterior.
class AttachmentOwnershipCoordinator {
  static final Queue<Future<void> Function()> _operations = Queue();
  static bool _operationRunning = false;
  static final Map<int, List<AttachmentDraft>> _pendingOwners = {};
  static final Map<int, List<AttachmentDraft>> _producerOwners = {};
  static final List<_DeferredAttachmentCleanup> _deferredCleanups = [];
  static int _nextPendingOwner = 0;
  static final Object _ownershipZoneKey = Object();

  static int? reservePendingOwner(Iterable<AttachmentDraft> attachments) {
    final owned = attachments
        .where((item) => item.uploadState != AttachmentUploadState.removed)
        .toList(growable: false);
    if (owned.isEmpty) return null;
    final token = ++_nextPendingOwner;
    _pendingOwners[token] = owned;
    return token;
  }

  static Future<void> withdrawPendingOwner(
    int? token,
    Future<void> Function(List<AttachmentDraft>) cleanup,
  ) {
    if (token == null) return Future<void>.value();
    return serialize(() async {
      if (_pendingOwners.remove(token) == null) return;
      await _runReadyCleanups();
    });
  }

  static int? retainProducer(Iterable<AttachmentDraft> attachments) {
    final retained = attachments
        .where((item) => item.uploadState != AttachmentUploadState.removed)
        .toList(growable: false);
    if (retained.isEmpty) return null;
    final token = ++_nextPendingOwner;
    _producerOwners[token] = retained;
    return token;
  }

  static void updateProducerRetention(
    int? token,
    Iterable<AttachmentDraft> attachments,
  ) {
    if (token == null) return;
    _producerOwners[token] = attachments
        .where((item) => item.uploadState != AttachmentUploadState.removed)
        .toList(growable: false);
  }

  static Future<void> releaseProducer(
    int? token,
    Future<void> Function(List<AttachmentDraft>) cleanup,
  ) {
    if (token == null) return Future<void>.value();
    return serialize(() async {
      final released = _producerOwners.remove(token);
      if (released == null) return;
      for (final attachment in released) {
        deferCleanup(attachment, cleanup);
      }
      await _runReadyCleanups();
    });
  }

  static Future<void> _runReadyCleanups() async {
    final ready = _deferredCleanups
        .where((item) => !hasPendingOwner(item.attachment))
        .toList(growable: false);
    _deferredCleanups.removeWhere(ready.contains);
    for (final item in ready) {
      await item.cleanup([item.attachment]);
    }
  }

  static void deferCleanup(
    AttachmentDraft attachment,
    Future<void> Function(List<AttachmentDraft>) cleanup,
  ) {
    if (_deferredCleanups.any(
      (item) => _sameAttachment(item.attachment, attachment),
    )) {
      return;
    }
    _deferredCleanups.add(_DeferredAttachmentCleanup(attachment, cleanup));
  }

  static bool _sameAttachment(AttachmentDraft left, AttachmentDraft right) =>
      left.localPath == right.localPath;

  static bool hasPendingOwner(AttachmentDraft candidate) => [
    ..._pendingOwners.values,
    ..._producerOwners.values,
  ].expand((items) => items).any((item) => _sameAttachment(item, candidate));

  /// Returns null when any relevant ownership surface is unavailable or
  /// structurally unreadable; callers must then veto physical deletion.
  static Future<List<Object?>?> loadDurableReferences(
    FlutterSecureStorage secure, {
    SharedPreferences? preferences,
  }) async {
    try {
      final values = <Object?>[];
      final native = Platform.isAndroid ? await _readNativeOutbox() : null;
      if (native != null) {
        final decoded = jsonDecode(native.payload);
        if (decoded is! Map) return null;
        values.add(decoded);
      }
      final secureEntries = await secure.readAll();
      for (final entry in secureEntries.entries) {
        if (native != null && entry.key == TurnOutboxStore._storageKey) {
          continue;
        }
        final relevant =
            entry.key == 'chat_turn_outbox_v1' ||
            entry.key.startsWith('chat_draft_v3.') ||
            entry.key.startsWith('chat_draft_v2_');
        if (!relevant) continue;
        final decoded = jsonDecode(entry.value);
        if (decoded is! Map) return null;
        values.add(decoded);
      }
      final prefs = preferences ?? await SharedPreferences.getInstance();
      for (final key in prefs.getKeys()) {
        if (!key.startsWith('chat_draft_v1_')) continue;
        final raw = prefs.getString(key);
        if (raw == null) return null;
        final decoded = jsonDecode(raw);
        if (decoded is! Map) return null;
        values.add(decoded);
      }
      return values;
    } catch (_) {
      return null;
    }
  }

  static bool durableReferencesAttachment(
    Object? value,
    AttachmentDraft target,
  ) => _outboxReferencesAttachment(value, target);

  static Future<T> serialize<T>(Future<T> Function() operation) {
    if (Zone.current[_ownershipZoneKey] == true) {
      return Future<T>.sync(operation);
    }
    final completer = Completer<T>();
    _operations.add(() async {
      try {
        completer.complete(await operation());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    _drain();
    return completer.future;
  }

  static void resetForTesting() {
    _operations.clear();
    _operationRunning = false;
    _pendingOwners.clear();
    _producerOwners.clear();
    _deferredCleanups.clear();
    _nextPendingOwner = 0;
  }

  static void _drain() {
    if (_operationRunning || _operations.isEmpty) return;
    _operationRunning = true;
    final operation = _operations.removeFirst();
    Future<void>.sync(
      () => runZoned(operation, zoneValues: {_ownershipZoneKey: true}),
    ).whenComplete(() {
      _operationRunning = false;
      _drain();
    });
  }
}

typedef _QueuePromotion = ({
  String id,
  String base,
  String? profileId,
  int order,
  String token,
});

/// Android commits an encrypted, revisioned outbox snapshot to SQLite. The
/// local coordinator also serializes attachment ownership with composer drafts;
/// it is not the durable claim or commit boundary.
class TurnOutboxStore
    implements TurnOutboxPersistence, FailedPreparedTurnDiscardPersistence {
  static const _storageKey = 'chat_turn_outbox_v1';
  static const _discardStoragePrefix = '@failed-before-acceptance-discard-v1:';
  static const maxAge = Duration(days: 30);
  static const discardTombstoneMaxAge = Duration(days: 30);
  static const maxDiscardTombstones = 64;

  static final _declinedSharedHandoffs = StreamController<String>.broadcast();

  /// Wake other chat views after a local handoff was provably not written.
  /// This is only a nudge; consumers must read the exact durable row.
  static Stream<String> get declinedSharedHandoffs =>
      _declinedSharedHandoffs.stream;

  @visibleForTesting
  static const storageKeyForTesting = _storageKey;
  static final Map<
    ({
      String connectionId,
      String profile,
      String sessionId,
      String clientTurnId,
    }),
    int
  >
  _mutationGenerations = {};

  // All local readers share this grant set. A different isolate/process cannot
  // infer a grant from disk. Only an exact first claim can consume the marker.
  static final Set<_QueuePromotion> _approvedPromotions = {};
  static const _reservedPromotionPrefix = 'reserved:';
  static const _committingPromotionPrefix = 'promoting:';

  static String _newQueueReservation() {
    final random = Random.secure();
    final nonce = base64UrlEncode(
      List<int>.generate(16, (_) => random.nextInt(256)),
    );
    return '$_reservedPromotionPrefix$nonce';
  }

  static _QueuePromotion? _promotionOf(PreparedTurn turn) {
    final token = turn.queuePromotionToken;
    final base = turn.queueDashboardBase;
    final order = turn.queueOrder;
    if (token == null ||
        !token.startsWith(_committingPromotionPrefix) ||
        base == null ||
        order == null ||
        !turn.queued ||
        turn.state != PreparedTurnState.pendingQueueAdmission) {
      return null;
    }
    return (
      id: turn.storageId,
      base: base,
      profileId: turn.queueProfileId,
      order: order,
      token: token,
    );
  }

  static bool holdsQueueAdmission(PreparedTurn turn) =>
      turn.state == PreparedTurnState.pendingQueueAdmission &&
      !_approvedPromotions.contains(_promotionOf(turn));

  static bool isQueueReadyForClaim(PreparedTurn turn) =>
      turn.state == PreparedTurnState.prepared ||
      turn.state == PreparedTurnState.failedBeforeAcceptance ||
      (turn.state == PreparedTurnState.pendingQueueAdmission &&
          !holdsQueueAdmission(turn));

  static String _profileOwner(String value) {
    final owner = value.trim();
    return owner.isEmpty ? 'default' : owner;
  }

  static PreparedTurn _normalizedTurn(PreparedTurn turn) {
    final owner = _profileOwner(turn.profile);
    return owner == turn.profile ? turn : turn.copyWith(profile: owner);
  }

  static ({
    String connectionId,
    String profile,
    String sessionId,
    String clientTurnId,
  })
  _mutationScope(
    String connectionId,
    String profile,
    String sessionId,
    String clientTurnId,
  ) => (
    connectionId: connectionId,
    profile: _profileOwner(profile),
    sessionId: sessionId,
    clientTurnId: clientTurnId,
  );

  static int _currentMutationGeneration(
    ({
      String connectionId,
      String profile,
      String sessionId,
      String clientTurnId,
    })
    scope,
  ) => _mutationGenerations.putIfAbsent(scope, () => 0);

  static int _advanceMutationGeneration(
    ({
      String connectionId,
      String profile,
      String sessionId,
      String clientTurnId,
    })
    scope,
  ) => _mutationGenerations.update(
    scope,
    (value) => value + 1,
    ifAbsent: () => 1,
  );

  final FlutterSecureStorage _secure;
  final Future<bool> Function(AttachmentDraft) _deletePrivateCopy;
  final int Function() _nowMs;
  final LocalConversationLifecycle? lifecycle;

  TurnOutboxStore({
    FlutterSecureStorage secureStorage = sharedSecureStorage,
    Future<bool> Function(AttachmentDraft)? deletePrivateCopy,
    int Function()? nowMs,
    this.lifecycle,
  }) : _secure = secureStorage,
       _deletePrivateCopy =
           deletePrivateCopy ?? AttachmentUploader.deletePrivateDraftCopy,
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// Cada widget test usa una zona FakeAsync distinta. Un Future estático que
  /// quedó ligado a la zona anterior no puede avanzar en la siguiente aunque
  /// ya estuviera completado. Producción tiene un único isolate/zona; este reset
  /// existe únicamente para aislar casos de prueba consecutivos.
  @visibleForTesting
  static void resetSerializationForTesting() {
    AttachmentOwnershipCoordinator.resetForTesting();
    _mutationGenerations.clear();
    _approvedPromotions.clear();
  }

  Future<T> _serialized<T>(Future<T> Function() operation) =>
      AttachmentOwnershipCoordinator.serialize(operation);

  static String _discardStorageKey(String identity) =>
      '$_discardStoragePrefix${sha256.convert(utf8.encode(identity))}';

  static String _draftStorageScope(String value) =>
      base64Url.encode(utf8.encode(value)).replaceAll('=', '');

  static String _linkedDraftStorageKey(_FailedPreparedTurnDiscard discard) =>
      'chat_draft_v3.${_draftStorageScope(discard.connectionId)}.'
      '${_draftStorageScope(discard.profile)}.'
      '${_draftStorageScope(discard.sessionId)}';

  Future<bool> _retireLinkedDraftBeforeDiscardEviction(
    _FailedPreparedTurnDiscard discard,
  ) async {
    final key = _linkedDraftStorageKey(discard);
    final raw = await _secure.read(key: key);
    if (raw == null || raw.isEmpty) return true;
    late final Map<String, dynamic> decoded;
    try {
      final value = jsonDecode(raw);
      if (value is! Map) return false;
      decoded = Map<String, dynamic>.from(value);
    } catch (_) {
      // Sin identidad legible no se borra ni el draft ni su valla.
      return false;
    }
    if ((decoded['preparedTurnClientTurnId'] ?? '').toString() !=
        discard.clientTurnId) {
      // La clave ya pertenece a un sucesor o a otro draft independiente.
      return true;
    }
    final attachments = <AttachmentDraft>[];
    try {
      for (final value in decoded['attachments'] as List? ?? const []) {
        if (value is! Map) return false;
        attachments.add(
          AttachmentDraft.fromJson(Map<String, dynamic>.from(value)),
        );
      }
    } catch (_) {
      return false;
    }
    // Orden seguro de compactación: draft primero, tombstone después. Un
    // process death entre ambos deja una valla redundante, nunca resurrección.
    await _secure.delete(key: key);
    await _cleanupUnowned(attachments);
    return true;
  }

  Future<void> _pruneDiscards(_TurnOutboxState state) async {
    final oldestAllowed = _nowMs() - discardTombstoneMaxAge.inMilliseconds;
    List<_FailedPreparedTurnDiscard> oldestFirst() =>
        state.discards.values.toList(growable: false)..sort((left, right) {
          final byTime = left.discardedAtMs.compareTo(right.discardedAtMs);
          return byTime != 0 ? byTime : left.identity.compareTo(right.identity);
        });
    final attempted = <String>{};
    for (final discard in oldestFirst().where(
      (discard) => discard.discardedAtMs < oldestAllowed,
    )) {
      attempted.add(discard.identity);
      if (await _retireLinkedDraftBeforeDiscardEviction(discard)) {
        state.discards.remove(discard.identity);
        state.retiredDiscardIdentities.add(discard.identity);
        state.dirty = true;
      }
    }
    for (final discard in oldestFirst()) {
      if (state.discards.length <= maxDiscardTombstones) break;
      if (!attempted.add(discard.identity)) continue;
      if (!await _retireLinkedDraftBeforeDiscardEviction(discard)) continue;
      state.discards.remove(discard.identity);
      state.retiredDiscardIdentities.add(discard.identity);
      state.dirty = true;
    }
  }

  Future<_TurnOutboxState> _readState({bool failOnCorruption = false}) async {
    final native = Platform.isAndroid ? await _readNativeOutbox() : null;
    final raw = native?.payload ?? await _secure.read(key: _storageKey);
    if (raw == null || raw.isEmpty) {
      if (Platform.isAndroid && raw != null) {
        throw StateError('Invalid legacy encrypted outbox');
      }
      final fresh = _TurnOutboxState();
      if (Platform.isAndroid) await _writeState(fresh);
      return fresh;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid turn outbox');
      }
      final state = _TurnOutboxState();
      for (final entry in decoded.entries) {
        if (entry.value is! Map) {
          if (failOnCorruption) {
            throw const FormatException('Invalid turn outbox entry');
          }
          throw StateError('Encrypted turn outbox contains an invalid entry');
        }
        try {
          final value = Map<String, dynamic>.from(entry.value as Map);
          if (value['record_type'] == _SharedDraftBinding.type) {
            final binding = _SharedDraftBinding.fromJson(value);
            if (entry.key != binding.key) {
              throw const FormatException(
                'Invalid Shared draft binding identity',
              );
            }
            state.bindings[binding.key] = binding;
            continue;
          }
          if (entry.key.startsWith(_discardStoragePrefix) ||
              value.containsKey('record_type')) {
            final discard = _FailedPreparedTurnDiscard.fromJson(value);
            if (entry.key != _discardStorageKey(discard.identity)) {
              throw const FormatException('Invalid discard identity');
            }
            if (state.discards.containsKey(discard.identity)) {
              throw const FormatException('Duplicate discard identity');
            }
            state.discards[discard.identity] = discard;
            continue;
          }
          final turn = PreparedTurn.fromJson(value);
          if (Platform.isAndroid &&
              ((value.containsKey('shared_prompt') &&
                      turn.sharedPrompt == null) ||
                  (value.containsKey('rest_run_receipt') &&
                      turn.restRunReceipt == null) ||
                  (value.containsKey('retry_boundary') &&
                      turn.retryBoundary == null) ||
                  (turn.queueDashboardBase != null &&
                      SavedGatewayBinding.canonicalBase(
                            turn.queueDashboardBase!,
                          ) !=
                          turn.queueDashboardBase) ||
                  (value.containsKey('transport') &&
                      !PreparedTurnTransport.values.any(
                        (item) => item.name == value['transport'],
                      )) ||
                  (value.containsKey('state') &&
                      !PreparedTurnState.values.any(
                        (item) => item.name == value['state'],
                      )))) {
            throw const FormatException('Invalid encrypted delivery metadata');
          }
          if (entry.key != turn.storageId &&
              entry.key != turn.legacyStorageId) {
            if (failOnCorruption) {
              throw const FormatException('Invalid turn outbox identity');
            }
            throw StateError('Encrypted turn outbox identity mismatch');
          }
          final normalized = _normalizedTurn(turn);
          final scope = normalized.sharedPrompt;
          if (Platform.isAndroid &&
              scope != null &&
              (scope.submissionId != normalized.clientTurnId ||
                  _profileOwner(scope.profileSelector ?? '') !=
                      normalized.profile ||
                  (normalized.queueDashboardBase != null &&
                      normalized.queueDashboardBase != scope.dashboardBase) ||
                  (normalized.queueProfileId != null &&
                      normalized.queueProfileId != scope.profileId))) {
            throw const FormatException(
              'Mismatched encrypted delivery identity',
            );
          }
          final existing = state.turns[normalized.storageId];
          if (existing != null &&
              jsonEncode(existing.toJson()) !=
                  jsonEncode(normalized.toJson())) {
            if (failOnCorruption) {
              throw const FormatException('Invalid turn outbox identity');
            }
            throw StateError('Encrypted turn outbox identity collision');
          }
          state.turns[normalized.storageId] = normalized;
        } on StateError {
          rethrow;
        } on FormatException {
          rethrow;
        } catch (_) {
          if (failOnCorruption) {
            throw const FormatException('Invalid turn outbox entry');
          }
          throw StateError('Encrypted turn outbox contains an invalid entry');
        }
      }
      state.revision = native?.revision ?? 0;
      // Import the validated snapshot as one SQLite commit; legacy storage is
      // never authoritative after an initialized native revision.
      if (Platform.isAndroid && native == null) {
        state.turns.updateAll(
          (_, turn) =>
              turn.queued &&
                  turn.queueDashboardBase == null &&
                  turn.sharedPrompt == null
              ? turn.copyWith(legacyQueueUnbound: true)
              : turn,
        );
        await _writeState(state);
      }
      await _pruneDiscards(state);
      return state;
    } on StateError {
      rethrow;
    } on FormatException {
      if (failOnCorruption) rethrow;
      throw StateError('Encrypted turn outbox cannot be read safely');
    } catch (_) {
      if (failOnCorruption) {
        throw const FormatException('Corrupt turn outbox');
      }
      throw StateError('Encrypted turn outbox cannot be read safely');
    }
  }

  Future<void> _writeState(_TurnOutboxState state) async {
    if (!Platform.isAndroid &&
        state.turns.isEmpty &&
        state.discards.isEmpty &&
        state.bindings.isEmpty) {
      await _secure.delete(key: _storageKey);
      _approvedPromotions.clear();
      return;
    }
    final payload = jsonEncode({
      for (final entry in state.turns.entries) entry.key: entry.value.toJson(),
      for (final discard in state.discards.values)
        _discardStorageKey(discard.identity): discard.toJson(),
      for (final binding in state.bindings.values)
        binding.key: binding.toJson(),
    });
    if (Platform.isAndroid) {
      final committed = await _outboxChannel.invokeMethod<int>('commit', {
        'revision': state.revision,
        'payload': payload,
      });
      if (committed != state.revision + 1) {
        throw StateError('Encrypted outbox changed concurrently');
      }
      state.revision = committed!;
    } else {
      await _secure.write(key: _storageKey, value: payload);
    }
    _approvedPromotions.removeWhere((approval) {
      final row = state.turns[approval.id];
      return row == null || _promotionOf(row) != approval;
    });
    state.dirty = false;
  }

  @override
  Future<void> save(PreparedTurn turn) => _save(turn);

  Future<PreparedTurn> appendSharedQueue(PreparedTurn turn) async {
    PreparedTurn? committed;
    await _save(turn, append: (row) => committed = row);
    return committed ?? (throw StateError('Shared enqueue did not commit'));
  }

  Future<PreparedTurn> promotePendingSharedQueue(
    PreparedTurn pending, {
    required bool Function() canPromote,
    SharedAttachmentEnqueueCancellation? cancellation,
  }) async {
    final reservation = pending.queuePromotionToken;
    if (reservation == null ||
        !reservation.startsWith(_reservedPromotionPrefix)) {
      throw StateError('Shared queue reservation cannot be promoted');
    }
    final nonce = reservation.substring(_reservedPromotionPrefix.length);
    final promoting = pending.copyWith(
      queuePromotionToken: '$_committingPromotionPrefix$nonce',
    );
    try {
      await _save(
        promoting,
        expected: pending,
        promote: () => cancellation?.cancelled != true && canPromote(),
        attachmentEnqueueCancellation: cancellation,
      );
      return promoting;
    } catch (_) {
      // A failed platform response can follow a successful commit. Delete
      // only this attempt's exact gated row. The caller can separately remove
      // the original reservation if promotion never changed it.
      try {
        await _delete(
          promoting,
          cleanupAttachments: false,
          requireUnapprovedPromotion: true,
        );
      } catch (_) {
        // A failed rollback is still a durable, non-dispatchable FIFO fence.
      }
      rethrow;
    }
  }

  Future<void> claimSharedHead(
    PreparedTurn snapshot,
    PreparedTurn submitting,
  ) => _save(submitting, claim: snapshot);

  Future<void> mutateExisting(PreparedTurn snapshot, PreparedTurn next) =>
      _save(next, expected: snapshot);

  Future<void> reserveDocumentCreate(
    PreparedTurn snapshot,
    PreparedTurn next,
  ) => _save(next, expected: snapshot, reserveDocumentCreate: true);

  Future<void> prepareSharedHandoff(PreparedTurn snapshot, PreparedTurn next) =>
      _save(next, expected: snapshot, handoff: true);

  Future<PreparedTurn> rejectUndispatchedSharedHandoff(
    PreparedTurn snapshot, {
    required int updatedAtMs,
  }) async {
    final scope = snapshot.sharedPrompt;
    if (!snapshot.queued ||
        snapshot.queueDashboardBase == null ||
        snapshot.transport != PreparedTurnTransport.sharedDesktop ||
        snapshot.state != PreparedTurnState.submitting ||
        scope == null ||
        scope.admissionId != null) {
      throw StateError('No live Shared handoff to revoke');
    }
    final rejected = snapshot.copyWith(
      state: PreparedTurnState.failedBeforeAcceptance,
      updatedAtMs: updatedAtMs,
      queueProfileId: snapshot.queueProfileId ?? scope.profileId,
    );
    // The view may have retired after the exact handoff committed. This can
    // only update that existing row; deletion and outbox cleanup still win.
    await _save(rejected, expected: snapshot, detachedSharedRejection: true);
    _declinedSharedHandoffs.add(rejected.storageId);
    return rejected;
  }

  Future<void> saveSharedAcceptance(PreparedTurn next) =>
      _save(next, acceptShared: true);

  Future<PreparedTurn?> readQueueIdentity(PreparedTurn turn) =>
      _serialized(() async {
        final state = await _readState(failOnCorruption: true);
        final row = state.turns[_normalizedTurn(turn).storageId];
        if (row == null || row.state == PreparedTurnState.terminal) return null;
        if (row.queueDashboardBase != turn.queueDashboardBase) {
          throw StateError('Shared queue backend changed');
        }
        return row;
      });

  static bool _sameRoute(
    PreparedTurn a,
    PreparedTurn b,
    _TurnOutboxState state,
  ) {
    if (a.connectionId != b.connectionId || a.profile != b.profile) {
      return false;
    }
    final aBase = a.queueDashboardBase ?? a.sharedPrompt?.dashboardBase;
    final bBase = b.queueDashboardBase ?? b.sharedPrompt?.dashboardBase;
    if (aBase != null && bBase != null && aBase != bBase) return false;
    if (a.sessionId == b.sessionId) return true;
    final base = aBase ?? bBase;
    if (base == null) return false;
    Set<String> canonical(PreparedTurn row) => {
      if (!row.sessionId.startsWith('mob-')) row.sessionId,
      if (row.sharedPrompt case final receipt?) receipt.sessionId,
      if (row.retryBoundary?.createdSessionId case final String canonicalId
          when row.queueDashboardBase == base)
        canonicalId,
      for (final binding in state.bindings.values)
        if (binding.connectionId == row.connectionId &&
            binding.profile == row.profile &&
            binding.dashboardBase == base &&
            binding.draftId == row.sessionId)
          binding.canonicalId,
      for (final pending in state.turns.values)
        if (pending.connectionId == row.connectionId &&
            pending.profile == row.profile &&
            pending.sessionId == row.sessionId &&
            pending.sharedPrompt?.dashboardBase == base)
          pending.sharedPrompt!.sessionId,
      for (final pending in state.turns.values)
        if (pending.retryBoundary?.createdSessionId case final String id
            when pending.connectionId == row.connectionId &&
                pending.profile == row.profile &&
                pending.sessionId == row.sessionId &&
                pending.queueDashboardBase == base)
          id,
    };
    final left = canonical(a), right = canonical(b);
    if (left.length > 1 || right.length > 1) {
      throw StateError('Conflicting Shared route');
    }
    return left.length == 1 && right.contains(left.single);
  }

  /// True only for the writer which first committed terminal settlement.
  /// False requires a persisted witness for this exact turn and admission.
  Future<bool> commitSharedTerminal(
    PreparedTurn turn, {
    bool recoverMissingAdmission = false,
    SharedReceiptReply? receiptReply,
  }) async {
    if (turn.transport != PreparedTurnTransport.sharedDesktop ||
        turn.state != PreparedTurnState.terminal ||
        _bindingForTerminal(_normalizedTurn(turn)) == null) {
      throw StateError('Expected an exact Shared terminal admission');
    }
    var alreadyCommitted = false;
    await _save(
      turn,
      onAlreadyCommitted: () => alreadyCommitted = true,
      recoverMissingAdmission: recoverMissingAdmission,
      receiptReply: receiptReply,
    );
    return !alreadyCommitted;
  }

  static bool _hasOwnSharedRoute(PreparedTurn turn, String canonicalId) =>
      turn.sessionId == canonicalId ||
      turn.retryBoundary?.createdSessionId == canonicalId;

  static bool _canUseSavedSharedAlias(
    PreparedTurn turn,
    PreparedSharedPrompt receipt,
  ) =>
      turn.queued &&
      turn.sessionId.startsWith('mob-') &&
      turn.retryBoundary?.createdSessionId == null &&
      turn.queueDashboardBase == receipt.dashboardBase &&
      (turn.queueProfileId == null || turn.queueProfileId == receipt.profileId);

  static _SharedDraftBinding? _bindingForTerminal(PreparedTurn turn) {
    final receipt = turn.sharedPrompt;
    if (turn.transport != PreparedTurnTransport.sharedDesktop ||
        turn.state != PreparedTurnState.terminal ||
        receipt == null ||
        PreparedSharedPrompt.validatedIdentity(receipt.admissionId) == null ||
        receipt.submissionId != turn.clientTurnId ||
        (!_hasOwnSharedRoute(turn, receipt.sessionId) &&
            !_canUseSavedSharedAlias(turn, receipt)) ||
        _profileOwner(receipt.profileSelector ?? '') != turn.profile) {
      return null;
    }
    final binding = _SharedDraftBinding(
      turn.connectionId,
      turn.profile,
      turn.sessionId,
      receipt.sessionId,
      receipt.dashboardBase,
      receipt,
    );
    return binding.valid ? binding : null;
  }

  Future<void> _save(
    PreparedTurn turn, {
    void Function()? onAlreadyCommitted,
    void Function(PreparedTurn)? append,
    PreparedTurn? claim,
    PreparedTurn? expected,
    bool handoff = false,
    bool acceptShared = false,
    bool recoverMissingAdmission = false,
    SharedReceiptReply? receiptReply,
    bool reserveDocumentCreate = false,
    bool detachedSharedRejection = false,
    bool Function()? promote,
    SharedAttachmentEnqueueCancellation? attachmentEnqueueCancellation,
  }) {
    final normalized = _normalizedTurn(turn);
    final writeLifecycle = detachedSharedRejection ? null : lifecycle;
    final binding = _bindingForTerminal(normalized);
    // Shared dispatch and settlement treat successful completion as proof of a
    // durable write, not permission to silently abandon a stale operation.
    final mustCommit =
        normalized.transport == PreparedTurnTransport.sharedDesktop ||
        normalized.queueDashboardBase != null;
    void rejectSkippedWrite() {
      if (mustCommit) throw StateError('Shared outbox write did not commit');
    }

    final scope = _mutationScope(
      normalized.connectionId,
      normalized.profile,
      normalized.sessionId,
      normalized.clientTurnId,
    );
    final admittedGeneration = _currentMutationGeneration(scope);
    final resource = LocalConversationResourceKey(
      connectionId: normalized.connectionId,
      profile: normalized.profile,
      sessionId: normalized.sessionId,
      clientTurnId: normalized.clientTurnId,
      physicalKey: _storageKey,
    );
    late final LocalConversationOperation journalOperation;
    try {
      journalOperation = LocalConversationCleanupFence.admitOperation(
        connectionId: normalized.connectionId,
        profile: normalized.profile,
        sessionId: normalized.sessionId,
        clientTurnId: normalized.clientTurnId,
        lifecycle: writeLifecycle,
        kind: LocalConversationOperationKind.save,
        resources: [resource],
      );
    } catch (error, stackTrace) {
      return Future<void>.error(error, stackTrace);
    }
    // Promotion only changes the token on an existing exact reservation; the
    // previous durable row already owns the files. Do not run deferred cleanup
    // after granting permission and turn a successful promotion into a failure.
    final pendingOwner = promote == null
        ? AttachmentOwnershipCoordinator.reservePendingOwner(
            normalized.attachments,
          )
        : null;
    final saving = LocalConversationCleanupFence.write(
      connectionId: normalized.connectionId,
      profile: normalized.profile,
      sessionId: normalized.sessionId,
      lifecycle: writeLifecycle,
      admittedOperation: journalOperation,
      operation: () => _serialized(() async {
        LocalConversationCleanupFence.ensureOperationAllowed(journalOperation);
        if (binding == null &&
            _currentMutationGeneration(scope) != admittedGeneration) {
          rejectSkippedWrite();
          return;
        }
        final state = await _readState(failOnCorruption: mustCommit);
        LocalConversationCleanupFence.ensureOperationAllowed(journalOperation);
        final previous = state.turns[normalized.storageId];
        // Compaction may have advanced the generation. An exact witness can
        // settle that stale reader, but never overwrite another live record.
        if (binding != null &&
            state.bindings.containsKey(binding.key) &&
            (previous == null ||
                (previous.state == PreparedTurnState.terminal &&
                    _bindingForTerminal(previous)?.key == binding.key))) {
          onAlreadyCommitted?.call();
          return;
        }
        if (state.bindings.values.any(
          (witness) =>
              witness.connectionId == normalized.connectionId &&
              witness.profile == normalized.profile &&
              witness.draftId == normalized.sessionId &&
              witness.settledAdmission?.submissionId == normalized.clientTurnId,
        )) {
          throw StateError('Shared turn has already settled');
        }
        if (mustCommit &&
            _currentMutationGeneration(scope) != admittedGeneration) {
          rejectSkippedWrite();
          return;
        }
        // El tombstone es la autoridad del descarte, no una optimización de
        // delete. Un callback P0 que se admite después del descarte ve aquí
        // la identidad exacta y queda en no-op; un clientTurnId nuevo sí entra.
        if (state.discards.containsKey(normalized.storageId) ||
            state.retiredDiscardIdentities.contains(normalized.storageId)) {
          rejectSkippedWrite();
          if (state.dirty) await _writeState(state);
          return;
        }
        if (expected != null &&
            (previous == null ||
                jsonEncode(previous.toJson()) !=
                    jsonEncode(_normalizedTurn(expected).toJson()))) {
          throw StateError('Outbox snapshot changed');
        }
        if ((previous?.legacyQueueUnbound == true ||
                normalized.legacyQueueUnbound) &&
            (previous == null ||
                !normalized.legacyQueueUnbound ||
                handoff ||
                claim != null ||
                append != null ||
                normalized.state == PreparedTurnState.submitting)) {
          throw StateError(
            'Imported queue entry cannot be submitted or recreated',
          );
        }
        final scopedQueue = normalized.queueDashboardBase != null;
        final previousPending =
            previous?.state == PreparedTurnState.pendingQueueAdmission;
        final nextPending =
            normalized.state == PreparedTurnState.pendingQueueAdmission;
        final promotion = _promotionOf(normalized);
        final previousPromotion = previous == null
            ? null
            : _promotionOf(previous);
        final approvedPromotion = _approvedPromotions.contains(
          previousPromotion,
        );
        if (promote != null
            ? (!previousPending ||
                  previous!.queuePromotionToken?.startsWith(
                        _reservedPromotionPrefix,
                      ) !=
                      true ||
                  promotion == null ||
                  jsonEncode(previous.toJson()) !=
                      jsonEncode(
                        normalized
                            .copyWith(
                              queuePromotionToken: previous.queuePromotionToken,
                            )
                            .toJson(),
                      ))
            : previousPending
            ? (!approvedPromotion ||
                  (claim != null
                      ? nextPending || normalized.queuePromotionToken != null
                      : expected == null || promotion != previousPromotion))
            : (normalized.queuePromotionToken != null ||
                  (nextPending && append == null))) {
          throw StateError(
            'Shared queue reservation requires exact promotion or rollback',
          );
        }
        final sameDocumentClaim =
            previous?.sharedDocumentClaim != null &&
            previous!.sharedDocumentClaim == normalized.sharedDocumentClaim;
        if (reserveDocumentCreate &&
            (previous?.isSharedDocumentStaging != true ||
                !sameDocumentClaim ||
                !normalized.isUnresolvedSharedDocumentCreate ||
                normalized.state != PreparedTurnState.submitting ||
                previous.retryBoundary?.createdSessionId != null ||
                normalized.retryBoundary?.createdSessionId != null)) {
          throw StateError('Invalid Shared document create reservation');
        }
        final recordDocumentAlias =
            expected != null &&
            sameDocumentClaim &&
            previous.state == PreparedTurnState.submitting &&
            previous.isUnresolvedSharedDocumentCreate &&
            previous.retryBoundary?.createdSessionId == null &&
            normalized.isSharedDocumentStaging &&
            normalized.retryBoundary?.createdSessionId?.isNotEmpty == true;
        if (expected == null &&
            ((previous?.isSharedDocumentStaging == true && claim == null) ||
                previous?.isUnresolvedSharedDocumentCreate == true)) {
          throw StateError('Shared document write requires its exact claim');
        }
        if (handoff) {
          final ref = normalized.sharedPrompt;
          if (previous?.transport != PreparedTurnTransport.desktop ||
              !(previous?.isSharedDocumentStaging == true ||
                  (previous?.state == PreparedTurnState.submitting &&
                      previous?.isUnresolvedSharedDocumentCreate != true)) ||
              normalized.state != PreparedTurnState.submitting ||
              ref == null ||
              ref.admissionId != null ||
              ref.submissionId != normalized.clientTurnId ||
              (normalized.queueProfileId != null &&
                  normalized.queueProfileId != ref.profileId) ||
              (scopedQueue &&
                  normalized.queueDashboardBase != ref.dashboardBase) ||
              _profileOwner(ref.profileSelector ?? '') != normalized.profile ||
              (normalized.sessionId != ref.sessionId &&
                  normalized.retryBoundary?.createdSessionId != ref.sessionId &&
                  !state.bindings.values.any(
                    (binding) =>
                        binding.connectionId == normalized.connectionId &&
                        binding.profile == normalized.profile &&
                        binding.draftId == normalized.sessionId &&
                        binding.canonicalId == ref.sessionId &&
                        binding.dashboardBase == ref.dashboardBase,
                  ))) {
            throw StateError('Invalid Shared socket handoff scope');
          }
        }
        if (acceptShared &&
            (previous?.isUnsettledSharedDelivery != true ||
                previous?.sharedPrompt == null ||
                normalized.sharedPrompt?.admissionId == null ||
                normalized.state != PreparedTurnState.accepted)) {
          throw StateError('Shared ACK has no durable socket handoff');
        }
        if (previous?.queueProfileId case final owner?) {
          if (normalized.queueProfileId != owner) {
            throw StateError('Shared queue profile pin changed');
          }
        }
        if (previous?.isUnsettledSharedDelivery == true) {
          final saved = previous!.sharedPrompt, next = normalized.sharedPrompt;
          if (saved != null &&
              (next == null ||
                  jsonEncode(saved.toJson()..remove('admission_id')) !=
                      jsonEncode(next.toJson()..remove('admission_id')) ||
                  (saved.admissionId != null &&
                      saved.admissionId != next.admissionId) ||
                  (normalized.state == PreparedTurnState.accepted &&
                      next.admissionId == null))) {
            throw StateError('Shared admission scope changed');
          }
        }
        final peers =
            (scopedQueue ||
                normalized.transport == PreparedTurnTransport.sharedDesktop ||
                normalized.state == PreparedTurnState.submitting)
            ? state.turns.values.where(
                (row) =>
                    row.storageId != normalized.storageId &&
                    row.state != PreparedTurnState.terminal &&
                    _sameRoute(normalized, row, state),
              )
            : const <PreparedTurn>[];
        var toSave = normalized;
        if (append != null) {
          if (!scopedQueue ||
              !normalized.queued ||
              normalized.queueOrder != null ||
              previous != null ||
              (normalized.state != PreparedTurnState.prepared &&
                  !nextPending)) {
            throw StateError('Invalid Shared queue append');
          }
          var order = 0;
          // Allocate across Shared routes so two provisional views that are
          // later proven aliases never collide when their FIFOs merge.
          for (final row in state.turns.values) {
            if (row.queued &&
                row.queueDashboardBase != null &&
                row.queueOrder != null &&
                row.queueOrder! >= order) {
              order = row.queueOrder! + 1;
            }
          }
          final knownProfiles = <String>{
            if (normalized.queueProfileId case final String id) id,
            for (final peer in peers)
              if ((peer.queueProfileId ?? peer.sharedPrompt?.profileId)
                  case final String id)
                id,
          };
          if (knownProfiles.length > 1) {
            throw StateError('Conflicting Shared queue profile');
          }
          toSave = normalized.copyWith(
            queueOrder: order,
            queueProfileId: knownProfiles.firstOrNull,
            queuePromotionToken: nextPending ? _newQueueReservation() : null,
          );
        } else if (claim != null || reserveDocumentCreate) {
          final claiming = claim ?? expected!;
          if (!scopedQueue ||
              previous == null ||
              !previous.queued ||
              previous.queueOrder == null ||
              !isQueueReadyForClaim(previous) ||
              (normalized.state != PreparedTurnState.submitting &&
                  !normalized.isSharedDocumentStaging) ||
              previous.retryBoundary?.createdSessionId !=
                  claiming.retryBoundary?.createdSessionId ||
              jsonEncode(previous.toJson()..remove('retry_boundary')) !=
                  jsonEncode(
                    _normalizedTurn(claiming).toJson()
                      ..remove('retry_boundary'),
                  ) ||
              peers.any(
                (row) =>
                    row.requiresReceiptToSettle ||
                    (row.queued &&
                        (row.queueOrder == null ||
                            row.queueOrder! <= previous.queueOrder!)),
              )) {
            throw StateError('Shared queue head changed');
          }
        } else if (scopedQueue &&
            previous == null &&
            (Platform.isAndroid ||
                normalized.state != PreparedTurnState.prepared)) {
          throw StateError('Shared queue entry disappeared');
        }
        final updatingOwnedClaim =
            expected != null &&
            scopedQueue &&
            (previous?.state == PreparedTurnState.submitting ||
                reserveDocumentCreate) &&
            previous?.transport == PreparedTurnTransport.desktop;
        if (claim == null &&
            !handoff &&
            !updatingOwnedClaim &&
            normalized.state == PreparedTurnState.submitting &&
            peers.any((row) => row.queueDashboardBase != null && row.queued)) {
          throw StateError('Shared queue owns dispatch');
        }
        if (handoff &&
            peers.any(
              (row) =>
                  row.requiresReceiptToSettle ||
                  (row.queueDashboardBase != null &&
                      row.queued &&
                      (!scopedQueue ||
                          row.queueOrder == null ||
                          normalized.queueOrder == null ||
                          row.queueOrder! <= normalized.queueOrder!)),
            )) {
          throw StateError('Shared queue owns dispatch');
        }
        final queueClaimed =
            previous?.queueDashboardBase != null &&
            (previous?.state == PreparedTurnState.submitting ||
                previous?.state == PreparedTurnState.ambiguous);
        if (queueClaimed &&
            ((normalized.state == PreparedTurnState.prepared &&
                    !recordDocumentAlias) ||
                (normalized.state == PreparedTurnState.terminal &&
                    previous?.sharedPrompt == null))) {
          throw StateError('Shared queue claim cannot be overwritten');
        }
        final preparing =
            normalized.state == PreparedTurnState.prepared &&
            (!normalized.queued || previous?.requiresReceiptToSettle == true);
        final submitting = normalized.state == PreparedTurnState.submitting;
        if ((preparing || submitting) &&
            state.turns.values.any((pending) {
              if (!pending.requiresReceiptToSettle ||
                  pending.connectionId != normalized.connectionId ||
                  pending.profile != normalized.profile ||
                  (pending.sessionId != normalized.sessionId &&
                      pending.sharedPrompt?.sessionId !=
                          normalized.sessionId)) {
                return false;
              }
              if (scopedQueue &&
                  normalized.transport == PreparedTurnTransport.sharedDesktop &&
                  pending.storageId == normalized.storageId &&
                  pending.transport == PreparedTurnTransport.desktop) {
                return false;
              }
              if (recordDocumentAlias &&
                  pending.storageId == normalized.storageId) {
                return false;
              }
              // Attachment progress may update the same submitting record.
              return !(submitting &&
                  pending.storageId == normalized.storageId &&
                  pending.state == PreparedTurnState.submitting &&
                  normalized.transport == pending.transport);
            })) {
          throw StateError('Previous delivery is unresolved');
        }
        if (binding != null) {
          final settled = binding.settledAdmission!;
          final saved = previous?.sharedPrompt;
          // Receipt-by-submission proves the missing ACK for this exact saved
          // handoff. Save the recovered ID and terminal witness together.
          final savedWithReceipt =
              recoverMissingAdmission &&
                  saved != null &&
                  saved.admissionId == null
              ? saved.admitted(settled.admissionId!)
              : saved;
          if (previous == null ||
              !previous.isUnsettledSharedDelivery ||
              jsonEncode(savedWithReceipt?.toJson()) !=
                  jsonEncode(settled.toJson())) {
            throw StateError(
              'Shared draft settlement requires its saved admission',
            );
          }
          // A follower does not create the canonical session. Its durable
          // handoff supplies the exact submission/owner above; the persisted
          // binding must independently prove the route in this transaction.
          if (!_hasOwnSharedRoute(previous, settled.sessionId) &&
              !(_canUseSavedSharedAlias(previous, settled) &&
                  state.bindings.values.any(
                    (route) =>
                        route.connectionId == binding.connectionId &&
                        route.profile == binding.profile &&
                        route.draftId == binding.draftId &&
                        route.canonicalId == binding.canonicalId &&
                        route.dashboardBase == binding.dashboardBase &&
                        (route.settledAdmission == null ||
                            route.settledAdmission!.profileId ==
                                settled.profileId),
                  ))) {
            throw StateError('Shared draft settlement has no saved route');
          }
          // Followers can have entered the FIFO before the session owner was
          // known. Bind them as part of the predecessor's terminal commit,
          // not to whichever owner next answers this endpoint and selector.
          final followers = peers
              .where(
                (row) =>
                    row.queued &&
                    row.queueProfileId == null &&
                    row.queueDashboardBase == settled.dashboardBase &&
                    (normalized.queueOrder == null ||
                        (row.queueOrder ?? -1) > normalized.queueOrder!),
              )
              .toList();
          for (final follower in followers) {
            state.turns[follower.storageId] = follower.copyWith(
              queueProfileId: settled.profileId,
            );
          }
          final reply = receiptReply;
          state.bindings[binding.key] =
              reply != null &&
                  _SharedDraftBinding.replyBytes(reply.text) <=
                      _SharedDraftBinding.maxReplyBytes
              ? binding.withReply(reply)
              : binding;
          var bytes = 0;
          // Evict only optional text; the terminal witness keys never change.
          for (final witness in state.bindings.values.toList().reversed) {
            final text = witness.reply?.text;
            if (text == null) continue;
            final size = _SharedDraftBinding.replyBytes(text);
            if (bytes + size <= _SharedDraftBinding.maxTotalReplyBytes) {
              bytes += size;
            } else {
              state.bindings[witness.key] = witness.withReply(null);
            }
          }
        }
        state.turns[normalized.storageId] = toSave;
        final committed = await LocalConversationCleanupFence.commitEffect(
          operation: journalOperation,
          resource: resource,
          mutation: () {
            // This write is deliberately not dispatch authorization. Even a
            // reader that sees the committed bytes still sees a pending row.
            if (promote != null && !promote()) {
              throw StateError(
                'Shared attachment owner changed before promotion',
              );
            }
            return _writeState(state);
          },
        );
        if (!committed) {
          rejectSkippedWrite();
        } else {
          if (promote != null) {
            // Authorize synchronously only after storage acknowledges the
            // pending marker. Stop/socket replacement during that await wins.
            if (!promote()) {
              throw StateError(
                'Shared attachment owner changed during promotion',
              );
            }
            LocalConversationCleanupFence.ensureOperationAllowed(
              journalOperation,
            );
            _approvedPromotions.add(promotion!);
            attachmentEnqueueCancellation?._authorized = true;
          } else {
            append?.call(toSave);
            if (previous != null) await _cleanupUnowned(previous.attachments);
          }
        }
      }),
    );
    return saving.whenComplete(
      () => AttachmentOwnershipCoordinator.withdrawPendingOwner(
        pendingOwner,
        _cleanupUnowned,
      ),
    );
  }

  Future<Set<String>> loadSharedDraftBindings({
    required String connectionId,
    required String profile,
    required String draftId,
    required String dashboardBase,
  }) => _serialized(() async {
    final state = await _readState(failOnCorruption: true);
    return {
      for (final binding in state.bindings.values)
        if (binding.connectionId == connectionId &&
            binding.profile == _profileOwner(profile) &&
            binding.draftId == draftId &&
            binding.dashboardBase == dashboardBase)
          binding.canonicalId,
    };
  });

  Future<List<({PreparedSharedPrompt scope, SharedReceiptReply reply})>>
  loadSharedReceiptReplies({
    required String connectionId,
    required String profile,
    required String sessionId,
    required String dashboardBase,
  }) => _serialized(() async {
    final state = await _readState(failOnCorruption: true);
    return [
      for (final binding in state.bindings.values.toList().reversed)
        if (binding.connectionId == connectionId &&
            binding.profile == _profileOwner(profile) &&
            binding.canonicalId == sessionId &&
            binding.dashboardBase == dashboardBase)
          if (binding.settledAdmission case final scope?)
            if (_profileOwner(scope.profileSelector ?? '') ==
                    _profileOwner(profile) &&
                binding.reply != null)
              (scope: scope, reply: binding.reply!),
    ];
  });

  Future<List<PreparedTurn>> loadAllForChat(
    String connectionId,
    String sessionId, {
    String? profile,
    String? storedSessionId,
    String? storedDashboardBase,
  }) => _serialized(() async {
    if (profile == null) {
      throw StateError('A canonical profile is required for outbox recovery');
    }
    final outboxState = await _readState();
    final turns = outboxState.turns;
    final restored = <PreparedTurn>[];
    final cleanupCandidates = <AttachmentDraft>[];
    var changed = outboxState.dirty;
    for (final entry in turns.entries.toList()) {
      final turn = entry.value;
      if (turn.state == PreparedTurnState.terminal) {
        turns.remove(entry.key);
        cleanupCandidates.addAll(turn.attachments);
        changed = true;
        continue;
      }
      final canonicalId = storedSessionId ?? sessionId;
      final exactSharedAlias =
          (turn.isUnsettledSharedDelivery ||
              turn.isUnsettledLegacyDesktopDelivery) &&
          (turn.sharedPrompt?.sessionId == canonicalId ||
              turn.retryBoundary?.createdSessionId == canonicalId);
      final queueBase = turn.queueDashboardBase;
      final exactQueuedAlias =
          turn.queued &&
          queueBase != null &&
          (storedDashboardBase == null || queueBase == storedDashboardBase) &&
          (turn.sessionId == canonicalId ||
              outboxState.bindings.values.any(
                (binding) =>
                    binding.connectionId == connectionId &&
                    binding.profile == _profileOwner(profile) &&
                    binding.draftId == turn.sessionId &&
                    binding.canonicalId == canonicalId &&
                    binding.dashboardBase == queueBase,
              ) ||
              turns.values.any(
                (pending) =>
                    pending.connectionId == connectionId &&
                    pending.profile == _profileOwner(profile) &&
                    pending.sessionId == turn.sessionId &&
                    pending.sharedPrompt?.dashboardBase == queueBase &&
                    pending.sharedPrompt?.sessionId == canonicalId,
              ) ||
              (storedDashboardBase == queueBase &&
                  turns.values.any(
                    (pending) =>
                        pending.connectionId == connectionId &&
                        pending.profile == _profileOwner(profile) &&
                        pending.sessionId == turn.sessionId &&
                        pending.queueDashboardBase == queueBase &&
                        pending.retryBoundary?.createdSessionId == canonicalId,
                  )));
      if (turn.connectionId != connectionId ||
          (turn.sessionId != sessionId &&
              !exactSharedAlias &&
              !exactQueuedAlias) ||
          _profileOwner(turn.profile) != _profileOwner(profile)) {
        continue;
      }
      // A pending reservation is a FIFO fence, not a dispatch or composer
      // recovery candidate. Preserve its exact snapshot for promotion/removal.
      if (holdsQueueAdmission(turn)) {
        restored.add(turn);
        continue;
      }
      final validAttachments = <AttachmentDraft>[];
      var attachmentsChanged = false;
      for (final item in turn.attachments) {
        if (item.uploadState == AttachmentUploadState.removed) {
          cleanupCandidates.add(item);
          attachmentsChanged = true;
          changed = true;
          continue;
        }
        final hasLocalCopy =
            item.localPath.isNotEmpty && File(item.localPath).existsSync();
        final hasRemoteAssociation =
            item.uploadState == AttachmentUploadState.attached &&
            item.remoteRef?.isNotEmpty == true &&
            item.remoteSessionId?.isNotEmpty == true &&
            item.remoteTransport != null;
        if (!hasLocalCopy && !hasRemoteAssociation) {
          validAttachments.add(
            item.copyWith(
              uploadState: AttachmentUploadState.error,
              errorKind: AttachmentErrorKind.missingFile,
            ),
          );
          attachmentsChanged = true;
          changed = true;
          continue;
        }
        if (item.uploadState == AttachmentUploadState.uploading) {
          validAttachments.add(
            item.copyWith(
              uploadState: AttachmentUploadState.error,
              errorKind: AttachmentErrorKind.interrupted,
            ),
          );
          attachmentsChanged = true;
          changed = true;
        } else {
          validAttachments.add(item);
        }
      }
      var candidate = attachmentsChanged
          ? turn.copyWith(attachments: validAttachments)
          : turn;
      if (candidate.state == PreparedTurnState.submitting) {
        candidate = candidate.copyWith(
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
          state: PreparedTurnState.ambiguous,
        );
        if (candidate.queueDashboardBase == null &&
            !turn.isUnsettledSharedDelivery) {
          changed = true;
        }
      }
      if (candidate.queued && candidate.queueOrder == null) {
        candidate = candidate.copyWith(
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
          state: PreparedTurnState.ambiguous,
        );
        changed = true;
      }
      if (candidate.text.trim().isEmpty && candidate.attachments.isEmpty) {
        turns.remove(entry.key);
        cleanupCandidates.addAll(turn.attachments);
        changed = true;
        continue;
      }
      if (!identical(candidate, turn) &&
          !(turn.state == PreparedTurnState.submitting &&
              (turn.queueDashboardBase != null ||
                  turn.isUnsettledSharedDelivery))) {
        turns[entry.key] = candidate;
      }
      restored.add(candidate);
    }
    final orderCounts = <(String?, int), int>{};
    for (final turn in restored) {
      final order = turn.queueOrder;
      if (turn.queued && order != null) {
        orderCounts.update(
          (turn.queueDashboardBase, order),
          (value) => value + 1,
          ifAbsent: () => 1,
        );
      }
    }
    for (var index = 0; index < restored.length; index++) {
      final turn = restored[index];
      final order = turn.queueOrder;
      if (turn.state == PreparedTurnState.pendingQueueAdmission) continue;
      // An unbound import is already held. An order collision is not evidence
      // that a prepared import started delivery, and must not prevent removal.
      if (turn.legacyQueueUnbound &&
          turn.queueDashboardBase == null &&
          turn.state == PreparedTurnState.prepared) {
        continue;
      }
      if (turn.queued &&
          order != null &&
          orderCounts[(turn.queueDashboardBase, order)]! > 1) {
        final ambiguous = turn.copyWith(
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
          state: PreparedTurnState.ambiguous,
        );
        restored[index] = ambiguous;
        if (turn.queueDashboardBase == null) {
          turns[ambiguous.storageId] = ambiguous;
          changed = true;
        }
      }
    }
    restored.sort((left, right) {
      final leftOrder = left.queueOrder;
      final rightOrder = right.queueOrder;
      if (!left.queued && !right.queued) {
        // The composer restores the last non-queued record. A newer draft
        // must not hide an earlier run with unproven execution.
        if (left.requiresReceiptToSettle != right.requiresReceiptToSettle) {
          return left.requiresReceiptToSettle ? 1 : -1;
        }
        final byCreated = left.createdAtMs.compareTo(right.createdAtMs);
        return byCreated != 0
            ? byCreated
            : left.clientTurnId.compareTo(right.clientTurnId);
      }
      if (leftOrder == null && rightOrder == null) return 0;
      if (leftOrder == null) return -1;
      if (rightOrder == null) return 1;
      return leftOrder.compareTo(rightOrder);
    });
    if (changed) await _writeState(outboxState);
    await _cleanupUnowned(cleanupCandidates);
    return List<PreparedTurn>.unmodifiable(restored);
  });

  Future<PreparedTurn?> loadForChat(
    String connectionId,
    String sessionId, {
    String? profile,
  }) => _serialized(() async {
    final outboxState = await _readState();
    final turns = outboxState.turns;
    var changed = outboxState.dirty;
    final cleanupCandidates = <AttachmentDraft>[];
    PreparedTurn? newest;
    String? matchedProfile;
    var ambiguousOwners = false;
    for (final entry in turns.entries.toList()) {
      final turn = entry.value;
      if (turn.state == PreparedTurnState.terminal) {
        turns.remove(entry.key);
        cleanupCandidates.addAll(turn.attachments);
        changed = true;
        continue;
      }
      if (turn.state == PreparedTurnState.pendingQueueAdmission ||
          turn.connectionId != connectionId ||
          turn.sessionId != sessionId ||
          (profile != null &&
              _profileOwner(turn.profile) != _profileOwner(profile))) {
        continue;
      }
      final validAttachments = <AttachmentDraft>[];
      var attachmentsChanged = false;
      for (final item in turn.attachments) {
        if (item.uploadState == AttachmentUploadState.removed) {
          cleanupCandidates.add(item);
          changed = true;
          attachmentsChanged = true;
          continue;
        }
        final hasLocalCopy =
            item.localPath.isNotEmpty && File(item.localPath).existsSync();
        final hasRemoteAssociation =
            item.uploadState == AttachmentUploadState.attached &&
            item.remoteRef?.isNotEmpty == true &&
            item.remoteSessionId?.isNotEmpty == true &&
            item.remoteTransport != null;
        if (!hasLocalCopy && !hasRemoteAssociation) {
          validAttachments.add(
            item.copyWith(
              uploadState: AttachmentUploadState.error,
              errorKind: AttachmentErrorKind.missingFile,
            ),
          );
          attachmentsChanged = true;
          changed = true;
          continue;
        }
        if (item.uploadState == AttachmentUploadState.uploading) {
          validAttachments.add(
            item.copyWith(
              uploadState: AttachmentUploadState.error,
              errorKind: AttachmentErrorKind.interrupted,
            ),
          );
          changed = true;
          attachmentsChanged = true;
        } else {
          validAttachments.add(item);
        }
      }
      var candidate = attachmentsChanged
          ? turn.copyWith(attachments: validAttachments)
          : turn;
      // Si el proceso murió mientras esperaba el ACK, no hay evidencia para
      // clasificarlo como no enviado. Se restaura como ambiguo y jamás se
      // reenvía automáticamente.
      if (candidate.state == PreparedTurnState.submitting) {
        candidate = candidate.copyWith(
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
          state: PreparedTurnState.ambiguous,
        );
        if (turn.queueDashboardBase == null &&
            !turn.isUnsettledSharedDelivery) {
          turns[entry.key] = candidate;
          changed = true;
        }
      }
      if (candidate.text.trim().isEmpty && candidate.attachments.isEmpty) {
        turns.remove(entry.key);
        cleanupCandidates.addAll(turn.attachments);
        changed = true;
        continue;
      }
      if (!identical(candidate, turn) &&
          !(turn.state == PreparedTurnState.submitting &&
              (turn.queueDashboardBase != null ||
                  turn.isUnsettledSharedDelivery))) {
        turns[entry.key] = candidate;
        changed = true;
      }
      if (profile == null) {
        final candidateOwner = _profileOwner(candidate.profile);
        if (matchedProfile != null && matchedProfile != candidateOwner) {
          ambiguousOwners = true;
        }
        matchedProfile ??= candidateOwner;
      }
      if (newest == null || candidate.updatedAtMs > newest.updatedAtMs) {
        newest = candidate;
      }
    }
    if (changed) await _writeState(outboxState);
    await _cleanupUnowned(cleanupCandidates);
    return ambiguousOwners ? null : newest;
  });

  @override
  Future<void> delete(PreparedTurn turn) =>
      _delete(turn, cleanupAttachments: true);

  /// Roll back a pre-wire enqueue without deleting the composer's private files.
  Future<void> deleteReturningAttachmentsToComposer(PreparedTurn turn) =>
      _delete(turn, cleanupAttachments: false);

  Future<void> _delete(
    PreparedTurn turn, {
    required bool cleanupAttachments,
    bool requireUnapprovedPromotion = false,
  }) {
    if (turn.requiresReceiptToSettle) {
      return Future<void>.error(StateError('Previous delivery is unresolved'));
    }
    final normalized = _normalizedTurn(turn);
    return _serialized(() async {
      final state = await _readState();
      // A stale draft may be passed by composer cleanup after an ACK storage
      // failure. Keep even the pre-ACK marker until a terminal is persisted.
      final existing = state.turns[normalized.storageId];
      if (existing?.requiresReceiptToSettle == true) {
        throw StateError('Previous delivery is unresolved');
      }
      if (requireUnapprovedPromotion &&
          (existing == null || !holdsQueueAdmission(existing))) {
        throw StateError('Shared queue promotion is no longer held');
      }
      if (existing != null &&
          (requireUnapprovedPromotion ||
              normalized.queueDashboardBase != null ||
              existing.queueDashboardBase != null ||
              existing.legacyQueueUnbound) &&
          jsonEncode(existing.toJson()) != jsonEncode(normalized.toJson())) {
        throw StateError('Shared queue snapshot changed');
      }
      _advanceMutationGeneration(
        _mutationScope(
          normalized.connectionId,
          normalized.profile,
          normalized.sessionId,
          normalized.clientTurnId,
        ),
      );
      final removed = state.turns.remove(normalized.storageId);
      if (removed != null) {
        await _writeState(state);
        if (cleanupAttachments) await _cleanupUnowned(removed.attachments);
      } else if (state.dirty) {
        await _writeState(state);
      }
    });
  }

  @override
  Future<bool> discardFailedBeforeAcceptance(PreparedTurn turn) {
    final normalized = _normalizedTurn(turn);
    if (normalized.state != PreparedTurnState.failedBeforeAcceptance ||
        !normalized.restoresComposer) {
      return Future<bool>.value(false);
    }
    final scope = _mutationScope(
      normalized.connectionId,
      normalized.profile,
      normalized.sessionId,
      normalized.clientTurnId,
    );
    // Invalida de forma síncrona todo save que ya fue admitido pero todavía
    // no entregó su efecto. Los saves admitidos después quedan cercados por el
    // tombstone cifrado que se consulta dentro de la misma cola serializada.
    _advanceMutationGeneration(scope);
    return _serialized(() async {
      final state = await _readState(failOnCorruption: true);
      final existingDiscard = state.discards[normalized.storageId];
      if (existingDiscard != null ||
          state.retiredDiscardIdentities.contains(normalized.storageId)) {
        if (state.dirty) await _writeState(state);
        return true;
      }
      final stored = state.turns[normalized.storageId];
      if (stored != null &&
          (stored.state != PreparedTurnState.failedBeforeAcceptance ||
              !stored.restoresComposer)) {
        if (state.dirty) await _writeState(state);
        return false;
      }
      final discard = _FailedPreparedTurnDiscard(
        connectionId: normalized.connectionId,
        profile: normalized.profile,
        sessionId: normalized.sessionId,
        clientTurnId: normalized.clientTurnId,
        discardedAtMs: _nowMs(),
      );
      final removed = state.turns.remove(normalized.storageId);
      state.discards[discard.identity] = discard;
      await _pruneDiscards(state);
      await _writeState(state);
      if (removed != null) await _cleanupUnowned(removed.attachments);
      return true;
    });
  }

  Future<bool> isFailedBeforeAcceptanceDiscarded({
    required String connectionId,
    required String profile,
    required String sessionId,
    required String clientTurnId,
  }) => _serialized(() async {
    final identity = jsonEncode([
      connectionId,
      _profileOwner(profile),
      sessionId,
      clientTurnId,
    ]);
    final state = await _readState(failOnCorruption: true);
    final discarded =
        state.discards.containsKey(identity) ||
        state.retiredDiscardIdentities.contains(identity);
    if (state.dirty) await _writeState(state);
    return discarded;
  });

  Future<int> deleteForChat(
    String connectionId,
    String sessionId, {
    String? profile,
  }) {
    for (final scope
        in _mutationGenerations.keys
            .where(
              (scope) =>
                  scope.connectionId == connectionId &&
                  scope.sessionId == sessionId &&
                  (profile == null || scope.profile == _profileOwner(profile)),
            )
            .toList(growable: false)) {
      _advanceMutationGeneration(scope);
    }
    return _serialized(() async {
      final state = await _readState(failOnCorruption: true);
      final turns = state.turns;
      final before = turns.length;
      final removedAttachments = <AttachmentDraft>[];
      turns.removeWhere((_, turn) {
        final remove =
            turn.connectionId == connectionId &&
            turn.sessionId == sessionId &&
            (profile == null ||
                _profileOwner(turn.profile) == _profileOwner(profile));
        if (remove) removedAttachments.addAll(turn.attachments);
        return remove;
      });
      final discardsBefore = state.discards.length;
      state.discards.removeWhere(
        (_, discard) =>
            discard.connectionId == connectionId &&
            discard.sessionId == sessionId &&
            (profile == null || discard.profile == _profileOwner(profile)),
      );
      state.removeBindingsWhere(
        (binding) =>
            binding.connectionId == connectionId &&
            (binding.draftId == sessionId ||
                binding.canonicalId == sessionId) &&
            (profile == null || binding.profile == _profileOwner(profile)),
      );
      if (turns.length != before ||
          state.discards.length != discardsBefore ||
          state.dirty) {
        await _writeState(state);
      }
      await _cleanupUnowned(removedAttachments);
      return before - turns.length;
    });
  }

  Future<int> deleteForProfile(String connectionId, String profile) {
    final owner = _profileOwner(profile);
    return LocalConversationCleanupFence.cleanupProfile(
      connectionId: connectionId,
      profile: owner,
      operation: () => _serialized(() async {
        final state = await _readState(failOnCorruption: true);
        final turns = state.turns;
        final before = turns.length;
        final removedAttachments = <AttachmentDraft>[];
        turns.removeWhere((_, turn) {
          final remove =
              turn.connectionId == connectionId &&
              _profileOwner(turn.profile) == owner;
          if (remove) removedAttachments.addAll(turn.attachments);
          return remove;
        });
        final discardsBefore = state.discards.length;
        state.discards.removeWhere(
          (_, discard) =>
              discard.connectionId == connectionId && discard.profile == owner,
        );
        state.removeBindingsWhere(
          (binding) =>
              binding.connectionId == connectionId && binding.profile == owner,
        );
        if (turns.length != before ||
            state.discards.length != discardsBefore ||
            state.dirty) {
          await _writeState(state);
        }
        await _cleanupUnowned(removedAttachments);
        return before - turns.length;
      }),
    );
  }

  Future<int> deleteForConnection(String connectionId) =>
      LocalConversationCleanupFence.cleanupConnection(
        connectionId: connectionId,
        operation: () => _serialized(() async {
          final state = await _readState(failOnCorruption: true);
          final turns = state.turns;
          final before = turns.length;
          final removedAttachments = <AttachmentDraft>[];
          turns.removeWhere((_, turn) {
            final remove = turn.connectionId == connectionId;
            if (remove) removedAttachments.addAll(turn.attachments);
            return remove;
          });
          final discardsBefore = state.discards.length;
          state.discards.removeWhere(
            (_, discard) => discard.connectionId == connectionId,
          );
          state.removeBindingsWhere(
            (binding) => binding.connectionId == connectionId,
          );
          if (turns.length != before ||
              state.discards.length != discardsBefore ||
              state.dirty) {
            await _writeState(state);
          }
          await _cleanupUnowned(removedAttachments);
          return before - turns.length;
        }),
      );

  Future<int> prune() => _serialized(() async {
    final state = await _readState();
    final turns = state.turns;
    final before = turns.length;
    final removedAttachments = <AttachmentDraft>[];
    turns.removeWhere((_, turn) {
      final remove = turn.state == PreparedTurnState.terminal;
      if (remove) removedAttachments.addAll(turn.attachments);
      return remove;
    });
    if (turns.length != before || state.dirty) await _writeState(state);
    await _cleanupUnowned(removedAttachments);
    return before - turns.length;
  });

  Future<TurnOutboxDiagnosticSummary> diagnosticSummary() =>
      _serialized(() async {
        final state = await _readState();
        final turns = state.turns;
        final counts = <PreparedTurnState, int>{};
        int? oldest;
        for (final turn in turns.values) {
          counts.update(turn.state, (value) => value + 1, ifAbsent: () => 1);
          if (turn.state == PreparedTurnState.terminal) continue;
          oldest = oldest == null
              ? turn.updatedAtMs
              : oldest < turn.updatedAtMs
              ? oldest
              : turn.updatedAtMs;
        }
        if (state.dirty) await _writeState(state);
        return TurnOutboxDiagnosticSummary(
          counts: Map.unmodifiable(counts),
          oldestPendingUpdatedAtMs: oldest,
        );
      });

  Future<void> _cleanupUnowned(List<AttachmentDraft> candidates) async {
    if (candidates.isEmpty) return;
    final decoded = await AttachmentOwnershipCoordinator.loadDurableReferences(
      _secure,
    );
    if (decoded == null) return;
    final visitedPaths = <String>{};
    for (final candidate in candidates) {
      if (candidate.localPath.isEmpty ||
          !visitedPaths.add(candidate.localPath)) {
        continue;
      }
      if (AttachmentOwnershipCoordinator.hasPendingOwner(candidate)) {
        AttachmentOwnershipCoordinator.deferCleanup(candidate, _cleanupUnowned);
        continue;
      }
      if (decoded.any(
        (value) => _outboxReferencesAttachment(value, candidate),
      )) {
        continue;
      }
      await _deletePrivateCopy(candidate);
    }
  }
}

bool _outboxReferencesAttachment(Object? value, AttachmentDraft target) {
  if (value is List) {
    return value.any((item) => _outboxReferencesAttachment(item, target));
  }
  if (value is! Map) return false;
  final map = Map<String, dynamic>.from(value);
  if ((map['upload_state'] ?? '').toString() ==
      AttachmentUploadState.removed.name) {
    return false;
  }
  if ((map['local_path'] ?? '').toString() == target.localPath) {
    // Logical IDs cannot prove two references name different physical files.
    return true;
  }
  return map.values.any(
    (nested) => _outboxReferencesAttachment(nested, target),
  );
}
