import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:javhub_desktop/api.dart';
import 'package:javhub_desktop/screens/reviews.dart';
import 'package:javhub_desktop/theme.dart';

Map<String, dynamic> _review(int i) =>
    {'user': '影迷$i', 'stars': i % 5 + 1, 'date': '2024-05-0${i % 9 + 1}', 'text': '第 $i 条：这部片很赞，演员的表演非常自然。' * (i == 0 ? 6 : 1), 'likes': i};

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json; charset=utf-8'});

/// JavHub answering /api/reviews/<code> with [reviews], and keeping a JavDB login.
JavHubApi _api(Map<String, dynamic> reviews, {List<String>? calls, int status = 200}) {
  var login = {'cookie_set': false, 'status': 'none'};
  return JavHubApi(
    client: MockClient((r) async {
      calls?.add('${r.method} ${r.url.path}${r.body.isEmpty ? '' : ' ${r.body}'}');
      if (r.url.path.startsWith('/api/reviews/')) return _json(reviews, status);
      if (r.url.path == '/api/settings/javdb') {
        if (r.method == 'PUT') login = {'cookie_set': true, 'status': 'ok', 'checked_at': 1700000000};
        if (r.method == 'DELETE') login = {'cookie_set': false, 'status': 'none'};
        return _json(login);
      }
      return http.Response('{}', 404);
    }),
  );
}

Future<void> _show(WidgetTester tester, Widget child, {Size size = const Size(1280, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: child)),
  ));
  await tester.pumpAndSettle();
}

const _base = {'code': 'SSIS-469', 'found': true, 'url': 'https://javdb.com/v/Mm2QnR', 'rating': 4.61, 'votes': 9119, 'count': 250};

void main() {
  for (final (name, size) in [('desktop', const Size(1280, 900)), ('phone', const Size(390, 844))]) {
    testWidgets('a movie\'s JavDB rating and short reviews ($name)', (tester) async {
      final calls = <String>[];
      final api = _api({..._base, 'login': 'ok', 'items': [for (var i = 0; i < 8; i++) _review(i)]}, calls: calls);
      await _show(tester, JavdbReviewsSection(code: 'SSIS-469', api: api), size: size);
      expect(calls, ['GET /api/reviews/SSIS-469']);
      expect(find.text('JavDB 评价'), findsOneWidget);
      expect(find.text('★ 4.61'), findsOneWidget);
      expect(find.text('9119 人评价 · 短评 250 条'), findsOneWidget);
      expect(find.text('影迷1'), findsOneWidget);
      expect(find.text('★★★☆☆'), findsWidgets);
      // the first six, then all of them
      expect(find.text('影迷7'), findsNothing);
      await tester.tap(find.text('显示全部 8 条'));
      await tester.pumpAndSettle();
      expect(find.text('影迷7'), findsOneWidget);
      expect(find.textContaining('设置 → JavDB 短评'), findsNothing);
      expect(tester.takeException(), isNull); // nothing overflows
    });
  }

  testWidgets('without a JavDB login: the rating, and where to set one; a login gone: said so', (tester) async {
    await _show(tester, JavdbReviewsSection(code: 'SSIS-469', api: _api({..._base, 'login': 'none', 'items': []})));
    expect(find.text('★ 4.61'), findsOneWidget);
    expect(find.textContaining('设置 → JavDB 短评'), findsOneWidget);
    await _show(
      tester,
      JavdbReviewsSection(code: 'SSIS-470', api: _api({..._base, 'login': 'expired', 'stale': true, 'items': [_review(1)]})),
    );
    expect(find.textContaining('JavDB 登录已失效'), findsOneWidget);
    expect(find.text('（以上是之前读到的短评）'), findsOneWidget);
    expect(find.text('影迷1'), findsOneWidget);
  });

  testWidgets('a movie JavDB does not have shows nothing; JavDB out of reach is said', (tester) async {
    await _show(tester, JavdbReviewsSection(code: 'NOPE-001', api: _api({'code': 'NOPE-001', 'found': false, 'items': []})));
    expect(find.text('JavDB 评价'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await _show(tester, JavdbReviewsSection(code: 'SSIS-471', api: _api({'error': 'JavDB 暂时连不上：timeout'}, status: 502)));
    expect(find.textContaining('JavDB 评价：'), findsOneWidget);
  });

  testWidgets('设置 → JavDB 短评: the login is pasted (never shown), tried, and can be cleared', (tester) async {
    final calls = <String>[];
    await _show(tester, Card(child: JavdbLoginTile(api: _api(const {}, calls: calls))));
    expect(find.textContaining('未设置'), findsOneWidget);
    await tester.tap(find.text('粘贴 Cookie'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '_jdb_session=abc; locale=zh');
    expect(tester.widget<TextField>(find.byType(TextField)).obscureText, isTrue);
    await tester.tap(find.text('保存并验证'));
    await tester.pumpAndSettle();
    expect(calls, contains('PUT /api/settings/javdb {"cookie":"_jdb_session=abc; locale=zh"}'));
    expect(find.textContaining('已登录'), findsOneWidget);
    expect(find.text('更换'), findsOneWidget);
    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    expect(calls.last, 'DELETE /api/settings/javdb');
    expect(find.textContaining('未设置'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
