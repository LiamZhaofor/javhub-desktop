import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api.dart';
import '../app.dart';
import '../models.dart';
import '../widgets.dart' show Palette, toast;

const _gold = Color(0xFFF5A623);

String _stars(int n) => '★' * n.clamp(0, 5) + '☆' * (5 - n.clamp(0, 5));

/// A movie's JavDB rating, votes and short reviews - in simplified Chinese; the reviews with
/// the JavDB login of 设置 → JavDB - on its page and under a search result.
class JavdbReviewsSection extends StatefulWidget {
  const JavdbReviewsSection({super.key, required this.code, this.api});

  final String code;

  /// JavHub; a test's own.
  final JavHubApi? api;

  @override
  State<JavdbReviewsSection> createState() => _JavdbReviewsSectionState();
}

class _JavdbReviewsSectionState extends State<JavdbReviewsSection> {
  JavHubApi get _api => widget.api ?? App.api;
  JavdbReviews? _d;
  String? _error;
  bool _all = false;
  int _loads = 0;

  /// Reviews shown before 显示全部.
  static const _first = 6;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(JavdbReviewsSection old) {
    super.didUpdateWidget(old);
    if (old.code != widget.code) {
      _d = null;
      _error = null;
      _all = false;
      _load();
    }
  }

  Future<void> _load() async {
    final n = ++_loads;
    try {
      final d = await _api.reviews(widget.code);
      if (mounted && n == _loads) setState(() => _d = d);
    } catch (e) {
      if (mounted && n == _loads) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final muted = TextStyle(color: p.muted, fontSize: 12.5);
    final d = _d;
    if (d == null) {
      return Row(children: [
        if (_error == null) ...[
          const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
        ],
        Flexible(child: Text(_error == null ? '正在读取 JavDB 评价…' : 'JavDB 评价：$_error', style: muted)),
      ]);
    }
    if (!d.found) return const SizedBox.shrink();
    final summary = [
      if (d.rating > 0) '${d.votes} 人评价' else '暂无评分',
      if (d.count != null) '短评 ${d.count} 条',
    ].join(' · ');
    final hint = switch (d.login) {
      'none' => '短评要登录 JavDB 才能看：在 设置 → JavDB 短评 里粘贴你自己的 JavDB 登录 Cookie 后，这里会显示中文短评。',
      'expired' => 'JavDB 登录已失效：请到 设置 → JavDB 短评 重新粘贴 Cookie。',
      'blocked' => 'JavDB 暂时拒绝了请求，过半小时再试。',
      'error' => 'JavDB 暂时连不上${d.error.isEmpty ? '' : '：${d.error}'}',
      _ => null,
    };
    final items = d.items;
    final shown = _all ? items : items.take(_first).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text('JavDB 评价', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: p.text)),
        if (d.rating > 0) Text('★ ${d.rating.toStringAsFixed(2)}', style: const TextStyle(color: _gold, fontWeight: FontWeight.w700)),
        Text(summary, style: muted),
        if (d.url.isNotEmpty)
          TextButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: d.url));
              toast(context, '已复制 JavDB 链接');
            },
            icon: const Icon(Icons.link_rounded, size: 17),
            label: const Text('复制链接'),
            style: TextButton.styleFrom(foregroundColor: p.muted, visualDensity: VisualDensity.compact),
          ),
      ]),
      const SizedBox(height: 6),
      for (final r in shown)
        Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(border: Border(top: BorderSide(color: p.line))),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(r.user.isEmpty ? '匿名' : r.user, style: TextStyle(fontWeight: FontWeight.w600, color: p.text, fontSize: 13)),
              if (r.stars > 0) Text(_stars(r.stars), style: const TextStyle(color: _gold, fontSize: 12, letterSpacing: 1)),
              Text([r.date, if (r.likes > 0) '👍 ${r.likes}'].where((s) => s.isNotEmpty).join(' · '), style: muted),
            ]),
            const SizedBox(height: 4),
            SelectableText(r.text, style: TextStyle(color: p.text, height: 1.65, fontSize: 14)),
          ]),
        ),
      if (items.length > shown.length)
        TextButton(onPressed: () => setState(() => _all = true), child: Text('显示全部 ${items.length} 条')),
      if (items.isEmpty && d.login == 'ok') Text('还没有短评。', style: muted),
      if (hint != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(hint, style: muted)),
      if (d.stale && items.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text('（以上是之前读到的短评）', style: muted)),
    ]);
  }
}

/// Where to paste the Cookie (its field lives as long as the dialog does - also while it fades out).
class _CookieDialog extends StatefulWidget {
  const _CookieDialog();

  @override
  State<_CookieDialog> createState() => _CookieDialogState();
}

class _CookieDialogState extends State<_CookieDialog> {
  final _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('JavDB 登录 Cookie'),
    content: SizedBox(
      width: 460,
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('在电脑浏览器里登录 javdb.com，按 F12 打开「网络(Network)」，刷新页面，点任意一个 javdb.com 的请求，'
            '把「请求标头」里 Cookie 那一行的值整个复制过来。\n\n只用来读取短评（每部影片打开时读一次，缓存一周），保存后不会再显示。'),
        const SizedBox(height: 12),
        TextField(
          controller: _ctl,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Cookie', border: OutlineInputBorder(), isDense: true),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
      ]),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: () => Navigator.pop(context, _ctl.text), child: const Text('保存并验证')),
    ],
  );
}

/// 设置 → JavDB 短评: one's own JavDB login (its Cookie), for the short reviews.
class JavdbLoginTile extends StatefulWidget {
  const JavdbLoginTile({super.key, this.api});

  /// JavHub; a test's own.
  final JavHubApi? api;

  @override
  State<JavdbLoginTile> createState() => _JavdbLoginTileState();
}

class _JavdbLoginTileState extends State<JavdbLoginTile> {
  JavHubApi get _api => widget.api ?? App.api;
  Map<String, dynamic>? _s;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final s = await _api.javdbLogin();
      if (mounted) setState(() => _s = s);
    } catch (_) {}
  }

  Future<void> _paste() async {
    final cookie = await showDialog<String>(context: context, builder: (_) => const _CookieDialog());
    if (cookie == null || cookie.trim().isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      final s = await _api.setJavdbCookie(cookie.trim());
      if (!mounted) return;
      setState(() => _s = s);
      toast(context, switch (s['status']) {
        'ok' => 'JavDB 登录可用',
        'expired' => '这个 Cookie 已失效，请重新复制',
        _ => '已保存（打开一部影片时验证）',
      });
    } catch (e) {
      if (mounted) toast(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    try {
      final s = await _api.clearJavdbCookie();
      if (mounted) setState(() => _s = s);
    } catch (e) {
      if (mounted) toast(context, '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final s = _s;
    final set = s?['cookie_set'] == true;
    final status = switch (s?['status']) {
      'ok' => '已登录：影片页会显示中文短评',
      'expired' => '登录已失效：请重新粘贴',
      'unchecked' => '已保存，还没验证',
      _ => '未设置：影片页只显示评分和短评数',
    };
    return ListTile(
      leading: const Icon(Icons.rate_review_outlined),
      title: const Text('JavDB 登录'),
      subtitle: Text(s == null ? '…' : status,
          style: TextStyle(color: s?['status'] == 'expired' ? Theme.of(context).colorScheme.error : p.muted)),
      trailing: Wrap(spacing: 6, children: [
        if (set) TextButton(onPressed: _busy ? null : _clear, child: const Text('清除')),
        FilledButton.tonal(
          onPressed: _busy ? null : _paste,
          child: _busy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(set ? '更换' : '粘贴 Cookie'),
        ),
      ]),
    );
  }
}
