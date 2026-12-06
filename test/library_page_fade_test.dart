import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/artwork_cache_service.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/library_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _likedCoverUrl = 'https://example.invalid/liked-song.png';
const _liked = PlaylistSummary(
  id: 'liked',
  title: '我喜欢',
  listId: '12',
  isDefault: 2,
  type: 0,
);

class _Auth extends AuthController {
  _Auth(super.api, super.cache) {
    playlists = const [
      _liked,
      PlaylistSummary(
        id: 'created-1',
        title: '创建歌单',
        listId: 'created-1',
        sourceGlobalId: 'created-1',
        type: 0,
      ),
    ];
  }

  @override
  String get likedCoverUrl => _likedCoverUrl;

  @override
  List<PlaylistSummary> get collectedPlaylists => const [
    PlaylistSummary(id: 'collected-1', title: '收藏歌单', listId: 'collected-1'),
  ];

  @override
  List<PlaylistSummary> get collectedAlbums => const [
    PlaylistSummary(
      id: 'album-1',
      title: '收藏专辑',
      musiclibId: 'album-1',
      sourceGlobalId: null,
    ),
  ];
}

class _Player extends ChangeNotifier implements PlayerController {
  @override
  CacheService? cacheService;

  @override
  final positionListenable = ValueNotifier(Duration.zero);

  @override
  Song? get currentSong => null;

  @override
  void dispose() {
    positionListenable.dispose();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PendingPlaylistApi extends MusicApi {
  _PendingPlaylistApi() : super(ApiClient());

  @override
  Future<PlaylistSummary> playlistInfo(String id) =>
      Completer<PlaylistSummary>().future;

  @override
  Future<SongPage> playlistSongPage(
    String id, {
    int page = 1,
    int pageSize = 80,
  }) => Completer<SongPage>().future;
}

class _EmptyCache extends CacheService {
  @override
  Future<CacheResult<T>?> read<T>(
    String key, {
    required T Function(Map<String, dynamic>) decode,
    Duration? ttl,
  }) async => null;
}

class _Downloads extends DownloadController {
  _Downloads(MusicApi api) : super(DownloadService(), api);

  @override
  List<Song> get downloadedSongs => const [];
}

class _LocalMusic extends LocalMusicController {
  @override
  List<Song> get songs => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late final Directory temp;
  late final File coverFile;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('library_cover_test');
    messenger.setMockMethodCallHandler(channel, (_) async => temp.path);
    SharedPreferences.setMockInitialValues({});
    final cache = ArtworkCacheService.instance;
    coverFile = await cache.fileFor(_likedCoverUrl);
    await File('test/fixtures/covers/k0.png').copy(coverFile.path);
    await cache.initialize();
  });

  tearDownAll(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await coverFile.delete();
    await coverFile.parent.delete();
    await temp.delete();
  });

  testWidgets('详情页首帧显示歌单列表使用的封面', (tester) async {
    final api = _PendingPlaylistApi();
    final cache = _EmptyCache();
    final auth = _Auth(api, cache);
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
          playlist: _liked,
        ),
      ),
    );
    expect(tester.widget<Artwork>(find.byType(Artwork)).url, _likedCoverUrl);
    await tester.pumpWidget(const SizedBox());
  });

  for (final testCase in const [
    (name: '手机列表', size: Size(390, 844)),
    (name: '平板网格', size: Size(1024, 768)),
  ]) {
    testWidgets('${testCase.name}切页从点击当帧开始淡入且动画层保持稳定', (tester) async {
      tester.view.physicalSize = testCase.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = MusicApi(ApiClient());
      final cache = CacheService();
      final auth = _Auth(api, cache);
      final player = _Player();
      final downloads = _Downloads(api);
      final theme = ThemeController();
      final localMusic = _LocalMusic();
      addTearDown(auth.dispose);
      addTearDown(player.dispose);
      addTearDown(downloads.dispose);
      addTearDown(localMusic.dispose);
      addTearDown(cache.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPage(
              api: api,
              auth: auth,
              player: player,
              cache: cache,
              downloads: downloads,
              theme: theme,
              localMusic: localMusic,
            ),
          ),
        ),
      );
      await tester.pump();

      final shortcuts = find.byWidgetPredicate(
        (widget) =>
            widget is ListView && widget.scrollDirection == Axis.horizontal,
      );
      expect(
        find.descendant(
          of: shortcuts,
          matching: find.byIcon(Icons.favorite_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: shortcuts, matching: find.byType(Artwork)),
        findsNothing,
      );
      final likedArtwork = find.descendant(
        of: find.byKey(const ValueKey('playlist:12')),
        matching: find.byType(Artwork),
      );
      expect(tester.widget<Artwork>(likedArtwork).url, _likedCoverUrl);

      final fadeFinder = find.byType(SliverFadeTransition);
      final fadeElement = tester.element(fadeFinder);

      await tester.tap(find.textContaining('收藏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      expect(find.text('收藏歌单'), findsOneWidget);
      expect(find.text('创建歌单'), findsNothing);
      expect(fadeFinder, findsOneWidget);
      expect(
        tester.widget<SliverFadeTransition>(fadeFinder).opacity.value,
        lessThan(1),
      );

      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.element(fadeFinder), same(fadeElement));
      expect(
        tester.widget<SliverFadeTransition>(fadeFinder).opacity.value,
        closeTo(1, 0.001),
      );
    });
  }
}
