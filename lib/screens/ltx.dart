import 'package:flutter/material.dart';

import '../api.dart';
import '../app.dart';
import '../models.dart';
import '../widgets.dart' show Palette, toast;

/// The LTX badge's colour (as the web's).
const ltxPurple = Color(0xFF7C3AED);

/// What a library movie is, against one's LTX mirror.
String ltxStateLabel(String state) => switch (state) {
  'yes' => 'LTX 版本',
  'switch' => 'LTX 版本已在库里',
  'other' => '不是 LTX 版本',
  'pending' => 'LTX 镜像上还没有可用链接',
  'unknown' => 'LTX 待核对（等网盘同步出文件大小）',
  _ => state,
};

/// 切换 / 替换, the button's words; null: nothing to do.
String? ltxActionLabel(String state) => switch (state) {
  'switch' => '切换到 LTX',
  'other' => '替换成 LTX',
  _ => null,
};

const _states = [('switch', '可切换'), ('other', '可替换'), ('yes', 'LTX 版本'), ('pending', '待发布'), ('unknown', '待核对')];

/// What 切换 / 替换 did, in a line.
String ltxApplyMessage(Map<String, dynamic> r) {
  final n = <String, int>{};
  for (final d in (r['done'] as List? ?? const [])) {
    if (d is Map) n[d['action'] as String? ?? ''] = (n[d['action']] ?? 0) + 1;
  }
  final errors = [for (final e in (r['errors'] as List? ?? const [])) if (e is Map) '${e['code']}：${e['error']}'];
  final parts = [
    if ((n['switch'] ?? 0) > 0) '已切换 ${n['switch']} 部',
    if ((n['replace'] ?? 0) > 0) '已开始替换 ${n['replace']} 部（进度见「任务」页）',
    if ((n['running'] ?? 0) > 0) '${n['running']} 部已在下载',
    ...errors.take(3),
  ];
  return parts.isEmpty ? '没有要处理的影片' : parts.join('；');
}

String _ago(double t) {
  final d = DateTime.now().millisecondsSinceEpoch / 1000 - t;
  if (d < 60) return '刚刚';
  if (d < 3600) return '${d ~/ 60} 分钟前';
  if (d < 86400) return '${d ~/ 3600} 小时前';
  return '${d ~/ 86400} 天前';
}

/// 设置 → LTX 镜像: the mirror's state in a line; opens its page.
class LtxTile extends StatefulWidget {
  const LtxTile({super.key, this.api});

  /// JavHub; a test's own.
  final JavHubApi? api;

  @override
  State<LtxTile> createState() => _LtxTileState();
}

class _LtxTileState extends State<LtxTile> {
  JavHubApi get _api => widget.api ?? App.api;
  LtxStatus? _s;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final s = await _api.ltx();
      if (mounted) setState(() => _s = s);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final s = _s;
    final line = s == null
        ? '…'
        : s.url.isEmpty
        ? '未连接：填上你自己镜像站的地址，片库里的 LTX 版本会贴上标签'
        : !s.mirrorOk
        ? '读取失败：${s.error}'
        : s.syncedAt == 0
        ? '已保存，还没同步'
        : 'LTX 版本 ${s.count('yes')} 部 · 可切换 ${s.count('switch')} · 可替换 ${s.count('other')}${s.auto ? ' · 自动替换' : ''}';
    return ListTile(
      leading: const Icon(Icons.verified_outlined),
      title: const Text('LTX 镜像'),
      subtitle: Text(line, style: TextStyle(color: s != null && s.url.isNotEmpty && !s.mirrorOk ? Theme.of(context).colorScheme.error : p.muted)),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () async {
        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => LtxPage(api: widget.api)));
        _load();
      },
    );
  }
}

/// One's LTX mirror (docs/ltx-mirror.md on the server): its address and token, reading it,
/// and the library's movies it has - the LTX versions, and those to switch or replace.
class LtxPage extends StatefulWidget {
  const LtxPage({super.key, this.api});

  /// JavHub; a test's own.
  final JavHubApi? api;

  @override
  State<LtxPage> createState() => _LtxPageState();
}

class _LtxPageState extends State<LtxPage> {
  JavHubApi get _api => widget.api ?? App.api;
  final _url = TextEditingController();
  final _token = TextEditingController();
  final _daily = TextEditingController();
  LtxStatus? _s;
  String? _error;
  bool _busy = false;
  bool _nfo = true;
  bool _auto = false;

  /// What 测试连接 said.
  Map<String, dynamic>? _test;
  String _state = '';
  List<LtxRow>? _rows;

  @override
  void initState() {
    super.initState();
    _load(fill: true);
  }

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    _daily.dispose();
    super.dispose();
  }

  Future<void> _load({bool fill = false}) async {
    try {
      final s = await _api.ltx();
      if (!mounted) return;
      setState(() {
        _s = s;
        _error = null;
        if (fill) {
          _url.text = s.url;
          _daily.text = '${s.daily}';
          _nfo = s.nfo;
          _auto = s.auto;
        }
        if (_state.isEmpty) _state = _states.map((e) => e.$1).firstWhere((k) => s.count(k) > 0, orElse: () => '');
      });
      if (_state.isNotEmpty) await _list(_state);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _list(String state) async {
    setState(() {
      _state = state;
      _rows = null;
    });
    try {
      final rows = await _api.ltxItems(state);
      if (mounted && _state == state) setState(() => _rows = rows);
    } catch (e) {
      if (mounted) toast(context, '$e');
    }
  }

  Map<String, Object?> _settings() => {
    'url': _url.text.trim(),
    'nfo': _nfo,
    'auto': _auto,
    'daily': int.tryParse(_daily.text.trim()) ?? 10,
    if (_token.text.trim().isNotEmpty) 'token': _token.text.trim(),
  };

  Future<void> _run(Future<void> Function() f) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      if (mounted) toast(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() => _run(() async {
    final s = await _api.setLtx(_settings());
    _token.clear();
    if (!mounted) return;
    setState(() => _s = s);
    toast(context, '已保存');
  });

  Future<void> _tryIt() => _run(() async {
    setState(() => _test = null);
    final t = _token.text.trim();
    final r = await _api.testLtx(url: _url.text.trim(), token: t.isEmpty ? null : t);
    if (mounted) setState(() => _test = r);
  });

  Future<void> _sync() => _run(() async {
    final s = await _api.syncLtx();
    if (!mounted) return;
    setState(() => _s = s);
    toast(context, '已同步');
    _state = '';
    await _load();
  });

  Future<void> _clearToken() => _run(() async {
    final s = await _api.setLtx({'token': ''});
    if (!mounted) return;
    setState(() => _s = s);
    toast(context, '已清除令牌');
  });

  Future<void> _apply({String? id, required String state, int n = 1}) async {
    if (id == null) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(state == 'other' ? '全部替换成 LTX 版本？' : '全部切换到 LTX 版本？'),
          content: Text(state == 'other'
              ? '开始下载这 $n 部的 LTX 版本，下载好后替换掉片库里的这些影片（115 上的旧文件不删除，只是移出片库）。进度在「任务」页。'
              : 'LTX 版本已经在片库里：不下载，把这 $n 份移出片库（115 上的文件不删除，NAS 上的进 .trash）。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(state == 'other' ? '全部替换' : '全部切换')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _run(() async {
      final r = await _api.ltxApply(ids: id == null ? null : [id], allOf: id == null ? state : null);
      if (!mounted) return;
      toast(context, ltxApplyMessage(r));
      setState(() => _s = LtxStatus(r));
    });
    if (mounted) await _list(state);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final s = _s;
    final muted = TextStyle(color: p.muted, fontSize: 12.5);
    Widget card(List<Widget> children) => Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      ),
    );
    final head = s == null
        ? null
        : s.url.isEmpty
        ? ('未连接', p.muted)
        : !s.mirrorOk
        ? ('读取失败：${s.error}', Theme.of(context).colorScheme.error)
        : s.syncedAt == 0
        ? ('已保存，还没同步', p.muted)
        : ('已同步 ${_ago(s.syncedAt)} · 镜像上 ${s.mirrorCount} 部 · 片库里 ${s.inLibrary} 部${s.updated.isEmpty ? '' : ' · 数据更新于 ${s.updated}'}', p.text);
    final test = _test;
    final rows = _rows;
    final act = ltxActionLabel(_state);
    return Scaffold(
      appBar: AppBar(title: const Text('LTX 镜像')),
      body: _error != null && s == null
          ? Center(child: Text(_error!, style: muted))
          : s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 820),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      card([
                        Row(children: [
                          Expanded(child: Text(head!.$1, style: TextStyle(color: head.$2, fontWeight: FontWeight.w600))),
                          if (_busy || s.busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                        ]),
                        if (s.inLibrary > 0) ...[
                          const SizedBox(height: 10),
                          Wrap(spacing: 8, runSpacing: 6, children: [
                            for (final (k, label) in _states)
                              ChoiceChip(
                                label: Text('$label ${s.count(k)}'),
                                selected: _state == k,
                                onSelected: s.count(k) == 0 ? null : (_) => _list(k),
                              ),
                          ]),
                        ],
                        const SizedBox(height: 10),
                        Text('填你自己镜像站的 JSON 地址（格式见服务端 docs/ltx-mirror.md）。JavHub 每天同步一次，按文件大小认出片库里的 LTX 版本、'
                            '贴上 LTX 标签；不是 LTX 版本的可以一键替换。', style: muted),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _url,
                          decoration: const InputDecoration(labelText: '镜像地址', hintText: 'https://你的镜像/javhub-ltx.json', border: OutlineInputBorder(), isDense: true),
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: _token,
                          obscureText: true,
                          decoration: InputDecoration(
                            labelText: '访问令牌（可选）',
                            hintText: s.tokenSet ? '已保存（填新的可替换）' : '没有就留空',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          value: _nfo,
                          onChanged: (v) => setState(() => _nfo = v),
                          title: const Text('NFO 里写 LTX 标签'),
                          subtitle: Text('Emby 里也能看到 LTX 标签', style: muted),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          value: _auto,
                          onChanged: (v) => setState(() => _auto = v),
                          title: const Text('自动替换'),
                          subtitle: Text('每次同步后自动切换 115 影片、开始替换下载', style: muted),
                        ),
                        Row(children: [
                          Text('每天最多自动下载', style: TextStyle(color: p.text)),
                          const SizedBox(width: 10),
                          SizedBox(
                            width: 72,
                            child: TextField(
                              controller: _daily,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), suffixText: '部'),
                            ),
                          ),
                        ]),
                        const SizedBox(height: 14),
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          FilledButton(onPressed: _busy ? null : _save, child: const Text('保存')),
                          OutlinedButton(onPressed: _busy ? null : _tryIt, child: const Text('测试连接')),
                          if (s.url.isNotEmpty) OutlinedButton(onPressed: _busy ? null : _sync, child: const Text('立即同步')),
                          if (s.tokenSet) TextButton(onPressed: _busy ? null : _clearToken, child: const Text('清除令牌')),
                        ]),
                        if (test != null) ...[
                          const SizedBox(height: 12),
                          if (test['ok'] == true) ...[
                            Text('读到 ${test['count']} 部（${test['pages']} 页），片库里有 ${test['in_library']} 部', style: const TextStyle(color: Color(0xFF16A34A))),
                            for (final x in (test['sample'] as List? ?? const []))
                              if (x is Map)
                                Text('${x['code']} ${x['title'] ?? ''} — ${[for (final y in (x['releases'] as List? ?? const [])) if (y is Map) '${y['pending'] == true ? '待发布' : y['kind']} ${y['name'] ?? ''} ${(y['size'] ?? 0) == 0 ? '' : fmtSize(y['size'] as num)}'].join('；')}',
                                    style: muted),
                            for (final pr in (test['problems'] as List? ?? const []).take(20)) Text('· $pr', style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12.5)),
                          ] else
                            Text('${test['error']}', style: TextStyle(color: Theme.of(context).colorScheme.error)),
                        ],
                      ]),
                      if (_state.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Row(children: [
                          Text(ltxStateLabel(_state), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: p.text)),
                          const SizedBox(width: 8),
                          if (rows != null) Text('${rows.length} 部', style: muted),
                          const Spacer(),
                          if (act != null && rows != null && rows.any((r) => r.job == null))
                            FilledButton.tonal(
                              onPressed: _busy ? null : () => _apply(state: _state, n: rows.length),
                              child: Text(_state == 'other' ? '全部替换' : '全部切换'),
                            ),
                        ]),
                        const SizedBox(height: 8),
                        if (rows == null)
                          const Padding(padding: EdgeInsets.all(20), child: Center(child: CircularProgressIndicator()))
                        else
                          Card(
                            child: Column(children: [
                              for (var i = 0; i < rows.length && i < 300; i++) ...[
                                if (i > 0) const Divider(height: 1),
                                _row(rows[i], act, muted),
                              ],
                              if (rows.length > 300) Padding(padding: const EdgeInsets.all(12), child: Text('还有 ${rows.length - 300} 部没列出', style: muted)),
                            ]),
                          ),
                      ],
                    ]),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _row(LtxRow r, String? act, TextStyle muted) {
    final rel = r.release;
    final where = [
      r.cloud ? '115' : 'NAS',
      r.sizes.isEmpty ? '大小未知' : r.sizes.map(fmtSize).join('+'),
      if (rel != null) '→ ${rel['kind']} ${(rel['size'] ?? 0) == 0 ? '' : fmtSize(rel['size'] as num)}',
    ].join(' · ');
    final job = r.job;
    return ListTile(
      title: Text(r.folder, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text([if (r.title.isNotEmpty) r.title, where].join('\n'), maxLines: 3, overflow: TextOverflow.ellipsis, style: muted),
      isThreeLine: r.title.isNotEmpty,
      trailing: job != null
          ? Chip(label: Text('下载中 ${((job['progress'] as num? ?? 0) * 100).round()}%'))
          : act == null
          ? null
          : OutlinedButton(onPressed: _busy ? null : () => _apply(id: r.id, state: r.state), child: Text(r.state == 'other' ? '替换' : '切换')),
    );
  }
}
