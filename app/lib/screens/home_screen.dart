import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../api.dart';
import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';
import 'qr_scan_screen.dart';
import 'settings_screen.dart';

/// 首页（UI 改版，方向 1：小狗管家）。
///
/// 结构：小狗状态区 → “小汪嘴里叼着”（当前剪贴板）→
/// “小汪捡回来的”（按天分组的历史）。同步引擎、API、加密一律不动，
/// 只有表现层、排版和文案变了。
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int? _deviceCount;

  @override
  void initState() {
    super.initState();
    widget.sync.addListener(_onSyncChanged);
    widget.sync.refreshHistory();
    if (widget.settings.isConfigured) _loadDeviceCount();
  }

  @override
  void dispose() {
    widget.sync.removeListener(_onSyncChanged);
    super.dispose();
  }

  void _onSyncChanged() {
    if (mounted) setState(() {});
  }

  /// 设备数只用来在状态区显示“3 台设备”。失败时不许改写首页的
  /// 同步状态文案（loadDevices 失败会写 statusMessage）。
  Future<void> _loadDeviceCount() async {
    final prev = widget.sync.statusMessage;
    final list = await widget.sync.loadDevices();
    if (!mounted) return;
    if (list != null) {
      setState(() => _deviceCount = list.length);
    } else {
      widget.sync.statusMessage = prev;
    }
  }

  PuppyMood _mood(SyncService sync) {
    switch (sync.status) {
      case SyncStatus.unconfigured:
        return PuppyMood.pixel;
      case SyncStatus.syncing:
        return PuppyMood.running;
      case SyncStatus.ok:
        return PuppyMood.happy;
      case SyncStatus.error:
        return PuppyMood.worried;
      case SyncStatus.idle:
        return PuppyMood.dozing;
    }
  }

  String _statusLine(SyncService sync) {
    switch (sync.status) {
      case SyncStatus.unconfigured:
        return '小汪还没安家';
      case SyncStatus.syncing:
        return '小汪正在跑腿…';
      case SyncStatus.ok:
        return '都同步好啦，汪！';
      case SyncStatus.error:
        return '小汪遇到点麻烦';
      case SyncStatus.idle:
        return '小汪准备好了';
    }
  }

  /// 状态区第二行：设备数 + 上次同步；出错时显示可操作的错误原因。
  String _statusSub(SyncService sync) {
    if (sync.status == SyncStatus.unconfigured) {
      return '剪贴汪会在你的设备之间互相传剪贴板';
    }
    if (sync.status == SyncStatus.error && sync.statusMessage.isNotEmpty) {
      return sync.statusMessage;
    }
    final last = formatLastSync(sync.lastSyncAt);
    final parts = <String>[
      if (_deviceCount != null) '$_deviceCount 台设备',
      if (last.isEmpty) '还没同步过' else last,
    ];
    return parts.join(' · ');
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            SettingsScreen(settings: widget.settings, sync: widget.sync),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _scanToJoin() async {
    final joined = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => QrScanScreen(sync: widget.sync)),
    );
    if (joined == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('小汪到家啦，开始同步')),
      );
      setState(() {});
    }
  }

  Future<void> _syncNow() async {
    await widget.sync.syncNow();
    await widget.sync.refreshHistory();
  }

  void _toggleCollapsed() {
    setState(() {
      widget.settings.puppyCollapsed = !widget.settings.puppyCollapsed;
    });
    widget.settings.save();
  }

  /// 小狗状态区：约 1/3 屏，可收起（收起偏好会保存下来）。
  Widget _puppyCard(SyncService sync) {
    final collapsed = widget.settings.puppyCollapsed;
    final canScan =
        Platform.isAndroid || Platform.isIOS || Platform.isMacOS;
    if (collapsed) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              PuppyImage(mood: _mood(sync), size: 48, borderRadius: 16),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _statusLine(sync),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _statusSub(sync),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: PuppyColors.muted,
                          ),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.sync),
                tooltip: '同步一下',
                onPressed:
                    sync.status == SyncStatus.syncing ? null : _syncNow,
              ),
              IconButton(
                icon: const Icon(Icons.expand_more),
                tooltip: '展开',
                onPressed: _toggleCollapsed,
              ),
            ],
          ),
        ),
      );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                PuppyImage(mood: _mood(sync), size: 120),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _statusLine(sync),
                        style: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _statusSub(sync),
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: PuppyColors.muted,
                            ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.expand_less),
                  tooltip: '收起',
                  onPressed: _toggleCollapsed,
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                if (sync.status == SyncStatus.unconfigured) ...[
                  Expanded(
                    child: FilledButton(
                      onPressed: _openSettings,
                      child: const Text('带小汪回家'),
                    ),
                  ),
                  if (canScan) ...[
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _scanToJoin,
                        child: const Text('扫码加入'),
                      ),
                    ),
                  ],
                ] else if (sync.status == SyncStatus.error) ...[
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _syncNow,
                      icon: const Icon(Icons.refresh),
                      label: const Text('让小汪再试一次'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _openSettings,
                      child: const Text('去设置看看'),
                    ),
                  ),
                ] else ...[
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: sync.status == SyncStatus.syncing
                          ? null
                          : _syncNow,
                      icon: const Icon(Icons.sync),
                      label: Text(
                        sync.status == SyncStatus.syncing ? '跑腿中…' : '同步一下',
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 当前剪贴板卡片。图片是拍立得样式：白边 + 下面的说明行。
  Widget _currentClipBody(Clip clip) {
    final source =
        '来自 ${displayDeviceName(clip.device, widget.settings.deviceName)} · ${formatClipTs(clip.ts)}';
    if (!clip.isImage) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(clip.text, maxLines: 5, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 8),
          Text(source, style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: PuppyColors.muted,
              )),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (clip.thumbnail != null)
          Container(
            padding: const EdgeInsets.all(8),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.memory(clip.thumbnail!, fit: BoxFit.cover),
                ),
                const SizedBox(height: 8),
                Text('图片 · ${clip.imageLabel}'),
              ],
            ),
          )
        else
          const Row(
            children: [
              Icon(Icons.image),
              SizedBox(width: 8),
              Text('图片（无缩略图，点开查看大图）'),
            ],
          ),
        const SizedBox(height: 8),
        Text(source, style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: PuppyColors.muted,
            )),
      ],
    );
  }

  /// 全尺寸图片查看：取回密文 blob、解密、可缩放查看、恢复到剪贴板。
  Future<void> _showImage(Clip clip) async {
    if (!mounted) return;
    final future = widget.sync.fetchImageBytes(clip);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('图片 · ${clip.imageLabel}'),
        content: FutureBuilder<Uint8List?>(
          future: future,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const SizedBox(
                height: 200,
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final bytes = snapshot.data;
            if (bytes == null) {
              return const Text('取回图片失败，请稍后重试');
            }
            return InteractiveViewer(child: Image.memory(bytes));
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: () async {
              final err =
                  await widget.sync.restoreImageFromHistory(clip);
              if (context.mounted) {
                Navigator.of(context).pop();
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(err ?? '已恢复到剪切板')),
                );
              }
            },
            child: const Text('复制到剪切板'),
          ),
        ],
      ),
    );
  }

  Widget _historyItem(Clip clip) {
    final source =
        '${displayDeviceName(clip.device, widget.settings.deviceName)} · ${formatClipTs(clip.ts)}';
    return Card(
      child: ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: clip.isImage
            ? (clip.thumbnail != null
                ? Container(
                    padding: const EdgeInsets.all(3),
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.all(Radius.circular(8)),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(5),
                      child: Image.memory(
                        clip.thumbnail!,
                        width: 50,
                        height: 50,
                        fit: BoxFit.cover,
                      ),
                    ),
                  )
                : const Icon(Icons.image))
            : null,
        title: clip.isImage
            ? const Text('图片')
            : Text(
                clip.text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
        subtitle: Text(
          clip.isImage ? '${clip.imageLabel} · $source' : source,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: PuppyColors.muted,
              ),
        ),
        onTap: () async {
          if (clip.isImage) {
            await _showImage(clip);
            return;
          }
          // Restore through the service (B7/I8): writes the clipboard,
          // updates the sync state and pushes once, so the next poll
          // can't silently undo the tap.
          final err = await widget.sync.restoreFromHistory(clip);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(err ?? '已恢复到剪切板')),
            );
          }
        },
      ),
    );
  }

  /// 历史按天分组：今天 / 昨天 / 12月4日。
  List<Widget> _historyGrouped(List<Clip> history) {
    final groups = <DateTime, List<Clip>>{};
    for (final clip in history) {
      final parsed = DateTime.tryParse(clip.ts)?.toLocal();
      final day = parsed == null
          ? DateTime(1970)
          : DateTime(parsed.year, parsed.month, parsed.day);
      groups.putIfAbsent(day, () => []).add(clip);
    }
    final days = groups.keys.toList()
      ..sort((a, b) => b.compareTo(a));
    final widgets = <Widget>[];
    for (final day in days) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 8),
          child: Text(
            day.year == 1970 ? '更早' : dayGroupTitle(day),
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  color: PuppyColors.muted,
                  fontWeight: FontWeight.bold,
                ),
          ),
        ),
      );
      widgets.addAll(groups[day]!.map(_historyItem));
    }
    return widgets;
  }

  Widget _statusAndCurrent(SyncService sync) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _puppyCard(sync),
        const SizedBox(height: 20),
        if (sync.currentClip != null) ...[
          Text('小汪嘴里叼着', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: InkWell(
              borderRadius: BorderRadius.circular(24),
              onTap: sync.currentClip!.isImage
                  ? () => _showImage(sync.currentClip!)
                  : null,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: _currentClipBody(sync.currentClip!),
              ),
            ),
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  Widget _historyColumn(SyncService sync) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('小汪捡回来的', style: Theme.of(context).textTheme.titleMedium),
            TextButton(
              onPressed: () => sync.refreshHistory(),
              child: const Text('刷新'),
            ),
          ],
        ),
        if (sync.history.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Center(
              child: Column(
                children: [
                  const PuppyImage(mood: PuppyMood.pixel, size: 120),
                  const SizedBox(height: 12),
                  Text(
                    '小汪的嘴巴空空的——复制点东西，\n它就帮你叼去别的设备啦',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: PuppyColors.muted,
                        ),
                  ),
                ],
              ),
            ),
          )
        else
          ..._historyGrouped(sync.history),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final sync = widget.sync;
    return Scaffold(
      appBar: AppBar(
        leading: const Padding(
          padding: EdgeInsets.all(10),
          child: PuppyImage(mood: PuppyMood.pixel, size: 36, borderRadius: 12),
        ),
        title: const Text('ClipPup 剪贴汪'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: '设置',
            onPressed: _openSettings,
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          // 宽屏（桌面拉宽后）：左栏状态 + 当前内容，右栏历史。
          if (constraints.maxWidth >= 700) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 340,
                  child: RefreshIndicator(
                    onRefresh: () async {
                      await sync.syncNow();
                      await sync.refreshHistory();
                    },
                    child: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [_statusAndCurrent(sync)],
                    ),
                  ),
                ),
                Expanded(
                  child: RefreshIndicator(
                    onRefresh: () async {
                      await sync.syncNow();
                      await sync.refreshHistory();
                    },
                    child: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [_historyColumn(sync)],
                    ),
                  ),
                ),
              ],
            );
          }
          return RefreshIndicator(
            onRefresh: () async {
              await sync.syncNow();
              await sync.refreshHistory();
            },
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _statusAndCurrent(sync),
                _historyColumn(sync),
              ],
            ),
          );
        },
      ),
    );
  }
}
