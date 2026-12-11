import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import '../app.dart';
import 'jav_player.dart';
import 'settings.dart';
import 'stream_proxy.dart' show trace;

const _subtitleExts = ['srt', 'ass', 'ssa', 'vtt'];

/// The stats panel's buffer line, from mpv's `demuxer-cache-duration`,
/// `demuxer-cache-state` and `cache-speed`. mpv's read speed is the network's
/// only while its cache fills: once [aheadBytes] are buffered it reads just what
/// playback uses (the movie's bitrate), so a full cache says so instead of
/// passing for a slow download.
String bufferLine({required String seconds, required String cacheState, required String speed, required int aheadBytes}) {
  final secs = double.tryParse(seconds)?.toStringAsFixed(1) ?? '-';
  final mbs = ((double.tryParse(speed) ?? 0) / 1024 / 1024).toStringAsFixed(2);
  Object? state;
  try {
    state = jsonDecode(cacheState);
  } catch (_) {}
  if (state is Map && state['eof-cached'] == true) return '缓冲    $secs 秒（已到片尾）';
  final ahead = state is Map ? state['fw-bytes'] : null;
  if (ahead is num && ahead >= aheadBytes * 0.95) return '缓冲    $secs 秒（已满）   按播放读取 $mbs MB/s';
  return '缓冲    $secs 秒   下载 $mbs MB/s';
}

/// One hit of the online subtitle search: JavHub's (迅雷 and SubtitleCat), or
/// Xunlei's own when JavHub can't be asked.
class OnlineSubtitle {
  const OnlineSubtitle({
    required this.name,
    required this.url,
    required this.ext,
    this.extra = '',
    this.duration,
    this.source = '迅雷',
    this.viaServer = false,
  });

  /// A hit in JavHub's `/api/subs/search` answer (its duration in seconds).
  factory OnlineSubtitle.fromServer(Map<String, dynamic> j) {
    final secs = (j['duration'] as num?)?.toInt() ?? 0;
    return OnlineSubtitle(
      name: '${j['name'] ?? ''}',
      url: '${j['url'] ?? ''}',
      ext: '${j['ext'] ?? 'srt'}',
      extra: '${j['extra'] ?? ''}',
      duration: secs > 0 ? Duration(seconds: secs) : null,
      source: '${j['source'] ?? ''}',
      viaServer: true,
    );
  }

  final String name;

  /// Where it was found: 迅雷 or SubtitleCat.
  final String source;

  /// Fetched through JavHub (which only hands out what its search found; SubtitleCat
  /// may need its proxy).
  final bool viaServer;

  /// Xunlei's links carry no extension; the format is in [ext].
  final String url;
  final String ext;
  final String extra;

  /// The length of the video the subtitle was made for: one close to this
  /// video's length is usually the right release.
  final Duration? duration;

  String get label => extra.isEmpty ? name : '$name ($extra)';

  /// Made for (about) this video: within 2 minutes of its length.
  bool fits(Duration video) => duration != null && video > Duration.zero && (duration! - video).abs() < const Duration(minutes: 2);
}

/// Subtitles in a Xunlei `oracle/subtitle` response that mpv can load.
List<OnlineSubtitle> parseXunleiSubtitles(Object? json) {
  if (json is! Map || json['code'] != 0 || json['data'] is! List) return const [];
  final out = <OnlineSubtitle>[];
  for (final item in json['data'] as List) {
    if (item is! Map) continue;
    final url = item['url'];
    if (url is! String || url.isEmpty) continue;
    final name = (item['name'] as String?)?.trim() ?? '';
    var ext = (item['ext'] as String?)?.trim().toLowerCase() ?? '';
    if (!_subtitleExts.contains(ext)) {
      final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
      ext = _subtitleExts.firstWhere(
        (e) => path.endsWith('.$e') || name.toLowerCase().endsWith('.$e'),
        orElse: () => '',
      );
    }
    if (ext.isEmpty) continue;
    final ms = int.tryParse('${item['duration'] ?? ''}');
    out.add(OnlineSubtitle(
      name: name.isEmpty ? url.split('/').last : name,
      url: url,
      ext: ext,
      extra: (item['extra_name'] as String?)?.trim() ?? '',
      duration: ms == null || ms <= 0 ? null : Duration(milliseconds: ms),
    ));
  }
  return out;
}

/// The player's helpers around mpv: subtitle look, online subtitles, the
/// hold-to-speed-up and skip keys, and a short on-screen message.
class JavPlayerTools extends ChangeNotifier {
  JavPlayerTools({required this.player, required this.code, http.Client? client}) : _client = client ?? http.Client();

  final Player player;

  /// 番号 of the playing movie ('' when it has none).
  final String code;
  final http.Client _client;

  JavPlayerSettings settings = JavPlayerSettings();

  /// Short status line shown over the video.
  final message = ValueNotifier<String?>(null);
  int _messageSerial = 0;

  StreamSubscription<Tracks>? _tracksSub;
  Timer? _reapplyTimer;
  bool _accelerating = false;
  double? _speedBeforeAcceleration;
  int _pendingSeekMs = 0;
  Timer? _seekTimer;
  Duration? _lastTarget;
  DateTime _lastSeekAt = DateTime(2000);
  bool _disposed = false;

  bool get accelerating => _accelerating;

  /// Subtitles shown (mpv `sub-visibility`).
  bool subtitlesOn = true;

  /// URLs of the online subtitles already loaded (to mark them in the list).
  final loadedOnline = <String>{};

  Future<void> init() async {
    settings = await JavPlayerSettings.load();
    if (_disposed) return;
    notifyListeners();
    // a newly opened file resets some subtitle properties: write ours again
    _tracksSub = player.stream.tracks.listen((_) {
      _reapplyTimer?.cancel();
      _reapplyTimer = Timer(const Duration(milliseconds: 600), () {
        if (!_disposed) unawaited(applySubtitleSettings());
      });
    });
    await applySubtitleSettings();
  }

  void toast(String text) {
    final serial = ++_messageSerial;
    message.value = text;
    Future<void>.delayed(const Duration(milliseconds: 2200), () {
      if (!_disposed && serial == _messageSerial) message.value = null;
    });
  }

  // ---------------- mpv ----------------

  NativePlayer? get native => player.platform is NativePlayer ? player.platform as NativePlayer : null;

  Future<void> setProperty(String property, String value) async {
    try {
      await native?.setProperty(property, value);
    } catch (_) {}
  }

  Future<String> getProperty(String property) async {
    try {
      return await native?.getProperty(property) ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<bool> _command(List<String> args) async {
    final n = native;
    if (n == null) return false;
    try {
      await n.command(args);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Position, size, colour; after every file change (mpv resets some of them).
  Future<void> applySubtitleSettings() async {
    await setProperty('sub-pos', '${settings.mpvSubPos}');
    await setProperty('sub-font-size', settings.subtitleSize.round().toString());
    await setProperty('sub-color', settings.subtitleColor);
    await setProperty('sub-border-size', '2.5');
    await setProperty('sub-shadow-offset', '1');
    // ASS subtitles carry their own styles; keep them readable at our size
    await setProperty('sub-ass-override', 'force');
    await setProperty('sub-visibility', 'yes');
  }

  String? _sidBeforeOff;

  /// Off = no subtitle track (works with mpv drawing the subtitles and with
  /// Flutter drawing them, as on Android); on = the track that was showing.
  Future<void> setSubtitlesOn(bool on) async {
    if (!on) {
      final sid = await getProperty('sid');
      if (sid.isNotEmpty && sid != 'no') _sidBeforeOff = sid;
      await setProperty('sid', 'no');
    } else {
      await setProperty('sid', _sidBeforeOff ?? 'auto');
    }
    subtitlesOn = on;
    notifyListeners();
    toast(on ? '字幕已开启' : '字幕已关闭');
  }

  // ---------------- keys ----------------

  /// The hold-to-speed-up and skip keys (z / x / c by default). True when the
  /// event was one of them, so the player's own bindings don't also run.
  bool handleKey(KeyEvent event) {
    final label = event.logicalKey.keyLabel.toLowerCase();
    if (label.length != 1) return false;
    if (HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isAltPressed || HardwareKeyboard.instance.isMetaPressed) {
      return false;
    }
    if (label == settings.accelerateKey) {
      if (event is KeyDownEvent) unawaited(startAcceleration());
      if (event is KeyUpEvent) unawaited(stopAcceleration());
      return true;
    }
    final isForward = label == settings.forwardKey;
    final isBackward = label == settings.backwardKey;
    if (!isForward && !isBackward) return false;
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      queueSeek(isForward ? settings.skipSeconds : -settings.skipSeconds);
    }
    return true;
  }

  /// 快进 / 快退's step, kept for next time.
  Future<void> setSeekStep(double s) async {
    final fresh = await JavPlayerSettings.load(); // (the settings page may have changed others)
    fresh.seekStep = s;
    await fresh.save();
    settings.seekStep = s;
    notifyListeners();
    toast('快进 / 快退：${s.toStringAsFixed(s % 1 == 0 ? 0 : 1)} 秒');
  }

  /// 小窗 on going home (Android), kept for next time.
  Future<void> setSmallWindow(bool on) async {
    final fresh = await JavPlayerSettings.load();
    fresh.smallWindow = on;
    await fresh.save();
    settings.smallWindow = on;
    notifyListeners();
    toast(on ? '回到桌面时小窗播放' : '回到桌面时暂停，不开小窗');
  }

  Future<void> startAcceleration() async {
    if (_accelerating) return;
    _accelerating = true;
    _speedBeforeAcceleration = player.state.rate;
    notifyListeners();
    await player.setRate(settings.accelerationRate);
  }

  Future<void> stopAcceleration() async {
    if (!_accelerating) return;
    _accelerating = false;
    notifyListeners();
    await player.setRate(_speedBeforeAcceleration ?? 1.0);
    _speedBeforeAcceleration = null;
  }

  /// The stretches of the movie mpv holds in memory (its demuxer cache), in seconds:
  /// a seek into one of them needs no network.
  Future<List<(double, double)>> cachedRanges() async {
    try {
      return JavPlayer.parseRanges(await getProperty('demuxer-cache-state'));
    } catch (_) {
      return const [];
    }
  }

  int _burstMs = 0;
  Timer? _burstTimer;

  /// A jump of [seconds]. Into what is already buffered it happens at once (no
  /// network, nothing to wait for); anywhere else quick repeated presses become one
  /// seek: 115 counts every connection a seek opens, so five taps must not be five requests.
  void queueSeek(double seconds) {
    final ms = (seconds * 1000).round();
    trace('seek asked ${ms > 0 ? '+' : ''}$ms ms');
    _pendingSeekMs += ms;
    // the message adds up the presses of a burst, also those already done
    _burstMs += ms;
    _burstTimer?.cancel();
    _burstTimer = Timer(const Duration(milliseconds: 1500), () => _burstMs = 0);
    final total = _burstMs / 1000;
    toast('${total >= 0 ? '前进' : '后退'} ${total.abs().toStringAsFixed(total.abs() % 1 == 0 ? 0 : 1)} 秒');
    _seekTimer?.cancel();
    _seekTimer = Timer(const Duration(milliseconds: 400), _flushSeek);
    final target = _targetOf(_pendingSeekMs);
    final pendingNow = _pendingSeekMs;
    unawaited(cachedRanges().then((ranges) {
      final t = target.inMilliseconds / 1000;
      // still the same press (no newer one, not flushed yet) and its target is in memory
      if (_disposed || _pendingSeekMs != pendingNow || pendingNow == 0) return;
      if (ranges.any((r) => t >= r.$1 && t <= r.$2 - 0.5)) {
        _seekTimer?.cancel();
        _flushSeek();
      }
    }));
  }

  /// Where a jump of [ms] from here lands. A 115 seek takes a moment: until it lands
  /// the position still reads the old place, and the next jump builds on the last target.
  Duration _targetOf(int ms) {
    final duration = player.state.duration;
    final pending = _lastTarget != null && DateTime.now().difference(_lastSeekAt) < const Duration(seconds: 4) &&
        (player.state.position - _lastTarget!).abs() > const Duration(seconds: 2);
    var target = (pending ? _lastTarget! : player.state.position) + Duration(milliseconds: ms);
    if (target < Duration.zero) target = Duration.zero;
    if (duration > Duration.zero && target > duration) target = duration - const Duration(seconds: 1);
    return target;
  }

  void _flushSeek() {
    final ms = _pendingSeekMs;
    _pendingSeekMs = 0;
    if (ms == 0 || _disposed) return;
    final target = _targetOf(ms);
    _lastTarget = target;
    _lastSeekAt = DateTime.now();
    trace('seek to ${target.inMilliseconds} ms');
    // (a step lands where it says, never on a keyframe before)
    final p = player;
    unawaited(p is JavPlayer ? p.exactSeek(target) : p.seek(target));
  }

  // ---------------- subtitles ----------------

  Future<bool> addSubtitleFile(String path, String title) async {
    final ok = await _command(['sub-add', path, 'select', title, 'zh']);
    if (ok) {
      if (!subtitlesOn) {
        subtitlesOn = true;
        notifyListeners();
      }
      await applySubtitleSettings();
    }
    return ok;
  }

  Future<String> _tempFile(String name, List<int> bytes) async {
    final dir = Directory('${(await getTemporaryDirectory()).path}${Platform.pathSeparator}javhub-subtitles');
    await dir.create(recursive: true);
    final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final file = File('${dir.path}${Platform.pathSeparator}${DateTime.now().millisecondsSinceEpoch}-$safe');
    await file.writeAsBytes(bytes);
    return file.path;
  }

  /// A subtitle file of the library item (served by JavHub, behind the login).
  Future<void> loadRemoteFile(String name, String url, Map<String, String> headers) async {
    try {
      if (!url.startsWith('http')) {
        // a downloaded movie's subtitles: a file next to it
        final bytes = await File(url).readAsBytes();
        if (bytes.isNotEmpty) await addSubtitleFile(await _tempFile(name, bytes), name);
        return;
      }
      final r = await _client.get(Uri.parse(url), headers: headers).timeout(const Duration(seconds: 30));
      if (r.statusCode != 200 || r.bodyBytes.isEmpty) return;
      await addSubtitleFile(await _tempFile(name, r.bodyBytes), name);
    } catch (_) {}
  }

  /// Searches through JavHub (迅雷 and SubtitleCat at once); JavHub not answering:
  /// Xunlei itself.
  Future<List<OnlineSubtitle>> searchOnline() async {
    if (code.isEmpty) throw Exception('无法从片名识别番号');
    try {
      final d = await App.api.get('/api/subs/search', {'q': code}).timeout(const Duration(seconds: 40));
      return [
        for (final j in (d['items'] as List? ?? const []))
          if (j is Map && '${j['url'] ?? ''}'.isNotEmpty) OnlineSubtitle.fromServer(j.cast<String, dynamic>()),
      ];
    } catch (_) {
      return _searchXunlei();
    }
  }

  Future<List<OnlineSubtitle>> _searchXunlei() async {
    final uri = Uri.https('api-shoulei-ssl.xunlei.com', '/oracle/subtitle', {'name': code});
    final r = await _client
        .get(uri, headers: {'Accept': 'application/json, text/plain, */*', 'Cache-Control': 'no-cache'})
        .timeout(const Duration(seconds: 15));
    if (r.statusCode < 200 || r.statusCode >= 300) throw Exception('迅雷字幕接口返回 HTTP ${r.statusCode}');
    return parseXunleiSubtitles(jsonDecode(utf8.decode(r.bodyBytes)));
  }

  Future<bool> loadOnlineSubtitle(OnlineSubtitle sub) async {
    try {
      final r = sub.viaServer
          ? await _client
                .get(Uri.parse(App.api.url('/api/subs/fetch', {'u': sub.url, 'raw': '1'})), headers: App.api.authHeaders)
                .timeout(const Duration(seconds: 40))
          : await _client.get(Uri.parse(sub.url)).timeout(const Duration(seconds: 20));
      if (r.statusCode < 200 || r.statusCode >= 300 || r.bodyBytes.isEmpty) {
        toast('字幕下载失败 (HTTP ${r.statusCode})');
        return false;
      }
      // mpv detects the charset (GBK, UTF-16 ...) itself: the bytes are stored untouched
      final path = await _tempFile('${code.isEmpty ? 'subtitle' : code}.${sub.ext}', r.bodyBytes);
      final ok = await addSubtitleFile(path, '在线 · ${sub.name}');
      if (ok) {
        loadedOnline.add(sub.url);
        notifyListeners();
      }
      toast(ok ? '已加载字幕：${sub.name}' : '字幕加载失败');
      return ok;
    } on TimeoutException {
      toast('下载字幕超时');
    } catch (e) {
      toast('字幕加载失败: $e');
    }
    return false;
  }

  @override
  void dispose() {
    _disposed = true;
    _seekTimer?.cancel();
    _burstTimer?.cancel();
    _reapplyTimer?.cancel();
    unawaited(_tracksSub?.cancel());
    if (_accelerating) unawaited(player.setRate(_speedBeforeAcceleration ?? 1.0).catchError((_) {}));
    _client.close();
    message.dispose();
    super.dispose();
  }
}
