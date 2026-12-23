import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'secure_storage_policy.dart';

/// Immutable owner identity for a saved, display-only server chat preview.
final class ChatPreviewScope {
  final String connectionId;
  final String profile;
  final String sessionId;

  const ChatPreviewScope({
    required this.connectionId,
    required this.profile,
    required this.sessionId,
  });
}

/// Safe, non-authoritative rows rendered while canonical history is loading.
final class ChatPreviewSnapshot {
  final List<Map<String, dynamic>> messages;
  final ({int scope, int profile, int connection, int session})? _admission;

  const ChatPreviewSnapshot(this.messages, [this._admission]);

  bool get isEmpty => messages.isEmpty;
}

/// Encrypted, bounded display cache for remote chat only.
///
/// All platform storage operations share one FIFO. A cleanup advances its
/// in-process publication admission synchronously, then waits for earlier native
/// work before physically deleting keys. Generation state is deliberately not
/// persisted: it fences this process's UI work only; durable deletion is the
/// secure-storage delete itself and valid previews survive an app restart.
final class ChatPreviewStore {
  static const _prefix = 'hermes.chat-preview.v1.';
  static const _maxMessages = 100;
  static const _maxTextCodeUnits = 4096;
  static const _maxSessionBytes = 96 * 1024;
  static const _maxGlobalBytes = 1024 * 1024;
  static final _storage = sharedSecureStorage;

  static final Map<String, int> _generations = <String, int>{};
  static final Map<String, int> _profileGenerations = <String, int>{};
  static final Map<String, int> _connectionGenerations = <String, int>{};
  static final Map<String, int> _sessionGenerations = <String, int>{};
  // Only live saves protect a key from eviction, including the first save
  // after restart. Failed operations must not pin a key indefinitely.
  static final _pendingSaves = <String, Object>{};
  static Future<void> _tail = Future<void>.value();
  static bool _tailIdle = true;
  static final ValueNotifier<int> _retirementEvents = ValueNotifier<int>(0);

  /// Changes synchronously whenever a cleanup revokes in-process display
  /// admission. Consumers use this only to discard an already-rendered preview;
  /// it has no bearing on canonical chat or durable turn authority.
  static ValueListenable<int> get retirementEvents => _retirementEvents;

  static String _hex(String value) => value.codeUnits
      .map((unit) => unit.toRadixString(16).padLeft(4, '0'))
      .join();

  static String debugKeyFor(ChatPreviewScope scope) =>
      '$_prefix${_hex(scope.connectionId)}.${_hex(scope.profile)}.${_hex(scope.sessionId)}';

  static String _profileKey(ChatPreviewScope scope) =>
      '${scope.connectionId}\u0000${scope.profile}';

  static ({int scope, int profile, int connection, int session}) _admission(
    ChatPreviewScope scope,
  ) {
    final key = debugKeyFor(scope);
    return (
      scope: _generations[key] ?? 0,
      profile: _profileGenerations[_profileKey(scope)] ?? 0,
      connection: _connectionGenerations[scope.connectionId] ?? 0,
      session: _sessionGenerations[scope.sessionId] ?? 0,
    );
  }

  static bool _sameAdmission(
    ({int scope, int profile, int connection, int session}) a,
    ({int scope, int profile, int connection, int session}) b,
  ) =>
      a.scope == b.scope &&
      a.profile == b.profile &&
      a.connection == b.connection &&
      a.session == b.session;

  static bool _stillAdmitted(
    ChatPreviewScope scope,
    ({int scope, int profile, int connection, int session}) admission,
  ) => _sameAdmission(_admission(scope), admission);

  /// Serializes reads, writes, enumeration, cleanup and eviction. A completed
  /// tail is recreated by the next caller so its continuation belongs to that
  /// caller's zone; active native work is never reset. Failed operations leave
  /// later work usable while their own caller still receives the real failure.
  static Future<T> _enqueue<T>(Future<T> Function() operation) {
    if (_tailIdle) _tail = Future<void>.value();
    _tailIdle = false;
    final prior = _tail;
    final queued = prior.catchError((Object _) {}).then<T>((_) => operation());
    final settled = queued.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tail = settled;
    settled.whenComplete(() {
      if (identical(_tail, settled)) _tailIdle = true;
    });
    return queued;
  }

  static String _identity(Map<String, dynamic> row) {
    final messageId = (row['message_id'] ?? row['_desktopMessageId'])
        ?.toString();
    final rowId = (row['row_id'] ?? row['_desktopRowId'])?.toString();
    if (messageId != null && messageId.isNotEmpty) return 'm:$messageId';
    if (rowId != null && rowId.isNotEmpty) return 'r:$rowId';
    return '';
  }

  static Map<String, dynamic>? _sanitize(Object? raw) {
    if (raw is! Map || raw['_pipeline'] == true || raw['_optimistic'] == true) {
      return null;
    }
    final row = Map<String, dynamic>.from(raw);
    final role = row['role']?.toString().trim().toLowerCase();
    final identity = _identity(row);
    final content = row['content'];
    if ((role != 'user' && role != 'assistant') ||
        identity.isEmpty ||
        content is! String ||
        content.trim().isEmpty) {
      return null;
    }
    var clipped = content;
    if (content.length > _maxTextCodeUnits) {
      var end = _maxTextCodeUnits;
      if (content.codeUnitAt(end - 1) & 0xfc00 == 0xd800) end--;
      clipped = '${content.substring(0, end)}…';
    }
    final displayKind = row['display_kind']?.toString();
    return <String, dynamic>{
      'role': role,
      'content': clipped,
      if (row['message_id'] is String) 'message_id': row['message_id'],
      if (row['_desktopMessageId'] is String)
        '_desktopMessageId': row['_desktopMessageId'],
      if (row['row_id'] is String || row['row_id'] is int)
        'row_id': row['row_id'],
      if (row['_desktopRowId'] is String || row['_desktopRowId'] is int)
        '_desktopRowId': row['_desktopRowId'],
      if (row['timestamp'] is num) 'timestamp': row['timestamp'],
      if (displayKind == 'process_complete' ||
          displayKind == 'async_delegation_complete')
        'display_kind': displayKind,
    };
  }

  static List<Map<String, dynamic>> _bound(
    Iterable<Object?> rows, {
    // Empty JSON array on load; complete empty envelope on save.
    int initialBytes = 2,
  }) {
    final byIdentity = <String, Map<String, dynamic>>{};
    for (final raw in rows) {
      final row = _sanitize(raw);
      if (row == null) continue;
      final identity = _identity(row);
      if (identity.isNotEmpty) byIdentity[identity] = row;
    }
    // Replacing an identity keeps its original chronological slot. Count the
    // newest contiguous suffix once, including escaping, UTF-8 and separators.
    final result = byIdentity.values.toList(growable: false);
    var start = result.length;
    var bytes = initialBytes;
    while (start > 0 && result.length - start < _maxMessages) {
      final rowBytes = utf8.encode(jsonEncode(result[start - 1])).length;
      bytes += rowBytes + (start == result.length ? 0 : 1);
      if (bytes > _maxSessionBytes) break;
      start--;
    }
    return List<Map<String, dynamic>>.unmodifiable(result.skip(start));
  }

  static String _encode(int savedAt, List<Map<String, dynamic>> messages) =>
      jsonEncode({'version': 1, 'saved_at_ms': savedAt, 'messages': messages});

  static Future<ChatPreviewSnapshot> load(ChatPreviewScope scope) {
    final admission = _admission(scope);
    final key = debugKeyFor(scope);
    return _enqueue(() async {
      try {
        final raw = await _storage.read(key: key);
        if (!_stillAdmitted(scope, admission) || raw == null || raw.isEmpty) {
          return const ChatPreviewSnapshot([]);
        }
        final decoded = jsonDecode(raw);
        if (decoded is! Map ||
            decoded['version'] != 1 ||
            decoded['messages'] is! List) {
          return const ChatPreviewSnapshot([]);
        }
        return ChatPreviewSnapshot(
          _bound(decoded['messages'] as List),
          admission,
        );
      } catch (_) {
        return const ChatPreviewSnapshot([]);
      }
    });
  }

  /// Verifies that a completed device read still belongs to its captured owner.
  static bool isCurrent(ChatPreviewScope scope, ChatPreviewSnapshot snapshot) {
    final admission = snapshot._admission;
    return admission != null && _stillAdmitted(scope, admission);
  }

  // Only the save time may differ. Match the complete canonical envelope, not
  // a sanitized read (which could hide extra fields or an obsolete prefix).
  static Future<bool> _alreadyStored(
    String key,
    List<Map<String, dynamic>> messages,
  ) async {
    try {
      final raw = await _storage.read(key: key);
      if (raw == null) return false;
      final savedAt = _savedAt(raw);
      return savedAt > 0 &&
          raw == _encode(savedAt, messages) &&
          utf8.encode(raw).length <= _maxSessionBytes;
    } catch (_) {
      // A failed comparison is not evidence that the write is unnecessary.
      return false;
    }
  }

  static Future<void> save(
    ChatPreviewScope scope,
    Iterable<Map<String, dynamic>> chronologicalRows,
  ) async {
    final key = debugKeyFor(scope);
    final admission = _admission(scope);
    final revision = Object();
    _pendingSaves[key] = revision;
    bool current() =>
        _pendingSaves[key] == revision && _stillAdmitted(scope, admission);
    try {
      final savedAt = DateTime.now().millisecondsSinceEpoch;
      final boundedRows = _bound(
        chronologicalRows,
        initialBytes: utf8.encode(_encode(savedAt, const [])).length,
      );
      await _enqueue(() async {
        if (!current()) return;
        if (boundedRows.isEmpty) {
          await _storage.delete(key: key);
          return;
        }
        final unchanged = await _alreadyStored(key, boundedRows);
        if (!current()) return;
        if (!unchanged) {
          await _storage.write(key: key, value: _encode(savedAt, boundedRows));
        }
        if (current()) await _evictOldestUntilBoundInternal(key);
      });
    } catch (_) {
      // Preview encoding and storage failures must not affect canonical chat.
    } finally {
      if (_pendingSaves[key] == revision) _pendingSaves.remove(key);
    }
  }

  /// Runs inside [_enqueue]; it must not enqueue nested operations.
  static Future<void> _evictOldestUntilBoundInternal(
    String protectedKey,
  ) async {
    final all = await _storage.readAll();
    var bytes = all.entries
        .where((entry) => entry.key.startsWith(_prefix))
        .fold<int>(0, (sum, entry) => sum + utf8.encode(entry.value).length);
    if (bytes <= _maxGlobalBytes) return;
    final candidates = [
      for (final entry in all.entries)
        if (entry.key.startsWith(_prefix) && entry.key != protectedKey)
          (key: entry.key, savedAt: _savedAt(entry.value)),
    ]..sort((a, b) => a.savedAt.compareTo(b.savedAt));
    for (final candidate in candidates) {
      if (bytes <= _maxGlobalBytes) return;
      final key = candidate.key;
      if (_pendingSaves.containsKey(key)) continue;
      bytes -= utf8.encode(all[key]!).length;
      await _storage.delete(key: key);
    }
  }

  static int _savedAt(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map && decoded['saved_at_ms'] is num
          ? (decoded['saved_at_ms'] as num).toInt()
          : 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> clear(ChatPreviewScope scope) {
    _invalidate(scope);
    _notifyRetirement();
    return _enqueue(() => _deleteScopeInternal(scope));
  }

  static Future<void> deleteForProfile(String connectionId, String profile) {
    final profileKey = '$connectionId\u0000$profile';
    _profileGenerations[profileKey] =
        (_profileGenerations[profileKey] ?? 0) + 1;
    _notifyRetirement();
    return _deleteWhere(
      (scope) => scope.connectionId == connectionId && scope.profile == profile,
    );
  }

  static Future<void> deleteForConnection(String connectionId) {
    _connectionGenerations[connectionId] =
        (_connectionGenerations[connectionId] ?? 0) + 1;
    _notifyRetirement();
    return _deleteWhere((scope) => scope.connectionId == connectionId);
  }

  /// Deletes every local preview that names a remotely deleted durable id.
  static Future<void> deleteForSession(String sessionId) {
    _sessionGenerations[sessionId] = (_sessionGenerations[sessionId] ?? 0) + 1;
    _notifyRetirement();
    return _deleteWhere((scope) => scope.sessionId == sessionId);
  }

  static Future<void> _deleteWhere(
    bool Function(ChatPreviewScope scope) matches,
  ) {
    return _enqueue(() async {
      final all = await _storage.readAll();
      for (final key in all.keys.where((key) => key.startsWith(_prefix))) {
        final scope = _scopeFromKey(key);
        if (scope != null && matches(scope)) {
          // The matching admission generation was advanced before this cleanup
          // entered the FIFO. Do not invalidate a pending save here: a valid
          // save admitted after that barrier is queued behind this physical
          // delete and must survive it.
          await _storage.delete(key: key);
        }
      }
    });
  }

  static Future<void> _deleteScopeInternal(ChatPreviewScope scope) async {
    await _storage.delete(key: debugKeyFor(scope));
  }

  static ChatPreviewScope? _scopeFromKey(String key) {
    try {
      final pieces = key.substring(_prefix.length).split('.');
      if (pieces.length != 3) return null;
      String decode(String value) => String.fromCharCodes([
        for (var offset = 0; offset < value.length; offset += 4)
          int.parse(value.substring(offset, offset + 4), radix: 16),
      ]);
      return ChatPreviewScope(
        connectionId: decode(pieces[0]),
        profile: decode(pieces[1]),
        sessionId: decode(pieces[2]),
      );
    } catch (_) {
      return null;
    }
  }

  static void _invalidate(ChatPreviewScope scope) {
    final key = debugKeyFor(scope);
    _generations[key] = (_generations[key] ?? 0) + 1;
  }

  static void _notifyRetirement() {
    _retirementEvents.value++;
  }

  @visibleForTesting
  static void resetForTesting() {
    _generations.clear();
    _profileGenerations.clear();
    _connectionGenerations.clear();
    _sessionGenerations.clear();
    _pendingSaves.clear();
    _tail = Future<void>.value();
    _tailIdle = true;
  }
}
