import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../downloads.dart';
import '../models.dart';
import '../platform.dart';
import '../widgets.dart';

const _statusText = {
  'queued': '排队中',
  'running': '下载中',
  'paused': '已暂停',
  'done': '已下载',
  'failed': '失败',
};

/// 下载任务 → 本地下载: the movies downloaded (or downloading) to this device.
class LocalDownloadsView extends StatelessWidget {
  const LocalDownloadsView({super.key});

  @override
  Widget build(BuildContext context) {
    final m = DownloadManager.instance;
    return ListenableBuilder(
      listenable: m,
      builder: (context, _) {
        final items = [...m.items]..sort((a, b) {
          final ra = a.active ? 0 : (a.isDone ? 2 : 1), rb = b.active ? 0 : (b.isDone ? 2 : 1);
          return ra != rb ? ra - rb : b.added - a.added;
        });
        if (items.isEmpty) {
          return const EmptyHint('还没有本地下载：在影片页点「下载到本地」', icon: Icons.download_for_offline_outlined);
        }
        return ListView(
          padding: EdgeInsets.fromLTRB(pagePad(context), 4, pagePad(context), bottomGap(context)),
          children: [
            if (m.waitingForWifi)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Card(
                  child: ListTile(
                    leading: const Icon(Icons.signal_cellular_alt_rounded),
                    title: const Text('正在用移动数据：下载等待 Wi-Fi'),
                    trailing: TextButton(onPressed: () => m.setSettings(wifiOnly: false), child: const Text('允许用移动数据')),
                  ),
                ),
              ),
            for (final d in items) ...[_DownloadCard(d), const SizedBox(height: 10)],
          ],
        );
      },
    );
  }
}

class _DownloadCard extends StatelessWidget {
  const _DownloadCard(this.d);

  final LocalDownload d;

  @override
  Widget build(BuildContext context) {
    final m = DownloadManager.instance;
    final p = Palette.of(context);
    final color = switch (d.status) {
      'done' => Colors.green,
      'failed' => Theme.of(context).colorScheme.error,
      'paused' => p.muted,
      _ => accent,
    };
    final meta = [
      if (d.note.isNotEmpty) d.note else _statusText[d.status] ?? d.status,
      if (d.isDone) fmtSize(d.size ?? 0) else if (d.size != null) '${fmtSize(d.got)} / ${fmtSize(d.size!)}',
      if (d.status == 'running' && d.speed > 0) '${fmtSize(d.speed)}/s',
      if (d.status == 'running' && d.conns > 0) '${d.conns} 个连接',
      if (d.status == 'running' && d.eta > 0) '剩余 ${fmtEta(d.eta)}',
      if (d.cloud) '115' else 'NAS',
    ].join(' · ');
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text.rich(TextSpan(children: [
                        TextSpan(text: d.code, style: const TextStyle(fontWeight: FontWeight.w700)),
                        if (d.parts > 1) TextSpan(text: ' (${d.part + 1}/${d.parts})', style: const TextStyle(fontWeight: FontWeight.w700)),
                        TextSpan(text: '  ${d.title.length > 60 ? d.title.substring(0, 60) : d.title}', style: TextStyle(color: p.muted)),
                      ])),
                      const SizedBox(height: 4),
                      Text(meta, style: TextStyle(color: color, fontSize: 12)),
                      if (d.error.isNotEmpty) Text(d.error, style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12)),
                      if (d.isDone) SelectableText(d.path, style: TextStyle(color: p.muted, fontSize: 11.5)),
                    ],
                  ),
                ),
                if (d.active)
                  IconButton(tooltip: '暂停', onPressed: () => m.pause(d.id), icon: const Icon(Icons.pause_rounded))
                else if (!d.isDone)
                  IconButton(tooltip: d.status == 'failed' ? '重试' : '继续', onPressed: () => m.resume(d.id), icon: const Icon(Icons.play_arrow_rounded)),
                PopupMenuButton<String>(
                  tooltip: '操作',
                  onSelected: (v) async {
                    switch (v) {
                      case 'folder':
                        await _reveal(d);
                      case 'delete':
                        if (await _confirmDelete(context, d)) await m.remove(d.id);
                      case 'forget':
                        await m.remove(d.id, files: false);
                    }
                  },
                  itemBuilder: (_) => [
                    if (Platform.isWindows) const PopupMenuItem(value: 'folder', child: Text('打开所在文件夹')),
                    PopupMenuItem(value: 'delete', child: Text(d.isDone ? '删除本地文件' : '取消并删除')),
                    if (d.isDone) const PopupMenuItem(value: 'forget', child: Text('从列表移除（保留文件）')),
                  ],
                ),
              ],
            ),
            if (!d.isDone) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: d.progress, color: color, minHeight: 4, borderRadius: BorderRadius.circular(2)),
            ],
          ],
        ),
      ),
    );
  }
}

Future<void> _reveal(LocalDownload d) async {
  try {
    final f = File(d.isDone ? d.path : d.partPath);
    if (f.existsSync()) {
      await Process.run('explorer.exe', ['/select,', f.path]);
    } else {
      await Process.run('explorer.exe', [d.dir]);
    }
  } catch (_) {}
}

Future<bool> _confirmDelete(BuildContext context, LocalDownload d) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(d.isDone ? '删除本地文件？' : '取消下载？'),
        content: Text('${d.code}${d.parts > 1 ? ' (${d.part + 1}/${d.parts})' : ''} 已下载的部分会从这台设备上删掉，网盘 / NAS 上的影片不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('删除')),
        ],
      ),
    ) ??
    false;

/// 本地下载的设置: where, how many connections, how many files at once, Wi-Fi only.
Future<void> showLocalDownloadSettings(BuildContext context) async {
  final m = DownloadManager.instance;
  await m.start();
  final root = await m.rootDir();
  if (!context.mounted) return;
  final dir = TextEditingController(text: m.dir.isEmpty ? root : m.dir);
  var conns = m.connections, parallel = m.parallel, wifi = m.wifiOnly;
  await showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, set) => AlertDialog(
        title: const Text('本地下载设置'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isDesktop) ...[
                TextField(controller: dir, decoration: const InputDecoration(labelText: '保存到', helperText: '只影响以后新加的下载')),
                const SizedBox(height: 14),
              ] else
                Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Text('保存到：$root\n（手机的文件管理里在 Android/data 下；卸载应用时会一起删除）', style: const TextStyle(fontSize: 12.5)),
                ),
              Text('每个文件的连接数：$conns'),
              Slider(value: conns.toDouble(), min: 1, max: 8, divisions: 7, label: '$conns', onChanged: (v) => set(() => conns = v.round())),
              const Text('115 的文件最多 2 个连接（115 的限制，多了会被拒绝），NAS 上的文件按这里的数量。', style: TextStyle(fontSize: 12)),
              const SizedBox(height: 14),
              Text('同时下载的文件数：$parallel'),
              Slider(value: parallel.toDouble(), min: 1, max: 4, divisions: 3, label: '$parallel', onChanged: (v) => set(() => parallel = v.round())),
              const Text('115 每个文件限 2 个连接，同时下几个文件总速度更快。', style: TextStyle(fontSize: 12)),
              if (Platform.isAndroid)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('只在 Wi-Fi 下下载'),
                  subtitle: const Text('用移动数据时下载会等待'),
                  value: wifi,
                  onChanged: (v) => set(() => wifi = v),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              final chosen = dir.text.trim();
              unawaited(m.setSettings(
                connections: conns,
                parallel: parallel,
                wifiOnly: wifi,
                dir: isDesktop ? (chosen == root ? '' : chosen) : null,
              ));
              Navigator.pop(context);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    ),
  );
  dir.dispose();
}

/// The movie page's 下载到本地: downloads all its videos; shows how far it is.
class DownloadButton extends StatelessWidget {
  const DownloadButton(this.item, {super.key});

  final LibraryItem item;

  @override
  Widget build(BuildContext context) {
    final m = DownloadManager.instance;
    return ListenableBuilder(
      listenable: m,
      builder: (context, _) {
        final ds = m.forItem(item.id);
        if (ds.isEmpty) {
          return OutlinedButton.icon(
            onPressed: () async {
              try {
                await m.add(item);
                if (context.mounted) toast(context, m.waitingForWifi ? '已加入本地下载：连上 Wi-Fi 后开始' : '已加入本地下载，进度在「下载任务 → 本地下载」');
              } catch (e) {
                if (context.mounted) toast(context, '$e'.replaceFirst('Exception: ', ''));
              }
            },
            icon: const Icon(Icons.download_rounded, size: 18),
            label: const Text('下载到本地'),
          );
        }
        if (ds.every((d) => d.isDone)) {
          return OutlinedButton.icon(
            onPressed: () async {
              if (!await _confirmDelete(context, ds.first)) return;
              for (final d in ds) {
                await m.remove(d.id);
              }
            },
            icon: const Icon(Icons.download_done_rounded, size: 18, color: Colors.green),
            label: const Text('已下载到本地'),
          );
        }
        final size = ds.fold<int>(0, (s, d) => s + (d.size ?? 0));
        final got = ds.fold<int>(0, (s, d) => s + d.got);
        final pct = size > 0 ? '${(got * 100 / size).floor()}%' : '';
        final failed = ds.any((d) => d.status == 'failed');
        final running = ds.any((d) => d.active);
        return OutlinedButton.icon(
          onPressed: () {
            for (final d in ds) {
              if (running) {
                m.pause(d.id);
              } else {
                m.resume(d.id);
              }
            }
          },
          icon: Icon(running ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 18),
          label: Text(failed && !running ? '下载失败，点此重试 $pct' : running ? '下载中 $pct' : '已暂停 $pct'),
        );
      },
    );
  }
}
