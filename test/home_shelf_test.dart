import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:javhub_desktop/api.dart';
import 'package:javhub_desktop/screens/home.dart';
import 'package:javhub_desktop/theme.dart';

String _code(int i) => 'SSIS-${i.toString().padLeft(3, '0')}';

/// JavHub with 40 movies watched, 30 picks and 25 recommendations (no pictures: no network).
JavHubApi _api(List<String> asked) => JavHubApi(
  client: MockClient((r) async {
    asked.add(r.url.path);
    final items = switch (r.url.path) {
      '/api/home/recent' => [
        for (var i = 0; i < 40; i++)
          {'id': 'm$i', 'code': _code(i), 'folder': _code(i), 'title': '${_code(i)} 标题', 'watched_at': 1700000000 + i,
            'progress': {'pos': 300, 'dur': 600, 'done': false, 'part': 0}},
      ],
      '/api/home/picks' => [for (var i = 0; i < 30; i++) {'id': 'p$i', 'code': 'ABP-$i', 'folder': 'ABP-$i', 'chinese_sub': i == 0}],
      '/api/home/recs' => [
        for (var i = 0; i < 25; i++) {'code': 'MIDV-$i', 'title': '推荐 $i', 'cover': '', 'reasons': ['和 SSIS-001 相似'], 'upcoming': i == 1, 'rating': 4.2},
      ],
      _ => null,
    };
    if (items == null) return http.Response('{}', 404);
    return http.Response(jsonEncode({'items': items}), 200, headers: {'content-type': 'application/json; charset=utf-8'});
  }),
);

Future<void> _show(WidgetTester tester, HomeShelf shelf, List<String> asked, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.dark), home: HomeShelfPage(shelf: shelf, api: _api(asked))));
  await tester.pumpAndSettle();
}

void main() {
  for (final (name, size) in [('desktop', const Size(1280, 800)), ('phone', const Size(390, 844))]) {
    testWidgets('最近观看 opens as a page with the whole history ($name)', (tester) async {
      final asked = <String>[];
      await _show(tester, HomeShelf.recent, asked, size);
      expect(asked, ['/api/home/recent']);
      expect(find.text('最近观看'), findsOneWidget);
      expect(find.textContaining('· 40 部'), findsOneWidget);
      expect(find.text(_code(0)), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsWidgets); // how far each was watched
      expect(tester.takeException(), isNull); // nothing overflows
      // all 40 are there, further down
      await tester.scrollUntilVisible(find.text(_code(39)), 400);
      expect(find.text(_code(39)), findsOneWidget);
    });
  }

  testWidgets('今日片库精选 and 每日新片推荐 open as grids of posters', (tester) async {
    final asked = <String>[];
    await _show(tester, HomeShelf.picks, asked, const Size(1280, 800));
    expect(find.textContaining('· 30 部'), findsOneWidget);
    expect(find.text('ABP-0'), findsOneWidget);
    expect(find.text('中字'), findsOneWidget);
    await _show(tester, HomeShelf.recs, asked, const Size(1280, 800));
    expect(asked, ['/api/home/picks', '/api/home/recs']);
    expect(find.textContaining('· 25 部'), findsOneWidget);
    expect(find.text('未发售'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
