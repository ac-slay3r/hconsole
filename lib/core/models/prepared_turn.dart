import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'attachment_draft.dart';
import 'bot_mention.dart';

enum PreparedTurnState {
  /// FIFO reservation persisted before the producer authorizes dispatch.
  /// This row has never reserved a wire attempt and is not a receipt candidate.
  pendingQueueAdmission,
  prepared,
  submitting,
  accepted,
  running,
  ambiguous,
  failedBeforeAcceptance,
  terminal,
}

enum PreparedTurnTransport {
  desktop,
  rest,
  bridgeLocal,
  unknown,
  sharedDesktop,
}

/// Qué había en el transcript durable visible JUSTO antes de enviar el turno.
/// Solo guarda identidades opacas (nunca texto) y decide un retry tras un
/// fallo de transporte pre-ACK: la frontera calculada en el momento del retry
/// puede haber adoptado ya la fila del propio turno y provocar doble envío.
enum PreparedTurnRetryBoundaryKind {
  /// Último user durable visible, por identidad exacta.
  identity,

  /// Transcript completo sin ningún user durable previo.
  empty,

  /// La sesión no existía en el servidor: este turno iba a crearla.
  knownMissing,

  /// No se pudo demostrar la frontera; el retry falla cerrado.
  unknown,
}

class PreparedTurnRetryBoundary {
  const PreparedTurnRetryBoundary._(
    this.kind, {
    this.messageId,
    this.rowId,
    this.createdSessionId,
  });

  const PreparedTurnRetryBoundary.empty()
    : this._(PreparedTurnRetryBoundaryKind.empty);

  const PreparedTurnRetryBoundary.knownMissing()
    : this._(PreparedTurnRetryBoundaryKind.knownMissing);

  const PreparedTurnRetryBoundary.unknown()
    : this._(PreparedTurnRetryBoundaryKind.unknown);

  /// Devuelve [PreparedTurnRetryBoundary.unknown] si no hay coordenada válida.
  factory PreparedTurnRetryBoundary.identity({String? messageId, int? rowId}) {
    final validMessageId =
        messageId != null && messageId.isNotEmpty && messageId.length <= 180
        ? messageId
        : null;
    final validRowId = rowId != null && rowId > 0 ? rowId : null;
    if (validMessageId == null && validRowId == null) {
      return const PreparedTurnRetryBoundary.unknown();
    }
    return PreparedTurnRetryBoundary._(
      PreparedTurnRetryBoundaryKind.identity,
      messageId: validMessageId,
      rowId: validRowId,
    );
  }

  final PreparedTurnRetryBoundaryKind kind;
  final String? messageId;
  final int? rowId;

  /// Solo para [PreparedTurnRetryBoundaryKind.knownMissing]: clave durable que
  /// devolvió `session.create` para ESTE turno, persistida en cuanto se conoce
  /// (antes de `prompt.submit`). Un 404 solo demuestra «no entregado» si la
  /// lectura se hizo contra exactamente esta clave; sin ella (process death
  /// antes del bind, lote antiguo, lectura con el id provisional `mob-…`) el
  /// retry falla cerrado.
  final String? createdSessionId;

  static String? _validSessionKey(String? value) =>
      value != null &&
          value.isNotEmpty &&
          value.length <= 256 &&
          value == value.trim()
      ? value
      : null;

  /// Copia con la clave creada. Solo aplica a `knownMissing` y nunca
  /// sobrescribe una clave ya fijada con otra distinta.
  PreparedTurnRetryBoundary withCreatedSessionId(String sessionId) {
    final key = _validSessionKey(sessionId);
    if (kind != PreparedTurnRetryBoundaryKind.knownMissing || key == null) {
      return this;
    }
    if (createdSessionId != null) return this;
    return PreparedTurnRetryBoundary._(kind, createdSessionId: key);
  }

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    if (messageId != null) 'message_id': messageId,
    if (rowId != null) 'row_id': rowId,
    if (createdSessionId != null) 'created_session_id': createdSessionId,
  };

  /// Un valor malformado nunca invalida el lote entero: se degrada a
  /// `unknown` (retry fail-closed) en vez de perder la outbox.
  static PreparedTurnRetryBoundary? fromJson(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map) return const PreparedTurnRetryBoundary.unknown();
    final kind = PreparedTurnRetryBoundaryKind.values
        .where((value) => value.name == raw['kind'])
        .firstOrNull;
    switch (kind) {
      case PreparedTurnRetryBoundaryKind.identity:
        final messageId = raw['message_id'];
        final rowId = raw['row_id'];
        return PreparedTurnRetryBoundary.identity(
          messageId: messageId is String ? messageId : null,
          rowId: rowId is int ? rowId : null,
        );
      case PreparedTurnRetryBoundaryKind.empty:
        return const PreparedTurnRetryBoundary.empty();
      case PreparedTurnRetryBoundaryKind.knownMissing:
        final created = raw['created_session_id'];
        final key = created is String ? _validSessionKey(created) : null;
        return key == null
            ? const PreparedTurnRetryBoundary.knownMissing()
            : PreparedTurnRetryBoundary._(
                PreparedTurnRetryBoundaryKind.knownMissing,
                createdSessionId: key,
              );
      case PreparedTurnRetryBoundaryKind.unknown:
      case null:
        return const PreparedTurnRetryBoundary.unknown();
    }
  }
}

/// An accepted REST run, scoped to this turn's connection, profile, and
/// client turn ID by its enclosing outbox record. A route may have a separate
/// durable server session key. Neither credentials nor response text belong here.
class PreparedRestRunReceipt {
  const PreparedRestRunReceipt._(
    this.runId,
    this.gatewayBase,
    this.serverSessionId,
  );

  final String runId;
  final String gatewayBase;
  final String serverSessionId;

  Map<String, String> toJson() => {
    'run_id': runId,
    'gateway_base': gatewayBase,
    'server_session_id': serverSessionId,
  };

  static PreparedRestRunReceipt? tryCreate({
    required Object? runId,
    required Object? gatewayBase,
    required Object? serverSessionId,
  }) {
    bool valid(Object? value) =>
        value is String &&
        value.isNotEmpty &&
        value == value.trim() &&
        !value.contains(RegExp(r'[\x00-\x1f\x7f]'));
    if (!valid(runId) ||
        runId == '.' ||
        runId == '..' ||
        !valid(gatewayBase) ||
        !valid(serverSessionId)) {
      return null;
    }
    return PreparedRestRunReceipt._(
      runId as String,
      gatewayBase as String,
      serverSessionId as String,
    );
  }

  static PreparedRestRunReceipt? fromJson(Object? raw) => raw is Map
      ? tryCreate(
          runId: raw['run_id'],
          gatewayBase: raw['gateway_base'],
          serverSessionId: raw['server_session_id'],
        )
      : null;
}

/// Exact Shared owner scope, recorded before submission and extended on ACK.
class PreparedSharedPrompt {
  const PreparedSharedPrompt({
    required this.dashboardBase,
    required this.sessionId,
    required this.profileId,
    required this.submissionId,
    this.profileSelector,
    this.admissionId,
  });

  final String dashboardBase;
  final String sessionId;
  final String profileId;
  final String submissionId;
  final String? profileSelector;
  final String? admissionId;

  PreparedSharedPrompt admitted(String id) => PreparedSharedPrompt(
    dashboardBase: dashboardBase,
    sessionId: sessionId,
    profileId: profileId,
    submissionId: submissionId,
    profileSelector: profileSelector,
    admissionId: id,
  );

  Map<String, String> toJson() => {
    'dashboard_base': dashboardBase,
    'session_id': sessionId,
    'profile_id': profileId,
    'submission_id': submissionId,
    'profile_selector': ?profileSelector,
    'admission_id': ?admissionId,
  };

  /// Identity values must round-trip unchanged through the durable outbox.
  static String? validatedIdentity(Object? value) =>
      value is String &&
          value.isNotEmpty &&
          value.trim() == value &&
          !value.contains(RegExp(r'[\x00-\x1f\x7f]'))
      ? value
      : null;

  static PreparedSharedPrompt? fromJson(Object? raw) {
    if (raw is! Map) return null;
    String? field(String key) => validatedIdentity(raw[key]);

    final base = field('dashboard_base');
    final session = field('session_id');
    final owner = field('profile_id');
    final submission = field('submission_id');
    final selector = field('profile_selector');
    if (base == null ||
        session == null ||
        owner == null ||
        submission == null ||
        (raw.containsKey('profile_selector') && selector == null)) {
      return null;
    }
    return PreparedSharedPrompt(
      dashboardBase: base,
      sessionId: session,
      profileId: owner,
      submissionId: submission,
      profileSelector: selector,
      admissionId: field('admission_id'),
    );
  }
}

/// Exact public result from a successful Shared terminal receipt. This is a
/// presentation fallback, not evidence that a transcript row has been loaded.
final class SharedReceiptReply {
  const SharedReceiptReply(this.text, this.assistantRowId);

  final String text;
  final int? assistantRowId;
}

/// Lote local recuperable de un único envío. Todo el JSON se guarda cifrado;
/// IDs, texto, nombres y rutas nunca deben copiarse a logs/diagnósticos.
class PreparedTurn {
  static const schemaVersion = 6;

  final String connectionId;
  final String sessionId;
  final String clientTurnId;
  final int createdAtMs;
  final int updatedAtMs;

  /// Orden de admisión monotónico de la cola durable. `null` solo existe para
  /// migraciones legacy y bloquea el drain hasta cancelación/reconciliación.
  final int? queueOrder;
  final String? queueDashboardBase;

  /// Server identity when it was already proven at local enqueue time.
  final String? queueProfileId;

  /// The identity and phase of a pending attachment reservation. Neither phase
  /// authorizes dispatch: only the store's matching live grant permits claiming
  /// it. The durable state stays pending until the first claim.
  final String? queuePromotionToken;

  /// Imported queue payload with no proof of its original backend. It can be
  /// recovered as text, but never submitted as this queued turn.
  final bool legacyQueueUnbound;
  final String text;
  final String fullText;
  final String? desktopText;
  final String mentionAnnotation;
  final List<BotMention> mentions;
  final List<AttachmentDraft> attachments;
  final String model;
  final String profile;
  final PreparedTurnTransport transport;
  final PreparedTurnState state;
  final bool restoresComposer;
  final bool queued;

  /// Locale frozen at queue admission; null for legacy outbox entries.
  final String? replyLanguage;

  /// Frontera durable capturada al enviar. `null` = lote anterior a 1.2.13
  /// (sin frontera persistida).
  final PreparedTurnRetryBoundary? retryBoundary;
  final PreparedRestRunReceipt? restRunReceipt;
  final PreparedSharedPrompt? sharedPrompt;

  /// A unique attempt owns Shared document staging. With desktop transport,
  /// prepared means only staging is possible; submitting/ambiguous means a
  /// session create might have run. Prompt handoff uses sharedDesktop instead.
  /// Absence does not relax any legacy submitting row's recovery fence.
  final String? sharedDocumentClaim;

  const PreparedTurn({
    required this.connectionId,
    required this.sessionId,
    required this.clientTurnId,
    required this.createdAtMs,
    required this.updatedAtMs,
    this.queueOrder,
    this.queueDashboardBase,
    this.queueProfileId,
    this.queuePromotionToken,
    this.legacyQueueUnbound = false,
    required this.text,
    String? fullText,
    this.desktopText,
    this.mentionAnnotation = '',
    this.mentions = const [],
    required this.attachments,
    required this.model,
    required this.profile,
    this.transport = PreparedTurnTransport.unknown,
    this.state = PreparedTurnState.prepared,
    this.restoresComposer = true,
    this.queued = false,
    this.replyLanguage,
    this.retryBoundary,
    this.restRunReceipt,
    this.sharedPrompt,
    this.sharedDocumentClaim,
  }) : fullText = fullText ?? text;

  bool get isSharedDocumentStaging =>
      sharedDocumentClaim != null &&
      queued &&
      queueDashboardBase != null &&
      transport == PreparedTurnTransport.desktop &&
      state == PreparedTurnState.prepared;

  bool get isUnresolvedSharedDocumentCreate =>
      sharedDocumentClaim != null &&
      queued &&
      queueDashboardBase != null &&
      isUnsettledLegacyDesktopDelivery;

  bool get isUnsettledRestDelivery =>
      transport == PreparedTurnTransport.rest &&
      const {
        PreparedTurnState.submitting,
        PreparedTurnState.ambiguous,
        PreparedTurnState.accepted,
        PreparedTurnState.running,
      }.contains(state);

  bool get isUnsettledSharedDelivery =>
      transport == PreparedTurnTransport.sharedDesktop && _isUnsettled;

  bool get isUnsettledLegacyDesktopDelivery =>
      transport == PreparedTurnTransport.desktop && _isUnsettled;

  bool get _isUnsettled => const {
    PreparedTurnState.submitting,
    PreparedTurnState.ambiguous,
    PreparedTurnState.accepted,
    PreparedTurnState.running,
  }.contains(state);

  bool get requiresReceiptToSettle =>
      isUnsettledRestDelivery ||
      isUnsettledSharedDelivery ||
      (queueDashboardBase != null && isUnsettledLegacyDesktopDelivery);

  String get storageId =>
      jsonEncode([connectionId, profile, sessionId, clientTurnId]);

  /// Identidad usada por el schema anterior, sin aislamiento por profile.
  String get legacyStorageId => '$connectionId::$sessionId::$clientTurnId';

  List<AttachmentDraft> get activeAttachments => attachments
      .where((item) => item.uploadState != AttachmentUploadState.removed)
      .toList(growable: false);

  /// A matching composer retry must reuse every frozen payload field.
  /// Solo reutiliza la identidad al reintentar exactamente el mismo lote.
  /// Cambiar modelo, perfil o cualquier metadato del adjunto crea otro turno.
  bool matchesBatch({
    required String text,
    required List<AttachmentDraft> attachments,
    required String model,
    required String profile,
    bool restoresComposer = true,
  }) {
    if (this.restoresComposer != restoresComposer) return false;
    if (this.text != text || this.model != model || this.profile != profile) {
      return false;
    }
    final previousAttachments = activeAttachments;
    final currentAttachments = attachments
        .where((item) => item.uploadState != AttachmentUploadState.removed)
        .toList(growable: false);
    if (previousAttachments.length != currentAttachments.length) return false;
    for (var index = 0; index < currentAttachments.length; index++) {
      if (!previousAttachments[index].sameSourceAs(currentAttachments[index])) {
        return false;
      }
    }
    return true;
  }

  PreparedTurn copyWith({
    String? mentionAnnotation,
    List<BotMention>? mentions,
    int? updatedAtMs,
    int? queueOrder,
    String? queueDashboardBase,
    String? queueProfileId,
    String? queuePromotionToken,
    bool clearQueuePromotionToken = false,
    bool? legacyQueueUnbound,
    String? text,
    String? profile,
    List<AttachmentDraft>? attachments,
    String? fullText,
    String? desktopText,
    PreparedTurnTransport? transport,
    PreparedTurnState? state,
    bool? restoresComposer,
    bool? queued,
    String? replyLanguage,
    PreparedTurnRetryBoundary? retryBoundary,
    PreparedRestRunReceipt? restRunReceipt,
    PreparedSharedPrompt? sharedPrompt,
    String? sharedDocumentClaim,
    bool clearSharedDocumentClaim = false,
  }) => PreparedTurn(
    connectionId: connectionId,
    sessionId: sessionId,
    clientTurnId: clientTurnId,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    queueOrder: queueOrder ?? this.queueOrder,
    queueDashboardBase: queueDashboardBase ?? this.queueDashboardBase,
    queueProfileId: queueProfileId ?? this.queueProfileId,
    queuePromotionToken: clearQueuePromotionToken
        ? null
        : queuePromotionToken ?? this.queuePromotionToken,
    legacyQueueUnbound: legacyQueueUnbound ?? this.legacyQueueUnbound,
    text: text ?? this.text,
    fullText: fullText ?? this.fullText,
    desktopText: desktopText ?? this.desktopText,
    mentionAnnotation: mentionAnnotation ?? this.mentionAnnotation,
    mentions: mentions ?? this.mentions,
    attachments: attachments ?? this.attachments,
    model: model,
    profile: profile ?? this.profile,
    transport: transport ?? this.transport,
    state: state ?? this.state,
    restoresComposer: restoresComposer ?? this.restoresComposer,
    queued: queued ?? this.queued,
    replyLanguage: replyLanguage ?? this.replyLanguage,
    retryBoundary: retryBoundary ?? this.retryBoundary,
    restRunReceipt: restRunReceipt ?? this.restRunReceipt,
    sharedPrompt: sharedPrompt ?? this.sharedPrompt,
    sharedDocumentClaim: clearSharedDocumentClaim
        ? null
        : sharedDocumentClaim ?? this.sharedDocumentClaim,
  );

  Map<String, dynamic> toJson() => {
    'schema_version': schemaVersion,
    'connection_id': connectionId,
    'session_id': sessionId,
    'client_turn_id': clientTurnId,
    'created_at_ms': createdAtMs,
    'updated_at_ms': updatedAtMs,
    if (queueOrder != null) 'queue_order': queueOrder,
    if (queueDashboardBase != null) 'queue_dashboard_base': queueDashboardBase,
    if (queueProfileId != null) 'queue_profile_id': queueProfileId,
    if (queuePromotionToken != null)
      'queue_promotion_token': queuePromotionToken,
    if (legacyQueueUnbound) 'legacy_queue_unbound': true,
    'text': text,
    'full_text': fullText,
    if (mentionAnnotation.isNotEmpty) 'mention_annotation': mentionAnnotation,
    if (mentions.isNotEmpty)
      'mentions': mentions.map((bot) => bot.toJson()).toList(),
    if (desktopText != null) 'desktop_text': desktopText,
    'attachments': attachments.map((item) => item.toJson()).toList(),
    'model': model,
    'profile': profile,
    'transport': transport.name,
    'state': state.name,
    'restores_composer': restoresComposer,
    'queued': queued,
    if (replyLanguage == 'en' || replyLanguage == 'es')
      'reply_language': replyLanguage,
    if (retryBoundary != null) 'retry_boundary': retryBoundary!.toJson(),
    if (restRunReceipt != null) 'rest_run_receipt': restRunReceipt!.toJson(),
    if (sharedPrompt != null) 'shared_prompt': sharedPrompt!.toJson(),
    if (sharedDocumentClaim != null)
      'shared_document_claim': sharedDocumentClaim,
  };

  factory PreparedTurn.fromJson(Map<String, dynamic> json) {
    final persistedSchema = (json['schema_version'] as num?)?.toInt();
    if (persistedSchema != 1 &&
        persistedSchema != 2 &&
        persistedSchema != 3 &&
        persistedSchema != 4 &&
        persistedSchema != 5 &&
        persistedSchema != schemaVersion) {
      throw const FormatException('Unsupported prepared turn schema');
    }
    String requiredString(String key) {
      final value = (json[key] ?? '').toString();
      if (value.isEmpty) throw FormatException('Missing $key');
      return value;
    }

    final queuePromotionToken = json['queue_promotion_token'];
    if (queuePromotionToken != null &&
        (queuePromotionToken is! String ||
            json['state'] != PreparedTurnState.pendingQueueAdmission.name ||
            json['queued'] != true)) {
      throw const FormatException('Invalid attachment queue reservation');
    }
    final createdAtMs = (json['created_at_ms'] as num?)?.toInt() ?? 0;
    final updatedAtMs = (json['updated_at_ms'] as num?)?.toInt() ?? 0;
    if (createdAtMs <= 0 || updatedAtMs < createdAtMs) {
      throw const FormatException('Invalid prepared turn timestamps');
    }
    int? queueOrder;
    if ((persistedSchema == 4 ||
            persistedSchema == 5 ||
            persistedSchema == schemaVersion) &&
        json.containsKey('queue_order')) {
      final rawQueueOrder = json['queue_order'];
      if (rawQueueOrder is! int || rawQueueOrder < 0) {
        throw const FormatException('Invalid prepared turn queue order');
      }
      queueOrder = rawQueueOrder;
    }
    final text = (json['text'] ?? '').toString();
    final connectionId = requiredString('connection_id');
    final sessionId = requiredString('session_id');
    final clientTurnId = requiredString('client_turn_id');
    final attachments = <AttachmentDraft>[];
    final rawAttachments = json['attachments'] as List? ?? const [];
    for (var index = 0; index < rawAttachments.length; index++) {
      final raw = rawAttachments[index];
      if (raw is! Map) throw const FormatException('Invalid attachment');
      final attachmentJson = Map<String, dynamic>.from(raw);
      var attachment = AttachmentDraft.fromJson(attachmentJson);
      if (persistedSchema == 1 &&
          (attachmentJson['local_id'] ?? '').toString().isEmpty) {
        attachment = attachment.copyWith(
          localId: _legacyTurnAttachmentId(
            connectionId: connectionId,
            sessionId: sessionId,
            clientTurnId: clientTurnId,
            index: index,
            attachment: attachment,
          ),
        );
      }
      attachments.add(attachment);
    }
    if (text.trim().isEmpty && attachments.isEmpty) {
      throw const FormatException('Prepared turn is empty');
    }
    T parseEnum<T extends Enum>(List<T> values, String key, T fallback) {
      final raw = (json[key] ?? '').toString();
      return values.cast<T>().firstWhere(
        (value) => value.name == raw,
        orElse: () => fallback,
      );
    }

    return PreparedTurn(
      connectionId: connectionId,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs,
      queueOrder: queueOrder,
      queueDashboardBase: json.containsKey('queue_dashboard_base')
          ? (json['queue_dashboard_base'] is String
                ? json['queue_dashboard_base'] as String
                : '')
          : null,
      queueProfileId: json['queue_profile_id'] as String?,
      legacyQueueUnbound: json['legacy_queue_unbound'] as bool? ?? false,
      text: text,
      fullText: persistedSchema != 1 && persistedSchema != 2
          ? (json['full_text'] ?? text).toString()
          : text,
      desktopText: persistedSchema != 1 && persistedSchema != 2
          ? json['desktop_text']?.toString()
          : null,
      mentionAnnotation: json['mention_annotation'] as String? ?? '',
      mentions: List.unmodifiable(
        (json['mentions'] as List? ?? const []).map(
          (raw) => BotMention.fromJson(Map<String, dynamic>.from(raw as Map)),
        ),
      ),
      attachments: attachments,
      model: (json['model'] ?? '').toString(),
      profile: (json['profile'] ?? '').toString(),
      transport: parseEnum(
        PreparedTurnTransport.values,
        'transport',
        PreparedTurnTransport.unknown,
      ),
      state: parseEnum(
        PreparedTurnState.values,
        'state',
        PreparedTurnState.ambiguous,
      ),
      restoresComposer: json['restores_composer'] as bool? ?? true,
      queued: persistedSchema != 1 && persistedSchema != 2
          ? json['queued'] as bool? ?? false
          : false,
      replyLanguage: json['reply_language'] == 'es'
          ? 'es'
          : json['reply_language'] == 'en'
          ? 'en'
          : null,
      retryBoundary: PreparedTurnRetryBoundary.fromJson(json['retry_boundary']),
      sharedPrompt: PreparedSharedPrompt.fromJson(json['shared_prompt']),
      sharedDocumentClaim: json['shared_document_claim'] as String?,
      queuePromotionToken: queuePromotionToken as String?,
      restRunReceipt: persistedSchema == schemaVersion
          ? PreparedRestRunReceipt.fromJson(json['rest_run_receipt'])
          : null,
    );
  }
}

String _legacyTurnAttachmentId({
  required String connectionId,
  required String sessionId,
  required String clientTurnId,
  required int index,
  required AttachmentDraft attachment,
}) {
  final input =
      '$connectionId\u0000$sessionId\u0000$clientTurnId\u0000$index'
      '\u0000${attachment.type}\u0000${attachment.name}'
      '\u0000${attachment.mimeType}\u0000${attachment.sizeBytes}'
      '\u0000${attachment.localPath}';
  return 'legacy-turn-${sha256.convert(utf8.encode(input))}';
}
