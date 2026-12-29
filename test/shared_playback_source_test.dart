import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/shared_playback_source.dart';

class _Service extends DownloadService {
  _Service(this.root);
  final Directory root;
  @override
  Future<Directory> playCacheDir() async => root;
}

void main() {
  const audio = [0x49, 0x44, 0x33, 1, 2, 3, 4, 5];
  const song = Song(
    id: 'shared',
    hash: 'shared',
    title: 'Song',
    artist: 'Artist',
  );
  late Directory root;
  late HttpServer server;
  late SharedPlaybackSource source;
  late _Service service;
  late List<String?> requests;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shared_stream_');
    service = _Service(root);
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      requests.add(range);
      final response = request.response;
      final data = range == null ? audio : audio.sublist(2, 6);
      if (range != null) {
        response.statusCode = 206;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 2-5/8');
      }
      response.contentLength = data.length;
      response.add(data);
      await response.close();
    });
    source = SharedPlaybackSource(
      Uri.parse('http://127.0.0.1:${server.port}/audio'),
      directory: root,
    );
  });

  tearDown(() async {
    source.release();
    await server.close(force: true);
    service.dispose();
    await root.delete(recursive: true);
  });

  test('one HTTP response supplies playback and validated cache', () async {
    final response = await source.request();
    final captured = source.takeFile();
    expect(await response.stream.expand((bytes) => bytes).toList(), audio);
    final path = await service.publishPlaybackStream(
      (await captured)!,
      song,
      AudioQuality.high,
    );
    expect(File(path).readAsBytesSync(), audio);
    expect(requests, [null]);
    expect(await source.takeFile(), isNull);
  });

  test('a seek does not publish partial audio', () async {
    final response = await source.request(2, 6);
    expect(
      await response.stream.expand((bytes) => bytes).toList(),
      audio.sublist(2, 6),
    );
    expect(requests, ['bytes=2-5']);
    expect(await source.takeFile(), isNull);
    expect(root.listSync(), isEmpty);
  });

  test('clearing the capture does not interrupt the decoder', () async {
    final response = await source.request();
    final captured = source.takeFile();
    source.abandon();
    expect(await captured, isNull);
    expect(await response.stream.expand((bytes) => bytes).toList(), audio);
    expect(root.listSync(), isEmpty);
  });
}
