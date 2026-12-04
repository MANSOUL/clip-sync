import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../api.dart';
import '../settings_store.dart';
import '../sync_service.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  @override
  void initState() {
    super.initState();
    widget.sync.addListener(_onSyncChanged);
    widget.sync.refreshHistory();
  }

  @override
  void dispose() {
    widget.sync.removeListener(_onSyncChanged);
    super.dispose();
  }

  void _onSyncChanged() {
    if (mounted) setState(() {});
  }

  /// Current-clip card body: text as before, images as a thumbnail +
  /// label (tap the card to view full size).
  Widget _currentClipBody(Clip clip) {
    if (!clip.isImage) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            clip.text,
            maxLines: 5,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          Text(
            '来自 ${clip.device} · ${clip.ts}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (clip.thumbnail != null)
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.memory(clip.thumbnail!, fit: BoxFit.cover),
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
        Text('图片 · ${clip.imageLabel}'),
        const SizedBox(height: 8),
        Text(
          '来自 ${clip.device} · ${clip.ts}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  /// Full-size image viewer (Phase 5): fetches the blob, shows it
  /// zoomable, offers "复制到剪切板" (restore through the service so
  /// the sync state stays consistent).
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

  String _statusText(SyncService sync) {
    switch (sync.status) {
      case SyncStatus.unconfigured:
        return '未配置：请先在设置里填写服务器地址和 token';
      case SyncStatus.syncing:
        return '同步中…';
      case SyncStatus.ok:
        return '已同步';
      case SyncStatus.error:
        return '同步失败';
      case SyncStatus.idle:
        return '待同步';
    }
  }

  @override
  Widget build(BuildContext context) {
    final sync = widget.sync;
    return Scaffold(
      appBar: AppBar(
        title: const Text('ClipPup 剪贴汪'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: '设置',
            onPressed: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SettingsScreen(
                    settings: widget.settings,
                    sync: sync,
                  ),
                ),
              );
              setState(() {});
            },
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          await sync.syncNow();
          await sync.refreshHistory();
        },
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          sync.status == SyncStatus.ok
                              ? Icons.check_circle
                              : sync.status == SyncStatus.error
                                  ? Icons.error
                                  : Icons.sync,
                          color: sync.status == SyncStatus.ok
                              ? Colors.green
                              : sync.status == SyncStatus.error
                                  ? Colors.red
                                  : null,
                        ),
                        const SizedBox(width: 8),
                        Expanded(child: Text(_statusText(sync))),
                      ],
                    ),
                    if (sync.statusMessage.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        sync.statusMessage,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    if (sync.lastSyncAt != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        '上次同步：${sync.lastSyncAt!.toLocal()}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: sync.status == SyncStatus.syncing
                            ? null
                            : () async {
                                await sync.syncNow();
                                await sync.refreshHistory();
                              },
                        icon: const Icon(Icons.sync),
                        label: const Text('立即同步'),
                      ),
                    ),
                    if (sync.status == SyncStatus.unconfigured) ...[
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton(
                          onPressed: () async {
                            await Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => SettingsScreen(
                                  settings: widget.settings,
                                  sync: sync,
                                ),
                              ),
                            );
                            setState(() {});
                          },
                          child: const Text('没有 token？申请一个'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            if (sync.currentClip != null) ...[
              Text('当前剪切板',
                  style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              Card(
                child: InkWell(
                  onTap: sync.currentClip!.isImage
                      ? () => _showImage(sync.currentClip!)
                      : null,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: _currentClipBody(sync.currentClip!),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('历史', style: Theme.of(context).textTheme.titleMedium),
                TextButton(
                  onPressed: () => sync.refreshHistory(),
                  child: const Text('刷新'),
                ),
              ],
            ),
            if (sync.history.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: Text('暂无历史记录')),
              )
            else
              ...sync.history.map(
                (clip) => Card(
                  child: ListTile(
                    leading: clip.isImage
                        ? (clip.thumbnail != null
                            ? ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Image.memory(
                                  clip.thumbnail!,
                                  width: 56,
                                  height: 56,
                                  fit: BoxFit.cover,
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
                    subtitle: Text(clip.isImage
                        ? '${clip.imageLabel} · ${clip.device} · ${clip.ts}'
                        : '${clip.device} · ${clip.ts}'),
                    onTap: () async {
                      if (clip.isImage) {
                        await _showImage(clip);
                        return;
                      }
                      // Restore through the service (B7/I8): writes the
                      // clipboard, updates the sync state and pushes once,
                      // so the next poll can't silently undo the tap.
                      final err = await sync.restoreFromHistory(clip);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(err ?? '已恢复到剪切板'),
                          ),
                        );
                      }
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
