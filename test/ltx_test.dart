import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:javhub_desktop/api.dart';
import 'package:javhub_desktop/models.dart';
import 'package:javhub_desktop/screens/ltx.dart';
import 'package:javhub_desktop/theme.dart';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json; charset=utf-8'});

final _status = {
  'url': 'https://mirror.example/javhub-ltx.json',
  'token_set': true,
  'auto': false,
  'nfo': true,
  'daily': 10,
  'mirror': {'ok': true, 'synced_at': DateTime.now().millisecondsSinceEpoch / 1000 - 7200, 'count': 9, 'updated': '2026-12-08'},
  'counts': {'yes': 3, 'switch': 1, 'other': 2, 'pending': 0, 'unknown': 1},
  'in_library': 7,
};

Map<String, dynamic> _row(String id, String state, {Map<String, dynamic>? job}) => {
  'id': id,
  'code': id.replaceFirst('c~', ''),
  'folder': id.replaceFirst('c~', ''),
  'cloud': id.startsWith('c~'),
  'title': '$id 的标题，很长很长的一个标题用来看会不会溢出' * 2,
  'state': state,
  'sizes': [999],
  'release': {'name': '$id.mp4', 'size': 5368709120, 'kind': 'ed2k'},
  'job': job,
};

JavHubApi _api(List<String> calls) => JavHubApi(
  client: MockClient((r) async {
    calls.add('${r.method} ${r.url.path}${r.url.query.isEmpty ? '' : '?${r.url.query}'}${r.body.isEmpty ? '' : ' ${r.body}'}');
    switch ((r.method, r.url.path)) {
      case ('GET', '/api/ltx'):
        return _json(_status);
      case ('PUT', '/api/ltx'):
        return _json({..._status, ...(jsonDecode(r.body) as Map).map((k, v) => MapEntry('$k', v))..remove('token')});
      case ('POST', '/api/ltx/test'):
        return _json({
          'ok': true, 'count': 9, 'pages': 2, 'in_library': 8, 'problems': ['第 10 项的 code 认不出番号：（空）'],
          'sample': [{'code': 'SSIS-469', 'title': 'LTX 469', 'releases': [{'kind': 'ed2k', 'name': 'SSIS-469.mp4', 'size': 1500, 'pending': false}]}],
        });
      case ('GET', '/api/ltx/items'):
        final s = r.url.queryParameters['state'];
        return _json({'items': s == 'switch' ? [_row('c~IPX-100', 'switch')] : s == 'other' ? [_row('ABP-001', 'other'), _row('c~JUL-500', 'other', job: {'id': 'j1', 'status': 'downloading', 'progress': 0.42})] : []});
      case ('POST', '/api/ltx/apply'):
        return _json({..._status, 'done': [{'id': 'c~IPX-100', 'code': 'IPX-100', 'action': 'switch'}], 'errors': []});
    }
    return http.Response('{}', 404);
  }),
);

Future<void> _show(WidgetTester tester, Widget child, {Size size = const Size(1280, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.dark), home: child));
  await tester.pumpAndSettle();
}

void main() {
  test('the library and the LTX state', () {
    expect(LibraryItem.fromJson({'id': 'a', 'code': 'A-1', 'folder': 'A-1', 'ltx': 'yes'}).ltx, 'yes');
    expect(LibraryItem.fromJson({'id': 'a', 'code': 'A-1', 'folder': 'A-1'}).ltx, '');
    expect(ltxActionLabel('other'), '替换成 LTX');
    expect(ltxActionLabel('yes'), isNull);
    expect(
      ltxApplyMessage({
        'done': [{'action': 'switch'}, {'action': 'replace'}, {'action': 'replace'}],
        'errors': [{'code': 'SSIS-469', 'error': '已经是 LTX 版本'}],
      }),
      '已切换 1 部；已开始替换 2 部（进度见「任务」页）；SSIS-469：已经是 LTX 版本',
    );
    final s = LtxStatus(_status);
    expect((s.mirrorOk, s.count('other'), s.inLibrary, s.tokenSet), (true, 2, 7, true));
  });

  for (final (name, size) in [('desktop', const Size(1280, 900)), ('phone', const Size(390, 844))]) {
    testWidgets('设置 → LTX 镜像: the state, the movies to switch, all switched ($name)', (tester) async {
      final calls = <String>[];
      await _show(tester, LtxPage(api: _api(calls)), size: size);
      expect(calls.take(2), ['GET /api/ltx', 'GET /api/ltx/items?state=switch']);
      expect(find.textContaining('已同步 2 小时前 · 镜像上 9 部 · 片库里 7 部'), findsOneWidget);
      expect(find.text('可切换 1'), findsOneWidget);
      expect(find.text('IPX-100'), findsOneWidget);
      expect(tester.widget<TextField>(find.widgetWithText(TextField, '访问令牌（可选）')).obscureText, isTrue);
      expect(tester.takeException(), isNull); // nothing overflows

      // the ones to replace: one is downloading already
      await tester.tap(find.text('可替换 2'));
      await tester.pumpAndSettle();
      expect(find.text('ABP-001'), findsOneWidget);
      expect(find.text('下载中 42%'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '替换'), findsOneWidget);

      // all switched, once asked
      await tester.tap(find.text('可切换 1'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('全部切换'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部切换'));
      await tester.pumpAndSettle();
      expect(find.text('全部切换到 LTX 版本？'), findsOneWidget);
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('全部切换')));
      await tester.pumpAndSettle();
      expect(calls, contains('POST /api/ltx/apply {"all":true,"state":"switch"}')); // (that kind only)
      expect(find.text('已切换 1 部'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('设置 → LTX 镜像: saved with a new token (sent once, never shown), a mirror tried', (tester) async {
    final calls = <String>[];
    await _show(tester, LtxPage(api: _api(calls)));
    await tester.enterText(find.widgetWithText(TextField, '访问令牌（可选）'), 'new-token');
    await tester.tap(find.widgetWithText(SwitchListTile, '自动替换'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final put = calls.firstWhere((c) => c.startsWith('PUT /api/ltx'));
    final body = jsonDecode(put.substring('PUT /api/ltx '.length)) as Map;
    expect(body, {'url': 'https://mirror.example/javhub-ltx.json', 'nfo': true, 'auto': true, 'daily': 10, 'token': 'new-token'});
    expect(find.text('new-token'), findsNothing); // the field is emptied

    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();
    expect(calls.last, 'POST /api/ltx/test {"url":"https://mirror.example/javhub-ltx.json","token":null}');
    expect(find.text('读到 9 部（2 页），片库里有 8 部'), findsOneWidget);
    expect(find.textContaining('认不出番号'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('设置: the LTX line', (tester) async {
    await _show(tester, Scaffold(body: Card(child: LtxTile(api: _api([])))));
    expect(find.text('LTX 版本 3 部 · 可切换 1 · 可替换 2'), findsOneWidget);
  });
}
