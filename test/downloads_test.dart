import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:javhub_desktop/downloads.dart';
import 'package:javhub_desktop/models.dart';

/// A fake JavHub (its 115 route answers with a CDN link) and a fake CDN that keeps
/// 115's rule: 2 requests on a file at a time, a third refused with 403 "pmt"; a
/// request stops counting the moment its connection closes. (On raw sockets: dart:io's
/// HttpServer does not notice a client gone while the kernel's buffers take its writes.)
class FakeCdn {
  FakeCdn(this.data, {this.rate = 4 << 20});

  final Uint8List data;
  int rate; // bytes per second per connection
  late ServerSocket server;
  int live = 0;
  int maxLive = 0;
  int served = 0;
  int pmt = 0;
  int sig = 1;
  int expiredAnswers = 0;
  int resolves = 0;
  int held = 0; // slots another player holds
  final ranges = <String>[];

  String get base => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_conn);
  }

  void _conn(Socket s) {
    final buf = <int>[];
    var closed = false;
    var busy = false;
    late StreamSubscription<Uint8List> sub;

    void answer(int status, Map<String, String> headers, [List<int> body = const []]) {
      final h = StringBuffer('HTTP/1.1 $status X\r\n');
      headers.forEach((k, v) => h.write('$k: $v\r\n'));
      h.write('Content-Length: ${body.length}\r\n\r\n');
      s.add(latin1.encode(h.toString()));
      if (body.isNotEmpty) s.add(body);
    }

    Future<void> handle(String head) async {
      final lines = head.split('\r\n');
      final target = Uri.parse(lines.first.split(' ')[1]);
      final hs = <String, String>{};
      for (final l in lines.skip(1)) {
        final i = l.indexOf(':');
        if (i > 0) hs[l.substring(0, i).trim().toLowerCase()] = l.substring(i + 1).trim();
      }
      if (target.path.startsWith('/play/ol/')) {
        resolves++;
        if (hs['x-jav-resolve'] != '1' || hs['cookie'] != 'jh=test') return answer(400, {});
        if (hs['x-jav-fresh'] == '1') sig++;
        return answer(302, {'Location': '$base/cdn/file?sig=$sig', 'X-Jav-Size': '${data.length}'});
      }
      if (target.path == '/media/item1/sub.srt') return answer(200, {}, utf8.encode('1\n00:00:01,000 --> 00:00:02,000\nhi\n'));
      if (target.path != '/cdn/file') return answer(404, {});
      if (hs['cookie'] != null) return answer(400, {}); // (JavHub's login never goes to the CDN)
      if (target.queryParameters['sig'] != '$sig') {
        expiredAnswers++;
        return answer(403, {}, utf8.encode('expired'));
      }
      if (live + held >= 2) {
        pmt++;
        return answer(403, {}, utf8.encode('{"state":false,"msg":"pmt"}'));
      }
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(hs['range'] ?? '');
      final a = int.parse(m![1]!);
      final b = m[2]!.isEmpty ? data.length - 1 : math.min(int.parse(m[2]!), data.length - 1);
      ranges.add('$a-$b');
      live++;
      maxLive = math.max(maxLive, live);
      var counted = true;
      void release() {
        if (counted) {
          counted = false;
          live--;
        }
      }

      sub.onDone(() {
        closed = true;
        release();
      });
      try {
        s.add(latin1.encode('HTTP/1.1 206 X\r\nContent-Range: bytes $a-$b/${data.length}\r\nContent-Length: ${b - a + 1}\r\n\r\n'));
        const step = 64 << 10;
        for (var at = a; at <= b && !closed; at += step) {
          final end = math.min(b + 1, at + step);
          s.add(Uint8List.sublistView(data, at, end));
          served += end - at;
          await s.flush();
          await Future<void>.delayed(Duration(microseconds: (step * 1e6 / rate).round()));
        }
      } catch (_) {
        // the downloader hung up
      } finally {
        release();
      }
    }

    Future<void> pump() async {
      if (busy) return;
      busy = true;
      try {
        while (!closed) {
          final text = latin1.decode(buf, allowInvalid: true);
          final end = text.indexOf('\r\n\r\n');
          if (end < 0) break;
          buf.removeRange(0, end + 4);
          await handle(text.substring(0, end));
        }
      } finally {
        busy = false;
      }
    }

    sub = s.listen((d) {
      buf.addAll(d);
      unawaited(pump());
    }, onError: (_) => closed = true, onDone: () => closed = true);
    unawaited(s.done.then((_) {}, onError: (_) {}));
  }
}

Uint8List _data(int n) {
  final r = math.Random(7);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

LibraryItem _item({bool cloud = true}) => LibraryItem(
  id: 'item1',
  code: 'TEST-001',
  folder: 'TEST-001 测试',
  videos: const ['TEST-001.mp4'],
  sources: cloud ? const ['/115/movies/TEST-001.mp4'] : const [],
  subs: const ['sub.srt'],
  cloud: cloud,
);

DownloadManager _manager(FakeCdn cdn, Directory tmp) => DownloadManager(
  storeFile: () async => File('${tmp.path}/downloads.json'),
  originOf: (d) => d.cloud ? Uri.parse('${cdn.base}/play/ol${d.cloudPath}') : Uri.parse('${cdn.base}/cdn/file?sig=${cdn.sig}'),
  mediaOf: (d, name, w) => Uri.parse('${cdn.base}/media/${d.itemId}/$name'),
  headers: () => const {'Cookie': 'jh=test'},
  defaultDir: () async => '${tmp.path}/out',
  minPiece: 256 << 10,
  maxPiece: 1 << 20,
  flushBytes: 64 << 10,
  minSteal: 128 << 10,
  tick: const Duration(milliseconds: 100),
  retryBase: const Duration(milliseconds: 50),
);

Future<void> _until(bool Function() ok, {Duration max = const Duration(seconds: 30)}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  test('ranges written: merged, what is missing', () {
    final s = RangeSet()
      ..add(10, 20)
      ..add(30, 40)
      ..add(20, 30)
      ..add(50, 60);
    expect(s.toJson(), [
      [10, 40],
      [50, 60],
    ]);
    expect(s.total, 40);
    expect(s.missing(70), [
      [0, 10],
      [40, 50],
      [60, 70],
    ]);
    s.clip(55);
    expect(s.toJson().last, [50, 55]);
    expect((RangeSet()..add(0, 100)).covers(100), isTrue);
    expect(safeName('a<b>:c?.  '), 'a_b__c_');
  });

  test('a 115 file: 2 connections at most, the whole file, its subtitles', () async {
    final tmp = await Directory.systemTemp.createTemp('jhdl');
    final cdn = FakeCdn(_data(3 << 20), rate: 3 << 20);
    await cdn.start();
    final m = _manager(cdn, tmp)..connections = 6;
    try {
      await m.start();
      expect(await m.add(_item()), 1);
      final d = m.items.single;
      await _until(() => d.isDone || d.status == 'failed');
      expect(d.status, 'done', reason: d.error);
      expect(await File(d.path).readAsBytes(), cdn.data);
      expect(File(d.partPath).existsSync(), isFalse);
      expect(cdn.maxLive, 2); // (both of 115's slots used, never a third)
      expect(cdn.pmt, 0);
      // nothing fetched twice (but what was on its way when a connection that gave
      // its last part to the other one was dropped)
      expect(cdn.served, lessThan(cdn.data.length + (1 << 20)));
      expect(m.localPath('item1', 0), d.path);
      expect(m.localSubs('item1').keys, ['sub.srt']);
    } finally {
      await m.shutdown();
      await cdn.server.close();
      await tmp.delete(recursive: true);
    }
  });

  test('a player holding a slot, an expired link: the download makes do and ends whole', () async {
    final tmp = await Directory.systemTemp.createTemp('jhdl');
    final cdn = FakeCdn(_data(2 << 20), rate: 4 << 20)..held = 1;
    await cdn.start();
    final m = _manager(cdn, tmp);
    try {
      await m.start();
      await m.add(_item());
      final d = m.items.single;
      await _until(() => d.done.total > 300 << 10);
      cdn.sig++; // the link the downloader has expires
      cdn.held = 0;
      await _until(() => d.isDone || d.status == 'failed');
      expect(d.status, 'done', reason: d.error);
      expect(await File(d.path).readAsBytes(), cdn.data);
      expect(cdn.pmt, greaterThan(0));
      expect(cdn.expiredAnswers, greaterThan(0));
      expect(cdn.resolves, greaterThanOrEqualTo(2));
    } finally {
      await m.shutdown();
      await cdn.server.close();
      await tmp.delete(recursive: true);
    }
  });

  test('stopped half way (the app closed): goes on from what it has', () async {
    final tmp = await Directory.systemTemp.createTemp('jhdl');
    final cdn = FakeCdn(_data(3 << 20), rate: 2 << 20);
    await cdn.start();
    var m = _manager(cdn, tmp);
    try {
      await m.start();
      await m.add(_item());
      await _until(() => m.items.single.done.total > 1 << 20);
      await m.shutdown(); // (as the app closing)
      final had = m.items.single.done.total;
      expect(had, lessThan(cdn.data.length));
      final asked = cdn.ranges.length;

      m = _manager(cdn, tmp);
      await m.start();
      final d = m.items.single;
      expect(d.done.total, had);
      await _until(() => d.isDone || d.status == 'failed');
      expect(d.status, 'done', reason: d.error);
      expect(await File(d.path).readAsBytes(), cdn.data);
      // only what was missing was asked for again
      final again = RangeSet();
      for (final r in cdn.ranges.skip(asked)) {
        final ab = r.split('-').map(int.parse).toList();
        again.add(ab[0], ab[1] + 1);
      }
      expect(again.total, lessThanOrEqualTo(cdn.data.length - had));
    } finally {
      await m.shutdown();
      await cdn.server.close();
      await tmp.delete(recursive: true);
    }
  });

  test('paused and resumed; a movie playing pauses its own 115 download', () async {
    final tmp = await Directory.systemTemp.createTemp('jhdl');
    final cdn = FakeCdn(_data(2 << 20), rate: 2 << 20);
    await cdn.start();
    final m = _manager(cdn, tmp);
    try {
      await m.start();
      await m.add(_item());
      final d = m.items.single;
      await _until(() => d.done.total > 200 << 10);
      m.pause(d.id);
      await _until(() => d.status == 'paused');
      final at = d.done.total;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(d.done.total, at);
      m.playing('item1', true);
      m.resume(d.id);
      await _until(() => d.status == 'running');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(cdn.live, 0); // (its slots are the player's)
      m.playing('item1', false);
      await _until(() => d.isDone || d.status == 'failed');
      expect(await File(d.path).readAsBytes(), cdn.data);
    } finally {
      await m.shutdown();
      await cdn.server.close();
      await tmp.delete(recursive: true);
    }
  });

  test('removed: its files go too', () async {
    final tmp = await Directory.systemTemp.createTemp('jhdl');
    final cdn = FakeCdn(_data(1 << 20), rate: 1 << 20);
    await cdn.start();
    final m = _manager(cdn, tmp);
    try {
      await m.start();
      await m.add(_item());
      final d = m.items.single;
      await _until(() => d.done.total > 100 << 10);
      await m.remove(d.id);
      expect(m.items, isEmpty);
      expect(File(d.partPath).existsSync(), isFalse);
      expect(Directory(d.dir).existsSync(), isFalse);
    } finally {
      await m.shutdown();
      await cdn.server.close();
      await tmp.delete(recursive: true);
    }
  });
}
