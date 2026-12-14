import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../cast/cast_session.dart';
import '../cast/dlna.dart';
import '../models.dart';
import '../widgets.dart';

const _net = MethodChannel('javhub/net');

/// Finds the TVs on this network. Android: Wi-Fi drops multicast to save power unless
/// an app holds its "multicast lock" - held while searching only.
Future<List<DlnaDevice>> findTvs() async {
  if (Platform.isAndroid) {
    try {
      await _net.invokeMethod<void>('multicastLock', {'on': true});
    } catch (_) {}
  }
  try {
    final found = await discoverRenderers();
    final last = CastSession.instance.lastDevice;
    if (last != null) found.sort((a, b) => (a.id == last ? 0 : 1) - (b.id == last ? 0 : 1));
    return found;
  } finally {
    if (Platform.isAndroid) {
      try {
        await _net.invokeMethod<void>('multicastLock', {'on': false});
      } catch (_) {}
    }
  }
}

/// How the TVs are found (tests: TVs of their own, no network).
@visibleForTesting
Future<List<DlnaDevice>> Function() tvFinder = findTvs;

/// 投屏: picks a TV (and which part, and whether to go on from where it was left), then
/// plays it there and shows the controls.
Future<void> castItem(BuildContext context, LibraryItem it, {int part = 0, Duration? Function(int part)? resumeAt}) async {
  final picked = await showDialog<(DlnaDevice, int, bool)>(
    context: context,
    builder: (_) => _TvPicker(item: it, part: part, resumeAt: resumeAt),
  );
  if (picked == null || !context.mounted) return;
  final (tv, p, resume) = picked;
  final from = resume ? (resumeAt?.call(p) ?? Duration.zero) : Duration.zero;
  unawaited(CastSession.instance.start(it, p, tv, from: from));
  await showCastControls(context);
}

class _TvPicker extends StatefulWidget {
  const _TvPicker({required this.item, required this.part, this.resumeAt});

  final LibraryItem item;
  final int part;
  final Duration? Function(int part)? resumeAt;

  @override
  State<_TvPicker> createState() => _TvPickerState();
}

class _TvPickerState extends State<_TvPicker> {
  List<DlnaDevice>? _tvs;
  late int _part = widget.part;
  bool _resume = true;

  @override
  void initState() {
    super.initState();
    unawaited(_search());
  }

  Future<void> _search() async {
    if (_tvs != null) setState(() => _tvs = null);
    List<DlnaDevice> found;
    try {
      found = await tvFinder();
    } catch (_) {
      found = const [];
    }
    if (mounted) setState(() => _tvs = found);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final tvs = _tvs;
    final at = widget.resumeAt?.call(_part);
    return AlertDialog(
      title: const Text('投屏到电视'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.item.videos.length > 1) ...[
              Wrap(spacing: 8, children: [
                for (var i = 0; i < widget.item.videos.length; i++)
                  ChoiceChip(label: Text('第 ${i + 1} 部分'), selected: _part == i, onSelected: (_) => setState(() => _part = i)),
              ]),
              const SizedBox(height: 8),
            ],
            if (at != null && at > Duration.zero)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('从 ${fmtClock(at)} 继续'),
                value: _resume,
                onChanged: (v) => setState(() => _resume = v),
              ),
            if (tvs == null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Row(children: [
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 12),
                  Text('正在查找同一网络里的电视…', style: TextStyle(color: p.muted)),
                ]),
              )
            else if (tvs.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Text(
                  '没有找到可以投屏的电视。\n\n'
                  '· 电视和这台设备要连在同一个 Wi-Fi（同一个路由器）下；\n'
                  '· 电视要打开投屏功能（「无线投屏」「DLNA」，有的电视要先打开投屏应用）；\n'
                  '· 酒店、公司的 Wi-Fi 常常不让设备之间互相连接，这时找不到是正常的。',
                  style: TextStyle(color: p.muted, height: 1.5),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: ListView(shrinkWrap: true, children: [
                  for (final tv in tvs)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.tv_rounded),
                      title: Text(tv.name),
                      subtitle: Text([if (tv.detail.isNotEmpty) tv.detail, tv.location.host].join(' · ')),
                      trailing: tv.id == CastSession.instance.lastDevice ? Text('上次用过', style: TextStyle(color: p.muted, fontSize: 12)) : null,
                      onTap: () => Navigator.pop(context, (tv, _part, _resume && at != null && at > Duration.zero)),
                    ),
                ]),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: tvs == null ? null : _search, child: const Text('重新查找')),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ],
    );
  }
}

/// The controls of the movie on the TV (also when it ended: why).
Future<void> showCastControls(BuildContext context) => showDialog<void>(context: context, builder: (_) => const _CastControls());

class _CastControls extends StatefulWidget {
  const _CastControls();

  @override
  State<_CastControls> createState() => _CastControlsState();
}

class _CastControlsState extends State<_CastControls> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final c = CastSession.instance;
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final tv = c.device;
        if (tv == null) {
          return AlertDialog(
            title: const Text('投屏'),
            content: Text(c.ended ?? '投屏已结束'),
            actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
          );
        }
        final dur = c.duration.inMilliseconds.toDouble();
        final pos = _dragging ?? c.position.inMilliseconds.toDouble().clamp(0, dur > 0 ? dur : 0).toDouble();
        return AlertDialog(
          title: Row(children: [
            const Icon(Icons.cast_connected_rounded),
            const SizedBox(width: 10),
            Expanded(child: Text(tv.name, overflow: TextOverflow.ellipsis)),
          ]),
          content: SizedBox(
            width: 460,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(c.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(c.status, style: TextStyle(color: p.muted, fontSize: 12.5)),
              if (c.error != null) Text(c.error!, style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12.5)),
              const SizedBox(height: 10),
              Slider(
                value: pos,
                max: dur > 0 ? dur : 1,
                onChanged: dur > 0 ? (v) => setState(() => _dragging = v) : null,
                onChangeEnd: dur > 0
                    ? (v) {
                        setState(() => _dragging = null);
                        unawaited(c.seekTo(Duration(milliseconds: v.round())));
                      }
                    : null,
              ),
              Row(children: [
                Text(fmtClock(Duration(milliseconds: pos.round())), style: TextStyle(color: p.muted, fontSize: 12)),
                const Spacer(),
                Text(dur > 0 ? fmtClock(c.duration) : '--:--', style: TextStyle(color: p.muted, fontSize: 12)),
              ]),
              const SizedBox(height: 6),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(tooltip: '后退 10 秒', onPressed: () => c.skip(const Duration(seconds: -10)), icon: const Icon(Icons.replay_10_rounded)),
                const SizedBox(width: 8),
                IconButton.filled(
                  iconSize: 32,
                  tooltip: c.playing ? '暂停' : '播放',
                  onPressed: c.state.isEmpty ? null : c.togglePause,
                  icon: Icon(c.playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                ),
                const SizedBox(width: 8),
                IconButton(tooltip: '快进 30 秒', onPressed: () => c.skip(const Duration(seconds: 30)), icon: const Icon(Icons.forward_30_rounded)),
              ]),
            ]),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await c.stop();
                if (context.mounted) Navigator.pop(context);
              },
              child: const Text('停止投屏'),
            ),
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭（继续在电视上播放）')),
          ],
        );
      },
    );
  }
}

/// The movie page's 投屏 (or, while it plays on a TV, the way back to its controls).
class CastButton extends StatelessWidget {
  const CastButton(this.item, {super.key, this.resumeAt});

  final LibraryItem item;
  final Duration? Function(int part)? resumeAt;

  @override
  Widget build(BuildContext context) {
    final c = CastSession.instance;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        if (c.active && c.itemId == item.id) {
          return FilledButton.tonalIcon(
            onPressed: () => showCastControls(context),
            icon: const Icon(Icons.cast_connected_rounded, size: 18),
            label: Text('投屏中 · ${c.device!.name}', overflow: TextOverflow.ellipsis),
          );
        }
        return OutlinedButton.icon(
          onPressed: () => castItem(context, item, resumeAt: resumeAt),
          icon: const Icon(Icons.cast_rounded, size: 18),
          label: const Text('投屏'),
        );
      },
    );
  }
}

/// Anywhere in the app while a movie plays on a TV: what and where, a tap for its controls.
class CastBar extends StatelessWidget {
  const CastBar({super.key});

  @override
  Widget build(BuildContext context) {
    final c = CastSession.instance;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final tv = c.device;
        if (tv == null) return const SizedBox.shrink();
        return Material(
          color: Theme.of(context).colorScheme.secondaryContainer,
          borderRadius: BorderRadius.circular(22),
          elevation: 4,
          child: InkWell(
            borderRadius: BorderRadius.circular(22),
            onTap: () => showCastControls(context),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.cast_connected_rounded, size: 18),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 260),
                  child: Text('${c.code} → ${tv.name} · ${c.status}', overflow: TextOverflow.ellipsis),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: c.playing ? '暂停' : '播放',
                  onPressed: c.state.isEmpty ? null : c.togglePause,
                  icon: Icon(c.playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 20),
                ),
              ]),
            ),
          ),
        );
      },
    );
  }
}
