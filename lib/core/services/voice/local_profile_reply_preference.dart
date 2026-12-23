import 'package:shared_preferences/shared_preferences.dart';

/// Device-only playback consent. SharedPreferences updates its cache before
/// the storage ACK; never use that speculative cache to route a reply.
final class LocalProfileReplyPreference {
  factory LocalProfileReplyPreference(SharedPreferences prefs, String key) {
    final entries = _byPreferences[prefs] ??= {};
    return entries.putIfAbsent(
      key,
      () => LocalProfileReplyPreference._(prefs, key),
    );
  }

  // SharedPreferences is a process-level cache. Recreating a VoiceService
  // must not turn a failed write in that same cache into an acknowledged one.
  static final _byPreferences =
      Expando<Map<String, LocalProfileReplyPreference>>();

  LocalProfileReplyPreference._(this._prefs, this._key)
    : _enabled = _prefs.get(_key) == true,
      _unacknowledgedEnable = switch (_prefs.get(_key)) {
        null || true || false => false,
        _ => true,
      };

  final SharedPreferences _prefs;
  final String _key;
  bool _enabled;
  bool _unacknowledgedEnable;
  bool _writing = false;
  int _standardEpoch = 0;
  int _revocationEpoch = 0;

  int get standardEpoch => _standardEpoch;
  int get revocationEpoch => _revocationEpoch;
  bool get enabled => _enabled;

  // If enabling failed or is still pending, don't play automatically with any
  // voice until the user retries the write or explicitly confirms switching off.
  bool get requiresLocal => _enabled || _unacknowledgedEnable;

  Future<bool> setEnabled(bool enabled) async {
    if (_writing) return false;
    if (enabled == _enabled && !_unacknowledgedEnable) return true;
    _writing = true;
    if (enabled && !requiresLocal) _standardEpoch++;
    if (enabled && !_enabled) _unacknowledgedEnable = true;
    try {
      if (!await _prefs.setBool(_key, enabled)) return false;
      if (!enabled && requiresLocal) _revocationEpoch++;
      _enabled = enabled;
      _unacknowledgedEnable = false;
      return true;
    } catch (_) {
      return false;
    } finally {
      _writing = false;
    }
  }
}
