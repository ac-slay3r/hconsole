import 'package:shared_preferences/shared_preferences.dart';

const localVoiceProfileActiveKey = 'local_voice_profile_active_for_read_aloud';

/// A failed SharedPreferences operation can still change its in-memory cache.
/// Keep routing on the last acknowledged choice, and fail local if the saved
/// value is corrupted rather than treating corruption as consent to cloud TTS.
class LocalVoiceProfileSelection {
  factory LocalVoiceProfileSelection(SharedPreferences prefs) =>
      _byPreferences[prefs] ??= LocalVoiceProfileSelection._(prefs);

  LocalVoiceProfileSelection._(this._prefs)
    : _id = switch (_prefs.get(localVoiceProfileActiveKey)) {
        null => null,
        final String id => id,
        _ => '',
      };

  // Service recreation must not promote a speculative read of the same cache.
  static final _byPreferences = Expando<LocalVoiceProfileSelection>();
  final SharedPreferences _prefs;
  bool _changing = false;
  String? _id;
  int _revision = 0;
  // A failed clear is uncertain even when it adds no candidate ID.
  Set<String>? _possiblyPersisted;
  bool get changing => _changing;
  String? get id => _id;
  int get revision => _revision;
  bool get uncertain => _possiblyPersisted != null;

  /// A later cache value can hide an earlier write that reached storage.
  bool references(String id) =>
      _id == id ||
      _prefs.get(localVoiceProfileActiveKey) == id ||
      (_possiblyPersisted?.contains(id) ?? false);

  Future<void> select(String id) async {
    if (id.isEmpty) throw ArgumentError('Missing voice profile ID');
    return _write(id);
  }

  Future<void> restore() => _write(null);

  Future<void> _write(String? id) async {
    if (_changing) throw StateError('Voice profile selection is busy');
    if (_id == id && !uncertain) return;
    _revision++;
    _changing = true;
    final candidates = _possiblyPersisted ??= <String>{};
    if (id != null) candidates.add(id);
    try {
      final saved = id == null
          ? await _prefs.remove(localVoiceProfileActiveKey)
          : await _prefs.setString(localVoiceProfileActiveKey, id);
      if (!saved) {
        throw StateError(
          id == null
              ? 'Could not restore the previous voice.'
              : 'Could not select the local voice profile.',
        );
      }
      _id = id;
      _possiblyPersisted = null;
    } finally {
      _changing = false;
    }
  }
}
