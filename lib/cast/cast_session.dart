import 'dart:async';

import 'package:flutter/foundation.dart';

import '../app.dart';
import '../downloads.dart';
import '../models.dart';
import 'dlna.dart';

/// What a TV is given to play: JavHub's signed link (the TV can't log in), a subtitle,
/// and what it shows.
class CastMedia {
  const CastMedia({required this.url, required this.title, this.subtitle, this.size, this.mime = 'video/mp4'});

  final String url;
  final String title;
  final String? subtitle;
  final int? size;
  final String mime;
}

/// The movie playing on a TV (one at a time): started from a movie's page, followed
/// every second (where it is, playing or not), its place saved to JavHub every 15 s
/// while it plays and when it pauses - the other devices go on from there, and the
/// deploy script sees someone watching. It ends with 停止投屏, or when the TV stops on
/// its own (its remote, another phone casting) or can't be reached any more.
class CastSession extends ChangeNotifier {
  CastSession({
    required this.media,
    required this.saveProgress,
    DlnaRenderer Function(DlnaDevice d)? rendererFor,
    this.onPlaying,
    this.tick = const Duration(seconds: 1),
  }) : _rendererFor = rendererFor ?? ((d) => DlnaRenderer(d));

  static CastSession? _instance;

  static CastSession get instance => _instance ??= CastSession(
    media: _javhubMedia,
    saveProgress: App.api.saveProgress,
    onPlaying: (id, on) => DownloadManager.instance.playing(id, on),
  );

  final Future<CastMedia> Function(LibraryItem it, int part) media;
  final Future<void> Function(String id, int part, double pos, double dur, String device) saveProgress;
  final DlnaRenderer Function(DlnaDevice d) _rendererFor;

  /// A movie started or stopped being watched (local downloads make room: at home the
  /// NAS fetches it from 115 for the TV, on the same address).
  final void Function(String itemId, bool on)? onPlaying;
  final Duration tick;

  DlnaDevice? device;
  DlnaRenderer? _r;
  String itemId = '';
  int part = 0;
  String code = '';
  String title = '';
  Duration position = Duration.zero;
  Duration duration = Duration.zero;

  /// The TV's own word: PLAYING, PAUSED_PLAYBACK, TRANSITIONING, STOPPED ... ('' not yet).
  String state = '';
  String? error;

  /// Why the last one ended (shown once).
  String? ended;

  /// The TV last used (it comes first in the list).
  String? lastDevice;

  bool get active => device != null;
  bool get playing => state == 'PLAYING';

  String get status => switch (state) {
    'PLAYING' => '播放中',
    'PAUSED_PLAYBACK' => '已暂停',
    'TRANSITIONING' => '缓冲中',
    'STOPPED' => '已停止',
    'NO_MEDIA_PRESENT' => '电视上没有影片',
    '' => '正在连接电视…',
    _ => state,
  };

  Timer? _timer;
  bool _polling = false;
  int _fails = 0;
  int _stoppedPolls = 0;
  bool _started = false; // the TV played it (once)
  Duration? _resumeAt;
  Duration _savedAt = const Duration(days: 1);
  DateTime _since = DateTime.now();
  int _gen = 0;

  /// Plays part [part] of [it] on [d], from [from] (where it was left).
  Future<void> start(LibraryItem it, int part, DlnaDevice d, {Duration from = Duration.zero}) async {
    if (active) await stop(tv: device!.id != d.id);
    final gen = ++_gen;
    device = d;
    lastDevice = d.id;
    itemId = it.id;
    this.part = part;
    code = it.code;
    title = it.title.isEmpty ? it.code : it.title;
    position = from;
    duration = Duration.zero;
    state = '';
    error = null;
    ended = null;
    _started = false;
    _fails = 0;
    _stoppedPolls = 0;
    _savedAt = const Duration(days: 1);
    _since = DateTime.now();
    _resumeAt = from > const Duration(seconds: 5) ? from : null;
    onPlaying?.call(itemId, true);
    notifyListeners();
    try {
      final m = await media(it, part);
      if (gen != _gen) return;
      final r = _r = _rendererFor(d);
      // (some TVs take a new movie only when stopped; one with nothing on refuses Stop)
      try {
        await r.stop();
      } catch (_) {}
      await r.setUri(m.url, title: m.title, subtitle: m.subtitle, size: m.size, mime: m.mime);
      try {
        await r.play();
      } on DlnaError catch (e) {
        // 701: "transition not available" - many start by themselves once given the movie
        if (e.code != 701) rethrow;
      }
      if (gen != _gen) return;
      _timer = Timer.periodic(tick, (_) => unawaited(_poll(gen)));
    } catch (e) {
      if (gen == _gen) _end(error: '投屏失败：${'$e'.replaceFirst('Exception: ', '')}');
    }
  }

  Future<void> _poll(int gen) async {
    final r = _r;
    if (_polling || r == null || gen != _gen) return;
    _polling = true;
    try {
      final st = await r.state();
      final pos = await r.position();
      if (gen != _gen) return;
      _fails = 0;
      state = st;
      final dur = pos.duration;
      if (dur != null && dur > Duration.zero) duration = dur;
      final p = pos.position;
      if (p != null && (st == 'PLAYING' || st == 'PAUSED_PLAYBACK')) position = p;
      if (st == 'PLAYING') {
        _started = true;
        final at = _resumeAt;
        if (at != null) {
          _resumeAt = null;
          try {
            await r.seek(at);
            position = at;
          } catch (_) {
            error = '这台电视不能跳到上次看到的地方，从头播放';
          }
        }
      }
      if (_started && (st == 'PLAYING' || st == 'PAUSED_PLAYBACK')) {
        if ((position - _savedAt).abs() >= const Duration(seconds: 15) || (st == 'PAUSED_PLAYBACK' && position != _savedAt)) {
          await _save();
        }
      }
      // the TV stopped by itself (its remote, the movie's end, another phone casting)
      if (_started && (st == 'STOPPED' || st == 'NO_MEDIA_PRESENT')) {
        if (++_stoppedPolls >= 3) {
          // (stopped at the end: watched)
          if (duration > Duration.zero && position >= duration - const Duration(seconds: 90)) position = duration;
          await _save();
          _end(note: '电视已停止播放');
          return;
        }
      } else {
        _stoppedPolls = 0;
      }
      if (!_started && DateTime.now().difference(_since) > const Duration(seconds: 60)) {
        _end(error: '电视一直没有开始播放（${status.isEmpty ? st : status}）：可能放不了这个格式，或者连不上 JavHub');
        return;
      }
    } catch (e) {
      if (gen == _gen && ++_fails >= 6) {
        await _save();
        _end(error: '和电视的连接断了');
        return;
      }
    } finally {
      _polling = false;
      if (gen == _gen) notifyListeners();
    }
  }

  Future<void> _save() async {
    final d = device;
    if (d == null || itemId.isEmpty || position <= Duration.zero || duration <= Duration.zero) return;
    _savedAt = position;
    try {
      await saveProgress(itemId, part, position.inSeconds.toDouble(), duration.inSeconds.toDouble(), '投屏 · ${d.name}');
    } catch (_) {}
  }

  Future<void> togglePause() async {
    final r = _r;
    if (r == null) return;
    try {
      if (playing) {
        await r.pause();
        state = 'PAUSED_PLAYBACK';
        await _save();
      } else {
        await r.play();
        state = 'PLAYING';
      }
      error = null;
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  Future<void> seekTo(Duration to) async {
    final r = _r;
    if (r == null) return;
    if (to < Duration.zero) to = Duration.zero;
    if (duration > Duration.zero && to > duration) to = duration - const Duration(seconds: 1);
    try {
      await r.seek(to);
      position = to;
      error = null;
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  Future<void> skip(Duration by) => seekTo(position + by);

  /// 停止投屏: the place saved, the TV stopped ([tv]: told to - not when the same TV
  /// gets another movie at once).
  Future<void> stop({bool tv = true}) async {
    final r = _r;
    await _save();
    _gen++;
    if (tv && r != null) {
      try {
        await r.stop();
      } catch (_) {}
    }
    _end();
  }

  void _end({String? error, String? note}) {
    _gen++;
    _timer?.cancel();
    _timer = null;
    _r?.close();
    _r = null;
    if (device != null) onPlaying?.call(itemId, false);
    device = null;
    state = '';
    this.error = null;
    ended = error ?? note;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _r?.close();
    super.dispose();
  }

  // ---------------- JavHub's links ----------------

  static Future<CastMedia> _javhubMedia(LibraryItem it, int part) async {
    final String file;
    final Map<String, String> q;
    if (it.cloud) {
      file = it.sources.length > part ? it.sources[part] : (it.sources.isEmpty ? '' : it.sources.first);
      if (file.isEmpty) throw Exception('找不到网盘源文件，请先在网页端同步 STRM 片库');
      q = {'kind': 'ol', 'path': file};
    } else {
      file = it.videos[part];
      q = {'kind': 'lib', 'id': it.id, 'file': file};
    }
    final url = onBase((await App.api.get('/api/link', q))['url'] as String, App.api.base);
    String? sub;
    if (it.subs.isNotEmpty) {
      try {
        sub = onBase((await App.api.get('/api/link', {'kind': 'lib', 'id': it.id, 'file': it.subs.first}))['url'] as String, App.api.base);
      } catch (_) {}
    }
    final name = it.title.isEmpty ? it.code : (it.title.startsWith(it.code) ? it.title : '${it.code} ${it.title}');
    return CastMedia(
      url: url,
      title: it.videos.length > 1 ? '$name (${part + 1})' : name,
      subtitle: sub,
      mime: videoMime(file),
    );
  }

  /// JavHub's link on the address this device reaches JavHub by (at home: its address on
  /// the home network, which the TV reaches too; JavHub itself may not know which one).
  static String onBase(String link, String base) {
    final u = Uri.parse(link);
    final b = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return '$b${u.path}${u.hasQuery ? '?${u.query}' : ''}';
  }
}
