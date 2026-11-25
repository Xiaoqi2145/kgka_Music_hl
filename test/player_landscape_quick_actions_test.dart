import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/player_page_layout_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/widgets/player_page_actions.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_quick_actions_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpPlayer(WidgetTester tester, {required Size size}) async {
    await pumpQuickActionPlayer(tester, size: size);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await PlayerPageLayoutController.instance.load();
  });

  testWidgets('tablet landscape shows the three quick actions', (tester) async {
    await pumpPlayer(tester, size: const Size(1024, 768));

    expect(find.byTooltip('更换歌词'), findsOneWidget);
    expect(find.byTooltip('音质 · 标准'), findsOneWidget);
    expect(find.byTooltip('音效 · 关闭'), findsOneWidget);
    expect(find.text('更换歌词'), findsNothing);
  });

  testWidgets('phone landscape shows the same quick actions in control row', (
    tester,
  ) async {
    await pumpPlayer(tester, size: const Size(800, 360));

    expect(find.byTooltip('更换歌词'), findsOneWidget);
    expect(find.byTooltip('音质 · 标准'), findsOneWidget);
    expect(find.byTooltip('音效 · 关闭'), findsOneWidget);
  });

  testWidgets('custom config renders only the selected quick actions', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(
      quickActionPrefs([
        PlayerActionId.audioQuality,
        PlayerActionId.playbackSpeed,
      ]),
    );
    await PlayerPageLayoutController.instance.load();
    await pumpPlayer(tester, size: const Size(1024, 768));

    expect(find.byTooltip('音质 · 标准'), findsOneWidget);
    expect(find.byTooltip('倍速播放'), findsOneWidget);
    expect(find.byTooltip('更换歌词'), findsNothing);
    expect(find.byTooltip('音效 · 关闭'), findsNothing);
  });

  testWidgets('音质入口显示档位标识，向上展开并切换当前档位', (tester) async {
    final player = FakePlayer();
    await pumpQuickActionPlayer(
      tester,
      size: kPhoneLandscape,
      fakePlayer: player,
    );

    final shortcut = find.byTooltip('音质 · 标准');
    expect(find.text('SD'), findsOneWidget);
    final anchor = tester.getRect(shortcut);
    await tester.tap(shortcut);
    await pumpQuickActionFrames(tester);

    expect(find.text('播放音质'), findsOneWidget);
    expect(find.text('标准'), findsOneWidget);
    expect(find.text('高品质'), findsOneWidget);
    expect(find.text('无损'), findsOneWidget);
    expect(find.text('128K'), findsNothing);
    expect(find.text('320K'), findsNothing);
    expect(find.text('HQ'), findsOneWidget);
    expect(find.text('SQ'), findsOneWidget);
    expect(tester.getRect(find.text('无损')).bottom, lessThan(anchor.top));
    expect(
      find.descendant(
        of: find.widgetWithText(MenuItemButton, '标准'),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('高品质'));
    await pumpQuickActionFrames(tester);

    expect(player.audioQuality, AudioQuality.high);
    expect(player.reloadCurrentForQuality, isTrue);
    expect(find.byTooltip('音质 · 高品质'), findsOneWidget);
    expect(find.text('HQ'), findsOneWidget);
    expect(find.text('播放音质'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
