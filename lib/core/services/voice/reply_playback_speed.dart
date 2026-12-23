import 'package:shared_preferences/shared_preferences.dart';

/// A device-local listening preference, independent of the speech provider.
enum ReplyPlaybackSpeed {
  threeQuarter(0.75, '0.75×'),
  normal(1.0, '1×'),
  oneQuarter(1.25, '1.25×'),
  oneHalf(1.5, '1.5×'),
  oneThreeQuarter(1.75, '1.75×'),
  doubleSpeed(2.0, '2×');

  const ReplyPlaybackSpeed(this.multiplier, this.label);

  final double multiplier;
  final String label;

  static const _key = 'voice_reply_playback_speed';

  static ReplyPlaybackSpeed load(SharedPreferences prefs) {
    final stored = prefs.get(_key);
    return values.firstWhere(
      (speed) => speed.multiplier == stored,
      orElse: () => normal,
    );
  }

  Future<bool> save(SharedPreferences prefs) =>
      prefs.setDouble(_key, multiplier);
}
