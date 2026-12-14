import 'package:flutter/material.dart';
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
    tvFinder = () async => tvs;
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
}
