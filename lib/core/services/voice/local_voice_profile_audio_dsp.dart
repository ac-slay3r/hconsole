part of 'local_voice_profile_audio.dart';

VoiceProfileMetrics _measure(Int16List samples, int rate, int? words) {
  final activity = _scan(samples, rate);
  final pitches = _pitch(samples, rate, activity.threshold);
  final duration = samples.length / rate;
  final pauseSamples = activity.pauses.fold<int>(
    0,
    (n, gap) => n + gap.$2 - gap.$1,
  );
  final speechSamples = activity.end - activity.first - pauseSamples;
  final rms = math.sqrt(activity.energy / samples.length);
  return VoiceProfileMetrics(
    durationSeconds: duration,
    pauseSeconds: pauseSamples / rate,
    speechSeconds: speechSamples > 0 ? speechSamples / rate : null,
    // Silence is reported at the finite one-LSB measurement floor.
    levelDbfs: 20 * math.log(math.max(1.0, rms) / 32768) / math.ln10,
    medianPitchHz: pitches == null ? null : _percentile(pitches, 0.5),
    lowPitchHz: pitches == null ? null : _percentile(pitches, 0.1),
    highPitchHz: pitches == null ? null : _percentile(pitches, 0.9),
    scriptWordsPerMinute:
        words == null || activity.end - activity.first < rate ~/ 10
        ? null
        : words * 60 / duration,
  );
}

double _percentile(List<double> values, double p) {
  final index = p * (values.length - 1);
  final left = index.floor();
  return values[left] + (values[index.ceil()] - values[left]) * (index - left);
}

// 10 ms AC-RMS windows ignore DC offsets. A meaningful gap is below a
// conservative activity threshold for >=120 ms and has activity on both sides.
typedef _Pause = (int, int);

typedef _Activity = ({
  List<_Pause> pauses,
  int first,
  int end,
  int energy,
  double threshold,
});

_Activity _scan(Int16List samples, int rate) {
  final hop = rate ~/ 100;
  final rms = Float64List((samples.length + hop - 1) ~/ hop);
  var total = 0;
  for (
    var frame = 0, start = 0;
    start < samples.length;
    frame++, start += hop
  ) {
    final end = math.min(samples.length, start + hop);
    var sum = 0;
    var squares = 0;
    for (var i = start; i < end; i++) {
      final value = samples[i];
      sum += value;
      squares += value * value;
    }
    total += squares;
    final n = end - start;
    rms[frame] = math.sqrt(math.max(0, squares / n - (sum / n) * (sum / n)));
  }
  final sorted = rms.toList()..sort();
  final threshold = (_percentile(sorted, 0.9) * 0.065).clamp(24.0, 250.0);
  final pauses = <_Pause>[];
  var first = samples.length;
  var previousEnd = 0;
  var previousRun = 0;
  for (var i = 0; i < rms.length;) {
    if (rms[i] < threshold) {
      i++;
      continue;
    }
    final start = i;
    while (i < rms.length && rms[i] >= threshold) {
      i++;
    }
    final run = i - start;
    first = math.min(first, start * hop);
    if (previousRun >= 2 && run >= 2 && start - previousEnd >= 12) {
      pauses.add((previousEnd * hop, start * hop));
    }
    previousEnd = i;
    previousRun = run;
  }
  return (
    pauses: pauses,
    first: first,
    end: math.min(samples.length, previousEnd * hop),
    energy: total,
    threshold: threshold,
  );
}

// Blackman-windowed low-pass filter for pitch decimation. The cutoff is at
// one quarter of the reduced rate (~1 kHz), leaving a transition band before
// its Nyquist frequency. In particular, a box average leaves too much energy
// near 4 kHz, where it can fold back into the reporting range.
Float64List _pitchDecimationFilter(int step) {
  final radius = 8 * step;
  final weights = Float64List(2 * radius + 1);
  final cutoff = 0.25 / step;
  var total = 0.0;
  for (var i = 0; i < weights.length; i++) {
    final x = i - radius;
    final angle = math.pi * x / radius;
    final window = 0.42 + 0.5 * math.cos(angle) + 0.08 * math.cos(2 * angle);
    final sinc = x == 0
        ? 2 * cutoff
        : math.sin(2 * math.pi * cutoff * x) / (math.pi * x);
    total += weights[i] = sinc * window;
  }
  for (var i = 0; i < weights.length; i++) {
    weights[i] /= total;
  }
  return weights;
}

// YIN-style cumulative mean normalized difference over low-pass decimated
// windows. Report a 10th–90th percentile range, not min/max outliers.
// At most 600 windows per WAV, even at the duration limit.
List<double>? _pitch(Int16List samples, int rate, double threshold) {
  final decimate = rate ~/ 4000;
  final reducedRate = rate / decimate;
  final filter = _pitchDecimationFilter(decimate);
  final width = (reducedRate * 0.028).round();
  // Look for periodicity above the reported F0 range too, so an out-of-range
  // whistle is rejected rather than reported at its subharmonic.
  const first = 2;
  final last = (reducedRate / 55).ceil();
  final frame = Float64List(width + last + 1);
  final difference = Float64List(last + 2);
  final hop = math.max(rate ~/ 40, (samples.length + 599) ~/ 600);
  final pitches = <double>[];
  final minRms = math.max(40.0, threshold);
  var active = 0;
  for (
    var start = 0;
    start + (frame.length - 1) * decimate + filter.length <= samples.length;
    start += hop
  ) {
    var sum = 0.0;
    var squares = 0.0;
    var pos = start;
    for (var i = 0; i < frame.length; i++, pos += decimate) {
      var value = 0.0;
      for (var k = 0; k < filter.length; k++) {
        value += samples[pos + k] * filter[k];
      }
      frame[i] = value;
      sum += value;
      squares += value * value;
    }
    final rms2 =
        squares / frame.length - (sum / frame.length) * (sum / frame.length);
    if (rms2 < minRms * minRms) continue;
    active++;
    var cumulative = 0.0;
    for (var lag = 1; lag <= last + 1; lag++) {
      var error = 0.0;
      for (var i = 0; i < width; i++) {
        final delta = frame[i] - frame[i + lag];
        error += delta * delta;
      }
      cumulative += error;
      difference[lag] = cumulative == 0 ? 1 : error * lag / cumulative;
      if (lag > first &&
          difference[lag - 1] < 0.17 &&
          difference[lag - 1] <= difference[lag] &&
          difference[lag - 1] < difference[lag - 2]) {
        final center = difference[lag - 1];
        final left = difference[lag - 2];
        final right = difference[lag];
        final refined =
            lag - 1 + (left - right) / (2 * (left + right - 2 * center));
        final hz = reducedRate / refined;
        if (hz >= 55 && hz <= 500) pitches.add(hz);
        break;
      }
    }
  }
  if (pitches.length < 4 || pitches.length < active * 0.15) return null;
  return pitches..sort();
}

// A segment either keeps its original samples, scales a detected quiet span,
// or changes speech timing. Edge silence is always copied without resizing.
enum _Edit { copy, pause, speech }

typedef _Segment = ({int start, int end, int target, _Edit edit});

Uint8List _modulate(
  Int16List source,
  int rate,
  VoiceProfileTuning tuning, {
  int maxSeconds = _maxSeconds,
}) {
  final tempoEdit = tuning.pace != 1 || tuning.pitchSemitones != 0;
  final segments = <_Segment>[];
  var total = 0;
  void add(int start, int end, _Edit edit, [double multiplier = 1]) {
    if (end <= start) return;
    final target = math.max(1, ((end - start) * multiplier).round());
    total += target;
    segments.add((start: start, end: end, target: target, edit: edit));
  }

  if (tempoEdit || tuning.pauseScale != 1) {
    final activity = _scan(source, rate);
    if (activity.first >= activity.end) {
      add(0, source.length, _Edit.copy);
    } else {
      final speech = tempoEdit ? _Edit.speech : _Edit.copy;
      add(0, activity.first, _Edit.copy);
      var position = activity.first;
      for (final (begin, end) in activity.pauses) {
        add(position, begin, speech, 1 / tuning.pace);
        add(begin, end, _Edit.pause, tuning.pauseScale);
        position = end;
      }
      add(position, activity.end, speech, 1 / tuning.pace);
      add(activity.end, source.length, _Edit.copy);
    }
  } else {
    add(0, source.length, _Edit.copy);
  }
  if (total > maxSeconds * rate) {
    throw FormatException('The adjusted WAV exceeds $maxSeconds seconds.');
  }

  final wav = _allocateWav(total, rate);
  final output = Endian.host == Endian.little
      ? Int16List.view(wav.buffer, 44)
      : Int16List(total);
  final pitch = math.pow(2, tuning.pitchSemitones / 12).toDouble();
  final filter = pitch == 1 ? null : _pitchFilter(pitch);
  var cursor = 0;
  for (final segment in segments) {
    final dest = Int16List.sublistView(output, cursor, cursor + segment.target);
    final audio = Int16List.sublistView(source, segment.start, segment.end);
    switch (segment.edit) {
      case _Edit.copy:
        dest.setAll(0, audio);
      case _Edit.pause:
        _linearResize(audio, dest);
      case _Edit.speech:
        final pitched = filter == null
            ? audio
            : _resample(audio, pitch, filter);
        _stretch(pitched, dest, rate);
    }
    cursor += dest.length;
  }
  if (tuning.outputDb != 0) {
    final gain = math.pow(10, tuning.outputDb / 20).toDouble();
    for (var i = 0; i < output.length; i++) {
      output[i] = _pcm16(output[i] * gain);
    }
  }
  if (Endian.host != Endian.little) {
    final raw = ByteData.sublistView(wav, 44);
    for (var i = 0; i < output.length; i++) {
      raw.setInt16(i * 2, output[i], Endian.little);
    }
  }
  return wav;
}

int _pcm16(double value) => value.round().clamp(-32768, 32767);

Uint8List _allocateWav(int samples, int rate) {
  final data = ByteData(44 + samples * 2)
    ..setUint32(0, 0x52494646) // RIFF
    ..setUint32(4, 36 + samples * 2, Endian.little)
    ..setUint32(8, 0x57415645) // WAVE
    ..setUint32(12, 0x666d7420) // fmt + space
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(36, 0x64617461) // data
    ..setUint32(40, samples * 2, Endian.little);
  return data.buffer.asUint8List();
}

void _linearResize(Int16List input, Int16List output) {
  if (input.length == output.length) {
    output.setAll(0, input);
    return;
  }
  final step = (input.length - 1) / math.max(1, output.length - 1);
  for (var i = 0; i < output.length; i++) {
    final phase = i * step;
    final j = math.min(phase.floor(), input.length - 1);
    final next = math.min(j + 1, input.length - 1);
    output[i] = (input[j] + (input[next] - input[j]) * (phase - j)).round();
  }
}

const _radius = 6;
const _phases = 64;

// Short polyphase windowed-sinc interpolator. Below-unity cutoff when
// downsampling attenuates the high-frequency band that would otherwise alias.
Float64List _pitchFilter(double step) {
  final table = Float64List((_phases + 1) * 2 * _radius);
  final cutoff = math.min(1.0, 1 / step);
  for (var phase = 0; phase <= _phases; phase++) {
    final offset = phase * 2 * _radius;
    var total = 0.0;
    for (var tap = 0; tap < 2 * _radius; tap++) {
      final x = tap - _radius + 1 - phase / _phases;
      final theta = math.pi * x;
      final sinc = x == 0 ? cutoff : math.sin(theta * cutoff) / theta;
      final weight = sinc * (0.5 + 0.5 * math.cos(theta / _radius));
      table[offset + tap] = weight;
      total += weight;
    }
    for (var tap = 0; tap < 2 * _radius; tap++) {
      table[offset + tap] /= total;
    }
  }
  return table;
}

Int16List _resample(Int16List input, double step, Float64List table) {
  final out = Int16List(math.max(1, (input.length / step).round()));
  for (var i = 0; i < out.length; i++) {
    final at = i * step;
    final center = at.floor();
    final phase = ((at - center) * _phases).round() * 2 * _radius;
    final start = center - _radius + 1;
    var value = 0.0;
    if (start >= 0 && start + 2 * _radius <= input.length) {
      for (var tap = 0; tap < 2 * _radius; tap++) {
        value += input[start + tap] * table[phase + tap];
      }
    } else {
      for (var tap = 0; tap < 2 * _radius; tap++) {
        value +=
            input[(start + tap).clamp(0, input.length - 1)] *
            table[phase + tap];
      }
    }
    out[i] = _pcm16(value);
  }
  return out;
}

// WSOLA: align each grain to the already synthesized overlap and anchor the
// first and last grains. The nominal source position is derived from the
// absolute output position so a series of correlations cannot drift in time.
void _stretch(Int16List source, Int16List target, int rate) {
  if (source.length == target.length) {
    target.setAll(0, source);
    return;
  }
  final shortest = math.min(source.length, target.length);
  // Sub-25 ms fragments do not offer a reliable overlap search.
  if (shortest < rate ~/ 40) {
    _linearResize(source, target);
    return;
  }
  final window = math.min(rate ~/ 25, shortest * 2 ~/ 3);
  final sourceLast = source.length - window;
  final targetLast = target.length - window;
  final hop = window ~/ 2;
  final hops = (targetLast + hop - 1) ~/ hop;
  final search = rate * 11 ~/ 1000;
  final stride = rate ~/ 4000;
  target.setRange(0, window, source);
  var written = window;
  for (var grain = 1; grain <= hops; grain++) {
    final dest = (grain * targetLast / hops).round();
    final overlap = written - dest;
    final expected = (dest * sourceLast / targetLast).round();
    final start = grain == hops
        ? sourceLast
        : _align(
            source,
            target,
            dest,
            overlap,
            expected,
            sourceLast,
            search,
            stride,
          );
    for (var k = 0; k < overlap; k++) {
      final t = (k + 1) / (overlap + 1);
      final w = t * t * (3 - 2 * t);
      final before = target[dest + k];
      target[dest + k] = (before + (source[start + k] - before) * w).round();
    }
    target.setRange(written, dest + window, source, start + overlap);
    written = dest + window;
  }
}

int _align(
  Int16List source,
  Int16List output,
  int dest,
  int overlap,
  int expected,
  int last,
  int search,
  int stride,
) {
  final low = math.max(0, expected - search);
  final high = math.min(last, expected + search);
  var referenceEnergy = 0.0;
  for (var i = 0; i < overlap; i += stride) {
    final value = output[dest + i];
    referenceEnergy += value * value;
  }
  if (referenceEnergy < 64 * 64 * (overlap / stride)) return expected;
  var best = expected;
  var bestScore = -double.infinity;
  void score(int candidate) {
    var dot = 0.0;
    var energy = 0.0;
    for (var i = 0; i < overlap; i += stride) {
      final value = source[candidate + i];
      dot += value * output[dest + i];
      energy += value * value;
    }
    if (energy < 1) return;
    final similarity =
        dot / math.sqrt(energy * referenceEnergy) -
        0.06 * (candidate - expected).abs() / search;
    if (similarity > bestScore) {
      best = candidate;
      bestScore = similarity;
    }
  }

  final coarse = stride * 2;
  score(expected);
  for (var i = low; i <= high; i += coarse) {
    score(i);
  }
  final coarseBest = best;
  final fineStep = math.max(1, stride ~/ 3);
  for (
    var i = math.max(low, coarseBest - coarse + 1);
    i <= math.min(high, coarseBest + coarse - 1);
    i += fineStep
  ) {
    score(i);
  }
  return best;
}
