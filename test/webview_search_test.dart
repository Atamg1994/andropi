import 'dart:convert';

import 'package:andropi/agent/webview_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final payload = jsonEncode({
    'state': 'results',
    'url': 'https://www.google.com/search?q=test',
    'results': [
      {'title': 'First', 'url': 'https://one.example/', 'snippet': 'one'},
    ],
  });

  test('reads plain JSON', () {
    final m = unwrapWebViewSearchAnswer(payload);
    expect(m, isNotNull);
    expect(m!['state'], 'results');
    expect((m['results'] as List).length, 1);
  });

  test('reads JSON wrapped in a JSON string once or twice (Android WebView)', () {
    final once = jsonEncode(payload);
    final twice = jsonEncode(once);
    for (final raw in [once, twice]) {
      final m = unwrapWebViewSearchAnswer(raw);
      expect(m, isNotNull);
      expect(m!['state'], 'results');
      expect(((m['results'] as List).first as Map)['url'], 'https://one.example/');
    }
  });

  test('reads an already decoded map', () {
    final m = unwrapWebViewSearchAnswer(jsonDecode(payload));
    expect(m!['state'], 'results');
  });

  test('rejects garbage and non-objects', () {
    expect(unwrapWebViewSearchAnswer(null), isNull);
    expect(unwrapWebViewSearchAnswer(''), isNull);
    expect(unwrapWebViewSearchAnswer('   '), isNull);
    expect(unwrapWebViewSearchAnswer('not json at all'), isNull);
    expect(unwrapWebViewSearchAnswer(42), isNull);
    expect(unwrapWebViewSearchAnswer('["a", "b"]'), isNull);
  });

  test('reads JSON string with quotes inside', () {
    final tricky = jsonEncode({
      'state': 'captcha',
      'url': 'https://www.google.com/sorry/index?continue="x"',
      'results': [],
    });
    final m = unwrapWebViewSearchAnswer(jsonEncode(tricky));
    expect(m!['state'], 'captcha');
    expect(m['url'], contains('continue='));
  });

  test('rewrites /goto links with the addresses the WebView reached', () {
    final answer = <String, dynamic>{
      'state': 'results',
      'results': [
        {'title': 'Goto', 'url': '/goto?url=CAESabc', 'snippet': 'g'},
        {'title': 'Direct', 'url': 'https://two.example/', 'snippet': 'd'},
        {'title': 'Still', 'url': '/goto?url=CAESdef', 'snippet': 's'},
      ],
    };
    final out = withResolvedResultUrls(answer, {
      '/goto?url=CAESabc': 'https://one.example/page',
    });
    final list = out['results'] as List;
    expect((list[0] as Map)['url'], 'https://one.example/page');
    expect((list[1] as Map)['url'], 'https://two.example/');
    expect((list[2] as Map)['url'], '/goto?url=CAESdef');
  });

  test('leaves an answer alone when nothing was resolved', () {
    final answer = <String, dynamic>{
      'results': [
        {'url': '/goto?url=CAESabc'},
      ],
    };
    expect(withResolvedResultUrls(answer, const {}), same(answer));
  });
}
