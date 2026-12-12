import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';

import 'model_download.dart';

/// Owns the explicitly installed, versioned PocketTTS data. [root] must be an
/// app-private directory. Readiness checks and synthesis never download it.
class LocalVoiceCloneModel {
  LocalVoiceCloneModel(Directory root) : _root = root.absolute;

  // GitHub release asset 774308067; Kyutai weights CC BY 4.0, converted by
  // the sherpa-onnx project. Preserve the archive's attribution and license.
  static const _asset = 'sherpa-onnx-pocket-tts-int8-2026-01-26';
  static const _url =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/'
      '$_asset.tar.bz2';
  static const downloadBytes = 98337865;
  static const _sha256 =
      'f4da7c7bd465f7b91e89191487fe90504396a51d6f0bcf94d0787633e2657293';
  static const _tarBytes = 203227136;
  static const _marker = '.archive-sha256';

  static const _files = <String, (int, String)>{
    'LICENSE': (
      18655,
      'fe7b4ce83b8381cc5b216bbb4af73c570688d1b819c73bbaed8ca401f4677cd6',
    ),
    'README.md': (
      499,
      '57398d41e9091ba710054999362805361a5826090711f43c2fe0861abe534678',
    ),
    'token_scores.json': (
      123616,
      '5be2f278caf9b9800741f0fd82bff677f4943ec764c356f907213434b622d958',
    ),
    'vocab.json': (
      69478,
      '6fb646346cf931016f70c4921aab0900ce7a304b893cb02135c74e294abfea01',
    ),
    'text_conditioner.onnx': (
      16388343,
      '0b84e837d7bfaf2c896627b03e3f080320309f37f4fc7df7698c644f7ba5e6b1',
    ),
    'encoder.onnx': (
      72713165,
      'e8f2f6d301ffb96e398b138a7dc6d3038622d236044636b73d920bab85890260',
    ),
    'lm_flow.int8.onnx': (
      9962530,
      '8d627d235c44a597da908e1085ebe241cbbe358964c502c5a5063d18851a5529',
    ),
    'lm_main.int8.onnx': (
      76341079,
      'bfc0c7e7e3d72864fa3bb2ee499f62f21ddc1474b885f5f3ca570f8be73e787e',
    ),
    'decoder.int8.onnx': (
      22693618,
      '12b0857402d31aead94df19d6783b4350d1f740e811f3a3202c70ad89ae11eea',
    ),
  };
  // Upstream examples are present in the archive; none is installed or used.
  static const _skippedFiles = {
    'test_wavs/loona.wav': 50478,
    'test_wavs/bria.wav': 2152986,
    'test_wavs/sample_fr_hibiki_crepes.wav': 2701766,
  };

  final Directory _root;
  Directory get _directory => Directory('${_root.path}/$_asset');
  static final _activeRoots = <String>{};
  _InstallAttempt? _attempt;

  Future<bool> get installed async {
    final directory = _directory;
    return _isReady(directory) && await _verifyOnWorker(directory.path);
  }

  Future<Directory> requireInstalled() async {
    final directory = _directory;
    if (!_isReady(directory)) {
      throw StateError('The local voice clone model is not installed.');
    }
    return directory;
  }

  /// Cancels this instance's install without publishing any partial files.
  /// Once extraction starts, it finishes in its own isolate before cleanup.
  void cancelInstall() => _attempt?.cancel();

  Future<void> install({void Function(double)? onProgress}) {
    final active = _attempt;
    if (active != null) return active.done;
    final attempt = _InstallAttempt(onProgress);
    _attempt = attempt;
    // Schedule the work after assigning the future, including for observers
    // which synchronously call back into install or cancelInstall.
    return attempt.done = Future<void>.microtask(() async {
      try {
        await _install(attempt);
      } finally {
        _attempt = null;
      }
    });
  }

  Future<void> _install(_InstallAttempt attempt) async {
    attempt.check();
    if (_isReady(_directory) && await _verifyOnWorker(_directory.path)) {
      attempt.check();
      attempt.progress(1);
      return;
    }
    attempt.check();
    await _root.create(recursive: true);
    final ownerKey = await _root.resolveSymbolicLinks();
    if (!_activeRoots.add(ownerKey)) {
      throw StateError('A local voice clone model install is already running.');
    }
    final stage = Directory('$ownerKey/.pocket-install');
    try {
      attempt.check();
      _deleteIfPresent(stage.path);
      stage.createSync();
      final archivePath = '${stage.path}/model.tar.bz2';
      await _download(File(archivePath), attempt);
      attempt.check();
      final pendingPath = '${stage.path}/model';
      await Isolate.run(() => _prepareArchive(archivePath, pendingPath));
      attempt.check();
      // No await between the cancellation check and publication. The ready
      // directory appears all at once, and never contains the input archive.
      _deleteIfPresent(_directory.path);
      Directory(pendingPath).renameSync(_directory.path);
      attempt.progress(1);
    } finally {
      try {
        _deleteIfPresent(stage.path);
      } finally {
        _activeRoots.remove(ownerKey);
      }
    }
  }

  static Future<void> _download(File file, _InstallAttempt attempt) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 25)
      ..autoUncompress = false;
    attempt.client = client;
    final deadline = Timer(const Duration(minutes: 15), () {
      attempt.timedOut = true;
      client.close(force: true);
    });
    try {
      attempt.progress(0);
      var url = Uri.parse(_url);
      HttpClientResponse? response;
      for (var redirects = 0; redirects <= 2; redirects++) {
        attempt.check();
        final request = await client.getUrl(url).timeout(_idleTimeout);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        response = await request.close().timeout(_idleTimeout);
        if (response.statusCode == HttpStatus.ok) break;
        final status = response.statusCode;
        final location = response.headers.value(HttpHeaders.locationHeader);
        if ((status != 301 &&
                status != 302 &&
                status != 307 &&
                status != 308) ||
            location == null ||
            redirects == 2) {
          throw const HttpException('PocketTTS model download failed.');
        }
        url = url.resolve(location);
        if (url.scheme != 'https' ||
            url.port != 443 ||
            url.userInfo.isNotEmpty ||
            url.host != 'release-assets.githubusercontent.com') {
          throw const HttpException('Unexpected PocketTTS download redirect.');
        }
        // Do not consume an unbounded body from a redirect response.
        await response.listen((_) {}).cancel();
      }
      final download = response!;
      if (download.contentLength >= 0 &&
          download.contentLength != downloadBytes) {
        throw const FormatException('Unexpected PocketTTS download size.');
      }
      final output = await file.open(mode: FileMode.write);
      var received = 0;
      var previousPercent = 0;
      try {
        await for (final chunk in download.timeout(_idleTimeout)) {
          attempt.check();
          received += chunk.length;
          if (received > downloadBytes) {
            throw const FormatException('PocketTTS download exceeds its size.');
          }
          await output.writeFrom(chunk);
          final fraction = received / downloadBytes * 0.9;
          final percent = (fraction * 100).floor();
          if (percent > previousPercent) {
            previousPercent = percent;
            attempt.progress(fraction);
          }
        }
      } finally {
        await output.close();
      }
      if (received != downloadBytes) {
        throw const FormatException('Incomplete PocketTTS download.');
      }
    } catch (_) {
      attempt
          .check(); // Report an explicit cancellation rather than a socket error.
      rethrow;
    } finally {
      deadline.cancel();
      attempt.client = null;
      client.close(force: true);
    }
  }

  static const _idleTimeout = Duration(seconds: 30);

  /// Used by the inference worker before handing model data to native code.
  /// Detects even same-size corruption without blocking the UI isolate.
  static Future<bool> verifyInstalledDirectory(Directory directory) async =>
      _isReady(directory) && await _hasExpectedContents(directory);

  static Future<bool> _verifyOnWorker(String path) =>
      Isolate.run(() => verifyInstalledDirectory(Directory(path)));

  static bool _isReady(Directory directory) {
    try {
      if (!_isDirectory(directory.path)) return false;
      final marker = File('${directory.path}/$_marker');
      if (!_hasSize(marker, _sha256.length) ||
          marker.readAsStringSync() != _sha256) {
        return false;
      }
      return _files.entries.every(
        (entry) =>
            _hasSize(File('${directory.path}/${entry.key}'), entry.value.$1),
      );
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  static Future<bool> _hasExpectedContents(Directory dir) async {
    try {
      for (final MapEntry(key: name, value: (_, digest)) in _files.entries) {
        if (!await _matchesDigest(File('${dir.path}/$name'), digest)) {
          return false;
        }
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static bool _hasSize(File file, int bytes) =>
      FileSystemEntity.typeSync(file.path, followLinks: false) ==
          FileSystemEntityType.file &&
      file.lengthSync() == bytes;

  static bool _isDirectory(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.directory;

  static Future<bool> _matchesDigest(File file, String digest) async =>
      (await sha256.bind(file.openRead()).first).toString() == digest;

  static Future<void> _prepareArchive(
    String archivePath,
    String pendingPath,
  ) async {
    final archive = File(archivePath);
    if (!_hasSize(archive, downloadBytes) ||
        !await _matchesDigest(archive, _sha256)) {
      throw const FormatException(
        'PocketTTS archive did not match its pinned SHA-256.',
      );
    }
    final tar = File('${archive.parent.path}/model.tar');
    final input = InputFileStream(archivePath);
    try {
      final output = _BoundedTarOutput(tar.path);
      try {
        if (!BZip2Decoder().decodeStream(input, output, verify: true) ||
            output.length != _tarBytes) {
          throw const FormatException('Invalid PocketTTS bzip2 stream.');
        }
      } finally {
        output.closeSync();
      }
    } finally {
      input.closeSync();
    }
    archive.deleteSync();
    final pending = Directory(pendingPath)..createSync();
    _extractTar(tar, pending);
    tar.deleteSync();
    if (!await _hasExpectedContents(pending)) {
      throw const FormatException(
        'PocketTTS files did not match their pinned SHA-256.',
      );
    }
    File('$pendingPath/$_marker').writeAsStringSync(_sha256, flush: true);
  }

  /// Accept only the regular files and directories in the pinned ustar.
  /// Never use a header's path as a destination; skipped samples are not read
  /// into memory or extracted. The full tar is bounded before parsing.
  static void _extractTar(File tar, Directory pending) {
    final input = tar.openSync();
    final seen = <String>{};
    try {
      while (input.positionSync() < _tarBytes) {
        final header = input.readSync(512);
        if (header.length != 512) throw const FormatException('Truncated tar.');
        if (header.every((byte) => byte == 0)) {
          // ustar terminates with at least two all-zero 512-byte blocks.
          if (_tarBytes - input.positionSync() < 512) {
            throw const FormatException('Invalid PocketTTS tar trailer.');
          }
          while (input.positionSync() < _tarBytes) {
            final block = input.readSync(512);
            if (block.length != 512 || block.any((byte) => byte != 0)) {
              throw const FormatException('Invalid PocketTTS tar trailer.');
            }
          }
          break;
        }
        final nameField = header.sublist(0, 100);
        final nul = nameField.indexOf(0);
        final name = ascii.decode(
          nul < 0 ? nameField : nameField.sublist(0, nul),
        );
        final size = int.tryParse(
          ascii.decode(header.sublist(124, 135)),
          radix: 8,
        );
        if (size == null ||
            size < 0 ||
            !seen.add(name) ||
            ascii.decode(header.sublist(257, 262)) != 'ustar' ||
            header.sublist(345, 500).any((byte) => byte != 0) ||
            header.sublist(157, 257).any((byte) => byte != 0)) {
          throw const FormatException('Invalid PocketTTS tar entry.');
        }
        if (name == '$_asset/' || name == '$_asset/test_wavs/') {
          if (header[156] != 53 || size != 0) {
            throw const FormatException('Invalid PocketTTS tar directory.');
          }
          continue;
        }
        if (!name.startsWith('$_asset/') || header[156] != 48) {
          throw const FormatException('Unexpected PocketTTS tar entry.');
        }
        final basename = name.substring(_asset.length + 1);
        final kept = _files[basename];
        final expected = kept?.$1 ?? _skippedFiles[basename];
        final next = input.positionSync() + ((size + 511) ~/ 512) * 512;
        if (size != expected || next > _tarBytes) {
          throw const FormatException('Unexpected PocketTTS tar file.');
        }
        if (kept != null) {
          final output = File(
            '${pending.path}/$basename',
          ).openSync(mode: FileMode.write);
          try {
            var remaining = size;
            while (remaining > 0) {
              final chunk = input.readSync(
                remaining < 1048576 ? remaining : 1048576,
              );
              if (chunk.isEmpty) {
                throw const FormatException('Truncated tar file.');
              }
              output.writeFromSync(chunk);
              remaining -= chunk.length;
            }
            output.flushSync();
          } finally {
            output.closeSync();
          }
        }
        input.setPositionSync(next);
      }
      if (!_files.keys.every((name) => seen.contains('$_asset/$name'))) {
        throw const FormatException('Incomplete PocketTTS model files.');
      }
    } finally {
      input.closeSync();
    }
  }

  static void _deleteIfPresent(String path) {
    switch (FileSystemEntity.typeSync(path, followLinks: false)) {
      case FileSystemEntityType.directory:
        Directory(path).deleteSync(recursive: true);
      case FileSystemEntityType.file:
        File(path).deleteSync();
      case FileSystemEntityType.link:
        Link(path).deleteSync();
      default:
        break;
    }
  }
}

class _BoundedTarOutput extends OutputFileStream {
  _BoundedTarOutput(String path)
    : super.withFileHandle(FileHandle(path, mode: FileAccess.write));

  // BZip2Decoder emits bytes via writeByte, including run-length expansion.
  @override
  void writeByte(int value) {
    _checkLimit(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _checkLimit(length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }

  void _checkLimit(int added) {
    if (length + added > LocalVoiceCloneModel._tarBytes) {
      throw const FormatException('PocketTTS tar exceeds its pinned size.');
    }
  }
}

class _InstallAttempt {
  _InstallAttempt(this._progress);
  final void Function(double)? _progress;
  late final Future<void> done;
  HttpClient? client;
  bool _cancelled = false;
  bool timedOut = false;

  void cancel() {
    _cancelled = true;
    client?.close(force: true);
  }

  void check() {
    if (_cancelled) throw const ModelDownloadCancelled();
    if (timedOut) throw TimeoutException('PocketTTS model download timed out.');
  }

  void progress(double value) {
    try {
      _progress?.call(value);
    } catch (_) {
      // An observer is not the owner of installation state.
    }
  }
}
