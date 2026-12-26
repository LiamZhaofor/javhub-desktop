import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:javhub_desktop/cast/cast_session.dart';
import 'package:javhub_desktop/cast/dlna.dart';
import 'package:javhub_desktop/models.dart';
import 'package:javhub_desktop/screens/cast.dart';
import 'package:javhub_desktop/theme.dart';

// (its own file: a widget test's binding answers every HttpClient request with a 400,
// which the fake TVs of cast_test.dart can't live with)
void main() {
  testWidgets('投屏 on a phone: the TV list, going on from where it was left, the controls, the bar', (tester) async {
    tester.view.physicalSize = const Size(375 * 3, 812 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final tv = DlnaDevice(
      name: '客厅的电视',
      location: Uri.parse('http://192.168.31.20:49152/desc.xml'),
      avTransport: Uri.parse('http://192.168.31.20:49152/AVTransport/control'),
      serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
      udn: 'uuid:tv-1',
      model: 'TV 1',
      manufacturer: 'Fake',
    );
    var tvs = <DlnaDevice>[];
    // (a hotel room's casting Wi-Fi: no internet on it, the phone on mobile data, a VPN on)
    tvFinder = () async => DlnaDiscovery(tvs, via: ['wlan0 192.168.43.12'], wifi: true, internet: false, isDefault: false, vpn: true);
    final c = CastSession.instance;
    addTearDown(() {
      tvFinder = findTvs;
      c
        ..device = null
        ..itemId = ''
        ..state = '';
    });
    final it = LibraryItem(id: 'x~ABC-123', code: 'ABC-123', folder: 'ABC-123', videos: const ['ABC-123-1.mp4', 'ABC-123-2.mp4']);
    Widget page(String key) => MaterialApp(
      key: ValueKey(key),
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Stack(children: [
          Center(child: CastButton(it, resumeAt: (p) => p == 0 ? const Duration(minutes: 10) : null)),
          const Positioned(left: 0, right: 0, bottom: 12, child: Center(child: CastBar())),
        ]),
      ),
    );
    await tester.pumpWidget(page('idle'));

    // no TV on this network: why, and what to do
    await tester.tap(find.text('投屏'));
    await tester.pumpAndSettle();
    expect(find.textContaining('没有找到可以投屏的电视'), findsOneWidget);
    expect(find.textContaining('VPN 或代理'), findsOneWidget);
    expect(find.textContaining('没有任何设备回应'), findsOneWidget);
    expect(find.text('查找详情：经 wlan0 192.168.43.12 · Wi-Fi 没有互联网 · 上网走的不是这个 Wi-Fi · 开着 VPN · 0 台设备回应'), findsOneWidget);
    expect(find.text('从 10:00 继续'), findsOneWidget);
    // searched again: the TV
    tvs = [tv];
    await tester.tap(find.text('重新查找'));
    await tester.pumpAndSettle();
    expect(find.text('客厅的电视'), findsOneWidget);
    expect(find.text('Fake TV 1 · 192.168.31.20'), findsOneWidget);
    // part 2, never watched: from its start
    await tester.tap(find.text('第 2 部分'));
    await tester.pumpAndSettle();
    expect(find.text('从 10:00 继续'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('投屏到电视'), findsNothing);

    // playing on the TV: the movie page says so, the bar is there, and its controls
    c
      ..device = tv
      ..itemId = it.id
      ..code = 'ABC-123'
      ..title = 'ABC-123 标题'
      ..state = 'PLAYING'
      ..duration = const Duration(hours: 2)
      ..position = const Duration(minutes: 12);
    await tester.pumpWidget(page('casting'));
    expect(find.text('投屏中 · 客厅的电视'), findsOneWidget);
    expect(find.text('ABC-123 → 客厅的电视 · 播放中'), findsOneWidget);
    await tester.tap(find.text('ABC-123 → 客厅的电视 · 播放中'));
    await tester.pumpAndSettle();
    expect(find.text('ABC-123 标题'), findsOneWidget);
    expect(find.text('12:00'), findsOneWidget);
    expect(find.text('2:00:00'), findsOneWidget);
    expect(find.text('停止投屏'), findsOneWidget);
    await tester.tap(find.text('关闭（继续在电视上播放）'));
    await tester.pumpAndSettle();
    expect(find.text('停止投屏'), findsNothing);
  });

  test('Android: the TVs found and told over the Wi-Fi itself (the app’s Kotlin side)', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const ch = MethodChannel('javhub/cast');
    final calls = <MethodCall>[];
    var refuse = '';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
      calls.add(call);
      final a = (call.arguments as Map?) ?? const {};
      switch (call.method) {
        case 'info':
          return {'lan': true, 'iface': 'wlan0', 'addresses': ['192.168.43.12'], 'isDefault': false, 'internet': false, 'vpn': false};
        case 'search':
          return {
            'answers': [
              {'from': '192.168.43.1', 'text': 'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.43.1:49152/desc.xml\r\nST: ssdp:all\r\n\r\n'},
              {'from': '192.168.43.1', 'text': 'NOTIFY * HTTP/1.1\r\nLOCATION: http://192.168.43.1:49152/desc.xml\r\nNTS: ssdp:alive\r\n\r\n'},
            ],
            'problems': ['listen: Address already in use'],
          };
        case 'http':
          if (refuse.isNotEmpty) throw PlatformException(code: 'net', message: refuse);
          if (a['method'] == 'GET') {
            return {
              'status': 200,
              'body': '<root><device><friendlyName>房间电视</friendlyName><UDN>uuid:room</UDN><serviceList><service>'
                  '<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/upnp/control/AVTransport1</controlURL>'
                  '</service></serviceList></device></root>',
            };
          }
          return {'status': 200, 'body': '<s:Envelope><s:Body><u:GetTransportInfoResponse><CurrentTransportState>PLAYING</CurrentTransportState></u:GetTransportInfoResponse></s:Body></s:Envelope>'};
      }
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));

    final net = AndroidDlnaNet();
    expect(await net.wifiAddresses(), {'192.168.43.12'});
    final d = await discover(nets: [net], timeout: const Duration(milliseconds: 200));
    expect(d.devices.single.name, '房间电视');
    expect(d.devices.single.avTransport.toString(), 'http://192.168.43.1:49152/upnp/control/AVTransport1');
    expect(d.responders, 1);
    expect(castDetails(d), '查找详情：经 wlan0 192.168.43.12 · Wi-Fi 没有互联网 · 上网走的不是这个 Wi-Fi · 1 台设备回应 · listen: Address already in use');
    final search = calls.firstWhere((c) => c.method == 'search').arguments as Map;
    expect((search['messages'] as List).where((m) => '$m'.contains('ST: ssdp:all')), hasLength(1));
    expect(search['timeoutMs'], 200);

    // its commands go the same way
    final r = DlnaRenderer(d.devices.single);
    expect(await r.state(), 'PLAYING');
    final post = calls.lastWhere((c) => c.method == 'http').arguments as Map;
    expect(post['method'], 'POST');
    expect(post['url'], 'http://192.168.43.1:49152/upnp/control/AVTransport1');
    expect((post['headers'] as Map)['SOAPACTION'], '"urn:schemas-upnp-org:service:AVTransport:1#GetTransportInfo"');
    expect(post['body'], contains('<u:GetTransportInfo xmlns:u="urn:schemas-upnp-org:service:AVTransport:1"><InstanceID>0</InstanceID>'));
    refuse = 'failed to connect to /192.168.43.1 (port 49152) after 6000ms: isConnected failed: ECONNREFUSED';
    await expectLater(r.play(), throwsA(isA<DlnaError>().having((e) => e.message, 'message', startsWith('连不上电视：failed to connect'))));
    refuse = 'Read timed out';
    await expectLater(r.play(), throwsA(isA<DlnaError>().having((e) => e.message, 'message', '电视没有回应')));
  });
}
