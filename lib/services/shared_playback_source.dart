// just_audio marks its custom stream interface experimental. Keep it isolated here.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';

import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';

/// Capture a complete decoder request. Never splice seek ranges into it.
class SharedPlaybackSource extends StreamAudioSource {
  SharedPlaybackSource(this.uri, {super.tag, this.directory});

  final Uri uri;
  final Directory? directory;
  final _client = HttpClient()
    ..autoUncompress = false
    ..connectionTimeout = const Duration(seconds: 15);
  final _finished = Completer<File?>();
  bool _capturing = false;
  bool _claimed = false;
  bool _abandoned = false;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final request = await _client.getUrl(uri);
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (start != null || end != null) {
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=${start ?? 0}-${end == null ? '' : end - 1}',
      );
    }
    final response = await request.close().timeout(const Duration(seconds: 15));
    final partial = response.statusCode == HttpStatus.partialContent;
    final range = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+)$',
    ).firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
    final offset = partial && range != null ? int.parse(range[1]!) : 0;
    final total = partial && range != null
        ? int.parse(range[3]!)
        : response.contentLength;
    final length = partial && range != null
        ? int.parse(range[2]!) - offset + 1
        : total;
    if (partial
        ? range == null ||
              offset != (start ?? 0) ||
              length <= 0 ||
              offset + length > total
        : response.statusCode != HttpStatus.ok) {
      await response.listen(null).cancel();
      throw HttpException('Invalid playback response ${response.statusCode}');
    }
    final capture =
        !_abandoned &&
        !_capturing &&
        offset == 0 &&
        total > 0 &&
        length == total &&
        total <= AppConfig.maxPlayCacheMaxBytes;
    if (capture) _capturing = true;
    final stream = response.timeout(const Duration(seconds: 30));
    return StreamAudioResponse(
      rangeRequestsSupported:
          partial ||
          response.headers.value(HttpHeaders.acceptRangesHeader) != 'none',
      sourceLength: total < 0 ? null : total,
      contentLength: length < 0 ? null : length,
      offset: partial ? offset : null,
      contentType:
          response.headers.contentType?.mimeType ?? 'application/octet-stream',
      stream: capture ? _tee(stream, total) : stream,
    );
  }

  Stream<List<int>> _tee(Stream<List<int>> stream, int length) async* {
    File? file;
    RandomAccessFile? writer;
    var bytes = 0;
    var complete = false;
    try {
      try {
        final dir =
            directory ??
            Directory(
              '${(await getTemporaryDirectory()).path}/${AppConfig.playCacheDirName}',
            );
        await dir.create(recursive: true);
        file = File(
          '${dir.path}/stream-${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(this)}.part',
        );
        writer = await file.open(mode: FileMode.write);
      } catch (_) {
        // Storage or path-provider failure must not interrupt playback.
        abandon();
      }
      await for (final chunk in stream) {
        if (writer != null && !_abandoned) {
          try {
            await writer.writeFrom(chunk);
            bytes += chunk.length;
          } on FileSystemException {
            abandon();
          }
        }
        yield chunk;
      }
      complete = bytes == length;
    } finally {
      try {
        await writer?.close();
      } on FileSystemException {
        complete = false;
      }
      if (complete && !_abandoned) {
        _finished.complete(file);
      } else {
        if (file != null) await _delete(file);
        if (!_finished.isCompleted) _finished.complete(null);
      }
    }
  }

  static Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Stale .part files are swept on startup.
    }
  }

  Future<File?> takeFile() async {
    if (!_capturing || _claimed || _abandoned) return null;
    _claimed = true;
    return _finished.future;
  }

  void abandon() {
    if (_abandoned) return;
    _abandoned = true;
    if (!_finished.isCompleted) _finished.complete(null);
    if (!_claimed) {
      unawaited(
        _finished.future.then((file) async {
          if (file != null) await _delete(file);
        }),
      );
    }
  }

  void release() {
    _client.close(force: true);
    if (!_claimed) abandon();
  }
}
