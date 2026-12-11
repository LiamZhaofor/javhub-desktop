import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:javhub_desktop/downloads.dart';
import 'package:javhub_desktop/models.dart';

/// A fake JavHub (its 115 route answers with a CDN link) and a fake CDN that keeps
/// 115's rule: 2 requests on a file at a time, a third refused with 403 "pmt".
class FakeCdn {
  FakeCdn(this.data, {this.rate = 4 << 20});

  final Uint8List data;
  int rate; // bytes per second per connection
  late HttpServer server;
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
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest r) async {
    final res = r.response;
    if (r.uri.path.startsWith('/play/ol/')) {
      resolves++;
      if (r.headers.value('X-Jav-Resolve') != '1' || r.headers.value('cookie') != 'jh=test') {
        res.statusCode = 400;
        await res.close();
        return;
      }
      if (r.headers.value('X-Jav-Fresh') == '1') sig++;
      res.statusCode = 302;
      res.headers
        ..set('Location', '$base/cdn/file?sig=$sig')
        ..set('X-Jav-Size', '${data.length}');
      await res.close();
      return;
    }
    if (r.uri.path == '/media/item1/sub.srt') {
      res.write('1\n00:00:01,000 --> 00:00:02,000\nhi\n');
      await res.close();
      return;
    }
    if (r.uri.path != '/cdn/file') {
      res.statusCode = 404;
      await res.close();
      return;
    }
    if (r.headers.value('cookie') != null) {
      res.statusCode = 400; // (JavHub's login never goes to the CDN)
      await res.close();
      return;
    }
    if (r.uri.queryParameters['sig'] != '$sig') {
      expiredAnswers++;
      res.statusCode = 403;
      res.write('expired');
      await res.close();
      return;
    }
    if (live + held >= 2) {
      pmt++;
      res.statusCode = 403;
      res.write('{"state":false,"msg":"pmt"}');
      await res.close();
      return;
    }
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(r.headers.value('range') ?? '');
    final a = int.parse(m![1]!);
    final b = m[2]!.isEmpty ? data.length - 1 : math.min(int.parse(m[2]!), data.length - 1);
    ranges.add('$a-$b');
    live++;
    maxLive = math.max(maxLive, live);
    try {
      res.statusCode = 206;
      res.headers
        ..set('Content-Range', 'bytes $a-$b/${data.length}')
        ..contentLength = b - a + 1;
      const step = 64 << 10;
      for (var at = a; at <= b; at += step) {
        final end = math.min(b + 1, at + step);
        res.add(Uint8List.sublistView(data, at, end));
        served += end - at;
        await res.flush();
        await Future<void>.delayed(Duration(microseconds: (step * 1e6 / rate).round()));
      }
      await res.close();
    } catch (_) {
      // the downloader hung up
    } finally {
      live--;
    }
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
  readTimeout: const Duration(seconds: 5),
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
      expect(cdn.served, cdn.data.length); // nothing fetched twice
      expect(m.localPath('item1', 0), d.path);
      expect(m.localSubs('item1').keys, ['sub.srt']);
    } finally {
      await m.shutdown();
      await cdn.server.close(force: true);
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
      await cdn.server.close(force: true);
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
      final again = cdn.ranges.skip(asked).map((r) {
        final ab = r.split('-').map(int.parse).toList();
        return ab[1] - ab[0] + 1;
      }).fold(0, (a, b) => a + b);
      expect(again, lessThanOrEqualTo(cdn.data.length - had));
    } finally {
      await m.shutdown();
      await cdn.server.close(force: true);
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
      await cdn.server.close(force: true);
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
      await cdn.server.close(force: true);
      await tmp.delete(recursive: true);
    }
  });
}
