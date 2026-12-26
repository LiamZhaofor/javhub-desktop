import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:javhub_desktop/cast/cast_session.dart';
import 'package:javhub_desktop/cast/dlna.dart';
import 'package:javhub_desktop/models.dart';

/// A TV (a DLNA renderer): answers an M-SEARCH, has a description, takes SOAP commands.
/// Its clock runs [speed] times as fast as the wall's while it plays.
class FakeTv {
  late RawDatagramSocket udp;
  late HttpServer http;
  late int httpPort; // (kept: the server may be gone, the answers not)
  final actions = <String>[];
  String uri = '';
  String meta = '';
  String state = 'NO_MEDIA_PRESENT';
  Duration pos = Duration.zero;
  DateTime? playingSince;
  double speed = 100;
  String refuse = ''; // an action answered with a UPnP error
  bool renderer = true; // false: it answers, but can't be sent a movie (a router, a TV that only mirrors)
  int searches = 0;

  Duration get now => playingSince == null ? pos : pos + DateTime.now().difference(playingSince!) * speed;

  Future<void> start() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpPort = http.port;
    http.listen(_http);
    udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    udp.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d; (d = udp.receive()) != null;) {
        final msg = latin1.decode(d!.data);
        if (!msg.startsWith('M-SEARCH')) continue;
        searches++;
        final st = RegExp(r'ST: (.+)\r\n').firstMatch(msg)![1];
        unawaited(_answer(
          latin1.encode('HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nEXT:\r\n'
              'LOCATION: http://127.0.0.1:$httpPort/dev/desc.xml\r\nST: $st\r\nUSN: uuid:tv-1::$st\r\n\r\n'),
          d.address,
          d.port,
        ));
      }
    });
  }

  // (one datagram at a time on Windows: tried until it goes)
  Future<void> _answer(List<int> bytes, InternetAddress to, int port) async {
    for (var i = 0; i < 40 && udp.send(bytes, to, port) == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> close() async {
    udp.close();
    await http.close(force: true);
  }

  void _freeze() {
    pos = now;
    playingSince = null;
  }

  Future<void> _http(HttpRequest r) async {
    final res = r.response;
    if (r.method == 'GET' && r.uri.path == '/dev/desc.xml') {
      res.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
      res.write('''<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major></specVersion>
<device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
<friendlyName>客厅的电视 &amp; 盒子</friendlyName><manufacturer>Fake</manufacturer><modelName>TV 1</modelName>
<UDN>uuid:tv-1</UDN><serviceList>
<service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType><controlURL>RC/control</controlURL></service>
${renderer ? '''<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
<controlURL>AVTransport/control</controlURL><eventSubURL>AVTransport/event</eventSubURL></service>''' : ''}
</serviceList></device></root>''');
      await res.close();
      return;
    }
    if (r.method != 'POST' || r.uri.path != '/dev/AVTransport/control') {
      res.statusCode = 404;
      await res.close();
      return;
    }
    final body = await utf8.decodeStream(r);
    final action = RegExp(r'#(\w+)"').firstMatch(r.headers.value('soapaction') ?? '')![1]!;
    actions.add(action);
    String arg(String n) => xmlUnescape(RegExp('<$n>([\\s\\S]*?)</$n>').firstMatch(body)?[1] ?? '');
    if (refuse == action) {
      res.statusCode = 500;
      res.write('<s:Envelope><s:Body><s:Fault><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">'
          '<errorCode>701</errorCode><errorDescription>Transition not available</errorDescription></UPnPError></detail></s:Fault></s:Body></s:Envelope>');
      await res.close();
      return;
    }
    var out = '';
    switch (action) {
      case 'SetAVTransportURI':
        uri = arg('CurrentURI');
        meta = arg('CurrentURIMetaData');
        _freeze();
        pos = Duration.zero;
        state = 'STOPPED';
      case 'Play':
        state = 'PLAYING';
        playingSince = DateTime.now();
      case 'Pause':
        _freeze();
        state = 'PAUSED_PLAYBACK';
      case 'Stop':
        _freeze();
        state = state == 'NO_MEDIA_PRESENT' ? state : 'STOPPED';
      case 'Seek':
        final t = parseDlnaTime(arg('Target'))!;
        final was = playingSince != null;
        pos = t;
        playingSince = was ? DateTime.now() : null;
      case 'GetPositionInfo':
        out = '<Track>1</Track><TrackDuration>2:00:00</TrackDuration><RelTime>${dlnaTime(now)}</RelTime>';
      case 'GetTransportInfo':
        out = '<CurrentTransportState>$state</CurrentTransportState><CurrentTransportStatus>OK</CurrentTransportStatus>';
    }
    res.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
    res.write('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
        '<u:${action}Response xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">$out</u:${action}Response></s:Body></s:Envelope>');
    await res.close();
  }
}

Future<void> _until(bool Function() ok, {Duration max = const Duration(seconds: 10)}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test('DLNA helpers: times, XML, SSDP answers, addresses', () {
    expect(parseDlnaTime('1:02:03'), const Duration(hours: 1, minutes: 2, seconds: 3));
    expect(parseDlnaTime('00:00:05.500'), const Duration(seconds: 5, milliseconds: 500));
    expect(parseDlnaTime('NOT_IMPLEMENTED'), isNull);
    expect(dlnaTime(const Duration(hours: 1, minutes: 5, seconds: 7)), '01:05:07');
    expect(xmlUnescape('a &amp; b &lt;c&gt; &#20013;&#x6587;'), 'a & b <c> 中文');
    expect(ssdpLocation('HTTP/1.1 200 OK\r\nLocation: http://192.168.1.5:49152/d.xml\r\nST: x\r\n\r\n'), 'http://192.168.1.5:49152/d.xml');
    expect(ssdpLocation('M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n\r\n'), isNull);
    expect(isPrivateIPv4('192.168.31.5') && isPrivateIPv4('10.1.2.3') && isPrivateIPv4('172.20.0.1'), isTrue);
    // (a VPN's TUN, Tailscale, the internet: no TVs there)
    expect(isPrivateIPv4('198.18.0.1') || isPrivateIPv4('100.101.1.2') || isPrivateIPv4('8.8.8.8'), isFalse);
    expect(videoMime('/115/x/ABC-123.mkv'), 'video/x-matroska');
    expect(videoMime('ABC-123.MP4'), 'video/mp4');
    final didl = didlLite(url: 'http://h/s/x?a=1&b=2', title: 'ABC-123 <测试>', mime: 'video/mp4', subtitle: 'http://h/s/sub.srt');
    expect(didl, contains('<dc:title>ABC-123 &lt;测试&gt;</dc:title>'));
    expect(didl, contains('>http://h/s/x?a=1&amp;b=2</res>'));
    expect(didl, contains('sec:type="srt">http://h/s/sub.srt</sec:CaptionInfoEx>'));
    // JavHub's link, on the address this device uses (at home: the home network's)
    expect(CastSession.onBase('http://javhub.example/s/ab12/ol/115/a%20b.mp4', 'http://192.168.31.11:8930/'),
        'http://192.168.31.11:8930/s/ab12/ol/115/a%20b.mp4');
  });

  test('the search says what answered: a device that only mirrors is no TV to send a movie to', () async {
    final tv = FakeTv()..renderer = false;
    await tv.start();
    try {
      final d = await discover(nets: [IoDlnaNet(targets: [InternetAddress.loopbackIPv4], port: tv.udp.port)], timeout: const Duration(milliseconds: 500));
      expect(d.devices, isEmpty);
      expect(d.responders, 1);
      expect(d.others, 1);
      expect(d.unreachable, 0);
      // gone before its description is read: an answer, but no TV reached
      tv.renderer = true;
      await tv.http.close(force: true);
      final d2 = await discover(nets: [IoDlnaNet(targets: [InternetAddress.loopbackIPv4], port: tv.udp.port)], timeout: const Duration(milliseconds: 300));
      expect(d2.devices, isEmpty);
      expect(d2.unreachable, 1);
    } finally {
      await tv.close();
    }
  });

  test('a TV is found, given a movie, played, paused, moved in, stopped', () async {
    final tv = FakeTv();
    await tv.start();
    try {
      final found = await discoverRenderers(targets: [InternetAddress.loopbackIPv4], port: tv.udp.port, timeout: const Duration(milliseconds: 600));
      expect(found, hasLength(1)); // (an answer to each of the searches: one TV)
      expect(tv.searches, greaterThanOrEqualTo(4)); // (renderers, AVTransport, root devices, all)
      final d = found.single;
      expect(d.name, '客厅的电视 & 盒子');
      expect(d.detail, 'Fake TV 1');
      expect(d.avTransport.toString(), 'http://127.0.0.1:${tv.http.port}/dev/AVTransport/control');
      expect(d.serviceType, 'urn:schemas-upnp-org:service:AVTransport:1');

      final r = DlnaRenderer(d);
      await r.setUri('http://192.168.31.11:8930/s/sig/ol/115/ABC-123.mp4?x=1&y=2', title: 'ABC-123 标题', subtitle: 'http://192.168.31.11:8930/s/s2/lib/i/a.srt');
      expect(tv.uri, 'http://192.168.31.11:8930/s/sig/ol/115/ABC-123.mp4?x=1&y=2');
      expect(tv.meta, contains('<dc:title>ABC-123 标题</dc:title>'));
      expect(tv.meta, contains('a.srt</sec:CaptionInfoEx>'));
      await r.play();
      expect(await r.state(), 'PLAYING');
      await r.seek(const Duration(minutes: 1, seconds: 5));
      final p = await r.position();
      expect(p.duration, const Duration(hours: 2));
      expect(p.position!.inSeconds, greaterThanOrEqualTo(65));
      await r.pause();
      expect(await r.state(), 'PAUSED_PLAYBACK');
      tv.refuse = 'Play';
      await expectLater(r.play(), throwsA(isA<DlnaError>().having((e) => e.code, 'code', 701)));
      tv.refuse = '';
      await r.stop();
      expect(tv.actions, ['SetAVTransportURI', 'Play', 'GetTransportInfo', 'Seek', 'GetPositionInfo', 'Pause', 'GetTransportInfo', 'Play', 'Stop']);
      r.close();
    } finally {
      await tv.close();
    }
  });

  test('casting: from where it was left, its place saved, over when the TV stops', () async {
    final tv = FakeTv();
    await tv.start();
    final saved = <(String, int, double, double, String)>[];
    final watching = <(String, bool)>[];
    final c = CastSession(
      media: (it, part) async => const CastMedia(url: 'http://192.168.31.11:8930/s/sig/ol/115/ABC-123.mp4', title: 'ABC-123'),
      saveProgress: (id, part, pos, dur, device) async => saved.add((id, part, pos, dur, device)),
      onPlaying: (id, on) => watching.add((id, on)),
      tick: const Duration(milliseconds: 60),
    );
    try {
      final d = (await discoverRenderers(targets: [InternetAddress.loopbackIPv4], port: tv.udp.port, timeout: const Duration(milliseconds: 400))).single;
      final it = LibraryItem(id: 'c~ABC-123', code: 'ABC-123', folder: 'ABC-123', videos: const ['ABC-123.strm'], sources: const ['/115/ABC-123.mp4'], cloud: true);
      await c.start(it, 0, d, from: const Duration(minutes: 10));
      expect(c.active, isTrue);
      expect(tv.actions.take(3), ['Stop', 'SetAVTransportURI', 'Play']);
      // playing: it goes to 10:00 (where it was left), then on
      await _until(() => tv.actions.contains('Seek') && c.position > const Duration(minutes: 10, seconds: 20));
      expect(c.status, '播放中');
      expect(c.duration, const Duration(hours: 2));
      // its place is saved as it plays (every 15 s of it)
      await _until(() => saved.length >= 2);
      expect(saved.first.$1, 'c~ABC-123');
      expect(saved.first.$3, greaterThanOrEqualTo(600));
      expect(saved.first.$4, 7200);
      expect(saved.first.$5, '投屏 · 客厅的电视 & 盒子');
      // paused from here: saved at once
      await c.togglePause();
      expect(tv.state, 'PAUSED_PLAYBACK');
      final n = saved.length;
      await _until(() => saved.length > n);
      // the TV stopped on its own (its remote): the casting is over
      await c.togglePause();
      await _until(() => c.playing);
      tv.state = 'STOPPED';
      tv.playingSince = null;
      await _until(() => !c.active);
      expect(c.ended, '电视已停止播放');
      expect(watching, [('c~ABC-123', true), ('c~ABC-123', false)]);
    } finally {
      if (c.active) await c.stop();
      await tv.close();
    }
  });

  test('a TV that never starts: the casting ends with why; 停止投屏 stops the TV', () async {
    final tv = FakeTv();
    await tv.start();
    final c = CastSession(
      media: (it, part) async => throw Exception('找不到网盘源文件'),
      saveProgress: (id, part, pos, dur, device) async {},
      tick: const Duration(milliseconds: 60),
    );
    try {
      final d = (await discoverRenderers(targets: [InternetAddress.loopbackIPv4], port: tv.udp.port, timeout: const Duration(milliseconds: 400))).single;
      final it = LibraryItem(id: 'x', code: 'ABC-123', folder: 'ABC-123', videos: const ['ABC-123.mp4']);
      await c.start(it, 0, d);
      expect(c.active, isFalse);
      expect(c.ended, '投屏失败：找不到网盘源文件');

      final ok = CastSession(
        media: (it, part) async => const CastMedia(url: 'http://h/x.mp4', title: 'x'),
        saveProgress: (id, part, pos, dur, device) async {},
        tick: const Duration(milliseconds: 60),
      );
      await ok.start(it, 0, d);
      await _until(() => ok.playing);
      await ok.stop();
      expect(ok.active, isFalse);
      expect(tv.actions.last, 'Stop');
      expect(tv.state, 'STOPPED');
    } finally {
      await tv.close();
    }
  });
}
