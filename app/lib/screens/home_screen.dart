import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'package:flutter/foundation.dart';

import '../api.dart';
import '../platform_info.dart';
import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';
import 'qr_scan_screen.dart';
import 'settings_screen.dart';

/// 首页（小狗邮差改版）。
///
/// 世界观：剪贴内容是信，设备是地址，小汪叼着信在设备之间跑腿。
/// 结构：会动的小汪状态区 → “小汪正在叼着的信”（当前剪贴板）→
/// “小汪送到的信”（按天分组的历史，新信会掉进信箱）。
/// 还没安家时先看欢迎页，讲清这 app 是干嘛的再配对。
/// 同步引擎、API、加密一律不动，只有表现层、排版和文案变了。
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int? _deviceCount;

  /// 每自增一次，状态区的小汪就开心蹦一次（新信送到、复制成功）。
  int _celebrate = 0;
  String? _lastCurrentId;

  /// 已经出现过的历史条目 id；新出现的才播“掉进信箱”动画。
  /// null 表示还没见过历史（首次加载不播动画，免得整页乱掉）。
  Set<String>? _seenHistoryIds;

  /// 网页版手动发送框（浏览器剪贴板在 HTTP 下被拦，只能手动粘贴）。
  final _manualCtrl = TextEditingController();
  bool _manualSending = false;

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
    _manualCtrl.dispose();
    super.dispose();
  }

  void _onSyncChanged() {
    if (!mounted) return;
    // 新信送到（当前内容换了新 id）时让小汪蹦一下庆祝。
    final currentId = widget.sync.currentClip?.id;
    if (currentId != null &&
        _lastCurrentId != null &&
        currentId != _lastCurrentId) {
      _celebrate++;
    }
    if (currentId != null) _lastCurrentId = currentId;
    setState(() {});
  }

  /// 设备数只用来在状态区显示“认识 3 个地址”。失败时不许改写首页的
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
        return PuppyMood.idle;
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
        return '小汪正在跑腿送信…';
      case SyncStatus.ok:
        return '都送到啦，汪！';
      case SyncStatus.error:
        return '小汪在路上遇到点麻烦';
      case SyncStatus.idle:
        return '小汪眯一会儿，有信就出发';
    }
  }

  /// 状态区第二行：地址数 + 上次同步；出错时显示可操作的错误原因。
  String _statusSub(SyncService sync) {
    if (sync.status == SyncStatus.unconfigured) {
      return '剪贴汪会在你的设备之间互相传剪贴板';
    }
    if (sync.status == SyncStatus.error && sync.statusMessage.isNotEmpty) {
      return sync.statusMessage;
    }
    final last = formatLastSync(sync.lastSyncAt);
    final parts = <String>[
      if (_deviceCount != null) '认识 $_deviceCount 个地址',
      if (last.isEmpty) '还没送过信' else last,
    ];
    return parts.join(' · ');
  }

  Future<void> _openSettings() async {
    final wasConfigured = widget.settings.isConfigured;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            SettingsScreen(settings: widget.settings, sync: widget.sync),
      ),
    );
    if (mounted) {
      setState(() {
        // 在设置里刚加入/配对成功回到首页：让小汪蹦一下庆祝。
        if (!wasConfigured && widget.settings.isConfigured) _celebrate++;
      });
      if (widget.settings.isConfigured) _loadDeviceCount();
    }
  }

  Future<void> _scanToJoin() async {
    final joined = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => QrScanScreen(sync: widget.sync)),
    );
    if (joined == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('扫码加入成功，小汪认得新地址了，开始送信'),
          duration: Duration(seconds: 4),
        ),
      );
      setState(() => _celebrate++);
      _loadDeviceCount();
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

  bool get _canScan => canScanQr;

  // -------------------------------------------------------------------------
  // 欢迎页：还没安家时先讲清这 app 是干嘛的，再配对
  // -------------------------------------------------------------------------

  Widget _welcomeCard() {
    return Card(
      clipBehavior: ui.Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SceneBanner(
            asset: 'assets/pup/scene-welcome.webp',
            aspectRatio: 3 / 2,
          ),
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '剪贴汪 · 小狗邮差',
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                const _WelcomeLine(
                  icon: Icons.mail_outline,
                  text: '在任意设备复制文字或图片，小汪就叼着它跑到你的其他设备。',
                ),
                const _WelcomeLine(
                  icon: Icons.lock_outline,
                  text: '信是密封的：内容在发出前就加密，服务器只能看到密文。',
                ),
                _WelcomeLine(
                  icon: Icons.qr_code_2,
                  text: kIsWeb
                      ? '在已配对的设备上打开配对二维码，复制配对码文字，'
                          '粘贴到设置里就能加入。'
                      : '手机、电脑都能用，扫个码就能给新设备安个家。',
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: _openSettings,
                        child: const Text('带小汪回家'),
                      ),
                    ),
                    if (_canScan) ...[
                      const SizedBox(width: 12),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: _scanToJoin,
                          child: const Text('扫码加入'),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // 小汪状态区：会动的小狗 + 状态文案，可收起（偏好会保存）
  // -------------------------------------------------------------------------

  Widget _puppyCard(SyncService sync) {
    final collapsed = widget.settings.puppyCollapsed;
    if (collapsed) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              AnimatedPuppy(
                mood: _mood(sync),
                height: 52,
                celebrate: _celebrate,
              ),
              const SizedBox(width: 8),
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
      clipBehavior: ui.Clip.antiAlias,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [PuppyColors.cream, PuppyColors.tealSoft],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          children: [
            // 小舞台：小汪居中表演，收起按钮在右上角。
            Stack(
              children: [
                Center(
                  child: AnimatedPuppy(
                    mood: _mood(sync),
                    height: 140,
                    celebrate: _celebrate,
                  ),
                ),
                Positioned(
                  right: 0,
                  top: 0,
                  child: IconButton(
                    icon: const Icon(Icons.expand_less),
                    tooltip: '收起',
                    onPressed: _toggleCollapsed,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _statusLine(sync),
              textAlign: TextAlign.center,
              style: Theme.of(context)
                  .textTheme
                  .titleLarge
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              _statusSub(sync),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: PuppyColors.muted,
                  ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                if (sync.status == SyncStatus.error) ...[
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
                        sync.status == SyncStatus.syncing
                            ? '跑腿中…'
                            : '让小汪跑一趟',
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

  // -------------------------------------------------------------------------
  // 信件：当前内容和历史
  // -------------------------------------------------------------------------

  String _fromLine(Clip clip) =>
      '寄自 ${displayDeviceName(clip.device, widget.settings.deviceName)}'
      ' · ${formatClipTs(clip.ts)}';

  /// 当前剪贴板：一封小汪正在叼着的信。图片是拍立得样式。
  Widget _currentClipBody(Clip clip) {
    if (!clip.isImage) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 56),
            child: Text(clip.text, maxLines: 5, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(height: 10),
          Text(
            _fromLine(clip),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: PuppyColors.muted,
                ),
          ),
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
                Text('一张照片 · ${clip.imageLabel}'),
              ],
            ),
          )
        else
          const Row(
            children: [
              Icon(Icons.image),
              SizedBox(width: 8),
              Text('一张照片（无缩略图，点开查看大图）'),
            ],
          ),
        const SizedBox(height: 10),
        Text(
          _fromLine(clip),
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: PuppyColors.muted,
              ),
        ),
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
        title: Text('照片 · ${clip.imageLabel}'),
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
          if (kIsWeb)
            const Padding(
              padding: EdgeInsets.only(right: 8),
              child: Text('网页版暂时不能把图片写进剪贴板'),
            )
          else
            FilledButton(
              onPressed: () async {
                final err =
                    await widget.sync.restoreImageFromHistory(clip);
                if (context.mounted) {
                  Navigator.of(context).pop();
                  if (err == null) setState(() => _celebrate++);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(err ?? '已复制到剪切板，汪！')),
                  );
                }
              },
              child: const Text('复制到剪切板'),
            ),
        ],
      ),
    );
  }

  Widget _historyItem(Clip clip, {required bool isNew}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: LetterDropIn(
        animate: isNew,
        child: LetterCard(
          stamp: StampBadge(isImage: clip.isImage, size: 38),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          onTap: () async {
            if (clip.isImage) {
              await _showImage(clip);
              return;
            }
            // Restore through the service (B7/I8): writes the clipboard,
            // updates the sync state and pushes once, so the next poll
            // can't silently undo the tap.
            final err = await widget.sync.restoreFromHistory(clip);
            if (!mounted) return;
            if (err == null) {
              setState(() => _celebrate++);
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已复制到剪切板，汪！')),
              );
            } else if (kIsWeb) {
              await _showSelectableText(clip.text, err);
            } else {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(err)),
              );
            }
          },
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (clip.isImage) ...[
                if (clip.thumbnail != null)
                  Container(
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
                else
                  const Icon(Icons.image, size: 40),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 52),
                      child: Text(
                        clip.isImage ? '一张照片' : clip.text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      clip.isImage
                          ? '${clip.imageLabel} · ${_fromLine(clip)}'
                          : _fromLine(clip),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: PuppyColors.muted,
                          ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 历史按天分组：今天 / 昨天 / 12月4日。新到的信播掉入动画。
  List<Widget> _historyGrouped(List<Clip> history) {
    final seen = _seenHistoryIds;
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
      for (final clip in groups[day]!) {
        widgets.add(
          _historyItem(clip, isNew: seen != null && !seen.contains(clip.id)),
        );
      }
    }
    // 本帧之后把当前历史都记为“见过”，下次只有真新信才掉。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _seenHistoryIds = history.map((c) => c.id).toSet();
    });
    return widgets;
  }

  /// 网页版手动发送：HTTP 下浏览器不让读剪贴板，用户把文字粘贴
  /// 到这里，小汪照样加密叼走。HTTPS 后自动同步会接管，这个框
  /// 留着当手动入口也不碍事。
  Widget _manualSendCard(SyncService sync) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('手动寄一封信',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              sync.manualClipboardMode
                  ? '网页版暂时不能自动读剪贴板（需要 HTTPS），'
                      '把文字粘贴到下面，小汪加密后叼到你的其他设备。'
                  : '把文字粘贴到下面，小汪加密后叼到你的其他设备。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: PuppyColors.muted,
                  ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _manualCtrl,
              maxLines: 3,
              decoration: const InputDecoration(
                hintText: '粘贴或输入要发送的文字',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _manualSending
                    ? null
                    : () async {
                        setState(() => _manualSending = true);
                        final err =
                            await sync.manualSendText(_manualCtrl.text);
                        if (!mounted) return;
                        setState(() => _manualSending = false);
                        if (err == null) {
                          _manualCtrl.clear();
                          setState(() => _celebrate++);
                          await sync.refreshHistory();
                        }
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                                content: Text(err ?? '已发送，小汪叼走啦')),
                          );
                        }
                      },
                icon: const Icon(Icons.send_outlined),
                label: Text(_manualSending ? '送信中…' : '让小汪叼走'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 网页版写不了剪贴板时，把文字摊开让用户手动选中复制。
  Future<void> _showSelectableText(String text, String hint) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('手动复制这段文字'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(hint,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: PuppyColors.muted,
                    )),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: SelectableText(text),
              ),
            ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Widget _statusAndCurrent(SyncService sync) {
    final current = sync.currentClip;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _puppyCard(sync),
        if (kIsWeb) ...[
          const SizedBox(height: 16),
          _manualSendCard(sync),
        ],
        const SizedBox(height: 20),
        if (current != null) ...[
          Text('小汪正在叼着的信',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          LetterDropIn(
            key: ValueKey('current-${current.id}'),
            child: LetterCard(
              stamp: StampBadge(isImage: current.isImage),
              onTap: current.isImage
                  ? () => _showImage(current)
                  : (kIsWeb
                      ? () async {
                          final err = await widget.sync
                              .restoreFromHistory(current);
                          if (!mounted) return;
                          if (err == null) {
                            setState(() => _celebrate++);
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                  content: Text('已复制到剪切板，汪！')),
                            );
                          } else {
                            await _showSelectableText(current.text, err);
                          }
                        }
                      : null),
              child: _currentClipBody(current),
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
            Text('小汪送到的信', style: Theme.of(context).textTheme.titleMedium),
            TextButton(
              onPressed: () => sync.refreshHistory(),
              child: const Text('刷新'),
            ),
          ],
        ),
        if (sync.history.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              children: [
                // 空信箱（只有邮箱，没有第二只小狗——主角在状态区）。
                ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: Image.asset(
                    'assets/pup/scene-empty-mailbox.webp',
                    width: 230,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const SizedBox(
                      width: 230,
                      height: 160,
                      child: ColoredBox(color: PuppyColors.tealSoft),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '信箱空空的——在任意设备复制点东西，\n小汪就叼着它跑过来啦',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: PuppyColors.muted,
                      ),
                ),
              ],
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
    final unconfigured = sync.status == SyncStatus.unconfigured;
    return Scaffold(
      appBar: AppBar(
        // 顶栏只放火漆印章标记——完整的小狗只出现在状态区主角位，
        // 一个界面不摆两只。
        leading: const Padding(
          padding: EdgeInsets.only(left: 14, top: 10, bottom: 10),
          child: WaxSealBadge(size: 34),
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
          if (unconfigured) {
            // 欢迎页：居中一栏，宽屏也不拉太宽。
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: _welcomeCard(),
                  ),
                ),
              ],
            );
          }
          // 宽屏（桌面拉宽后）：左栏状态 + 当前信件，右栏送到的信。
          if (constraints.maxWidth >= 700) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 360,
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

/// 欢迎页的一行说明：小图标 + 一句话。
class _WelcomeLine extends StatelessWidget {
  const _WelcomeLine({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: PuppyColors.teal),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
        ],
      ),
    );
  }
}
