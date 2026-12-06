import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';

import 'player_quick_actions_test_support.dart';

class _LyricPlayer extends FakePlayer {
  _LyricPlayer({required this.lines});

  final List<LyricLine> lines;
  LyricDisplayMode mode = LyricDisplayMode.lyricsWithTranslation;
  Duration? previewPosition;
  final seekTargets = <Duration>[];

  @override
  int get seekRevision => seekTargets.length;

  @override
  Future<void> seek(Duration position) async {
    seekTargets.add(position);
    previewPosition = null;
    positionListenable.value = position;
    notifyListeners();
  }

  @override
  List<LyricLine> get lyrics => lines;

  @override
  LyricDisplayMode get lyricDisplayMode => mode;

  @override
  bool get isScrubbing => previewPosition != null;

  @override
  Duration get smoothPosition => previewPosition ?? positionListenable.value;

  void updateScrubPreview(Duration position) {
    previewPosition = position;
    positionListenable.value = position;
  }

  void changeMode(LyricDisplayMode value) {
    mode = value;
    notifyListeners();
  }
}

List<LyricLine> _lyrics(int count) => [
  for (var i = 0; i < count; i++)
    LyricLine(
      time: Duration(seconds: i),
      text: 'Line $i',
      translation: 'Translation $i',
      romanization: 'Romanization $i',
    ),
];

final _lyricViewport = find.byKey(const Key('landscape-lyric-viewport'));

void main() {
  const phone = Size(800, 360);
  const tablet = Size(1024, 684);

  setUp(() => prepareQuickActionTests({}));

  for (final (size, insets, minimumGap, maximumGap) in [
    (phone, const FakeViewPadding(left: 32, top: 28, bottom: 12), 28.0, 40.0),
    (tablet, const FakeViewPadding(top: 26, bottom: 18), 44.0, 68.0),
    (kTabletLandscape, const FakeViewPadding(top: 26, bottom: 18), 44.0, 68.0),
  ]) {
    testWidgets('当前句居中，末行与进度条保留适度间距 $size', (tester) async {
      final player = _LyricPlayer(lines: _lyrics(24));
      tester.view.padding = insets;
      addTearDown(tester.view.resetPadding);
      await pumpQuickActionPlayer(tester, size: size, fakePlayer: player);

      final first = find.text('Line 0');
      final viewport = tester.getRect(_lyricViewport);
      final scrollViewport = tester.getRect(find.byType(SingleChildScrollView));
      final center = viewport.center.dy;
      expect(tester.getCenter(first).dy, closeTo(center, 0.5));
      final baseline = tester.getCenter(find.byType(Slider)).dy;
      player.positionListenable.value = const Duration(seconds: 8);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 540));
      expect(tester.getCenter(find.text('Line 8')).dy, closeTo(center, 0.5));

      final lastVisible = player.lines
          .map((line) => find.text(line.text))
          .where((finder) => finder.evaluate().isNotEmpty)
          .map(tester.getRect)
          .where(
            (rect) =>
                rect.top >= scrollViewport.top &&
                rect.bottom <= scrollViewport.bottom,
          )
          .map((rect) => rect.bottom)
          .reduce((a, b) => a > b ? a : b);
      expect(baseline - lastVisible, inInclusiveRange(minimumGap, maximumGap));

      player.updateScrubPreview(const Duration(seconds: 23));
      await tester.pump();
      await tester.pump();
      expect(tester.getCenter(find.text('Line 23')).dy, closeTo(center, 0.5));
      expect(find.text('Translation 23'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('紧凑横屏按偏好展示副行，长歌词换行且保留播放区', (tester) async {
    const longText = '明日も 君は まだ 抱くのでしょう 明日も 君は まだ 抱くのでしょう';
    final player = _LyricPlayer(
      lines: [
        const LyricLine(
          time: Duration.zero,
          text: longText,
          translation: '长句译文',
          romanization: 'Romaji',
        ),
        ..._lyrics(4).skip(1),
      ],
    );
    tester.view.padding = const FakeViewPadding(left: 32, top: 28, bottom: 12);
    addTearDown(tester.view.resetPadding);
    await pumpQuickActionPlayer(tester, size: phone, fakePlayer: player);

    final main = find.text(longText);
    final translation = find.text('长句译文');
    final progress = tester.getTopLeft(find.byType(Slider)).dy;
    expect(tester.getSize(main).height, greaterThan(35));
    expect(tester.getBottomLeft(translation).dy, lessThan(progress));

    player.changeMode(LyricDisplayMode.lyricsWithRomanization);
    await tester.pump();
    expect(translation, findsNothing);
    expect(find.text('Romaji'), findsOneWidget);
    expect(tester.getBottomLeft(find.text('Romaji')).dy, lessThan(progress));

    player.changeMode(LyricDisplayMode.lyricsOnly);
    await tester.pump();
    await tester.pump();
    expect(find.text('Romaji'), findsNothing);
    expect(
      tester.getCenter(main).dy,
      closeTo(tester.getCenter(_lyricViewport).dy, 0.5),
    );
    expect(tester.getCenter(find.byType(Slider)).dy, greaterThan(progress));
    expect(tester.takeException(), isNull);
  });

  testWidgets('逐字长歌词超出可用高度时可在歌词区内阅读', (tester) async {
    final words = List.generate(
      45,
      (i) => LyricWord(
        time: Duration(milliseconds: i * 200),
        duration: const Duration(milliseconds: 200),
        text: 'word$i ',
      ),
    );
    final player = _LyricPlayer(
      lines: [
        LyricLine(
          time: Duration.zero,
          text: words.map((word) => word.text).join(),
          words: words,
          translation: '逐字歌词译文',
        ),
      ],
    );
    tester.view.padding = const FakeViewPadding(left: 32, top: 28, bottom: 12);
    final dispatcher = tester.platformDispatcher;
    dispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(dispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.view.resetPadding);
    await pumpQuickActionPlayer(tester, size: phone, fakePlayer: player);

    final lyric = find.byType(SingleChildScrollView);
    final progress = tester.getRect(find.byType(Slider));
    expect(tester.getRect(lyric).bottom, lessThan(progress.top));
    await tester.drag(lyric, const Offset(0, -2000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('逐字歌词译文').hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byType(Slider)), progress);
    expect(tester.takeException(), isNull);
  });

  for (final size in [phone, tablet]) {
    testWidgets('横屏拖动后自动跟随，双击跳转，长按复制 $size', (tester) async {
      final player = _LyricPlayer(lines: _lyrics(48));
      final copied = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await pumpQuickActionPlayer(tester, size: size, fakePlayer: player);
      final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
      final center = tester.getCenter(_lyricViewport);

      await tester.dragFrom(center, const Offset(0, -170));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 650));
      final browsedOffset = scroll.position.pixels;
      expect(browsedOffset, greaterThan(120));

      player.positionListenable.value = const Duration(seconds: 25);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(scroll.position.pixels, closeTo(browsedOffset, 0.5));
      expect(player.seekTargets, isEmpty);

      await tester.pump(const Duration(milliseconds: 1100));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(
        tester.getCenter(find.text('Line 25')).dy,
        closeTo(center.dy, 0.5),
      );

      final nextLine = find.text('Line 24');
      await tester.longPress(nextLine);
      expect(copied, ['Line 24']);
      expect(player.seekTargets, isEmpty);
      await tester.tap(nextLine);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(nextLine);
      await tester.pump();
      await tester.pump();
      expect(player.seekTargets, [const Duration(seconds: 24)]);
      expect(tester.getCenter(nextLine).dy, closeTo(center.dy, 0.5));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
    });
  }
}
