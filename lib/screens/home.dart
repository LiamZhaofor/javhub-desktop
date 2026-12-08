import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../api.dart';
import '../app.dart';
import '../models.dart';
import '../platform.dart';
import '../widgets.dart';
import 'detail.dart';

/// The start page: what was watched lately, today's picks from the library,
/// today's recommendations to download, and what came in last.
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => HomePageState();
}

class HomePageState extends State<HomePage> {
  Home? _home;
  List<LibraryItem> _latest = [];
  Map<String, double> _progress = {};
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    unawaited(reload());
  }

  Future<void> reload() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final results = await Future.wait([App.api.home(), App.api.library()]);
      final home = results[0] as Home;
      final lib = (results[1] as List<LibraryItem>)..sort((a, b) => b.mtime.compareTo(a.mtime));
      // shared by every device (and Emby): JavHub sends it along with the list
      final progress = <String, double>{
        for (final it in home.recent)
          if (it.progress != null && it.progress!.dur > 0) it.id: it.progress!.fraction,
      };
      if (!mounted) return;
      setState(() {
        _home = home;
        _latest = lib.take(24).toList();
        _progress = progress;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _open(LibraryItem it) => openDetail(context, it).then((_) => reload());

  /// A row's own page (its title or 全部).
  void _more(HomeShelf shelf) => openHomeShelf(context, shelf).then((_) => reload());

  String _greeting() {
    final h = DateTime.now().hour;
    return h < 6
        ? '夜深了'
        : h < 12
        ? '早上好'
        : h < 18
        ? '下午好'
        : '晚上好';
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final home = _home;
    if (home == null) {
      return _error != null ? ErrorBox(_error!, onRetry: reload) : const SkeletonGrid(count: 12);
    }
    final backdrop = _backdrop(home);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      children: [
        // what was watched last (or today's first pick), blurred into frosted glass behind the page
        if (backdrop.isNotEmpty)
          Positioned.fill(
            child: ClipRect(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 600),
                // fill the page (the switcher's own stack would leave the image at its natural size)
                layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
                child: ImageFiltered(
                  key: ValueKey(backdrop),
                  imageFilter: ImageFilter.blur(sigmaX: 40, sigmaY: 40, tileMode: TileMode.clamp),
                  child: Opacity(opacity: dark ? 0.7 : 0.5, child: NetImage(backdrop, decodeWidth: 480)),
                ),
              ),
            ),
          ),
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0, 0.45, 1],
                colors: [p.bg.withValues(alpha: 0.2), p.bg.withValues(alpha: 0.5), p.bg.withValues(alpha: 0.8)],
              ),
            ),
          ),
        ),
        RefreshIndicator(
          onRefresh: reload,
          child: ListView(
            padding: EdgeInsets.only(bottom: bottomGap(context, 36)),
            children: [
              PageHeader(
                title: _greeting(),
                subtitle: '${home.date} · 每日推荐每天更新',
                actions: [
                  IconButton.outlined(
                    tooltip: '刷新',
                    onPressed: _loading ? null : reload,
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                    style: IconButton.styleFrom(side: BorderSide.none, backgroundColor: p.fill),
                  ),
                ],
              ),
              if (home.recent.isNotEmpty)
                _Row(
                  title: '最近观看',
                  subtitle: '包括网页和 Emby 里看过的',
                  onMore: () => _more(HomeShelf.recent),
                  height: 222,
                  children: [for (final it in home.recent) _WideCard(item: it, progress: _progress[it.id], onTap: () => _open(it))],
                ),
              if (home.picks.isNotEmpty)
                _Row(
                  title: '今日片库精选',
                  subtitle: '片库里还没看过、合你口味的',
                  onMore: () => _more(HomeShelf.picks),
                  height: 318,
                  children: [for (final it in home.picks) SizedBox(width: 170, child: _poster(it))],
                ),
              if (home.recs.isNotEmpty)
                _Row(
                  title: '每日新片推荐',
                  subtitle: '片库里没有的，点开去搜索下载',
                  onMore: () => _more(HomeShelf.recs),
                  height: 318,
                  children: [
                    for (final r in home.recs)
                      SizedBox(
                        width: 170,
                        child: PosterTile(
                          image: App.api.image(r.cover),
                          cover: true,
                          code: r.code,
                          subtitle: r.reasons.isEmpty ? r.title : r.reasons.first,
                          badges: [
                            if (r.subMagnet) const Badge2('中字磁链'),
                            if (r.rating > 0) Badge2('★ ${r.rating.toStringAsFixed(1)}', color: badgeDark),
                          ],
                          onTap: () => Shell.search(context, r.code),
                        ),
                      ),
                  ],
                ),
              if (_latest.isNotEmpty)
                _Row(
                  title: '最近入库',
                  onMore: () => _more(HomeShelf.latest),
                  height: 318,
                  children: [for (final it in _latest) SizedBox(width: 170, child: _poster(it))],
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// The image behind the page: the last watched movie's fanart, else a pick's or the newest poster.
  String _backdrop(Home home) {
    for (final it in [...home.recent, ...home.picks, ..._latest]) {
      if (it.fanart) return App.api.media(it.id, 'fanart.jpg', width: 480, version: it.posterVersion);
      if (it.poster) return App.api.media(it.id, 'poster.jpg', width: 360, version: it.posterVersion);
    }
    return '';
  }

  Widget _poster(LibraryItem it) => PosterTile(
    image: it.poster ? App.api.media(it.id, 'poster.jpg', width: 360, version: it.posterVersion) : '',
    code: it.folder,
    subtitle: it.shortTitle,
    badges: [
      if (it.chineseSub) const Badge2('中字'),
      if (it.cloud) const Badge2('115', color: badgeBlue),
    ],
    corner: markBadges(it),
    onTap: () => _open(it),
  );
}

/// A titled row that scrolls sideways, with arrow buttons (a mouse wheel scrolls up/down);
/// its title and 全部 open it as a page of its own ([onMore]).
class _Row extends StatefulWidget {
  const _Row({required this.title, required this.height, required this.children, this.subtitle, this.onMore});

  final String title;
  final String? subtitle;
  final double height;
  final List<Widget> children;
  final VoidCallback? onMore;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  final _c = ScrollController();
  bool _start = true, _end = false;

  @override
  void initState() {
    super.initState();
    _c.addListener(_update);
    WidgetsBinding.instance.addPostFrameCallback((_) => _update());
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _update() {
    if (!_c.hasClients || !mounted) return;
    final s = _c.offset <= 4, e = _c.offset >= _c.position.maxScrollExtent - 4;
    if (s != _start || e != _end) {
      setState(() {
        _start = s;
        _end = e;
      });
    }
  }

  void _page(int dir) {
    if (!_c.hasClients) return;
    final target = (_c.offset + dir * _c.position.viewportDimension * 0.85).clamp(0.0, _c.position.maxScrollExtent);
    unawaited(_c.animateTo(target, duration: const Duration(milliseconds: 380), curve: Curves.easeOutCubic));
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(pagePad(context), 0, isCompact(context) ? 4 : 20, 12),
            child: Row(
              children: [
                MouseRegion(
                  cursor: widget.onMore == null ? MouseCursor.defer : SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: widget.onMore,
                    child: Text(
                      widget.title,
                      style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: p.text, letterSpacing: -0.3),
                    ),
                  ),
                ),
                if (widget.subtitle != null && !isCompact(context)) ...[
                  const SizedBox(width: 10),
                  Text(widget.subtitle!, style: TextStyle(color: p.muted, fontSize: 12.5)),
                ],
                const Spacer(),
                // a phone swipes the row; the arrows are for a mouse: two small round grey buttons
                if (isDesktop) ...[
                  for (final (dir, icon) in [(-1, Icons.chevron_left_rounded), (1, Icons.chevron_right_rounded)]) ...[
                    const SizedBox(width: 6),
                    IconButton(
                      onPressed: (dir < 0 ? _start : _end) ? null : () => _page(dir),
                      icon: Icon(icon, size: 20),
                      style: IconButton.styleFrom(
                        backgroundColor: p.fill,
                        disabledBackgroundColor: p.fill.withValues(alpha: 0.4),
                        fixedSize: const Size(32, 32),
                        minimumSize: const Size(32, 32),
                        padding: EdgeInsets.zero,
                        shape: const CircleBorder(),
                      ),
                    ),
                  ],
                ],
                if (widget.onMore != null) ...[
                  const SizedBox(width: 6),
                  TextButton.icon(
                    onPressed: widget.onMore,
                    iconAlignment: IconAlignment.end,
                    icon: const Icon(Icons.chevron_right_rounded, size: 18),
                    label: const Text('全部'),
                    style: TextButton.styleFrom(foregroundColor: p.muted, visualDensity: VisualDensity.compact),
                  ),
                ],
              ],
            ),
          ),
          SizedBox(
            height: widget.height,
            child: ListView.separated(
              controller: _c,
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.symmetric(horizontal: pagePad(context), vertical: 6),
              itemCount: widget.children.length,
              separatorBuilder: (_, _) => const SizedBox(width: 16),
              itemBuilder: (_, i) => widget.children[i],
            ),
          ),
        ],
      ),
    );
  }
}

/// A 16:9 card: a movie's fanart, title, and how far it was watched.
class _WideCard extends StatefulWidget {
  const _WideCard({this.item, this.progress, required this.onTap, this.width, this.api});

  final LibraryItem? item;
  final double? progress;
  final VoidCallback onTap;

  /// The row's own width by default; a grid's cell.
  final double? width;
  final JavHubApi? api;

  @override
  State<_WideCard> createState() => _WideCardState();
}

class _WideCardState extends State<_WideCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final it = widget.item;
    final api = widget.api ?? App.api;
    final image =
        (it == null
            ? ''
            : it.fanart
            ? api.media(it.id, 'fanart.jpg', width: 480, version: it.posterVersion)
            : (it.poster ? api.media(it.id, 'poster.jpg', width: 360, version: it.posterVersion) : ''));
    final title = it?.folder ?? '';
    final subtitle = (it == null ? '' : [if (it.watchedAt > 0) '${fmtAgo(it.watchedAt)}看过', it.shortTitle].join(' · '));
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: SizedBox(
          width: widget.width ?? (isCompact(context) ? 232 : 268),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                transform: Matrix4.translationValues(0, _hover ? -4 : 0, 0),
                decoration: BoxDecoration(
                  color: p.raised,
                  borderRadius: BorderRadius.circular(14),
                  boxShadow: _hover ? p.liftShadow : p.cardShadow,
                ),
                foregroundDecoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: p.hair),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        NetImage(image, decodeWidth: 480),
                        if (_hover && it != null)
                          Container(
                            color: Colors.black26,
                            alignment: Alignment.center,
                            child: Container(
                              padding: const EdgeInsets.all(10),
                              decoration: const BoxDecoration(color: accent, shape: BoxShape.circle),
                              child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 28),
                            ),
                          ),
                        if (widget.progress != null)
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: LinearProgressIndicator(
                              value: widget.progress,
                              minHeight: 4,
                              color: accent,
                              backgroundColor: Colors.black45,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5, color: p.text),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: p.muted, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------- a home row in full: a page of its own ----------------

enum HomeShelf { recent, picks, recs, latest }

const _shelves = {
  HomeShelf.recent: ('最近观看', '包括网页和 Emby 里看过的'),
  HomeShelf.picks: ('今日片库精选', '今天的精选在前，后面是片库里还没看过、合你口味的'),
  HomeShelf.recs: ('每日新片推荐', '今天的推荐在前，后面是其余推荐；点开去搜索下载'),
  HomeShelf.latest: ('最近入库', '新入库的在前'),
};

Future<void> openHomeShelf(BuildContext context, HomeShelf shelf) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => HomeShelfPage(shelf: shelf)));

/// One of the home page's rows with all there is of it, in a grid: the whole history, more
/// picks, every recommendation, the newest movies.
class HomeShelfPage extends StatefulWidget {
  const HomeShelfPage({super.key, required this.shelf, this.api});

  final HomeShelf shelf;

  /// JavHub; a test's own.
  final JavHubApi? api;

  @override
  State<HomeShelfPage> createState() => _HomeShelfPageState();
}

class _HomeShelfPageState extends State<HomeShelfPage> {
  JavHubApi get _api => widget.api ?? App.api;
  List<LibraryItem>? _items;
  List<Rec>? _recs;
  String? _error;
  bool _loading = false;
  int _loads = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(HomeShelfPage old) {
    super.didUpdateWidget(old);
    // another row in the same place: its own items, not the last one's
    if (old.shelf != widget.shelf || old.api != widget.api) {
      _items = null;
      _recs = null;
      _error = null;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final n = ++_loads, shelf = widget.shelf;
    bool current() => mounted && n == _loads; // (not overtaken by a newer load)
    setState(() => _loading = true);
    try {
      if (shelf == HomeShelf.recs) {
        final r = await _api.homeRecs();
        if (current()) setState(() => _recs = r);
      } else {
        final r = await _api.homeShelf(shelf.name);
        if (current()) setState(() => _items = r);
      }
      if (current()) setState(() => _error = null);
    } catch (e) {
      if (current()) setState(() => _error = '$e');
    } finally {
      if (current()) setState(() => _loading = false);
    }
  }

  void _open(LibraryItem it) => openDetail(context, it).then((_) => _load());

  void _search(String code) {
    Navigator.of(context).popUntil((r) => r.isFirst);
    Shell.search(context, code);
  }

  @override
  Widget build(BuildContext context) {
    final (title, subtitle) = _shelves[widget.shelf]!;
    final n = widget.shelf == HomeShelf.recs ? _recs?.length : _items?.length;
    final pad = pagePad(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          if (_loading)
            const Padding(padding: EdgeInsets.all(16), child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
          IconButton(tooltip: '刷新', onPressed: _loading ? null : _load, icon: const Icon(Icons.refresh_rounded)),
        ],
      ),
      body: n == null
          ? (_error != null ? ErrorBox(_error!, onRetry: _load) : const SkeletonGrid(count: 12))
          : n == 0
          ? const EmptyHint('还没有内容', icon: Icons.inbox_outlined)
          : CustomScrollView(slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(pad, 4, pad, 14),
                sliver: SliverToBoxAdapter(
                  child: Text('$subtitle · $n 部', style: TextStyle(color: Palette.of(context).muted, fontSize: 12.5)),
                ),
              ),
              SliverPadding(padding: EdgeInsets.symmetric(horizontal: pad), sliver: _grid(n)),
              SliverToBoxAdapter(child: SizedBox(height: bottomGap(context))),
            ]),
    );
  }

  Widget _grid(int n) {
    final compact = isCompact(context);
    if (widget.shelf == HomeShelf.recent) {
      // 16:9 cards with how far each was watched, as on the home page
      return SliverLayoutBuilder(builder: (context, c) {
        final gap = compact ? 10.0 : 16.0;
        final cols = math.max(1, ((c.crossAxisExtent + gap) / ((compact ? 200 : 268) + gap)).floor());
        final cell = (c.crossAxisExtent - gap * (cols - 1)) / cols;
        return SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: gap,
            mainAxisSpacing: compact ? 14 : 22,
            mainAxisExtent: cell * 9 / 16 + 56,
          ),
          delegate: SliverChildBuilderDelegate((context, i) {
            final it = _items![i];
            final prog = it.progress;
            return _WideCard(
              item: it,
              api: _api,
              width: double.infinity,
              progress: prog != null && prog.dur > 0 ? prog.fraction : null,
              onTap: () => _open(it),
            );
          }, childCount: n),
        );
      });
    }
    final grid = SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: compact ? 140 : 186,
      mainAxisSpacing: compact ? 14 : 22,
      crossAxisSpacing: compact ? 10 : 18,
      childAspectRatio: 0.565,
    );
    if (widget.shelf == HomeShelf.recs) {
      return SliverGrid(
        gridDelegate: grid,
        delegate: SliverChildBuilderDelegate((context, i) {
          final r = _recs![i];
          return PosterTile(
            image: r.cover.isEmpty ? '' : _api.image(r.cover),
            cover: true,
            code: r.code,
            subtitle: r.reasons.isEmpty ? r.title : r.reasons.first,
            badges: [
              if (r.subMagnet) const Badge2('中字磁链'),
              if (r.upcoming) const Badge2('未发售', color: badgeDark) else if (r.wished) const Badge2('想看', color: badgeBlue),
              if (r.rating > 0) Badge2('★ ${r.rating.toStringAsFixed(1)}', color: badgeDark),
            ],
            onTap: () => _search(r.code),
          );
        }, childCount: n),
      );
    }
    return SliverGrid(
      gridDelegate: grid,
      delegate: SliverChildBuilderDelegate((context, i) {
        final it = _items![i];
        return PosterTile(
          image: it.poster ? _api.media(it.id, 'poster.jpg', width: 360, version: it.posterVersion) : '',
          code: it.folder,
          subtitle: it.shortTitle,
          badges: [
            if (it.chineseSub) const Badge2('中字'),
            if (it.cloud) const Badge2('115', color: badgeBlue),
          ],
          corner: markBadges(it),
          onTap: () => _open(it),
        );
      }, childCount: n),
    );
  }
}
