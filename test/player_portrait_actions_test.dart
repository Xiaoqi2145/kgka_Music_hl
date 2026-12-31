import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_quick_actions_test_support.dart';

void main() {
  setUp(() => prepareQuickActionTests({}));

  Future<void> finishTransition(WidgetTester tester) async {
    await pumpQuickActionFrames(tester);
    await tester.pump(const Duration(milliseconds: 500));
    await pumpQuickActionFrames(tester);
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('点封面或预览进入歌词，支持返回和滑动', (tester) async {
    await pumpQuickActionPlayer(tester, size: const Size(320, 568));
    await tester.tap(find.byType(Artwork));
    await finishTransition(tester);
    expect(find.text('封面'), findsNothing);
    expect(find.text('歌词'), findsNothing);
    expect(find.byTooltip('歌词设置').hitTestable(), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(280, 0));
    await finishTransition(tester);
    await tester.tap(find.text('暂无歌词').first);
    await finishTransition(tester);
    expect(find.byTooltip('歌词设置').hitTestable(), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(280, 0));
    await finishTransition(tester);
    expect(
      tester.widget<PageView>(find.byType(PageView)).controller!.page,
      closeTo(0, 0.01),
    );
  });

  testWidgets('歌词设置收纳换词和字号，字号调整后持久化', (tester) async {
    await pumpQuickActionPlayer(tester, size: kPhonePortrait);
    await tester.tap(find.text('暂无歌词').first);
    await finishTransition(tester);
    expect(find.byTooltip('更换歌词'), findsNothing);
    await tester.tap(find.byTooltip('歌词设置'));
    await finishTransition(tester);
    expect(find.text('更换歌词'), findsOneWidget);
    final slider = find.byType(Slider).hitTestable();
    await tester.tapAt(tester.getCenter(slider) + const Offset(65, 0));
    await pumpQuickActionFrames(tester);
    await tester.pump(const Duration(milliseconds: 500));
    final prefs = await SharedPreferences.getInstance();
    final scale = prefs.getDouble('settings.lyric_scale')!;
    expect(scale, greaterThan(1));
    expect(find.text('${(scale * 100).round()}%'), findsOneWidget);
  });

  testWidgets('横屏评论与喜欢同排，本地歌曲隐藏在线操作', (tester) async {
    await pumpQuickActionPlayer(tester, size: kPhoneLandscape);
    expect(
      tester.getCenter(find.byTooltip('评论')).dy,
      tester.getCenter(find.byTooltip('喜欢')).dy,
    );
    await pumpQuickActionPlayer(
      tester,
      size: kPhonePortrait,
      song: const Song(
        id: 'local',
        hash: 'local',
        title: 'Local',
        artist: 'Sample',
        source: SongSource.local,
      ),
    );
    expect(find.byTooltip('评论'), findsNothing);
    expect(find.byTooltip('添加到歌单'), findsNothing);
  });
}
