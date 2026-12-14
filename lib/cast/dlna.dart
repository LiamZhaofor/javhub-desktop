import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 投屏: DLNA (UPnP AV) - what most TVs and TV boxes take ("无线投屏" / "DLNA").
///
/// A renderer is found with SSDP: an M-SEARCH sent to 239.255.255.250:1900 from every
/// home-network address of this device (a VPN's TUN or Tailscale would carry it nowhere),
/// answered by unicast within a moment - which Windows' firewall lets in for a few seconds
/// after a multicast went out, without a rule of its own. Its description (XML) says what it
/// is called and where its AVTransport service takes commands (SOAP): the movie's address
/// (SetAVTransportURI), Play, Pause, Stop, Seek, and where it is (GetPositionInfo).
///
/// The TV fetches the movie itself, from the address it is given: JavHub's signed link (no
/// login needed) - at home JavHub's own address on the home network.
class DlnaDevice {
  DlnaDevice({
    required this.name,
    required this.location,
    required this.avTransport,
    required this.serviceType,
    this.udn = '',
    this.model = '',
    this.manufacturer = '',
  });

  final String name;
  final Uri location;

  /// Where the AVTransport service takes commands, and its exact type (…:AVTransport:1).
  final Uri avTransport;
  final String serviceType;
  final String udn;
  final String model;
  final String manufacturer;

  /// Who it is: the same TV found twice (two answers, two addresses) is one.
  String get id => udn.isNotEmpty ? udn : avTransport.toString();

  String get detail => [manufacturer, model].where((s) => s.isNotEmpty).join(' ');

  @override
  String toString() => '$name (${location.host})';
}

/// A command the renderer refused (a UPnP error), or no answer that makes sense.
class DlnaError implements Exception {
  DlnaError(this.message, {this.code});

  final String message;
  final int? code;

  @override
  String toString() => code == null ? message : '$message（错误 $code）';
}

const _searchTargets = ['urn:schemas-upnp-org:device:MediaRenderer:1', 'urn:schemas-upnp-org:service:AVTransport:1'];

/// The renderers that answered within [timeout]. [targets]: where the M-SEARCH goes
/// (the SSDP group, or - a test - a fake renderer's own address).
Future<List<DlnaDevice>> discoverRenderers({
  Duration timeout = const Duration(seconds: 3),
  List<InternetAddress>? targets,
  int port = 1900,
  HttpClient? client,
}) async {
  final dest = targets ?? [InternetAddress('239.255.255.250')];
  final multicast = targets == null;
  final locations = <String>{};
  final sockets = <RawDatagramSocket>[];
  for (final local in multicast ? await _homeAddresses() : [InternetAddress.anyIPv4]) {
    try {
      final s = await RawDatagramSocket.bind(local, 0);
      if (multicast) {
        s.multicastHops = 4;
        try {
          // (which interface the multicast leaves by: this one, not the default route's)
          s.setRawOption(RawSocketOption(RawSocketOption.levelIPv4, RawSocketOption.IPv4MulticastInterface, local.rawAddress));
        } catch (_) {}
      }
      s.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = s.receive();
        if (d == null) return;
        final loc = ssdpLocation(latin1.decode(d.data, allowInvalid: true));
        if (loc != null) locations.add(loc);
      });
      sockets.add(s);
    } catch (_) {}
  }
  if (sockets.isEmpty) return const [];
  void send() {
    for (final s in sockets) {
      for (final st in _searchTargets) {
        final msg = ascii.encode('M-SEARCH * HTTP/1.1\r\n'
            'HOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 2\r\n'
            'ST: $st\r\n'
            'USER-AGENT: JavHub/1.0 UPnP/1.1\r\n\r\n');
        for (final to in dest) {
          try {
            s.send(msg, to, port);
          } catch (_) {}
        }
      }
    }
  }

  send();
  // (UDP gets lost: once more a moment later)
  final again = Timer(const Duration(milliseconds: 800), send);
  await Future<void>.delayed(timeout);
  again.cancel();
  for (final s in sockets) {
    s.close();
  }
  final http = client ?? HttpClient();
  try {
    final found = await Future.wait([for (final l in locations) describe(Uri.parse(l), client: http).catchError((Object _) => null)]);
    final out = <String, DlnaDevice>{};
    for (final d in found) {
      if (d != null) out.putIfAbsent(d.id, () => d);
    }
    return out.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  } finally {
    if (client == null) http.close(force: true);
  }
}

/// This device's IPv4 addresses on a home network (private ranges only: not a VPN's
/// TUN - 198.18.x - nor Tailscale's 100.64/10).
Future<List<InternetAddress>> _homeAddresses() async {
  final out = <InternetAddress>[];
  for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
    for (final a in i.addresses) {
      if (isPrivateIPv4(a.address)) out.add(a);
    }
  }
  return out;
}

bool isPrivateIPv4(String ip) {
  final p = ip.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.any((x) => x == null)) return false;
  return p[0] == 10 || (p[0] == 172 && p[1]! >= 16 && p[1]! <= 31) || (p[0] == 192 && p[1] == 168);
}

/// The LOCATION of an SSDP answer (an M-SEARCH reply or a NOTIFY); null for others.
String? ssdpLocation(String msg) {
  final lines = msg.split(RegExp(r'\r?\n'));
  if (lines.isEmpty || !(lines.first.startsWith('HTTP/1.1 200') || lines.first.startsWith('NOTIFY'))) return null;
  for (final l in lines.skip(1)) {
    final i = l.indexOf(':');
    if (i > 0 && l.substring(0, i).trim().toLowerCase() == 'location') {
      final v = l.substring(i + 1).trim();
      return v.startsWith('http') ? v : null;
    }
  }
  return null;
}

/// Reads a renderer's description; null when it has no AVTransport service.
Future<DlnaDevice?> describe(Uri location, {HttpClient? client}) async {
  final http = client ?? HttpClient();
  try {
    final req = await http.getUrl(location).timeout(const Duration(seconds: 3));
    final resp = await req.close().timeout(const Duration(seconds: 3));
    if (resp.statusCode != 200) {
      await resp.drain<void>();
      return null;
    }
    final xml = await resp.transform(const Utf8Decoder(allowMalformed: true)).join().timeout(const Duration(seconds: 3));
    return parseDescription(xml, location);
  } finally {
    if (client == null) http.close(force: true);
  }
}

DlnaDevice? parseDescription(String xml, Uri location) {
  String tag(String src, String name) {
    final m = RegExp('<(?:[\\w-]+:)?$name(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[\\w-]+:)?$name>').firstMatch(src);
    return m == null ? '' : xmlUnescape(m[1]!.trim());
  }

  final base = tag(xml, 'URLBase');
  final root = base.isNotEmpty ? Uri.tryParse(base) ?? location : location;
  for (final m in RegExp(r'<(?:[\w-]+:)?service>([\s\S]*?)</(?:[\w-]+:)?service>').allMatches(xml)) {
    final svc = m[1]!;
    final type = tag(svc, 'serviceType');
    if (!type.startsWith('urn:schemas-upnp-org:service:AVTransport:')) continue;
    final control = tag(svc, 'controlURL');
    if (control.isEmpty) continue;
    // the device the service is in (a box may hold several): its name is the nearest one
    // before the service
    final before = xml.substring(0, m.start);
    final names = RegExp(r'<(?:[\w-]+:)?friendlyName>([\s\S]*?)</').allMatches(before).toList();
    final udns = RegExp(r'<(?:[\w-]+:)?UDN>([\s\S]*?)</').allMatches(before).toList();
    return DlnaDevice(
      name: names.isEmpty ? location.host : xmlUnescape(names.last[1]!.trim()),
      location: location,
      avTransport: root.resolve(control),
      serviceType: type,
      udn: udns.isEmpty ? '' : udns.last[1]!.trim(),
      model: tag(xml, 'modelName'),
      manufacturer: tag(xml, 'manufacturer'),
    );
  }
  return null;
}

String xmlEscape(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&apos;');

String xmlUnescape(String s) => s.replaceAllMapped(RegExp(r'&(#x[0-9a-fA-F]+|#\d+|amp|lt|gt|quot|apos);'), (m) {
  final e = m[1]!;
  switch (e) {
    case 'amp':
      return '&';
    case 'lt':
      return '<';
    case 'gt':
      return '>';
    case 'quot':
      return '"';
    case 'apos':
      return "'";
  }
  final n = e.startsWith('#x') ? int.tryParse(e.substring(2), radix: 16) : int.tryParse(e.substring(1));
  return n == null ? m[0]! : String.fromCharCode(n);
});

/// H:MM:SS (a DLNA time) -> duration; null for "NOT_IMPLEMENTED" and the like.
Duration? parseDlnaTime(String s) {
  final m = RegExp(r'^(\d+):(\d{1,2}):(\d{1,2})(?:\.(\d+))?').firstMatch(s.trim());
  if (m == null) return null;
  final ms = m[4] == null ? 0 : (double.parse('0.${m[4]}') * 1000).round();
  return Duration(hours: int.parse(m[1]!), minutes: int.parse(m[2]!), seconds: int.parse(m[3]!), milliseconds: ms);
}

String dlnaTime(Duration d) {
  final s = d.inSeconds < 0 ? 0 : d.inSeconds;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(s ~/ 3600)}:${two(s % 3600 ~/ 60)}:${two(s % 60)}';
}

/// The video's type for the TV, from its file name.
String videoMime(String name) {
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  return const {
        'mp4': 'video/mp4',
        'm4v': 'video/mp4',
        'mkv': 'video/x-matroska',
        'avi': 'video/x-msvideo',
        'wmv': 'video/x-ms-wmv',
        'ts': 'video/mp2t',
        'm2ts': 'video/mp2t',
        'mov': 'video/quicktime',
        'flv': 'video/x-flv',
        'webm': 'video/webm',
        'rmvb': 'application/vnd.rn-realmedia-vbr',
        'mpg': 'video/mpeg',
        'mpeg': 'video/mpeg',
      }[ext] ??
      'video/mp4';
}

/// What the TV shows about the movie (DIDL-Lite): its title, and a subtitle file for the
/// renderers that take one (Samsung's CaptionInfoEx, a text/srt res).
String didlLite({required String url, required String title, required String mime, int? size, String? subtitle}) {
  final u = xmlEscape(url);
  final sub = subtitle == null ? null : xmlEscape(subtitle);
  final subType = subtitle == null ? '' : (subtitle.toLowerCase().contains('.ass') ? 'ass' : 'srt');
  return '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:dlna="urn:schemas-dlna-org:metadata-1-0/" '
      'xmlns:sec="http://www.sec.co.kr/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${xmlEscape(title)}</dc:title>'
      '<upnp:class>object.item.videoItem.movie</upnp:class>'
      // (DLNA.ORG_OP=01: it can ask for any byte range - seeking works)
      '<res protocolInfo="http-get:*:$mime:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"'
      '${size != null && size > 0 ? ' size="$size"' : ''}>$u</res>'
      '${sub == null ? '' : '<res protocolInfo="http-get:*:text/$subType:*">$sub</res><sec:CaptionInfoEx sec:type="$subType">$sub</sec:CaptionInfoEx>'}'
      '</item></DIDL-Lite>';
}

/// Where the TV is in the movie, and how long the movie is (null: it does not say).
class DlnaPosition {
  const DlnaPosition(this.position, this.duration);

  final Duration? position;
  final Duration? duration;
}

/// Commands to one renderer's AVTransport.
class DlnaRenderer {
  DlnaRenderer(this.device, {HttpClient? client}) : _http = client ?? (HttpClient()..connectionTimeout = const Duration(seconds: 5));

  final DlnaDevice device;
  final HttpClient _http;

  Future<void> setUri(String url, {required String title, String? subtitle, int? size, String? mime}) => _call('SetAVTransportURI', {
    'CurrentURI': url,
    'CurrentURIMetaData': didlLite(url: url, title: title, mime: mime ?? videoMime(url), size: size, subtitle: subtitle),
  });

  Future<void> play() => _call('Play', {'Speed': '1'});

  Future<void> pause() => _call('Pause', const {});

  Future<void> stop() => _call('Stop', const {});

  Future<void> seek(Duration to) => _call('Seek', {'Unit': 'REL_TIME', 'Target': dlnaTime(to)});

  Future<DlnaPosition> position() async {
    final x = await _call('GetPositionInfo', const {});
    return DlnaPosition(parseDlnaTime(_field(x, 'RelTime')), parseDlnaTime(_field(x, 'TrackDuration')));
  }

  /// PLAYING, PAUSED_PLAYBACK, STOPPED, TRANSITIONING, NO_MEDIA_PRESENT ...
  Future<String> state() async => _field(await _call('GetTransportInfo', const {}), 'CurrentTransportState');

  void close() => _http.close(force: true);

  static String _field(String xml, String name) {
    final m = RegExp('<(?:[\\w-]+:)?$name(?:\\s[^>]*)?>([\\s\\S]*?)</').firstMatch(xml);
    return m == null ? '' : xmlUnescape(m[1]!.trim());
  }

  Future<String> _call(String action, Map<String, String> args) async {
    final type = device.serviceType;
    final body = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="$type"><InstanceID>0</InstanceID>'
        '${args.entries.map((e) => '<${e.key}>${xmlEscape(e.value)}</${e.key}>').join()}'
        '</u:$action></s:Body></s:Envelope>';
    final bytes = Uint8List.fromList(utf8.encode(body));
    final HttpClientResponse resp;
    final String text;
    try {
      final req = await _http.postUrl(device.avTransport).timeout(const Duration(seconds: 6));
      req.headers
        ..set(HttpHeaders.contentTypeHeader, 'text/xml; charset="utf-8"')
        ..set('SOAPACTION', '"$type#$action"')
        ..contentLength = bytes.length;
      req.add(bytes);
      resp = await req.close().timeout(const Duration(seconds: 8));
      text = await resp.transform(const Utf8Decoder(allowMalformed: true)).join().timeout(const Duration(seconds: 8));
    } on TimeoutException {
      throw DlnaError('电视没有回应');
    } on SocketException catch (e) {
      throw DlnaError('连不上电视：${e.osError?.message ?? e.message}');
    }
    if (resp.statusCode == 200) return text;
    final code = int.tryParse(_field(text, 'errorCode'));
    final desc = _field(text, 'errorDescription');
    throw DlnaError(desc.isNotEmpty ? '电视拒绝了 $action：$desc' : '电视拒绝了 $action（HTTP ${resp.statusCode}）', code: code);
  }
}
