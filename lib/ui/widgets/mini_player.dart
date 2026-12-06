import 'dart:ui';

import 'package:flutter/material.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../pages/player_page.dart';
import 'artwork.dart';
import 'play_queue_sheet.dart';
import 'preparing_indicator.dart';

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key, required this.player, required this.auth});

  final PlayerController player;
  final AuthController auth;

  @override
  Widget build(BuildContext context) {
    // 只订阅「结构性」通知：换歌、播放/暂停、错误、加载态。
    //
    // 旧实现把 player.positionListenable 也并进来，播放时每 ~200ms 就有一次
    // 通知，而这里重建的是整块含 BackdropFilter 的毛玻璃卡片——每次都要重新
    // saveLayer + 18px 高斯模糊。打开侧边面板时这块毛玻璃正好被滑入的面板压
    // 在下面，重建会连带触发整屏重绘，是打开瞬间掉帧的直接来源之一。现在进度
    // 条单独订阅 positionListenable，卡片其余部分不再跟着进度重建。
    return AnimatedBuilder(
      animation: player,
      builder: (context, _) {
        final song = player.currentSong;
        if (song == null) {
          return const SizedBox.shrink();
        }

        final colorScheme = Theme.of(context).colorScheme;
        final isDark = Theme.of(context).brightness == Brightness.dark;

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: isDark
                      ? colorScheme.surfaceContainerHighest.withValues(
                          alpha: .72,
                        )
                      : colorScheme.surfaceContainerHighest.withValues(
                          alpha: .64,
                        ),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: colorScheme.outlineVariant.withValues(alpha: .38),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: .08),
                      blurRadius: 12,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: InkWell(
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => PlayerPage(player: player, auth: auth),
                    ),
                  ),
                  child: SizedBox(
                    height: 64,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: Column(
                            children: [
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    8,
                                    7,
                                    8,
                                    8,
                                  ),
                                  child: Row(
                                    children: [
                                      Artwork(
                                        url: song.coverUrl,
                                        size: 48,
                                        borderRadius: 6,
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              song.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .titleSmall
                                                  ?.copyWith(
                                                    fontWeight: FontWeight.w900,
                                                    fontSize: 16,
                                                  ),
                                            ),
                                            Text(
                                              song.artist,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall
                                                  ?.copyWith(
                                                    color: colorScheme
                                                        .onSurfaceVariant,
                                                    fontWeight: FontWeight.w600,
                                                    fontSize: 14,
                                                  ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: player.isPreparing
                                            ? '正在加载'
                                            : (player.isPlaying ? '暂停' : '播放'),
                                        onPressed: player.isPreparing
                                            ? null
                                            : player.togglePlay,
                                        icon: player.isPreparing
                                            ? PreparingIndicator(
                                                color: colorScheme.primary,
                                                size: 20,
                                                strokeWidth: 2.2,
                                              )
                                            : Icon(
                                                player.isPlaying
                                                    ? Icons.pause_rounded
                                                    : Icons.play_arrow_rounded,
                                                color: colorScheme.onSurface,
                                                size: 30,
                                              ),
                                      ),
                                      IconButton(
                                        tooltip: '播放队列',
                                        onPressed: () =>
                                            showPlayQueueSheet(context, player),
                                        icon: Icon(
                                          Icons.queue_music_rounded,
                                          color: colorScheme.onSurface,
                                          size: 29,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              _MiniPlayerProgress(
                                player: player,
                                color: colorScheme.primary,
                              ),
                            ],
                          ),
                        ),
                        if (player.errorMessage case final message?)
                          Positioned(
                            left: 74,
                            right: 88,
                            bottom: 4,
                            child: Text(
                              message,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: colorScheme.error,
                                fontSize: 10,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 迷你播放器底部的进度线。
///
/// 单独成一个部件，只订阅 [PlayerController.positionListenable]，让每秒若干次
/// 的播放进度推进只重建这 2px 的进度条，不再带着整块毛玻璃卡片一起重绘。
class _MiniPlayerProgress extends StatelessWidget {
  const _MiniPlayerProgress({required this.player, required this.color});

  final PlayerController player;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Duration>(
      valueListenable: player.positionListenable,
      builder: (context, position, _) {
        final duration = player.duration.inMilliseconds;
        final progress = duration == 0
            ? 0.0
            : (position.inMilliseconds / duration).clamp(0.0, 1.0);
        return LinearProgressIndicator(
          value: progress,
          minHeight: 2,
          color: color,
          backgroundColor: color.withValues(alpha: .12),
        );
      },
    );
  }
}
