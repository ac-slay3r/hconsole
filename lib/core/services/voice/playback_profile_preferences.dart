import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// These choices affect reply output only. They do not grant playback consent.
enum PlaybackProfileRoute {
  manualReadAloud('manual_read_aloud'),
  autoRead('auto_read'),
  liveVoice('live_voice');

  const PlaybackProfileRoute(this._id);
  final String _id;
}

final class PlaybackProfilePreferences extends ChangeNotifier {
  factory PlaybackProfilePreferences(SharedPreferences prefs) =>
      _byPreferences[prefs] ??= PlaybackProfilePreferences._(prefs);

  PlaybackProfilePreferences._(this._prefs);

  // Keep the acknowledged state across services sharing the same speculative
  // SharedPreferences cache (including failed or thrown platform writes).
  static final _byPreferences = Expando<PlaybackProfilePreferences>();

  final SharedPreferences _prefs;
  final _acknowledged = <String, String?>{};
  // Entries exist during dispatch and until a positive acknowledgement. Even
  // a failed clear (with no candidate ID to add) makes the key uncertain.
  final _possiblyPersisted = <String, Set<String>>{};
  final _writing = <String>{};

  static String _defaultKey(PlaybackProfileRoute route) =>
      'voice_saved_profile_${route._id}_v1';

  String? _read(String key) => _acknowledged.containsKey(key)
      ? _acknowledged[key]
      : switch (_prefs.get(key)) {
          null => null,
          final String id => id,
          // A corrupt explicit selection must not select the standard voice.
          _ => '',
        };

  String? defaultId(PlaybackProfileRoute route) {
    final key = _defaultKey(route);
    final acknowledged = _read(key);
    // No acknowledged local voice for Manual while an explicit choice is
    // uncertain. Fail local as for a corrupt ID; never use the standard voice.
    if (route == PlaybackProfileRoute.manualReadAloud &&
        acknowledged == null &&
        _possiblyPersisted.containsKey(key)) {
      return '';
    }
    return acknowledged;
  }

  bool selectionUncertain(PlaybackProfileRoute route) =>
      _possiblyPersisted.containsKey(_defaultKey(route));

  /// Later speculative cache values can hide an earlier write that reached
  /// storage. Protect all candidates until an acknowledged replacement.
  bool references(String id) => PlaybackProfileRoute.values.any((route) {
    final key = _defaultKey(route);
    return _read(key) == id ||
        _prefs.get(key) == id ||
        (_possiblyPersisted[key]?.contains(id) ?? false);
  });

  Future<bool> setDefault(
    PlaybackProfileRoute route,
    String? id, {
    required bool Function() isCurrent,
    Future<bool> Function(Future<bool> Function() commit)? withReference,
  }) async {
    final key = _defaultKey(route);
    if (!isCurrent() || !_writing.add(key)) return false;
    try {
      Future<bool> commit() async {
        if (!isCurrent()) return false;
        final prior = _read(key);
        if (prior == id && !_possiblyPersisted.containsKey(key)) return true;
        _acknowledged[key] = prior;
        final candidates = _possiblyPersisted.putIfAbsent(key, () => {});
        if (id != null) candidates.add(id);
        final saved = id == null
            ? await _prefs.remove(key)
            : await _prefs.setString(key, id);
        if (!saved) return false;
        _acknowledged[key] = id;
        _possiblyPersisted.remove(key);
        notifyListeners();
        return true;
      }

      // Claim the route before reference validation and retain it through ACK.
      return await (withReference == null ? commit() : withReference(commit));
    } catch (_) {
      return false;
    } finally {
      _writing.remove(key);
    }
  }
}
