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

  String? defaultId(PlaybackProfileRoute route) => _read(_defaultKey(route));

  Future<bool> setDefault(
    PlaybackProfileRoute route,
    String? id,
    Future<bool> Function() validate,
  ) => _write(_defaultKey(route), id, validate);

  Future<bool> _write(
    String key,
    String? id,
    Future<bool> Function() validate,
  ) async {
    if (!_writing.add(key)) return false;
    try {
      if (!await validate()) return false;
      final prior = _read(key);
      if (prior == id) return true;
      _acknowledged[key] = prior;
      final saved = id == null
          ? await _prefs.remove(key)
          : await _prefs.setString(key, id);
      if (!saved) return false;
      _acknowledged[key] = id;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    } finally {
      _writing.remove(key);
    }
  }
}
