import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/services/network_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late CacheService cache;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    directory = await Directory.systemTemp.createTemp('ka_data_cache_test');
    cache = CacheService(directory: directory);
  });

  tearDown(() async {
    if (directory.existsSync()) await directory.delete(recursive: true);
  });

  test('reports TTL expiry without discarding stale payload', () async {
    await cache.write('cache_ttl_test', <String, dynamic>{'value': 7});

    final result = await cache.read<Map<String, dynamic>>(
      'cache_ttl_test',
      decode: (json) => json,
      ttl: Duration.zero,
    );

    expect(result?.data['value'], 7);
    expect(result?.isStale, isTrue);
  });

  group('refresh policy', () {
    late DateTime now;
    late NetworkStatus network;
    late List<int> shown;
    late int calls;
    late bool fail;
    setUp(() async {
      now = DateTime.utc(2026, 4, 1, 15, 59);
      network = NetworkStatus.online;
      shown = [];
      calls = 0;
      fail = false;
      cache = CacheService(
        directory: directory,
        now: () => now,
        networkStatus: () async => network,
      );
      await cache.write('sample', {'value': 7});
    });
    Future<void> load({bool force = false, bool daily = false}) =>
        cache.swr<int>(
          key: 'sample',
          ttl: AppConfig.homeCacheTtl,
          forceRefresh: force,
          freshSince: daily ? AppConfig.recommendationDayStart(now) : null,
          decode: (json) => json['value'] as int,
          encode: (value) => {'value': value},
          fetch: () async {
            calls++;
            if (fail) throw StateError('unavailable');
            return 8;
          },
          onData: shown.add,
          onError: (error) => throw error,
        );

    test(
      'fresh data skips requests, expiry revalidates, manual reload bypasses TTL',
      () async {
        await load();
        expect(calls, 0);
        now = now.add(AppConfig.homeCacheTtl);
        await load();
        expect(shown, [7, 7, 8]);
        expect(calls, 1);
        await load(force: true);
        expect(calls, 2);
        expect(shown, [7, 7, 8, 8]);
      },
    );
    test('daily recommendations change at Beijing midnight', () async {
      await load(daily: true);
      now = now.add(const Duration(minutes: 1));
      await load(daily: true);
      await load(daily: true);
      expect(calls, 1);
      expect(shown, [7, 7, 8, 8]);
    });
    test(
      'offline reads never fetch, reconnect is not subject to cooldown',
      () async {
        network = NetworkStatus.offline;
        now = now.add(const Duration(days: 1));
        await load();
        await load(force: true);
        expect(calls, 0);
        network = NetworkStatus.online;
        await load();
        expect(shown, [7, 7, 7, 8]);
      },
    );
    test(
      'automatic failures cool down, forced retries bypass cooldown',
      () async {
        now = now.add(const Duration(days: 1));
        fail = true;
        await load();
        await load();
        expect(calls, 1);
        now = now.add(const Duration(seconds: 60));
        await load();
        expect(calls, 2);
        fail = false;
        await load(force: true);
        expect(calls, 3);
        expect(shown, [7, 7, 7, 8]);
      },
    );
    test(
      'concurrent requests publish once and invalidation blocks late writes',
      () async {
        final gate = Completer<int>();
        final started = Completer<void>();
        var writes = 0;
        Future<int> read() => cache.revalidate(
          'sample',
          () {
            calls++;
            started.complete();
            return gate.future;
          },
          publish: (value) async {
            writes++;
          },
        );
        final first = read();
        final second = read();
        await started.future;
        expect(calls, 1);
        gate.complete(8);
        expect(await Future.wait([first, second]), [8, 8]);
        expect(writes, 1);
        final old = Completer<int>();
        final active = Completer<void>();
        final pending = cache.revalidate(
          'sample',
          () {
            active.complete();
            return old.future;
          },
          publish: (value) async {
            writes++;
          },
        );
        await active.future;
        await cache.remove('sample');
        old.complete(9);
        await expectLater(pending, throwsStateError);
        expect(writes, 1);
      },
    );
  });

  test('serializes concurrent writes to the same key', () async {
    await Future.wait([
      cache.write('cache_race_test', <String, dynamic>{'value': 1}),
      cache.write('cache_race_test', <String, dynamic>{'value': 2}),
    ]);

    final result = await cache.read<Map<String, dynamic>>(
      'cache_race_test',
      decode: (json) => json,
    );
    expect(result, isNotNull);
    expect(<int>{1, 2}, contains(result!.data['value']));
  });

  test('removes unreadable cache files after a failed read', () async {
    const key = 'cache_corrupt_test';
    final name = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    final file = File('${directory.path}/$name.json');
    await file.writeAsString('{broken json');

    final result = await cache.read<Map<String, dynamic>>(
      key,
      decode: (json) => json,
    );

    expect(result, isNull);
    expect(await file.exists(), isFalse);
  });

  test('prunes data cache to the configured capacity', () async {
    cache = CacheService(directory: directory, maxCacheBytes: 120);
    for (var i = 0; i < 16; i++) {
      await cache.write('cache_capacity_$i', <String, dynamic>{
        'value': 'x' * 30,
      });
    }

    expect(await cache.getCacheSize(), lessThanOrEqualTo(120));
    expect(await cache.getCacheCount(), lessThan(16));
  });

  test('clears data cache and legacy playlist preferences', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ka_music_cached_playlists_user', '[]');
    await cache.write('cache_clear_test', <String, dynamic>{'value': true});
    final generation = cache.clearGeneration;

    await cache.clearAllCache();

    expect(cache.clearGeneration, generation + 1);
    expect(prefs.containsKey('ka_music_cached_playlists_user'), isFalse);
    expect(
      await cache.read<Map<String, dynamic>>(
        'cache_clear_test',
        decode: (json) => json,
      ),
      isNull,
    );
  });
}
