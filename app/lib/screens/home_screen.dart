import 'package:material_ui/material_ui.dart';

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
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        sync.currentClip!.text,
                        maxLines: 5,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '来自 ${sync.currentClip!.device} · ${sync.currentClip!.ts}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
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
                    title: Text(
                      clip.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text('${clip.device} · ${clip.ts}'),
                    onTap: () async {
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
