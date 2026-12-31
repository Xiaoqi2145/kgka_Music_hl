import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playlist_ordering.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_order_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const target = (
  userId: '7',
  listId: '12',
  apiBase: 'https://example.invalid',
  sourceRevision: 0,
  accountRevision: 1,
);

Map<String, Object> track(
  int id,
  int sort, {
  String? name,
  bool hidden = false,
}) => {
  'fileid': id,
  'sort': sort,
  'name': name ?? (hidden ? '未知歌曲' : '歌曲$id'),
  'hash': hidden ? '' : 'same-hash',
};

http.Response response(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

http.Response page(
  List<Map<String, Object>> songs, {
  int? version = 9,
  int? count,
}) => response({
  'status': 1,
  'data': {
    if (version != null) 'list_info': {'list_ver': version},
    'count': count ?? songs.length,
    'info': songs,
  },
});

PlaylistOrdering ordering(MockClientHandler handler) =>
    PlaylistOrdering(MusicApi(ApiClient(client: MockClient(handler))));

bool active() => true;

class _MemoryCache extends CacheService {
  final data = <String, Map<String, dynamic>>{};

  @override
  Future<CacheResult<T>?> read<T>(
    String key, {
    required T Function(Map<String, dynamic>) decode,
    Duration? ttl,
  }) async {
    final value = data[key];
    return value == null
        ? null
        : CacheResult(data: decode(value), isStale: false);
  }

  @override
  Future<void> write(String key, Map<String, dynamic> payload) async {
    data[key] = payload;
  }

  @override
  Future<void> remove(String key) async {
    data.remove(key);
  }
}

class _Player extends ChangeNotifier implements PlayerController {
  List<Song>? startedQueue;

  @override
  final positionListenable = ValueNotifier(Duration.zero);
  @override
  Song? get currentSong => null;
  @override
  bool get isPlaying => false;
  @override
  bool isPreparingSong(Song song) => false;
  @override
  bool get isPersonalFmActive => false;
  @override
  int get queueRevision => 0;
  @override
  Future<void> playSong(Song song, {List<Song>? queue}) async {
    startedQueue = queue;
  }

  @override
  void dispose() {
    positionListenable.dispose();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('unchanged silent refresh does not notify listeners', () async {
    SharedPreferences.setMockInitialValues({});
    const login = LoginSession(userId: '7', token: 'test-token');
    final calls = <String>[];
    const playlistPayload = {
      'listid': 12,
      'global_collection_id': 'liked',
      'name': '我喜欢',
      'count': 2,
      'is_def': 2,
    };
    final api = MusicApi(
      ApiClient(
        client: MockClient((request) async {
          calls.add(request.url.path);
          switch (request.url.path) {
            case '/user/detail':
              return response({'userid': '7', 'nickname': '同名'});
            case '/user/playlist':
              return response({
                'userid': '7',
                'info': [playlistPayload],
              });
            case '/playlist/track/all':
              return response({
                'songs': [track(81, 0)],
              });
            default:
              fail('Unexpected request ${request.url.path}');
          }
        }),
      ),
    )..setSession(login);
    final cache = _MemoryCache();
    final auth = AuthController(api, cache)..session = login;
    addTearDown(auth.dispose);
    addTearDown(cache.dispose);

    await auth.refreshProfile(silent: true);
    auth.isRestoring = false;
    calls.clear();
    await auth.refreshExpiredAccount();
    expect(calls, isEmpty);
    cache.data.remove('cache_user_playlists_7');
    await auth.refreshExpiredAccount();
    expect(calls, ['/user/playlist']);
    calls.clear();
    cache.data.remove('cache_user_liked_sync_7_liked');
    await auth.refreshExpiredAccount();
    expect(calls, ['/playlist/track/all']);
    final playlistsAfterFirst = auth.playlists;
    var notifications = 0;
    auth.addListener(() => notifications++);

    // 第二次拉到的数据完全一样：不应产生任何界面重建。
    await auth.refreshProfile(silent: true);

    expect(notifications, 0);
    expect(identical(auth.playlists, playlistsAfterFirst), isTrue);
  });

  test('liked playlist cover follows the first song with artwork', () async {
    SharedPreferences.setMockInitialValues({
      'ka_music_user_id': '7',
      'ka_music_token': 'test-token',
    });
    const login = LoginSession(userId: '7', token: 'test-token');
    final tailRequested = Completer<void>();
    final releaseTail = Completer<void>();
    final profileRequested = Completer<void>();
    final releaseProfile = Completer<void>();
    var restoring = false;
    var songs = <Map<String, Object>>[
      {...track(81, 0), 'hash': 'no-cover'},
      {
        ...track(95, 1),
        'hash': 'liked-cover',
        'trans_param': {'union_cover': '//example.invalid/{size}/liked.jpg'},
      },
      {
        ...track(97, 2),
        'hash': 'next',
        'cover': 'https://example.invalid/next.jpg',
      },
    ];
    final api = MusicApi(
      ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/login/token':
              return response({'userid': '7', 'token': 'test-token'});
            case '/user/detail':
              if (restoring) {
                profileRequested.complete();
                await releaseProfile.future;
              }
              return response({'userid': '7'});
            case '/user/playlist':
              return response({
                'userid': '7',
                'info': [
                  {
                    'listid': 12,
                    'global_collection_id': 'liked',
                    'name': '我喜欢',
                    'count': songs.length,
                    'is_def': 2,
                  },
                ],
              });
            case '/playlist/track/all':
              expect(request.url.queryParameters['id'], 'liked');
              if (!releaseTail.isCompleted) {
                if (request.url.queryParameters['page'] == '2') {
                  tailRequested.complete();
                  await releaseTail.future;
                  return response({'songs': []});
                }
                return response({
                  'songs': [
                    ...songs,
                    for (var i = 3; i < 200; i++) track(i, i),
                  ],
                });
              }
              return response({'songs': songs});
            case '/playlist/tracks/del':
              expect(request.url.queryParameters['fileids'], '95');
              songs = songs.where((song) => song['fileid'] != 95).toList();
              return response({'status': 1});
            default:
              if (request.url.path == '/youth/month/vip/record') {
                return response({'status': 0});
              }
              fail('Unexpected request ${request.url.path}');
          }
        }),
      ),
    )..setSession(login);
    final cache = _MemoryCache();
    final auth = AuthController(api, cache)..session = login;
    addTearDown(auth.dispose);
    addTearDown(cache.dispose);

    final refresh = auth.refreshProfile();
    await tailRequested.future.timeout(const Duration(seconds: 2));
    expect(auth.likedCoverUrl, 'https://example.invalid/480/liked.jpg');
    releaseTail.complete();
    await refresh;

    cache.data.remove('cache_user_7'); // Force only the profile to refresh.
    restoring = true;
    final restored = AuthController(api, cache);
    addTearDown(restored.dispose);
    final restore = restored.restore();
    await profileRequested.future.timeout(const Duration(seconds: 2));
    expect(restored.isRestoring, isFalse);
    expect(restored.likedCoverUrl, auth.likedCoverUrl);
    releaseProfile.complete();
    await restore;
    restoring = false;

    final updated = Completer<void>();
    auth.addListener(() {
      if (auth.likedCoverUrl == 'https://example.invalid/next.jpg' &&
          !updated.isCompleted) {
        updated.complete();
      }
    });
    await auth.toggleLike(Song.fromPlaylist(songs[1]));
    await updated.future.timeout(const Duration(seconds: 2));

    songs = [];
    await auth.refreshProfile();
    expect(auth.likedCoverUrl, isNull);
  });

  test('liked cover refresh coalesces concurrent requests', () async {
    SharedPreferences.setMockInitialValues({});
    const login = LoginSession(userId: '7', token: 'test-token');
    var trackRequests = 0;
    var holdRequests = true;
    final release = Completer<void>();
    final firstRequest = Completer<void>();
    final songs = [
      {...track(81, 0), 'hash': 'no-cover'},
      {
        ...track(95, 1),
        'hash': 'liked-cover',
        'trans_param': {'union_cover': '//example.invalid/{size}/liked.jpg'},
      },
    ];
    final api = MusicApi(
      ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/user/detail':
              return response({'userid': '7'});
            case '/user/playlist':
              return response({
                'userid': '7',
                'info': [
                  {
                    'listid': 12,
                    'global_collection_id': 'liked',
                    'name': '我喜欢',
                    'count': songs.length,
                    'is_def': 2,
                  },
                ],
              });
            case '/playlist/track/all':
              trackRequests++;
              if (!firstRequest.isCompleted) firstRequest.complete();
              if (holdRequests) await release.future;
              return response({'songs': songs});
            default:
              fail('Unexpected request ${request.url.path}');
          }
        }),
      ),
    )..setSession(login);
    final cache = _MemoryCache();
    final auth = AuthController(api, cache)..session = login;
    addTearDown(auth.dispose);
    addTearDown(cache.dispose);

    // 第一次拉取被挂住时再触发一次：必须复用同一个在途请求。
    final first = auth.refreshProfile();
    await firstRequest.future.timeout(const Duration(seconds: 2));
    final second = auth.refreshProfile();
    // 让第二次刷新走到封面拉取那一步；此时第一次仍未返回。
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    holdRequests = false;
    release.complete();
    await first.timeout(const Duration(seconds: 2));
    await second.timeout(const Duration(seconds: 2));

    expect(trackRequests, 1);
    expect(auth.likedCoverUrl, 'https://example.invalid/480/liked.jpg');
  });

  testWidgets('playlist detail saves cloud order and uses it for Play All', (
    tester,
  ) async {
    var storedOrder = [track(81, 0, name: '晴天'), track(95, 1, name: '夜曲')];
    var version = 9;
    const login = LoginSession(userId: '7', sessionId: 'test-session');
    const playlist = PlaylistSummary(
      id: 'global-123',
      title: '我喜欢',
      songCount: 2,
      listId: '12',
      isDefault: 2,
      type: 0,
    );
    final api = MusicApi(
      ApiClient(
        client: MockClient((request) async {
          expect(request.headers['X-Kg-Session-Id'], 'test-session');
          if (request.method == 'POST') {
            expect(jsonDecode(request.body)['data'], '95|0,81|1');
            storedOrder = [track(95, 0, name: '夜曲'), track(81, 1, name: '晴天')];
            version++;
            return response({'status': 1});
          }
          expect(request.url.path, '/playlist/track/all/new');
          expect(request.url.queryParameters['listid'], '12');
          final limit = int.parse(request.url.queryParameters['pagesize']!);
          return page(
            storedOrder.take(limit).toList(),
            version: version,
            count: 2,
          );
        }),
      ),
    )..setSession(login);
    final cache = _MemoryCache();
    final auth = AuthController(api, cache)
      ..session = login
      ..playlists = [playlist];
    final player = _Player();
    addTearDown(auth.dispose);
    addTearDown(cache.dispose);
    addTearDown(player.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: PlaylistDetailPage(
          api: api,
          auth: auth,
          player: player,
          cache: cache,
          playlist: playlist,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('默认排序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('调整歌曲顺序'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('移动夜曲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上移'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存到酷狗'));
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistOrderPage), findsNothing);
    expect(
      tester.getTopLeft(find.text('夜曲')).dy,
      lessThan(tester.getTopLeft(find.text('晴天')).dy),
    );
    await tester.tap(find.text('播放全部'));
    await tester.pumpAndSettle();
    expect(player.startedQueue?.map((song) => song.id), ['95', '81']);
    expect(cache.data.values.single['songs'], hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'loads all pages in global sort order, retaining duplicate hashes',
    () async {
      final received = <String>[];
      final all = List.generate(1060, (i) => track(i + 1, 1059 - i));
      final service = ordering((request) async {
        final query = request.url.queryParameters;
        expect(query['listid'], '12');
        expect(query['pagesize'], '300');
        received.add(query['timestamp']!);
        final pageNumber = int.parse(query['page']!);
        return page(
          all.skip((pageNumber - 1) * 300).take(300).toList(),
          count: all.length,
          version: pageNumber == 1 ? 9 : null,
        );
      });
      final result = await service.load(target, isCurrent: active);
      expect(result.songs.map((song) => song.id), [
        for (var i = 1060; i > 0; i--) '$i',
      ]);
      expect(received.toSet(), hasLength(4));
    },
  );

  test(
    'rejects a short page with missing entries and repeated file IDs',
    () async {
      for (final invalid in [
        page([track(1, 0)], count: 2),
        page([track(1, 0), track(1, 1)]),
        page([track(1, 0), track(2, 0)]),
        page([track(1, 0)], version: null),
      ]) {
        final service = ordering((_) async => invalid);
        await expectLater(
          service.load(target, isCurrent: active),
          throwsA(isA<PlaylistOrderException>()),
        );
      }
    },
  );

  test(
    'saves the full permutation once with the original version and confirms',
    () async {
      var written = false;
      var invalidated = false;
      final original = [track(81, 0), track(90, 1, hidden: true), track(95, 2)];
      final updated = [track(95, 0), track(90, 1, hidden: true), track(81, 2)];
      final service = ordering((request) async {
        if (request.method == 'POST') {
          expect(written, false);
          expect(request.url.path, '/playlist/tracks/sort');
          expect(jsonDecode(request.body), {
            'listid': '12',
            'list_ver': 9,
            'type': 0,
            'data': '95|0,90|1,81|2',
          });
          written = true;
          return response({'status': '1', 'data': {}});
        }
        if (request.url.queryParameters['pagesize'] == '1') {
          return page(original.take(1).toList(), count: 3);
        }
        if (written) expect(invalidated, true);
        return written ? page(updated, version: 10) : page(original);
      });
      final snapshot = await service.load(target, isCurrent: active);
      expect(snapshot.songs.map((song) => song.id), ['81', '95']);
      final saved = await service.save(
        snapshot,
        ['95', '81'],
        isCurrent: active,
        invalidate: () async => invalidated = true,
      );
      expect(saved.songs.map((song) => song.id), ['95', '81']);
      expect(saved.entries, hasLength(3));
    },
  );

  test('a concurrent version change stops the write before dispatch', () async {
    final list = [track(81, 0), track(95, 1)];
    final service = ordering((request) async {
      expect(request.url.path, '/playlist/track/all/new');
      return request.url.queryParameters['pagesize'] == '1'
          ? page([list.first], version: 10, count: 2)
          : page(list);
    });
    final snapshot = await service.load(target, isCurrent: active);
    await expectLater(
      service.save(
        snapshot,
        ['95', '81'],
        isCurrent: active,
        invalidate: () async => fail('Unexpected invalidation'),
      ),
      throwsA(
        isA<PlaylistOrderException>().having(
          (error) => error.problem,
          'problem',
          PlaylistOrderProblem.conflict,
        ),
      ),
    );
  });

  test(
    'an account switch during preflight neither writes nor refreshes the session',
    () async {
      final preflight = Completer<http.Response>();
      final started = Completer<void>();
      final list = [track(81, 0), track(95, 1)];
      var current = true;
      final client = ApiClient(
        client: MockClient((request) async {
          expect(request.method, 'GET');
          if (request.url.queryParameters['pagesize'] == '1') {
            started.complete();
            return preflight.future;
          }
          return page(list);
        }),
      )..sessionId = 'original-session';
      final service = PlaylistOrdering(MusicApi(client));
      final snapshot = await service.load(target, isCurrent: () => current);
      final save = service.save(
        snapshot,
        ['95', '81'],
        isCurrent: () => current,
        invalidate: () async => fail('Unexpected invalidation'),
      );
      await started.future;
      client.sessionId = 'new-session';
      current = false;
      final preflightPage = page([list.first], count: 2);
      preflight.complete(
        http.Response(
          preflightPage.body,
          200,
          headers: {
            ...preflightPage.headers,
            'x-kg-session-id': 'stale-session',
          },
        ),
      );
      await expectLater(
        save,
        throwsA(
          isA<PlaylistOrderException>().having(
            (error) => error.problem,
            'problem',
            PlaylistOrderProblem.inactive,
          ),
        ),
      );
      expect(client.sessionId, 'new-session');
    },
  );

  test(
    'a timeout after dispatch waits for readback without replaying POST',
    () async {
      var writes = 0;
      var readbackAvailable = false;
      final original = [track(81, 0), track(95, 1)];
      final service = ordering((request) async {
        if (request.method == 'POST') {
          writes++;
          throw TimeoutException('lost response');
        }
        if (writes == 0) {
          return request.url.queryParameters['pagesize'] == '1'
              ? page([original.first], count: 2)
              : page(original);
        }
        if (!readbackAvailable) throw http.ClientException('offline');
        return page([track(95, 0), track(81, 1)], version: 10);
      });
      final snapshot = await service.load(target, isCurrent: active);
      await expectLater(
        service.save(
          snapshot,
          ['95', '81'],
          isCurrent: active,
          invalidate: () async {},
        ),
        throwsA(
          isA<PlaylistOrderPending>().having(
            (error) => error.accepted,
            'accepted',
            false,
          ),
        ),
      );
      readbackAvailable = true;
      final confirmed = await service.confirm(
        snapshot,
        ['95', '81'],
        accepted: false,
        isCurrent: active,
      );
      expect(confirmed.songs.first.id, '95');
      expect(writes, 1);
    },
  );

  test(
    'only unsupported POST uses GET fallback and long orders stay in POST',
    () async {
      final seen = <String>[];
      final api = MusicApi(
        ApiClient(
          client: MockClient((request) async {
            seen.add(request.method);
            if (request.method == 'POST') return http.Response('', 405);
            expect(request.url.queryParameters['data'], '95|0,81|1');
            return response({'status': 1});
          }),
        ),
      );
      await api.saveCloudPlaylistOrder('12', 9, '95|0,81|1', isCurrent: active);
      await expectLater(
        api.saveCloudPlaylistOrder(
          '12',
          9,
          '12345|999,' * 1000,
          isCurrent: active,
        ),
        throwsA(isA<ApiException>()),
      );
      expect(seen, ['POST', 'GET', 'POST']);
    },
  );

  testWidgets(
    'sorting editor moves to a position and returns the confirmed snapshot',
    (tester) async {
      final service = ordering(
        (_) async => page([track(81, 0, name: '晴天'), track(95, 1, name: '夜曲')]),
      );
      final saved = await service.load(target, isCurrent: active);
      final confirmation = Completer<PlaylistOrderSnapshot>();
      final writes = <List<String>>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  Navigator.of(context).push<PlaylistOrderSnapshot>(
                    MaterialPageRoute(
                      builder: (_) => PlaylistOrderPage(
                        title: '我喜欢',
                        load: (_) async => saved,
                        save: (_, draft, _, _) {
                          writes.add(draft);
                          return confirmation.future;
                        },
                      ),
                    ),
                  ),
              child: const Text('打开排序'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开排序'));
      await tester.pumpAndSettle();
      final nightHandle = find.descendant(
        of: find.ancestor(of: find.text('夜曲'), matching: find.byType(ListTile)),
        matching: find.byType(ReorderableDragStartListener),
      );
      await tester.drag(nightHandle, const Offset(0, -65));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('夜曲')).dy,
        lessThan(tester.getTopLeft(find.text('晴天')).dy),
      );
      await tester.tap(find.byTooltip('移动夜曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下移'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('移动夜曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移到第…位'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '1');
      await tester.tap(find.text('移动'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('夜曲')).dy,
        lessThan(tester.getTopLeft(find.text('晴天')).dy),
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('放弃本次排序？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存到酷狗'));
      await tester.pumpAndSettle();
      expect(writes, [
        ['95', '81'],
      ]);
      final saving = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '保存中…'),
      );
      expect(saving.onPressed, isNull);
      confirmation.complete(saved);
      await tester.pumpAndSettle();
      expect(find.text('打开排序'), findsOneWidget);
    },
  );
}
