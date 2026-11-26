import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/playlist_ordering.dart';
import '../adaptive_layout.dart';

class PlaylistOrderPage extends StatefulWidget {
  const PlaylistOrderPage({
    super.key,
    required this.title,
    required this.load,
    required this.save,
  });

  final String title;
  final Future<PlaylistOrderSnapshot> Function(bool Function() isActive) load;
  final Future<PlaylistOrderSnapshot> Function(
    PlaylistOrderSnapshot snapshot,
    List<String> draft,
    bool Function() isActive,
    PlaylistOrderPending? pending,
  )
  save;

  @override
  State<PlaylistOrderPage> createState() => _PlaylistOrderPageState();
}

enum _Move { up, down, position }

class _PlaylistOrderPageState extends State<PlaylistOrderPage> {
  final _scroll = ScrollController();
  PlaylistOrderSnapshot? _snapshot;
  var _draft = <PlaylistOrderEntry>[];
  var _initialOrder = <String>[];
  bool _loading = true;
  bool _saving = false;
  bool _confirmingExit = false;
  String? _error;
  String? _announcement;
  PlaylistOrderProblem? _problem;
  PlaylistOrderPending? _pending;

  bool get _dirty =>
      _draft.indexed.any((item) => item.$2.fileId != _initialOrder[item.$1]);
  bool get _editable =>
      !_loading &&
      !_saving &&
      _draft.length > 1 &&
      _problem != PlaylistOrderProblem.conflict &&
      _problem != PlaylistOrderProblem.inactive &&
      _pending == null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _problem = null;
      _announcement = null;
    });
    try {
      final snapshot = await widget.load(() => mounted);
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _draft = snapshot.entries.where((entry) => entry.editable).toList();
        _initialOrder = _draft.map((entry) => entry.fileId).toList();
        _pending = null;
      });
    } on Exception catch (error) {
      _showError(error, '读取歌曲顺序失败，请重试');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _showError(Exception error, String fallback) {
    if (!mounted) return;
    final orderError = error is PlaylistOrderException ? error : null;
    setState(() {
      _error = orderError?.message ?? fallback;
      _problem = orderError?.problem;
      _pending = error is PlaylistOrderPending ? error : null;
    });
  }

  Future<void> _save() async {
    final snapshot = _snapshot;
    if (snapshot == null ||
        _loading ||
        _saving ||
        !_dirty ||
        (!_editable && _pending == null)) {
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final result = await widget.save(
        snapshot,
        _draft.map((entry) => entry.fileId).toList(),
        () => mounted,
        _pending,
      );
      if (mounted) Navigator.of(context).pop(result);
    } on Exception catch (error) {
      _showError(error, '保存排序失败，草稿已保留');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _move(int from, int to, {bool reveal = false}) {
    if (!_editable || from == to) return;
    final entry = _draft[from];
    setState(() {
      _draft.removeAt(from);
      _draft.insert(to, entry);
      _announcement = '${entry.song.title}已移到第 ${to + 1} 位';
    });
    if (reveal && _scroll.hasClients) {
      final destination =
          (to * _rowExtent - _scroll.position.viewportDimension / 2).clamp(
            0.0,
            _scroll.position.maxScrollExtent,
          );
      _scroll.animateTo(
        destination,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Future<void> _moveFromMenu(PlaylistOrderEntry entry, _Move move) async {
    final from = _draft.indexOf(entry);
    if (from < 0) return;
    final to = switch (move) {
      _Move.up => from - 1,
      _Move.down => from + 1,
      _Move.position => await _askPosition(from + 1),
    };
    if (!mounted || to == null || !_editable) return;
    final currentIndex = _draft.indexOf(entry);
    if (currentIndex >= 0 && to >= 0 && to < _draft.length) {
      _move(currentIndex, to, reveal: true);
    }
  }

  Future<int?> _askPosition(int current) {
    final form = GlobalKey<FormState>();
    var position = current;
    return showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移到指定位置'),
        content: Form(
          key: form,
          child: TextFormField(
            autofocus: true,
            initialValue: '$current',
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: '目标位置（1–${_draft.length}）'),
            validator: (value) {
              final number = int.tryParse(value ?? '');
              if (number == null || number < 1 || number > _draft.length) {
                return '请输入 1 到 ${_draft.length} 之间的位置';
              }
              position = number;
              return null;
            },
            onFieldSubmitted: (_) {
              if (form.currentState!.validate()) {
                Navigator.pop(context, position - 1);
              }
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                Navigator.pop(context, position - 1);
              }
            },
            child: const Text('移动'),
          ),
        ],
      ),
    );
  }

  Future<bool> _discard({bool reload = false}) async {
    if (!_dirty) return true;
    if (_confirmingExit) return false;
    _confirmingExit = true;
    try {
      return await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(reload ? '重新加载歌单？' : '放弃本次排序？'),
              content: _pending == null
                  ? null
                  : const Text('这次保存的结果仍待确认，退出后可以重新查看歌单顺序。'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('继续编辑'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(reload ? '重新加载' : '放弃修改'),
                ),
              ],
            ),
          ) ??
          false;
    } finally {
      _confirmingExit = false;
    }
  }

  Future<void> _cancel() async {
    if (_saving || !await _discard() || !mounted) return;
    Navigator.of(context).pop();
  }

  double get _rowExtent =>
      68 + (MediaQuery.textScalerOf(context).scale(16) - 16).clamp(0, 40) * 2;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final canReload =
        _problem == PlaylistOrderProblem.conflict || _snapshot == null;
    final hasPending = _pending != null;
    final status = _saving
        ? '正在确认云端顺序…'
        : _error ??
              (_draft.length < 2
                  ? '至少需要两首可调整的歌曲'
                  : _dirty
                  ? '有未保存的更改'
                  : '拖动手柄，或使用歌曲旁的移动菜单');
    return PopScope<PlaylistOrderSnapshot>(
      canPop: !_saving && !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_saving) _cancel();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: _saving ? null : _cancel,
            icon: const BackButtonIcon(),
          ),
          title: const Text('调整歌曲顺序'),
        ),
        body: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: AdaptiveLayout.contentMaxWidth,
              ),
              child: Column(
                children: [
                  ListTile(
                    title: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: _snapshot == null
                        ? null
                        : Text('${_draft.length} 首可调整'),
                  ),
                  const Divider(height: 1),
                  if (_loading)
                    const Expanded(
                      child: Center(
                        child: CircularProgressIndicator(
                          semanticsLabel: '正在读取歌曲顺序',
                        ),
                      ),
                    )
                  else
                    Expanded(
                      child: ReorderableListView.builder(
                        scrollController: _scroll,
                        itemExtent: _rowExtent,
                        buildDefaultDragHandles: false,
                        itemCount: _draft.length,
                        onReorderItem: _move,
                        itemBuilder: (_, index) {
                          final entry = _draft[index];
                          return ListTile(
                            key: ValueKey(entry.fileId),
                            leading: Text(
                              '${index + 1}',
                              semanticsLabel: '第 ${index + 1} 位',
                            ),
                            title: Text(
                              entry.song.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              entry.song.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                PopupMenuButton<_Move>(
                                  enabled: _editable,
                                  tooltip: '移动${entry.song.title}',
                                  onSelected: (move) =>
                                      _moveFromMenu(entry, move),
                                  itemBuilder: (_) => [
                                    PopupMenuItem(
                                      value: _Move.up,
                                      enabled: index > 0,
                                      child: const Text('上移'),
                                    ),
                                    PopupMenuItem(
                                      value: _Move.down,
                                      enabled: index < _draft.length - 1,
                                      child: const Text('下移'),
                                    ),
                                    const PopupMenuItem(
                                      value: _Move.position,
                                      child: Text('移到第…位'),
                                    ),
                                  ],
                                ),
                                ReorderableDragStartListener(
                                  index: index,
                                  enabled: _editable,
                                  child: MouseRegion(
                                    cursor: _editable
                                        ? SystemMouseCursors.grab
                                        : MouseCursor.defer,
                                    child: SizedBox.square(
                                      dimension: 48,
                                      child: Icon(
                                        Icons.drag_handle_rounded,
                                        color: colors.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Semantics(
                          liveRegion: true,
                          label: _error == null && !_saving
                              ? _announcement
                              : null,
                          child: Text(
                            _loading ? '正在读取酷狗歌单…' : status,
                            style: TextStyle(
                              color: _error == null
                                  ? colors.onSurfaceVariant
                                  : colors.error,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 8,
                          children: [
                            TextButton(
                              onPressed: _saving ? null : _cancel,
                              child: const Text('取消'),
                            ),
                            if (canReload && !_loading)
                              FilledButton(
                                onPressed: () async {
                                  if (await _discard(reload: true) && mounted) {
                                    await _load();
                                  }
                                },
                                child: const Text('重新加载'),
                              )
                            else
                              FilledButton(
                                onPressed:
                                    !_saving &&
                                        !_loading &&
                                        (hasPending || (_editable && _dirty))
                                    ? _save
                                    : null,
                                child: Text(
                                  hasPending
                                      ? '刷新顺序'
                                      : _saving
                                      ? '保存中…'
                                      : '保存到酷狗',
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
