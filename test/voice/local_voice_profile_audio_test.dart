import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_audio.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  const neutral = VoiceProfileTuning();

  test(
    'neutral tuning preserves all input bytes, including metadata',
    () async {
      final wav = voiceWav(withMetadata: true);
      final before = Uint8List.fromList(wav);
      expect(
        const VoiceProfileTuning(sound: VoiceProfileSound.neutral),
        neutral,
      );
      expect(
        await LocalVoiceProfileAudio.tune(wav, neutral),
        orderedEquals(before),
      );
      expect(wav, orderedEquals(before));
    },
  );

  for (final rate in [16000, 24000, 44100, 48000]) {
    test('Warm and Clear have distinct measured bands at $rate Hz', () async {
      final wav = _wav(rate, (i) {
        return (7500 * _sin(200, i, rate) +
                3500 * _sin(2600, i, rate) +
                2200 * _sin(6300, i, rate))
            .round();
      }, rate: rate);
      final warm = await LocalVoiceProfileAudio.tune(
        wav,
        const VoiceProfileTuning(sound: VoiceProfileSound.warm),
      );
      final clear = await LocalVoiceProfileAudio.tune(
        wav,
        const VoiceProfileTuning(sound: VoiceProfileSound.clear),
      );
      double delta(Uint8List output, int hz) =>
          _bandDelta(wav, output, hz, rate: rate);
      expect(delta(warm, 200), greaterThan(1.3));
      expect(delta(warm, 6300), lessThan(-0.7));
      expect(delta(clear, 200), lessThan(-0.8));
      expect(delta(clear, 2600), greaterThan(1.2));
      expect(delta(clear, 2600), greaterThan(delta(warm, 2600) + 1.5));
      expect(delta(clear, 2600), greaterThan(delta(clear, 6300)));
    });

    test(
      'Soft S tames bright bursts more than voiced audio at $rate Hz',
      () async {
        final wav = _wav(rate, (i) {
          final bright = i >= rate ~/ 2;
          return ((bright ? 3200 : 9500) * _sin(200, i, rate) +
                  (bright ? 12300 : 850) * _sin(6300, i, rate))
              .round();
        }, rate: rate);
        final output = await LocalVoiceProfileAudio.tune(
          wav,
          const VoiceProfileTuning(sound: VoiceProfileSound.softS),
        );
        double delta(int hz, int offset) =>
            _bandDelta(wav, output, hz, rate: rate, offset: offset);
        expect(delta(6300, rate ~/ 5), closeTo(0, 0.2));
        expect(delta(6300, rate * 7 ~/ 10), inInclusiveRange(-7, -3));
        expect(delta(200, rate * 7 ~/ 10), closeTo(0, 0.2));
      },
    );
  }

  for (final sound in VoiceProfileSound.values.skip(1)) {
    test('$sound uses the same copy for comparison and replies', () async {
      final wav = _fixture();
      final snapshot = Uint8List.fromList(wav);
      final reference = voiceWav(withMetadata: true);
      final retained = Uint8List.fromList(reference);
      final tuning = VoiceProfileTuning(sound: sound, outputDb: -1);
      final comparison = await _compare(reference, wav, tuning: tuning);
      final playback = await LocalVoiceProfileAudio.tune(wav, tuning);
      expect(playback, isNot(orderedEquals(wav)));
      expect(comparison.tuned.wav, orderedEquals(playback));
      expect(comparison.clone.wav, orderedEquals(snapshot));
      expect(comparison.original.wav, orderedEquals(retained));
      expect(wav, orderedEquals(snapshot));
      expect(reference, orderedEquals(retained));
      expect(playback, hasLength(wav.length));
      expect(
        LocalVoiceProfileAudio.wavDuration(playback),
        LocalVoiceProfileAudio.wavDuration(wav),
      );
      expect(_crossingPitch(playback), closeTo(_crossingPitch(wav), 0.05));
    });

    test('$sound bounds even a full-scale source with maximum gain', () async {
      final wav = _wav(_rate, (i) {
        return (32600 * _sin(200, i, _rate)).round();
      });
      final output = await LocalVoiceProfileAudio.tune(
        wav,
        VoiceProfileTuning(sound: sound, outputDb: 6),
      );
      final data = ByteData.sublistView(output, 44);
      var peak = 0;
      for (var i = 0; i < data.lengthInBytes; i += 2) {
        peak = math.max(peak, data.getInt16(i, Endian.little).abs());
      }
      expect(peak, inInclusiveRange(31500, 32700));
      expect(_crossingPitch(output), closeTo(200, 0.05));
    });
  }

  test('even neutral tuning rejects malformed and oversized PCM', () async {
    final badRiff = voiceWav()..[4] = 0;
    final badByteRate = voiceWav()..[28] = 0;
    final badPadding = voiceWav(withMetadata: true)..[47] = 1;
    for (final wav in [
      voiceWav(channels: 2),
      badRiff,
      badByteRate,
      badPadding,
      voiceWav(pcm: const []),
      voiceWav(rate: 16000, pcm: Uint8List(180 * 16000 * 2 + 2)),
      Uint8List(180 * 48000 * 2 + 65537),
    ]) {
      await expectLater(
        LocalVoiceProfileAudio.tune(wav, neutral),
        throwsFormatException,
      );
    }
  });

  test('out-of-range and non-finite tuning are rejected', () async {
    final wav = voiceWav();
    for (final tuning in const [
      VoiceProfileTuning(pace: 1.21),
      VoiceProfileTuning(pitchSemitones: -2.01),
      VoiceProfileTuning(pauseScale: 0.49),
      VoiceProfileTuning(outputDb: double.nan),
    ]) {
      await expectLater(
        LocalVoiceProfileAudio.tune(wav, tuning),
        throwsArgumentError,
      );
    }
  });

  test(
    'comparison measures clip and internal silence, not edge silence',
    () async {
      final wav = _fixture();
      final result = await _compare(wav, wav);
      final metrics = result.original.metrics;
      expect(metrics.durationSeconds, closeTo(1.65, 0.001));
      expect(metrics.pauseSeconds, closeTo(0.30, 0.011));
      expect(metrics.speechSeconds, closeTo(1.05, 0.011));
      expect(metrics.medianPitchHz, closeTo(180, 2));
      expect(metrics.lowPitchHz, closeTo(180, 2));
      expect(metrics.highPitchHz, closeTo(180, 2));
      expect(metrics.levelDbfs, closeTo(-14.37, 0.3));
      expect(result.sameWords, isTrue);
      expect(metrics.scriptWordsPerMinute, closeTo(3 * 60 / 1.65, 0.01));
      expect(
        result.clone.metrics.scriptWordsPerMinute,
        metrics.scriptWordsPerMinute,
      );
      expect(result.tuned.wav, orderedEquals(wav));
    },
  );

  test(
    'script mismatch or empty scripts do not produce estimated WPM',
    () async {
      final wav = _fixture();
      for (final (referenceTranscript, text) in [
        ('Read this out', 'This read out'),
        ('...', ''),
      ]) {
        final result = await _compare(
          wav,
          wav,
          referenceTranscript: referenceTranscript,
          text: text,
        );
        expect(result.sameWords, isFalse);
        expect(result.original.metrics.scriptWordsPerMinute, isNull);
        expect(result.clone.metrics.scriptWordsPerMinute, isNull);
        expect(result.tuned.metrics.scriptWordsPerMinute, isNull);
      }
    },
  );

  for (final rate in [16000, 24000, 44100, 48000]) {
    test(
      'pitch rejects a 3.8 kHz alias and retains 200 Hz at $rate Hz',
      () async {
        Uint8List tone(int hz, int amplitude) => _wav(
          rate,
          (i) => (amplitude * math.sin(2 * math.pi * hz * i / rate)).round(),
          rate: rate,
        );
        final result = await _compare(tone(200, 9000), tone(3800, 14000));
        final voiced = result.original.metrics;
        expect(voiced.lowPitchHz, closeTo(200, 1));
        expect(voiced.medianPitchHz, closeTo(200, 1));
        expect(voiced.highPitchHz, closeTo(200, 1));
        final alias = result.clone.metrics;
        expect(alias.medianPitchHz, isNull);
        expect(alias.lowPitchHz, isNull);
        expect(alias.highPitchHz, isNull);
      },
    );
  }

  test('silence and seeded noise have no reliable voiced pitch', () async {
    final random = math.Random(180);
    final silence = voiceWav(pcm: Uint8List(_rate * 2));
    final noise = _wav(_rate, (_) => random.nextInt(12001) - 6000);
    final result = await _compare(silence, noise);
    expect(result.original.metrics.pauseSeconds, 0);
    expect(result.original.metrics.levelDbfs.isFinite, isTrue);
    expect(result.original.metrics.scriptWordsPerMinute, isNull);
    for (final metrics in [result.original.metrics, result.clone.metrics]) {
      expect(metrics.medianPitchHz, isNull);
      expect(metrics.lowPitchHz, isNull);
      expect(metrics.highPitchHz, isNull);
    }
  });

  test(
    'a two-semitone pitch change keeps the clip and pause duration',
    () async {
      final wav = _fixture();
      for (final semitones in [-2.0, 2.0]) {
        final result = await _compare(
          wav,
          wav,
          tuning: VoiceProfileTuning(pitchSemitones: semitones),
        );
        final before = result.clone.metrics;
        final after = result.tuned.metrics;
        expect(
          after.medianPitchHz,
          closeTo(180 * math.pow(2, semitones / 12), 3),
        );
        expect(
          _crossingPitch(result.tuned.wav),
          closeTo(180 * math.pow(2, semitones / 12), 3),
        );
        expect(after.durationSeconds, closeTo(before.durationSeconds, 0.003));
        expect(after.pauseSeconds, closeTo(before.pauseSeconds, 0.011));
      }
    },
  );

  test(
    'faster speech keeps voiced pitch and leaves internal gaps alone',
    () async {
      final wav = _fixture();
      final result = await _compare(
        wav,
        wav,
        tuning: const VoiceProfileTuning(pace: 1.2),
      );
      final before = result.clone.metrics;
      final after = result.tuned.metrics;
      expect(after.durationSeconds, closeTo(1.175 + 0.3, 0.003));
      expect(after.medianPitchHz, closeTo(before.medianPitchHz!, 3));
      expect(_crossingPitch(result.tuned.wav), closeTo(180, 3));
      expect(after.pauseSeconds, closeTo(before.pauseSeconds, 0.011));
    },
  );

  test(
    'pause and gain operate on the same playback WAV measured by compare',
    () async {
      final wav = _fixture();
      const tuning = VoiceProfileTuning(pauseScale: 1.5, outputDb: -6);
      final result = await _compare(wav, wav, tuning: tuning);
      final playback = await LocalVoiceProfileAudio.tune(wav, tuning);
      expect(result.tuned.wav, orderedEquals(playback));
      final replayed = (await _compare(wav, playback)).clone.metrics;
      final tuned = result.tuned.metrics;
      expect(tuned.durationSeconds, closeTo(1.8, 0.002));
      expect(tuned.pauseSeconds, closeTo(0.45, 0.011));
      expect(
        tuned.levelDbfs,
        closeTo(result.clone.metrics.levelDbfs - 6.38, 0.1),
      );
      expect(replayed.levelDbfs, tuned.levelDbfs);
      expect(replayed.pauseSeconds, tuned.pauseSeconds);
      expect(replayed.medianPitchHz, tuned.medianPitchHz);
    },
  );

  for (final rate in [16000, 24000, 44100, 48000]) {
    test('a real 100 ms gap is below the 120 ms cutoff at $rate Hz', () async {
      final wav = _wav((1.4 * rate).round(), (i) {
        if (i >= .6 * rate && i < .8 * rate) return 0;
        return (9000 * math.sin(2 * math.pi * 180 * i / rate)).round();
      }, rate: rate);
      final result = await _compare(
        wav,
        wav,
        tuning: const VoiceProfileTuning(pauseScale: 0.5),
      );
      expect(result.clone.metrics.pauseSeconds, closeTo(.2, .001));
      expect(result.tuned.metrics.pauseSeconds, 0);
      final samples = ByteData.sublistView(result.tuned.wav, 44);
      var current = 0;
      var longest = 0;
      for (var i = 0; i < samples.lengthInBytes; i += 2) {
        current = samples.getInt16(i, Endian.little) == 0 ? current + 1 : 0;
        longest = math.max(longest, current);
      }
      expect(longest * 1000 / rate, closeTo(100, 0.2));
    });
  }

  test('output gain saturates PCM16 instead of wrapping', () async {
    final wav = _wav(4, (i) => [25000, -25000, 1000, -1000][i]);
    final output = await LocalVoiceProfileAudio.tune(
      wav,
      const VoiceProfileTuning(outputDb: 6),
    );
    final bytes = ByteData.sublistView(output, 44);
    expect(List.generate(4, (i) => bytes.getInt16(i * 2, Endian.little)), [
      32767,
      -32768,
      1995,
      -1995,
    ]);
  });

  test('pause scaling never inserts silence at clip edges', () async {
    final wav = _fixture();
    final output = await LocalVoiceProfileAudio.tune(
      wav,
      const VoiceProfileTuning(pauseScale: 0.5),
    );
    final samples = Int16List.view(output.buffer, output.offsetInBytes + 44);
    expect(samples.length / _rate, closeTo(1.50, 0.001));
    expect(
      samples.indexWhere((sample) => sample != 0) / _rate,
      closeTo(0.15, 0.001),
    );
    expect(
      (samples.length - samples.lastIndexWhere((sample) => sample != 0) - 1) /
          _rate,
      closeTo(0.15, 0.001),
    );
  });

  test('combined tuning preserves a voiced pitch range at 44.1 kHz', () async {
    const rate = 44100;
    final wav = _wav(2 * rate, (i) {
      final frequency = i < rate ? 115 : 240;
      return (8000 * math.sin(2 * math.pi * frequency * i / rate)).round();
    }, rate: rate);
    final result = await _compare(
      wav,
      wav,
      tuning: const VoiceProfileTuning(pace: 0.85, pitchSemitones: 2),
    );
    final tuned = result.tuned.metrics;
    expect(tuned.durationSeconds, closeTo(2 / 0.85, 0.001));
    expect(tuned.lowPitchHz, closeTo(129.1, 3));
    expect(tuned.highPitchHz, closeTo(269.4, 3));
  });

  test(
    'estimates low voiced pitch without folding a whistle into range',
    () async {
      Uint8List tone(int hz) => _wav(
        _rate,
        (i) => (9000 * math.sin(2 * math.pi * hz * i / _rate)).round(),
      );
      final result = await _compare(tone(62), tone(700));
      expect(result.original.metrics.medianPitchHz, closeTo(62, 1));
      expect(result.clone.metrics.medianPitchHz, isNull);
    },
  );

  test(
    'projected output cap rejects slow audio and releases the worker',
    () async {
      const rate = 16000;
      final wav = _wav(180 * rate, (i) => i.isEven ? -4000 : 4000, rate: rate);
      const slower = VoiceProfileTuning(pace: 0.85);
      await expectLater(
        LocalVoiceProfileAudio.tune(wav, slower),
        throwsFormatException,
      );
      final short = await LocalVoiceProfileAudio.tune(_fixture(), slower);
      expect(short.length, greaterThan(_fixture().length));
    },
  );

  test(
    'studio comparison allows 90 seconds but rejects longer inputs',
    () async {
      const rate = 16000;
      final atLimit = voiceWav(rate: rate, pcm: Uint8List(90 * rate * 2));
      final overLimit = voiceWav(rate: rate, pcm: Uint8List(90 * rate * 2 + 2));
      final result = await _compare(atLimit, atLimit);
      expect(result.clone.metrics.durationSeconds, 90);
      await expectLater(_compare(atLimit, overLimit), throwsFormatException);
      await expectLater(_compare(overLimit, atLimit), throwsFormatException);
      expect(
        await LocalVoiceProfileAudio.tune(overLimit, neutral),
        same(overLimit),
      );
    },
  );

  test(
    'studio comparison rejects projected output beyond 90 seconds',
    () async {
      const rate = 16000;
      final wav = _wav(90 * rate, (i) => i.isEven ? -4000 : 4000, rate: rate);
      await expectLater(
        _compare(wav, wav, tuning: const VoiceProfileTuning(pace: .85)),
        throwsFormatException,
      );
      expect((await _compare(_fixture(), _fixture())).sameWords, isTrue);
    },
  );

  test('one studio comparison can overlap a playback worker', () async {
    final wav = _fixture();
    const gain = VoiceProfileTuning(outputDb: 1);
    final preview = _compare(wav, wav);
    final secondComparison = expectLater(_compare(wav, wav), throwsStateError);
    final playback = LocalVoiceProfileAudio.tune(wav, gain);
    await expectLater(LocalVoiceProfileAudio.tune(wav, gain), throwsStateError);
    await secondComparison;
    await preview;
    await playback;
    expect((await _compare(wav, wav)).sameWords, isTrue);
    expect(await LocalVoiceProfileAudio.tune(wav, gain), isNotEmpty);
  });
}

const _rate = 24000;

double _sin(int hz, int sample, int rate) =>
    math.sin(2 * math.pi * hz * sample / rate);

// A coherent 200 ms window excludes filter transients and measures one band
// independently of the implementation and the app's pitch estimator.
double _bandDelta(
  Uint8List input,
  Uint8List output,
  int hz, {
  required int rate,
  int? offset,
}) {
  double power(Uint8List wav) {
    final data = ByteData.sublistView(wav, 44);
    final start = offset ?? rate ~/ 5;
    var real = 0.0;
    var imaginary = 0.0;
    for (var i = start; i < start + rate ~/ 5; i++) {
      final value = data.getInt16(i * 2, Endian.little);
      final phase = 2 * math.pi * hz * i / rate;
      real += value * math.cos(phase);
      imaginary += value * math.sin(phase);
    }
    return real * real + imaginary * imaginary;
  }

  return 10 * math.log(power(output) / power(input)) / math.ln10;
}

Uint8List _wav(int samples, int Function(int) signal, {int rate = _rate}) {
  final pcm = ByteData(samples * 2);
  for (var i = 0; i < samples; i++) {
    pcm.setInt16(i * 2, signal(i), Endian.little);
  }
  return voiceWav(rate: rate, pcm: pcm.buffer.asUint8List());
}

// Independent frequency check on the middle of the first harmonic burst.
double _crossingPitch(Uint8List wav) {
  final data = ByteData.sublistView(wav, 44);
  final crossings = <int>[];
  for (var i = _rate ~/ 4; i < _rate * 0.54; i++) {
    if (data.getInt16(2 * (i - 1), Endian.little) <= 0 &&
        data.getInt16(2 * i, Endian.little) > 0) {
      crossings.add(i);
    }
  }
  return (crossings.length - 1) * _rate / (crossings.last - crossings.first);
}

// Exactly 1.65 s: 150 ms leading, 550 ms voiced, 300 ms internal,
// 500 ms voiced, 150 ms trailing. Harmonics make the test less sine-specific.
Uint8List _fixture() => _wav((1.65 * _rate).round(), (i) {
  final t = i / _rate;
  if (t < 0.15 || (t >= 0.70 && t < 1) || t >= 1.50) return 0;
  final phase = 2 * math.pi * 180 * t;
  return (11000 * math.sin(phase) + 2300 * math.sin(2 * phase)).round();
});

Future<VoiceProfileComparison> _compare(
  Uint8List reference,
  Uint8List clone, {
  String referenceTranscript = 'Read THIS out.',
  String text = 'read this, out!',
  VoiceProfileTuning tuning = const VoiceProfileTuning(),
}) => LocalVoiceProfileAudio.compare(
  reference: reference,
  clone: clone,
  referenceTranscript: referenceTranscript,
  text: text,
  tuning: tuning,
);
