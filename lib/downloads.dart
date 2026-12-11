import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'models.dart';
import 'player/stream_proxy.dart' show CdnClient, CdnResponse;

/// Local downloads (下载到本地): a library movie's videos, and its subtitles and
/// poster, to this device - to watch without JavHub, or without a connection.
///
/// A 115 movie comes straight from the CDN (JavHub only hands out the link, as
/// for playing); a NAS movie from JavHub. Each file is fetched in pieces over
/// several connections at once, the pieces written where they belong in a
/// `.jhpart` file and noted when written: a download stopped any way (paused,
/// the app closed, the network gone) goes on from what it has.
///
/// 115 serves one file at most 2 requests at a time from one address (a third
/// is refused with 403 "pmt"), and its connections differ a lot in speed (most
/// ~4-7 MB/s, now and then one at 20-30) and stay as they are. So a 115 file
/// takes at most 2 connections - more speed comes from several files at once -
/// and a connection much slower than the other one is dropped for a new one.
/// Pieces are long (one request each - ~12 s on the connection that fetches
/// them), taken in order; the last ones are split between the connections, so
/// the download does not end on one slow connection. A movie playing takes the
/// downloads down to 1 connection each, and the movie's own download (its
/// slots) pauses until it ends. On a phone, mobile data waits for Wi-Fi
/// (unless allowed).
class DownloadManager extends ChangeNotifier {
  DownloadManager({
    required this.storeFile,
    required this.originOf,
    required this.mediaOf,
    required this.headers,
    this.isMetered,
    this.defaultDir,
    this.usePrefs = false,
    this.minPiece = 8 << 20,
    this.maxPiece = 128 << 20,
    this.flushBytes = 1 << 20,
    this.minSteal = 4 << 20,
    this.tick = const Duration(seconds: 1),
    this.retryBase = const Duration(seconds: 1),
  }) {
    client
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 20)
      ..autoUncompress = false;
  }

  static DownloadManager? _instance;

  /// The app's own (the downloads of this device, kept in its support folder).
  static DownloadManager get instance => _instance ??= DownloadManager(
    storeFile: () async => File('${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}downloads.json'),
    originOf: (d) => Uri.parse(
      d.cloud
          ? App.api.url('/play/ol${d.cloudPath.split('/').map(Uri.encodeComponent).join('/')}', {'mode': 'direct', 'relay': '0'})
          : App.api.media(d.itemId, d.file),
    ),
    mediaOf: (d, name, width) => Uri.parse(App.api.media(d.itemId, name, width: width)),
    headers: () => App.api.authHeaders,
    isMetered: Platform.isAndroid ? _androidMetered : null,
    defaultDir: _defaultDir,
    usePrefs: true,
  );

  static const userAgent = 'JavHub-desktop/1.0 (download)';

  final Future<File> Function() storeFile;

  /// Where a download's video is asked for: JavHub's 115 route (which answers
  /// with the CDN link) or the NAS file.
  final Uri Function(LocalDownload d) originOf;

  /// A file of the movie (a subtitle, its poster) on JavHub.
  final Uri Function(LocalDownload d, String name, int? width) mediaOf;

  /// JavHub's login, for JavHub only (never sent to the CDN).
  final Map<String, String> Function() headers;

  /// Whether the network now is mobile data; null: never.
  final Future<bool> Function()? isMetered;
  final Future<String> Function()? defaultDir;
  final bool usePrefs;
  final int minPiece;
  final int maxPiece;
  final int flushBytes;
  final int minSteal;
  final Duration tick;
  final Duration retryBase;

  /// JavHub's answers (the 115 link, a NAS file's size, subtitles).
  final HttpClient client = HttpClient();

  /// The video's bytes: connections that close when a request is dropped (115
  /// keeps counting one dart:io's client would read to its end).
  final CdnClient cdn = CdnClient();

  // ---------------- settings ----------------

  /// Connections for one file (a 115 file: at most 2, 115's limit).
  int connections = 4;

  /// Files downloaded at the same time.
  int parallel = 2;

  /// Phone: mobile data waits for Wi-Fi.
  bool wifiOnly = true;

  /// Where new downloads go ('' = [defaultDir]).
  String dir = '';

  static const cloudLimit = 2;

  // ---------------- state ----------------

  final List<LocalDownload> items = [];
  final Map<String, _Job> _jobs = {};
  final Map<String, int> _playing = {};
  bool _loaded = false;
  bool _closed = false;
  Future<void>? _loading;
  Timer? _ticker;
  Timer? _saveTimer;
  bool _metered = false;
  DateTime _meteredAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Waiting for Wi-Fi (a phone on mobile data, [wifiOnly]).
  bool get waitingForWifi => wifiOnly && _metered && isMetered != null;

  LocalDownload? byId(String id) {
    for (final d in items) {
      if (d.id == id) return d;
    }
    return null;
  }

  List<LocalDownload> forItem(String itemId) => [for (final d in items) if (d.itemId == itemId) d]..sort((a, b) => a.part - b.part);

  /// The downloaded video of part [part], when it is all here.
  String? localPath(String itemId, int part) {
    final d = byId('$itemId#$part');
    if (d == null || !d.isDone) return null;
    return File(d.path).existsSync() ? d.path : null;
  }

  /// The movie's subtitles next to its download: name -> file.
  Map<String, String> localSubs(String itemId) {
    final out = <String, String>{};
    for (final d in forItem(itemId)) {
      for (final s in d.subs) {
        final f = '${d.dir}${Platform.pathSeparator}${_base(s)}';
        if (File(f).existsSync()) out[s] = f;
      }
    }
    return out;
  }

  // ---------------- start, settings ----------------

  /// Reads what was downloading (and goes on with it).
  Future<void> start() => _loading ??= _load();

  Future<void> _load() async {
    if (usePrefs) {
      final p = await SharedPreferences.getInstance();
      connections = p.getInt('dl.connections') ?? connections;
      parallel = p.getInt('dl.parallel') ?? parallel;
      wifiOnly = p.getBool('dl.wifiOnly') ?? wifiOnly;
      dir = p.getString('dl.dir') ?? dir;
    }
    try {
      final f = await storeFile();
      if (await f.exists()) {
        final list = jsonDecode(await f.readAsString()) as List;
        for (final j in list) {
          final d = LocalDownload.fromJson((j as Map).cast<String, dynamic>());
          if (d.status == 'running') d.status = 'queued'; // (the app closed while it ran)
          if (d.isDone && !File(d.path).existsSync()) continue; // deleted by hand
          if (byId(d.id) == null) items.add(d);
        }
      }
    } catch (_) {}
    _loaded = true;
    _ticker ??= Timer.periodic(tick, (_) => _onTick());
    await _checkNetwork(force: true);
    _pump();
    notifyListeners();
  }

  Future<void> setSettings({int? connections, int? parallel, bool? wifiOnly, String? dir}) async {
    if (connections != null) this.connections = connections.clamp(1, 8);
    if (parallel != null) this.parallel = parallel.clamp(1, 4);
    if (wifiOnly != null) this.wifiOnly = wifiOnly;
    if (dir != null) this.dir = dir.trim();
    if (usePrefs) {
      final p = await SharedPreferences.getInstance();
      await p.setInt('dl.connections', this.connections);
      await p.setInt('dl.parallel', this.parallel);
      await p.setBool('dl.wifiOnly', this.wifiOnly);
      await p.setString('dl.dir', this.dir);
    }
    for (final j in _jobs.values) {
      j.poke();
    }
    await _checkNetwork(force: true);
    _pump();
    notifyListeners();
  }

  /// The folder new downloads go to.
  Future<String> rootDir() async {
    if (dir.isNotEmpty) return dir;
    return defaultDir == null ? '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}downloads' : defaultDir!();
  }

  // ---------------- what the pages do ----------------

  /// Downloads all of [it]'s videos (those not downloading already).
  Future<int> add(LibraryItem it) async {
    await start();
    final root = await rootDir();
    final folder = '$root${Platform.pathSeparator}${safeName(it.folder.isEmpty ? it.code : it.folder)}';
    var added = 0;
    for (var i = 0; i < it.videos.length; i++) {
      final existing = byId('${it.id}#$i');
      if (existing != null) {
        if (existing.status == 'paused' || existing.status == 'failed') resume(existing.id);
        continue;
      }
      final src = it.cloud ? (it.sources.length > i ? it.sources[i] : (it.sources.length == 1 ? it.sources.first : '')) : '';
      if (it.cloud && src.isEmpty) throw Exception('找不到网盘源文件，请先在网页端同步 STRM 片库');
      final name = safeName(_base(it.cloud ? src : it.videos[i]));
      items.add(LocalDownload(
        itemId: it.id,
        part: i,
        parts: it.videos.length,
        code: it.code,
        title: it.title,
        folder: it.folder,
        cloudPath: src,
        file: it.videos[i],
        dir: folder,
        name: name,
        subs: i == 0 ? [for (final s in it.subs) s] : const [],
        poster: i == 0 && it.poster,
      ));
      added++;
    }
    _changed(save: true);
    return added;
  }

  void pause(String id) {
    final d = byId(id);
    if (d == null || d.isDone) return;
    final j = _jobs[id];
    if (j != null) {
      j.stop('paused');
    } else {
      d.status = 'paused';
    }
    _changed(save: true);
  }

  void resume(String id) {
    final d = byId(id);
    if (d == null || d.isDone || d.status == 'running') return;
    d
      ..status = 'queued'
      ..error = '';
    _changed(save: true);
  }

  /// Takes the download off the list; [files]: its files too.
  Future<void> remove(String id, {bool files = true}) async {
    final d = byId(id);
    if (d == null) return;
    final j = _jobs[id];
    if (j != null) {
      j.stop('removed');
      await j.ended;
    }
    items.remove(d);
    if (files) {
      for (final p in [d.partPath, d.path, if (d.part == 0) ...[
        for (final s in d.subs) '${d.dir}${Platform.pathSeparator}${_base(s)}',
        if (d.poster) '${d.dir}${Platform.pathSeparator}poster.jpg',
      ]]) {
        try {
          await File(p).delete();
        } catch (_) {}
      }
      try {
        final folder = Directory(d.dir);
        if (await folder.list().isEmpty) await folder.delete();
      } catch (_) {}
    }
    _changed(save: true);
  }

  /// A movie started or stopped playing (this device): downloads make room.
  void playing(String itemId, bool on) {
    if (itemId.isEmpty) return;
    final n = (_playing[itemId] ?? 0) + (on ? 1 : -1);
    if (n <= 0) {
      _playing.remove(itemId);
    } else {
      _playing[itemId] = n;
    }
    for (final j in _jobs.values) {
      j.poke();
    }
    notifyListeners();
  }

  /// Connections a download may have now.
  int _target(LocalDownload d) {
    if (d.cloud && _playing.containsKey(d.itemId)) return 0; // (its 115 slots are the player's)
    var n = d.cloud ? math.min(connections, cloudLimit) : connections;
    if (_playing.isNotEmpty) n = 1;
    return n;
  }

  // ---------------- running them ----------------

  void _pump() {
    if (!_loaded || _closed) return;
    if (waitingForWifi) {
      for (final j in _jobs.values.toList()) {
        j.stop('queued');
      }
      return;
    }
    var running = _jobs.length;
    for (final d in items) {
      if (running >= parallel) break;
      if (d.status != 'queued' || _jobs.containsKey(d.id)) continue;
      final j = _Job(this, d);
      _jobs[d.id] = j;
      d
        ..status = 'running'
        ..error = '';
      running++;
      unawaited(j.run().whenComplete(() {
        _jobs.remove(d.id);
        _changed(save: true);
      }));
    }
  }

  void _changed({bool save = false}) {
    if (save) _saveSoon();
    _pump();
    notifyListeners();
  }

  void _onTick() {
    for (final j in _jobs.values) {
      j.onTick();
    }
    if (_jobs.isNotEmpty) {
      _saveSoon();
      notifyListeners();
    }
    unawaited(_checkNetwork());
  }

  Future<void> _checkNetwork({bool force = false}) async {
    if (isMetered == null) return;
    final now = DateTime.now();
    if (!force && now.difference(_meteredAt) < const Duration(seconds: 15)) return;
    if (!force && !items.any((d) => d.status == 'queued' || d.status == 'running')) return;
    _meteredAt = now;
    bool m;
    try {
      m = await isMetered!();
    } catch (_) {
      m = true;
    }
    if (m != _metered) {
      _metered = m;
      _changed();
    }
  }

  void _saveSoon() {
    _saveTimer ??= Timer(const Duration(seconds: 2), () {
      _saveTimer = null;
      unawaited(save());
    });
  }

  Future<void>? _saving;

  /// Writes the list and how far each one is (also kept while they run).
  Future<void> save() async {
    while (_saving != null) {
      await _saving;
    }
    final f = _write();
    _saving = f;
    try {
      await f;
    } finally {
      _saving = null;
    }
  }

  Future<void> _write() async {
    try {
      final f = await storeFile();
      await f.parent.create(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode([for (final d in items) d.toJson()]), flush: true);
      await tmp.rename(f.path);
    } catch (_) {}
  }

  /// Stops everything (what was fetched is kept), for a test or the app's end.
  Future<void> shutdown() async {
    _closed = true;
    _ticker?.cancel();
    _ticker = null;
    final jobs = _jobs.values.toList();
    for (final j in jobs) {
      j.stop('queued');
    }
    for (final j in jobs) {
      await j.ended;
    }
    _saveTimer?.cancel();
    _saveTimer = null;
    await save();
    client.close(force: true);
    cdn.close();
  }

  // ---------------- Android: mobile data ----------------

  static const _net = MethodChannel('javhub/net');

  static Future<bool> _androidMetered() async => await _net.invokeMethod<bool>('metered') ?? true;

  static Future<String> _defaultDir() async {
    final sep = Platform.pathSeparator;
    if (Platform.isAndroid) {
      // the app's own folder on the phone's storage (no permission asked; the phone's
      // file manager shows it under Android/data)
      final ext = await getExternalStorageDirectory();
      return '${(ext ?? await getApplicationSupportDirectory()).path}${sep}JavHub';
    }
    final dl = await getDownloadsDirectory();
    return '${(dl ?? await getApplicationSupportDirectory()).path}${sep}JavHub';
  }
}

/// A file name the file system takes (Windows' reserved characters out).
String safeName(String s) {
  var out = s.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').trim();
  out = out.replaceAll(RegExp(r'[. ]+$'), '');
  if (out.isEmpty) out = 'video';
  return out.length > 150 ? out.substring(0, 150) : out;
}

String _base(String path) {
  final p = path.replaceAll('\\', '/');
  final i = p.lastIndexOf('/');
  return i < 0 ? p : p.substring(i + 1);
}

/// Byte ranges [a, b), sorted and merged: what of a file is written.
class RangeSet {
  RangeSet([List<List<int>>? from]) {
    for (final r in from ?? const <List<int>>[]) {
      add(r[0], r[1]);
    }
  }

  final List<List<int>> ranges = [];

  int get total => ranges.fold(0, (s, r) => s + r[1] - r[0]);

  int get end => ranges.isEmpty ? 0 : ranges.last[1];

  void add(int a, int b) {
    if (b <= a) return;
    final out = <List<int>>[];
    var na = a, nb = b;
    var placed = false;
    for (final r in ranges) {
      if (r[1] < na) {
        out.add(r);
      } else if (r[0] > nb) {
        if (!placed) {
          out.add([na, nb]);
          placed = true;
        }
        out.add(r);
      } else {
        na = math.min(na, r[0]);
        nb = math.max(nb, r[1]);
      }
    }
    if (!placed) out.add([na, nb]);
    ranges
      ..clear()
      ..addAll(out);
  }

  /// Nothing past [n] (a file found shorter than noted).
  void clip(int n) {
    ranges.removeWhere((r) => r[0] >= n);
    if (ranges.isNotEmpty && ranges.last[1] > n) ranges.last[1] = n;
  }

  /// What of [0, size) is not in it.
  List<List<int>> missing(int size) {
    final out = <List<int>>[];
    var at = 0;
    for (final r in ranges) {
      if (at >= size) break;
      if (r[0] > at) out.add([at, math.min(r[0], size)]);
      at = math.max(at, r[1]);
    }
    if (at < size) out.add([at, size]);
    return out;
  }

  bool covers(int size) => missing(size).isEmpty;

  List<List<int>> toJson() => [for (final r in ranges) [r[0], r[1]]];
}

/// One video of a movie, downloaded (or on its way) to this device.
class LocalDownload {
  LocalDownload({
    required this.itemId,
    required this.part,
    required this.parts,
    required this.code,
    required this.title,
    required this.folder,
    required this.cloudPath,
    required this.file,
    required this.dir,
    required this.name,
    this.subs = const [],
    this.poster = false,
    this.size,
    RangeSet? done,
    this.status = 'queued',
    this.error = '',
    int? added,
  }) : done = done ?? RangeSet(),
       added = added ?? DateTime.now().millisecondsSinceEpoch;

  factory LocalDownload.fromJson(Map<String, dynamic> j) => LocalDownload(
    itemId: '${j['itemId'] ?? ''}',
    part: (j['part'] as num?)?.toInt() ?? 0,
    parts: (j['parts'] as num?)?.toInt() ?? 1,
    code: '${j['code'] ?? ''}',
    title: '${j['title'] ?? ''}',
    folder: '${j['folder'] ?? ''}',
    cloudPath: '${j['cloudPath'] ?? ''}',
    file: '${j['file'] ?? ''}',
    dir: '${j['dir'] ?? ''}',
    name: '${j['name'] ?? ''}',
    subs: [for (final s in (j['subs'] as List?) ?? const []) '$s'],
    poster: j['poster'] == true,
    size: (j['size'] as num?)?.toInt(),
    done: RangeSet([for (final r in (j['done'] as List?) ?? const []) [for (final x in r as List) (x as num).toInt()]]),
    status: '${j['status'] ?? 'queued'}',
    error: '${j['error'] ?? ''}',
    added: (j['added'] as num?)?.toInt(),
  );

  Map<String, dynamic> toJson() => {
    'itemId': itemId,
    'part': part,
    'parts': parts,
    'code': code,
    'title': title,
    'folder': folder,
    'cloudPath': cloudPath,
    'file': file,
    'dir': dir,
    'name': name,
    'subs': subs,
    'poster': poster,
    'size': size,
    'done': done.toJson(),
    'status': status,
    'error': error,
    'added': added,
  };

  final String itemId;
  final int part;
  final int parts;
  final String code;
  final String title;
  final String folder;

  /// The 115 file (its OpenList path); '' for a NAS movie.
  final String cloudPath;

  /// The video's name in the library item (a NAS movie's file on JavHub).
  final String file;
  final String dir;
  final String name;
  final List<String> subs;
  final bool poster;
  int? size;
  RangeSet done;

  /// queued / running / paused / done / failed.
  String status;
  String error;
  final int added;

  // live (not kept)
  int speed = 0;
  int conns = 0;
  String note = '';

  String get id => '$itemId#$part';
  bool get cloud => cloudPath.isNotEmpty;
  bool get isDone => status == 'done';
  bool get active => status == 'running' || status == 'queued';
  String get path => '$dir${Platform.pathSeparator}$name';
  String get partPath => '$path.jhpart';
  int get got => isDone ? (size ?? done.total) : done.total;
  double get progress => isDone ? 1 : (size == null || size == 0 ? 0 : (done.total / size!).clamp(0, 1));

  /// Seconds left at the speed now; 0 when not known.
  int get eta => speed <= 0 || size == null ? 0 : ((size! - done.total) / speed).ceil();
}

/// A stretch of the file one connection fetches: [pos, end), [end] lowered when
/// another connection takes its last part.
class _Piece {
  _Piece(this.pos, this.end) : from = pos;

  /// Where it began: all of [from, end) is its own while it runs (bytes arrived may
  /// not be written yet).
  final int from;
  int pos;
  int end;
}

class _Worker {
  _Worker(this.n);

  final int n;
  _Piece? piece;

  /// Drops the request on its way, or the answer coming (closing its connection).
  void Function()? cancel;
  CdnResponse? resp;

  /// Bytes in a second, over the last few seconds of this connection.
  double rate = 0;
  int bytes = 0;
  final samples = ListQueue<(int, int)>();
  int connAt = 0;
  int lastRestart = 0;
  bool restart = false;

  void drop() {
    resp?.abort();
    cancel?.call();
  }
}

class _Refused implements Exception {
  _Refused(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One file downloading.
class _Job {
  _Job(this.m, this.d);

  final DownloadManager m;
  final LocalDownload d;
  final _done = Completer<void>();
  final _watch = Stopwatch()..start();
  final workers = <_Worker>[];
  final pieces = <_Piece>[];
  final _samples = ListQueue<(int, int)>();
  final _rand = math.Random();

  bool stopped = false;
  String stopAs = 'paused';
  Object? fatal;
  RandomAccessFile? _raf;
  Future<void> _io = Future<void>.value();
  Uri? _link;
  int _linkGen = 0;
  Future<Uri>? _resolving;
  int? _resolvedSize;
  int _bytes = 0;
  int _live = 0;
  int _nextWorker = 0;
  int _pmtCap = 99;
  int _pmtUntil = 0;
  Completer<void> _wake = Completer<void>();

  Future<void> get ended => _done.future;

  int get _now => _watch.elapsedMilliseconds;

  void poke() {
    if (!_wake.isCompleted) _wake.complete();
  }

  void stop(String as) {
    if (stopped) return;
    stopped = true;
    stopAs = as;
    for (final w in workers) {
      w.drop();
    }
    poke();
  }

  int get target {
    var n = m._target(d);
    if (_now < _pmtUntil) n = math.min(n, _pmtCap);
    return n;
  }

  Future<void> run() async {
    try {
      await _open();
      while (!stopped && fatal == null) {
        if (d.done.covers(d.size!) && _live == 0) break;
        _ensureWorkers();
        d.note = target == 0 ? '正在播放这部影片：下载暂停' : '';
        await _wake.future.timeout(m.tick, onTimeout: () {});
        if (_wake.isCompleted) _wake = Completer<void>();
      }
      if (fatal != null || stopped) {
        stopped = true;
        for (final w in workers) {
          w.drop();
        }
      }
      while (_live > 0) {
        await _wake.future.timeout(const Duration(milliseconds: 200), onTimeout: () {});
        if (_wake.isCompleted) _wake = Completer<void>();
      }
      await _io;
      final complete = fatal == null && d.size != null && d.done.covers(d.size!);
      if (complete) {
        await _finish();
      } else if (fatal != null) {
        d
          ..status = 'failed'
          ..error = _say(fatal!);
      } else {
        d.status = stopAs == 'removed' ? 'paused' : stopAs;
      }
    } catch (e) {
      d
        ..status = stopped ? (stopAs == 'removed' ? 'paused' : stopAs) : 'failed'
        ..error = stopped ? '' : _say(e);
    } finally {
      try {
        await _raf?.close();
      } catch (_) {}
      _raf = null;
      d
        ..speed = 0
        ..conns = 0
        ..note = '';
      if (!_done.isCompleted) _done.complete();
    }
  }

  String _say(Object e) {
    if (e is FileSystemException) return '无法写入文件（磁盘满了或没有权限）：${e.osError?.message ?? e.message}';
    if (e is _Refused) return e.message;
    if (e is SocketException || e is TimeoutException || e is HttpException) return '网络中断，重试多次仍失败：$e';
    return '$e';
  }

  // ---------------- the file ----------------

  Future<void> _open() async {
    await Directory(d.dir).create(recursive: true);
    await _getLink();
    var size = _resolvedSize;
    size ??= await _probeSize();
    if (size == null || size <= 0) throw _Refused('无法得知文件大小');
    final f = File(d.partPath);
    var reset = false;
    if (d.size != null && d.size != size) reset = true; // (the file changed on the server)
    if (!f.existsSync() && d.done.total > 0) reset = true;
    d.size = size;
    final raf = await f.open(mode: FileMode.append);
    _raf = raf;
    if (reset) {
      d.done = RangeSet();
      await raf.truncate(0);
    } else {
      d.done.clip(await raf.length());
    }
  }

  Future<void> _write(int at, Uint8List bytes) {
    final f = _io.then((_) async {
      final raf = _raf!;
      await raf.setPosition(at);
      await raf.writeFrom(bytes);
    });
    _io = f.catchError((_) {});
    return f;
  }

  Future<void> _finish() async {
    final raf = _raf!;
    await raf.flush();
    await raf.close();
    _raf = null;
    final out = File(d.path);
    if (out.existsSync()) await out.delete();
    await File(d.partPath).rename(d.path);
    d
      ..status = 'done'
      ..error = '';
    if (d.part == 0) await _extras();
  }

  /// The subtitles and the poster (small; a failure leaves them out).
  Future<void> _extras() async {
    final want = <(String, Uri)>[
      for (final s in d.subs) (_base(s), m.mediaOf(d, s, null)),
      if (d.poster) ('poster.jpg', m.mediaOf(d, 'poster.jpg', null)),
    ];
    for (final (name, uri) in want) {
      try {
        final req = await m.client.getUrl(uri);
        m.headers().forEach(req.headers.set);
        final resp = await req.close().timeout(const Duration(seconds: 30));
        if (resp.statusCode != 200) {
          await resp.drain<void>();
          continue;
        }
        final b = BytesBuilder(copy: false);
        await for (final c in resp.timeout(const Duration(seconds: 30))) {
          b.add(c);
        }
        await File('${d.dir}${Platform.pathSeparator}$name').writeAsBytes(b.takeBytes());
      } catch (_) {}
    }
  }

  // ---------------- the link ----------------

  Future<Uri> _getLink({bool fresh = false, int? gen}) {
    final kept = _link;
    if (kept != null && (!fresh || (gen != null && gen != _linkGen))) return Future.value(kept);
    return _resolving ??= _resolve(fresh).whenComplete(() => _resolving = null);
  }

  Future<Uri> _resolve(bool fresh) async {
    final origin = m.originOf(d);
    if (!d.cloud) {
      _link = origin;
      _linkGen++;
      return origin;
    }
    final req = await m.client.getUrl(origin);
    req.followRedirects = false;
    m.headers().forEach(req.headers.set);
    req.headers
      ..set(HttpHeaders.userAgentHeader, DownloadManager.userAgent)
      ..set(HttpHeaders.rangeHeader, 'bytes=0-0')
      ..set('X-Jav-Resolve', '1');
    if (fresh) req.headers.set('X-Jav-Fresh', '1');
    final resp = await req.close().timeout(const Duration(seconds: 30));
    final location = resp.headers.value(HttpHeaders.locationHeader);
    final size = int.tryParse(resp.headers.value('X-Jav-Size') ?? '');
    await resp.drain<void>().catchError((_) {});
    if (!resp.isRedirect || location == null) {
      throw _Refused(resp.statusCode == 401 ? '登录已失效，请重新登录' : 'JavHub 没有给出网盘链接（HTTP ${resp.statusCode}）');
    }
    if (size != null && size > 0) _resolvedSize = size;
    final link = origin.resolve(location);
    _link = link;
    _linkGen++;
    return link;
  }

  Map<String, String> _headersFor() => d.cloud ? const {} : m.headers();

  Future<int?> _probeSize() async {
    for (var i = 0; i < 3; i++) {
      try {
        final req = await m.client.getUrl(await _getLink());
        _headersFor().forEach(req.headers.set);
        req.headers
          ..set(HttpHeaders.userAgentHeader, DownloadManager.userAgent)
          ..set(HttpHeaders.rangeHeader, 'bytes=0-0');
        final resp = await req.close().timeout(const Duration(seconds: 30));
        final total = RegExp(r'/(\d+)$').firstMatch(resp.headers.value('content-range') ?? '');
        final len = resp.contentLength;
        final status = resp.statusCode;
        await resp.drain<void>().catchError((_) {});
        if (total != null) return int.parse(total[1]!);
        if (status == 200 && len > 0) return len;
        if (status == 403 || status == 404 || status == 410) {
          await _getLink(fresh: true, gen: _linkGen);
          continue;
        }
        throw _Refused('无法读取文件（HTTP $status）');
      } on _Refused {
        rethrow;
      } catch (_) {
        if (i == 2) rethrow;
        await Future<void>.delayed(m.retryBase * (i + 1));
      }
    }
    return null;
  }

  // ---------------- connections ----------------

  void _ensureWorkers() {
    final want = target;
    while (_live < want && !stopped && fatal == null && _hasWork()) {
      final w = _Worker(_nextWorker++);
      workers.add(w);
      _live++;
      unawaited(_work(w));
    }
  }

  bool _hasWork() => _freeGap() != null || _stealable() != null;

  /// The first stretch nobody has and that is not written yet.
  List<int>? _freeGap() {
    final taken = RangeSet(d.done.ranges.map((r) => [r[0], r[1]]).toList());
    for (final p in pieces) {
      taken.add(p.from, p.end);
    }
    final gaps = taken.missing(d.size!);
    return gaps.isEmpty ? null : gaps.first;
  }

  _Piece? _stealable() {
    _Piece? best;
    for (final p in pieces) {
      final left = p.end - p.pos;
      if (left >= 2 * m.minSteal + m.flushBytes && (best == null || left > best.end - best.pos)) best = p;
    }
    return best;
  }

  /// What [w] fetches next: the next stretch in order, as long as ~12 s on its
  /// connection; with none left, the second half of the longest one running.
  _Piece? _next(_Worker w) {
    final gap = _freeGap();
    if (gap != null) {
      var len = w.rate > 0 ? (w.rate * 12).round() : m.minPiece * 2;
      len = len.clamp(m.minPiece, m.maxPiece);
      return _Piece(gap[0], math.min(gap[1], gap[0] + len));
    }
    final victim = _stealable();
    if (victim == null) return null;
    final left = victim.end - victim.pos;
    var mid = victim.pos + left ~/ 2;
    mid -= mid % 65536;
    if (mid <= victim.pos + m.minSteal) return null;
    final p = _Piece(mid, victim.end);
    victim.end = mid;
    return p;
  }

  Future<void> _work(_Worker w) async {
    try {
      while (!stopped && fatal == null) {
        if (_live > target) return; // (fewer connections wanted now)
        final p = _next(w);
        if (p == null) return;
        w.piece = p;
        pieces.add(p);
        try {
          await _fetch(w, p);
        } finally {
          pieces.remove(p);
          w.piece = null;
        }
      }
    } catch (e) {
      if (!stopped) fatal ??= e;
    } finally {
      _live--;
      workers.remove(w);
      poke();
    }
  }

  Future<void> _fetch(_Worker w, _Piece p) async {
    var failures = 0;
    var renewed = 0;
    var refusals = 0;
    var redirects = 0;
    while (p.pos < p.end && !stopped && fatal == null) {
      if (_live > target) return;
      final link = await _getLink();
      final gen = _linkGen;
      final CdnResponse resp;
      final asked = p.end;
      try {
        resp = await m.cdn.get(link, p.pos, asked - 1, DownloadManager.userAgent, headers: _headersFor(),
            onConn: (cancel, warm, rate) {
          w.cancel = cancel;
          if (stopped) cancel();
          return asked - 1;
        });
        w.resp = resp;
      } catch (e) {
        w.cancel = null;
        if (stopped) return;
        await _backoff(++failures, e);
        continue;
      }
      final st = resp.status;
      if (st == HttpStatus.partialContent || (st == HttpStatus.ok && p.pos == 0)) {
        if (st == HttpStatus.partialContent) {
          final at = RegExp(r'bytes (\d+)-').firstMatch(resp.header('content-range') ?? '');
          if (at == null || int.parse(at[1]!) != p.pos) {
            resp.abort();
            throw _Refused('服务器返回的数据位置不对');
          }
        }
        w
          ..connAt = _now
          ..restart = false
          ..samples.clear()
          ..rate = 0;
        refusals = 0;
        try {
          await _read(w, p, resp, asked);
          failures = 0;
        } on FileSystemException {
          rethrow;
        } catch (e) {
          if (stopped) return;
          await _backoff(++failures, e);
        } finally {
          w
            ..resp = null
            ..cancel = null;
        }
        continue;
      }
      w
        ..resp = null
        ..cancel = null;
      if (st == HttpStatus.ok) {
        resp.abort();
        throw _Refused('服务器不支持分段下载');
      }
      final location = resp.header('location');
      if (st >= 300 && st < 400 && location != null && ++redirects <= 5) {
        resp.abort();
        if (gen == _linkGen) {
          _link = link.resolve(location);
          _linkGen++;
        }
        continue;
      }
      final body = await resp.text().timeout(const Duration(seconds: 10), onTimeout: () {
        resp.abort();
        return '';
      }).catchError((_) => '');
      if (st == HttpStatus.forbidden && body.contains('pmt')) {
        // 115 counts more requests on this file than it allows (a player at this
        // address, or a request it has not let go of yet): one connection fewer for a
        // minute, and this one waits
        if (_live > 1) {
          _pmtCap = _live - 1;
          _pmtUntil = _now + 60000;
        }
        if (++refusals > 60) throw _Refused('115 一直拒绝这个文件的连接（同时下载或播放太多）');
        await _sleep(Duration(milliseconds: 1000 + _rand.nextInt(2000)));
        continue;
      }
      if ((st == HttpStatus.forbidden || st == HttpStatus.notFound || st == HttpStatus.gone) && d.cloud && renewed < 3) {
        renewed++; // the signed link expired: a fresh one
        await _getLink(fresh: true, gen: gen);
        continue;
      }
      if (st == HttpStatus.unauthorized) throw _Refused('登录已失效，请重新登录');
      if (st >= 500 || st == HttpStatus.tooManyRequests || st == HttpStatus.forbidden) {
        await _backoff(++failures, HttpException('HTTP $st'));
        continue;
      }
      throw _Refused('下载失败（HTTP $st）');
    }
  }

  Future<void> _backoff(int failures, Object e) async {
    if (e is FileSystemException) throw e;
    if (failures > 8) throw e;
    await _sleep(m.retryBase * math.min(30, 1 << (failures - 1)));
  }

  Future<void> _sleep(Duration t) async {
    final until = _now + t.inMilliseconds;
    while (!stopped && _now < until) {
      await Future<void>.delayed(Duration(milliseconds: math.min(250, until - _now)));
    }
  }

  /// Bytes on their way to the file (not written yet), all connections.
  int _unwritten = 0;

  /// The answer's bytes into the file, in [DownloadManager.flushBytes] writes,
  /// each noted when written ([_Piece.pos] is where the bytes arrived to; when this
  /// ends, all of them are written). Ends at the piece's end (which may have come
  /// nearer: the rest of the answer is dropped with its connection), on a stop, or
  /// when the connection is to be replaced.
  Future<void> _read(_Worker w, _Piece p, CdnResponse resp, int asked) async {
    final buf = BytesBuilder(copy: false);
    var at = p.pos;
    var bufAt = at;
    Object? writeError;
    void flush() {
      if (buf.isEmpty) return;
      final n = buf.length, from = bufAt;
      final bytes = buf.takeBytes();
      bufAt += n;
      _unwritten += n;
      unawaited(_write(from, bytes).then((_) => d.done.add(from, from + n), onError: (Object e) => writeError ??= e).whenComplete(() => _unwritten -= n));
    }

    try {
      await resp.body((chunk) {
        if (stopped || w.restart || _live > target || writeError != null) return false;
        final room = p.end - at;
        if (room <= 0) return false;
        final data = chunk.length > room ? Uint8List.sublistView(chunk, 0, room) : chunk;
        buf.add(data);
        at += data.length;
        p.pos = at;
        _bytes += data.length;
        w.bytes += data.length;
        if (buf.length >= m.flushBytes) flush();
        // the piece's end: the answer ends here too, unless its last part went to another
        // connection (then the rest is dropped); a disk behind the network: a breath
        if (at >= p.end) return p.end == asked;
        return _unwritten < 64 << 20;
      });
    } finally {
      flush();
      await _io;
    }
    if (writeError != null) throw writeError!;
    if (at < p.end && !stopped && !w.restart && _live <= target) throw const SocketException('连接中断');
  }

  // ---------------- every second ----------------

  void onTick() {
    final now = _now;
    _samples.addLast((now, _bytes));
    while (_samples.length > 2 && now - _samples.first.$1 > 5000) {
      _samples.removeFirst();
    }
    final first = _samples.first;
    d.speed = now > first.$1 ? ((_bytes - first.$2) * 1000 / (now - first.$1)).round() : 0;
    d.conns = _live;
    var best = 0.0;
    for (final w in workers) {
      w.samples.addLast((now, w.bytes));
      while (w.samples.length > 2 && now - w.samples.first.$1 > 8000) {
        w.samples.removeFirst();
      }
      final f = w.samples.first;
      w.rate = now > f.$1 ? (w.bytes - f.$2) * 1000 / (now - f.$1) : 0;
      best = math.max(best, w.rate);
    }
    // a connection much slower than the best one (115's stay as they are): a new one
    if (workers.length >= 2) {
      for (final w in workers) {
        final p = w.piece;
        if (p == null || w.restart || w.resp == null) continue;
        if (now - w.connAt < 10000 || now - w.lastRestart < 30000) continue;
        if (p.end - p.pos < 16 << 20) continue;
        if (w.rate < best * 0.4) {
          w
            ..restart = true
            ..lastRestart = now;
        }
      }
    }
    poke();
  }
}
