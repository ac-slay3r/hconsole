import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';

class _Speaker implements TtsAudioPlayback, RateAwareTtsAudioPlayback {
  final completion = StreamController<void>.broadcast();
  final plays = <(List<int>, double)>[];
  double speed = 1;

  @override
  Stream<void> get onComplete => completion.stream;
  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    expect(mimeType, 'audio/wav');
    plays.add((bytes.toList(), speed));
    completion.add(null);
  }

  @override
  Future<void> setPlaybackRate(double value) async => speed = value;
  @override
  Future<void> playFile(String path) async => fail('No disk-backed playback');
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() => completion.close();
}

void main() {
  test(
    'cancelled synthesis cannot play on the current or next player',
    () async {
      final old = Completer<Uint8List>();
      final started = Completer<void>();
      final players = <_Speaker>[];
      final engine = LocalClonePlaybackEngine(
        synthesize: (text, cancellation) {
          if (text == 'Old') {
            started.complete();
            return old.future;
          }
          return Future.value(Uint8List.fromList([3, 4]));
        },
        playbackFactory: () {
          final player = _Speaker();
          players.add(player);
          return player;
        },
      );
      addTearDown(engine.dispose);
      final stale = engine.speak('Old');
      await started.future;
      await engine.stop();
      await stale.timeout(const Duration(seconds: 1));
      await engine.speak('New', playbackSpeed: ReplyPlaybackSpeed.oneHalf);
      old.complete(Uint8List.fromList([1, 2]));
      await pumpEventQueue();
      expect(players, hasLength(1));
      expect(players.single.plays.single.$1, [3, 4]);
      expect(players.single.plays.single.$2, 1.5);
    },
  );
}
