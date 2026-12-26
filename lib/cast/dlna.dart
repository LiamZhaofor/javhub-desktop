import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// 投屏: DLNA (UPnP AV) - what most TVs and TV boxes take ("无线投屏" / "DLNA").
///
/// A renderer is found with SSDP: an M-SEARCH sent to 239.255.255.250:1900 from every
/// network address of this device (not a VPN's TUN: it would carry it nowhere), answered by
/// unicast within a moment - which Windows' firewall lets in for a few seconds after a
/// multicast went out, without a rule of its own. On Android the Wi-Fi is searched (and the
/// TV given its commands) through the app's Kotlin side, bound to the Wi-Fi: an app's own
/// sockets go by the default network, which is mobile data when the Wi-Fi has no internet
/// (a hotel room's casting Wi-Fi), or a VPN. Its description (XML) says what it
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
    this.net,
  });

  final String name;
  final Uri location;

  /// Where the AVTransport service takes commands, and its exact type (…:AVTransport:1).
  final Uri avTransport;
  final String serviceType;
  final String udn;
  final String model;
  final String manufacturer;

  /// How it was reached (and is given its commands); null: this device's own sockets.
  final DlnaNet? net;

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

const _searchTargets = [
  'urn:schemas-upnp-org:device:MediaRenderer:1',
  'urn:schemas-upnp-org:service:AVTransport:1',
  // (some boxes answer only these two)
  'upnp:rootdevice',
  'ssdp:all',
];

List<String> _mSearches() => [
  for (final st in _searchTargets)
    'M-SEARCH * HTTP/1.1\r\n'
        'HOST: 239.255.255.250:1900\r\n'
        'MAN: "ssdp:discover"\r\n'
        'MX: 2\r\n'
        'ST: $st\r\n'
        'USER-AGENT: JavHub/1.0 UPnP/1.1\r\n\r\n',
];

/// An SSDP answer (or a TV's own announcement) and who sent it.
class SsdpAnswer {
  const SsdpAnswer(this.from, this.text);

  final String from;
  final String text;
}

/// What one way of searching got, and what it went by.
class SsdpSearch {
  SsdpSearch({this.answers = const [], this.via = const [], this.problems = const [], this.wifi, this.vpn, this.internet, this.isDefault});

  final List<SsdpAnswer> answers;

  /// What it searched through ("wlan0 192.168.43.12").
  final List<String> via;
  final List<String> problems;

  /// (Android) a Wi-Fi joined; a VPN on; the Wi-Fi has internet; it is what the phone uses.
  final bool? wifi, vpn, internet, isDefault;
}

/// How this device reaches the TVs: its own sockets, or (Android) the Wi-Fi's.
abstract class DlnaNet {
  /// [messages] sent to 239.255.255.250:1900, again after each of [resend]; what answered
  /// within [timeout].
  Future<SsdpSearch> search(List<String> messages, {required Duration timeout, List<Duration> resend = const []});

  /// One HTTP request to a TV (its description, a command): its status and body. A TV not
  /// reached or not answering: [DlnaError].
  Future<(int, String)> request(String method, Uri url, {Map<String, String> headers = const {}, String? body, Duration timeout = const Duration(seconds: 8)});

  void close();
}

/// This device's own sockets (dart:io): the desktop's way, and on Android a hotspot's (a TV
/// on the phone's own hotspot).
class IoDlnaNet implements DlnaNet {
  IoDlnaNet({this.targets, this.port = 1900, this.skip = const {}});

  /// Where the M-SEARCH goes instead of the SSDP group (a test: a fake TV's address).
  final List<InternetAddress>? targets;
  final int port;

  /// Addresses searched another way (Android: the Wi-Fi's).
  final Set<String> skip;

  HttpClient? _client;

  @override
  Future<SsdpSearch> search(List<String> messages, {required Duration timeout, List<Duration> resend = const []}) async {
    final multicast = targets == null;
    final dest = targets ?? [InternetAddress('239.255.255.250')];
    final answers = <SsdpAnswer>[];
    final via = <String>[];
    final problems = <String>[];
    final sockets = <RawDatagramSocket>[];
    final locals = multicast ? [for (final l in await lanAddresses()) if (!skip.contains(l.$2.address)) l] : [('', InternetAddress.anyIPv4)];
    for (final (name, local) in locals) {
      try {
        final s = await RawDatagramSocket.bind(local, 0);
        if (multicast) {
          s.multicastHops = 4;
          try {
            // (which interface the multicast leaves by: this one, not the default route's)
            s.setRawOption(RawSocketOption(RawSocketOption.levelIPv4, RawSocketOption.IPv4MulticastInterface, local.rawAddress));
          } catch (_) {}
          via.add('$name ${local.address}'.trim());
        }
        s.listen((e) {
          if (e != RawSocketEvent.read) return;
          final d = s.receive();
          if (d != null) answers.add(SsdpAnswer(d.address.address, latin1.decode(d.data, allowInvalid: true)));
        });
        sockets.add(s);
      } catch (e) {
        problems.add('${local.address}: $e');
      }
    }
    if (sockets.isEmpty) return SsdpSearch(via: via, problems: problems);
    // (Windows takes one datagram at a time on a socket: send() is 0 while the last one is
    // still going out - each tried again, or most searches would never leave)
    Future<void> send() async {
      for (final s in sockets) {
        for (final m in messages) {
          final bytes = ascii.encode(m);
          for (final to in dest) {
            for (var i = 0; i < 20; i++) {
              try {
                if (s.send(bytes, to, port) > 0) break;
              } catch (_) {
                break; // (closed: the search is over)
              }
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
          }
        }
      }
    }

    unawaited(send());
    // (UDP gets lost: again a moment later)
    final again = [for (final r in resend) if (r < timeout) Timer(r, () => unawaited(send()))];
    await Future<void>.delayed(timeout);
    for (final t in again) {
      t.cancel();
    }
    for (final s in sockets) {
      s.close();
    }
    return SsdpSearch(answers: answers, via: via, problems: problems);
  }

  @override
  Future<(int, String)> request(String method, Uri url, {Map<String, String> headers = const {}, String? body, Duration timeout = const Duration(seconds: 8)}) async {
    final c = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final req = await c.openUrl(method, url).timeout(timeout);
      req.followRedirects = false;
      // (as written: some TVs read SOAPACTION in capitals only)
      headers.forEach((k, v) => req.headers.set(k, v, preserveHeaderCase: true));
      if (body != null) {
        final bytes = Uint8List.fromList(utf8.encode(body));
        req.headers.contentLength = bytes.length;
        req.add(bytes);
      }
      final resp = await req.close().timeout(timeout);
      final text = await resp.transform(const Utf8Decoder(allowMalformed: true)).join().timeout(timeout);
      return (resp.statusCode, text);
    } on TimeoutException {
      throw DlnaError('电视没有回应');
    } on SocketException catch (e) {
      throw DlnaError('连不上电视：${e.osError?.message ?? e.message}');
    } on HttpException catch (e) {
      throw DlnaError('电视的回答看不懂：${e.message}');
    }
  }

  @override
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}

/// Android: the Wi-Fi, through the app's Kotlin side (CastNet), whichever network the phone
/// uses for the internet.
class AndroidDlnaNet implements DlnaNet {
  AndroidDlnaNet({MethodChannel? channel}) : _ch = channel ?? const MethodChannel('javhub/cast');

  final MethodChannel _ch;
  Map<String, Object?>? _info;

  /// The Wi-Fi: joined or not, its addresses, a VPN on, internet on it, the network in use.
  Future<Map<String, Object?>> info() async {
    try {
      return _info ??= await _ch.invokeMapMethod<String, Object?>('info') ?? const {};
    } catch (_) {
      return const {};
    }
  }

  Future<Set<String>> wifiAddresses() async => {for (final a in (await info())['addresses'] as List? ?? const []) '$a'};

  @override
  Future<SsdpSearch> search(List<String> messages, {required Duration timeout, List<Duration> resend = const []}) async {
    final i = await info();
    final wifi = i['lan'] == true;
    final vpn = i['vpn'] == true;
    final via = wifi ? ['${i['iface'] ?? 'Wi-Fi'} ${(i['addresses'] as List? ?? const []).join(' ')}'.trim()] : <String>[];
    bool? flag(String k) => wifi ? i[k] == true : null;
    if (!wifi) return SsdpSearch(wifi: false, vpn: vpn);
    final answers = <SsdpAnswer>[];
    final problems = <String>[];
    try {
      final r = await _ch.invokeMapMethod<String, Object?>('search', {
        'messages': messages,
        'timeoutMs': timeout.inMilliseconds,
        'resendMs': [for (final d in resend) d.inMilliseconds],
      }).timeout(timeout + const Duration(seconds: 5));
      for (final a in r?['answers'] as List? ?? const []) {
        final m = a as Map;
        answers.add(SsdpAnswer('${m['from']}', '${m['text']}'));
      }
      for (final p in r?['problems'] as List? ?? const []) {
        problems.add('$p');
      }
    } on PlatformException catch (e) {
      problems.add(e.message ?? e.code);
    } catch (e) {
      problems.add('$e');
    }
    return SsdpSearch(answers: answers, via: via, problems: problems, wifi: true, vpn: vpn, internet: flag('internet'), isDefault: flag('isDefault'));
  }

  @override
  Future<(int, String)> request(String method, Uri url, {Map<String, String> headers = const {}, String? body, Duration timeout = const Duration(seconds: 8)}) async {
    try {
      final r = await _ch.invokeMapMethod<String, Object?>('http', {
        'method': method,
        'url': '$url',
        'headers': headers,
        'body': body,
        'timeoutMs': timeout.inMilliseconds,
      }).timeout(timeout + const Duration(seconds: 3));
      return ((r?['status'] as num?)?.toInt() ?? 0, '${r?['body'] ?? ''}');
    } on TimeoutException {
      throw DlnaError('电视没有回应');
    } on PlatformException catch (e) {
      final why = e.message ?? e.code;
      if (why.toLowerCase().contains('timed out') || why.toLowerCase().contains('timeout')) throw DlnaError('电视没有回应');
      throw DlnaError('连不上电视：$why');
    }
  }

  @override
  void close() {}
}

/// What a search found, and (none found) what it went by: the way to tell why.
class DlnaDiscovery {
  DlnaDiscovery(this.devices, {this.via = const [], this.responders = 0, this.others = 0, this.unreachable = 0, this.problems = const [], this.wifi, this.vpn, this.internet, this.isDefault});

  final List<DlnaDevice> devices;
  final List<String> via;

  /// How many devices answered; of them, how many can't play a movie sent to them (no
  /// AVTransport: a router, a TV with screen mirroring only), and whose description could
  /// not be read.
  final int responders, others, unreachable;
  final List<String> problems;
  final bool? wifi, vpn, internet, isDefault;
}

/// The ways this device searches: its own sockets; on Android also the Wi-Fi itself.
Future<List<DlnaNet>> defaultDlnaNets() async {
  if (!Platform.isAndroid) return [IoDlnaNet()];
  final android = AndroidDlnaNet();
  return [android, IoDlnaNet(skip: await android.wifiAddresses())];
}

/// The renderers that answered within [timeout], over [nets] (default: [defaultDlnaNets]).
Future<DlnaDiscovery> discover({Duration timeout = const Duration(seconds: 4), List<DlnaNet>? nets}) async {
  final ways = nets ?? await defaultDlnaNets();
  final resend = [const Duration(milliseconds: 800), const Duration(seconds: 2)];
  final got = await Future.wait([
    for (final n in ways) n.search(_mSearches(), timeout: timeout, resend: resend).catchError((Object e) => SsdpSearch(problems: ['$e'])),
  ]);
  // where each device describes itself, and the way it was heard by
  final where = <String, DlnaNet>{};
  final responders = <String>{};
  for (var i = 0; i < ways.length; i++) {
    for (final a in got[i].answers) {
      final loc = ssdpLocation(a.text);
      if (loc == null) continue;
      responders.add(a.from);
      where.putIfAbsent(loc, () => ways[i]);
    }
  }
  var others = 0, unreachable = 0;
  final found = await Future.wait([
    for (final e in where.entries)
      describe(Uri.parse(e.key), net: e.value).then<DlnaDevice?>((d) {
        if (d == null) others++;
        return d;
      }, onError: (Object _) {
        unreachable++;
        return null;
      }),
  ]);
  final out = <String, DlnaDevice>{};
  for (final d in found) {
    if (d != null) out.putIfAbsent(d.id, () => d);
  }
  bool? any(bool? Function(SsdpSearch s) f) => got.map(f).whereType<bool>().fold<bool?>(null, (a, b) => (a ?? false) || b);
  return DlnaDiscovery(
    out.values.toList()..sort((a, b) => a.name.compareTo(b.name)),
    via: [for (final g in got) ...g.via],
    responders: responders.length,
    others: others,
    unreachable: unreachable,
    problems: [for (final g in got) ...g.problems],
    wifi: any((s) => s.wifi),
    vpn: any((s) => s.vpn),
    internet: any((s) => s.internet),
    isDefault: any((s) => s.isDefault),
  );
}

/// The renderers that answered within [timeout]. [targets]: where the M-SEARCH goes (the SSDP
/// group, or - a test - a fake renderer's own address).
Future<List<DlnaDevice>> discoverRenderers({Duration timeout = const Duration(seconds: 4), List<InternetAddress>? targets, int port = 1900}) async =>
    (await discover(timeout: timeout, nets: targets == null && port == 1900 ? null : [IoDlnaNet(targets: targets, port: port)])).devices;

/// This device's IPv4 addresses (and their interfaces') that a TV may share a network with:
/// not loopback or link-local, not a VPN's (its TUN - 198.18.x, Tailscale, WireGuard ...),
/// not mobile data's.
Future<List<(String, InternetAddress)>> lanAddresses() async {
  final out = <(String, InternetAddress)>[];
  final notLan = RegExp(r'^(tun|tap|utun|ppp|wg|ipsec|rmnet|ccmni|v4-|dummy)|tailscale|zerotier|wintun|clash|wireguard', caseSensitive: false);
  for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
    if (notLan.hasMatch(i.name)) continue;
    for (final a in i.addresses) {
      final p = a.rawAddress;
      if (a.isLoopback || a.isLinkLocal || (p[0] == 198 && (p[1] == 18 || p[1] == 19))) continue;
      out.add((i.name, a));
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
Future<DlnaDevice?> describe(Uri location, {DlnaNet? net}) async {
  final n = net ?? IoDlnaNet();
  try {
    final (status, xml) = await n.request('GET', location, timeout: const Duration(seconds: 3));
    return status == 200 ? parseDescription(xml, location, net: net) : null;
  } finally {
    if (net == null) n.close();
  }
}

DlnaDevice? parseDescription(String xml, Uri location, {DlnaNet? net}) {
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
      net: net,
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
  DlnaRenderer(this.device, {DlnaNet? net}) : _net = net ?? device.net ?? IoDlnaNet();

  final DlnaDevice device;
  final DlnaNet _net;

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

  void close() => _net.close();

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
    final (status, text) = await _net.request('POST', device.avTransport, body: body, headers: {
      HttpHeaders.contentTypeHeader: 'text/xml; charset="utf-8"',
      'SOAPACTION': '"$type#$action"',
    });
    if (status == 200) return text;
    final code = int.tryParse(_field(text, 'errorCode'));
    final desc = _field(text, 'errorDescription');
    throw DlnaError(desc.isNotEmpty ? '电视拒绝了 $action：$desc' : '电视拒绝了 $action（HTTP $status）', code: code);
  }
}
