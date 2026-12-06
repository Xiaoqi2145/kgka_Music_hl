import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';
import 'package:kgka_music_hl/ui/widgets/play_queue_sheet.dart';

class _Player extends ChangeNotifier implements PlayerController {
  _Player(this.queue, this.currentSong);

  @override
  List<Song> queue;
  @override
  Song? currentSong;
  @override
  bool isPlaying = true;

  @override
  List<PersonalFmSelection> personalFmQueueEntries = const [];
  @override
  List<PersonalFmSelection> personalFmCandidates = const [];

  Song? played;

  @override
  Future<void> playSong(Song song, {List<Song>? queue}) async {
    played = song;
  }

  @override
  Future<void> updateQueueContext(List<Song> songs) async {
    queue = List<Song>.of(songs);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Song _song(String hash) =>
    Song(id: hash, hash: hash, title: 'Song $hash', artist: 'Artist $hash');

Future<void> _openSheet(WidgetTester tester, _Player player) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: FilledButton(
              onPressed: () => showPlayQueueSheet(context, player),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {});

  testWidgets('row keys are song-identity based, not positional', (tester) async {
    tester.view.physicalSize = const Size(430, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final queue = List.generate(40, (index) => _song('song-$index'));
    final player = _Player(queue, queue[2]);
    addTearDown(player.dispose);

    await _openSheet(tester, player);

    // 下标为 2 的歌曲，key 只由歌曲身份决定。
    expect(find.byKey(const ValueKey('song:song-2')), findsOneWidget);

    // 删掉队首后，下标整体前移；旧实现里每个 key 都带下标因而全部变化，
    // 现在被观察的歌曲仍持有同一个 key。
    await player.updateQueueContext(player.queue.sublist(1));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('song:song-2')), findsOneWidget);
    expect(find.byKey(const ValueKey('song:song-2#0')), findsNothing);
  });

  testWidgets('active row follows current song and play state', (tester) async {
    tester.view.physicalSize = const Size(430, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 队列足够短，整屏可见，断言不依赖滚动位置。
    final queue = List.generate(5, (index) => _song('song-$index'));
    final player = _Player(queue, queue[0]);
    addTearDown(player.dispose);

    await _openSheet(tester, player);

    // 仅统计可见的选中行，避免把未构建的行也算进来。
    int selectedRows() =>
        tester.widgetList<ListTile>(find.byType(ListTile)).where((t) => t.selected).length;

    expect(selectedRows(), 1);
    expect(find.byIcon(Icons.equalizer_rounded), findsOneWidget);

    // 无关通知（仅切换播放态）只影响选中行，列表结构不动。
    player.isPlaying = false;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    expect(find.byIcon(Icons.equalizer_rounded), findsNothing);
    expect(selectedRows(), 1);

    // 切歌后高亮跟着走，且其余行仍然保留。
    player.currentSong = queue[3];
    player.isPlaying = true;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.equalizer_rounded), findsOneWidget);
    expect(selectedRows(), 1);
    expect(find.byKey(const ValueKey('song:song-3')), findsOneWidget);
    expect(find.byKey(const ValueKey('song:song-0')), findsOneWidget);
  });
}
