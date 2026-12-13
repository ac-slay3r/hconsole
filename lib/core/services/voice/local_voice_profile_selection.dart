import 'package:shared_preferences/shared_preferences.dart';

const localVoiceProfileActiveKey = 'local_voice_profile_active_for_read_aloud';

/// A failed SharedPreferences operation can still change its in-memory cache.
/// Keep routing on the last acknowledged choice, and fail local if the saved
/// value is corrupted rather than treating corruption as consent to cloud TTS.
class LocalVoiceProfileSelection {
  LocalVoiceProfileSelection(this._prefs)
    : _id = switch (_prefs.get(localVoiceProfileActiveKey)) {
        null => null,
        final String id => id,
        _ => '',
      };

  final SharedPreferences _prefs;
  bool _changing = false;
  String? _id;
  int _revision = 0;
  bool get changing => _changing;
  String? get id => _id;
  int get revision => _revision;

  Future<void> select(String id) async {
    if (id.isEmpty) throw ArgumentError('Missing voice profile ID');
    if (_changing) throw StateError('Voice profile selection is busy');
    if (_id == id) return;
    _revision++;
    _changing = true;
    try {
      if (!await _prefs.setString(localVoiceProfileActiveKey, id)) {
        throw StateError('Could not select the local voice profile.');
      }
      _id = id;
    } finally {
      _changing = false;
    }
  }

  Future<void> restore() async {
    if (_changing) throw StateError('Voice profile selection is busy');
    if (_id == null) return;
    _revision++;
    _changing = true;
    try {
      if (!await _prefs.remove(localVoiceProfileActiveKey)) {
        throw StateError('Could not restore the previous voice.');
      }
      _id = null;
    } finally {
      _changing = false;
    }
  }
}
