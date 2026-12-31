import 'dart:convert';

/// `runJavaScriptReturningResult` on Android may return the JSON string
/// wrapped in a JSON string once or twice; unwrap until it is a map.
/// Returns null when the value is not a JSON object at all.
Map<String, dynamic>? unwrapWebViewSearchAnswer(Object? raw) {
  var v = raw;
  for (var i = 0; i < 4; i++) {
    if (v is Map) return v.cast<String, dynamic>();
    if (v is! String) return null;
    final t = v.trim();
    if (t.isEmpty) return null;
    try {
      v = jsonDecode(t);
    } catch (_) {
      return null;
    }
  }
  return v is Map ? v.cast<String, dynamic>() : null;
}

/// Replaces Google's opaque `/goto?…` result links in a WebView answer with the
/// real addresses the WebView reached while resolving them.
Map<String, dynamic> withResolvedResultUrls(
  Map<String, dynamic> answer,
  Map<String, String> resolved,
) {
  final list = answer['results'];
  if (list is! List || resolved.isEmpty) return answer;
  final out = <dynamic>[];
  for (final item in list) {
    if (item is Map) {
      final m = item.cast<String, dynamic>();
      final url = m['url'];
      if (url is String) {
        final target = resolved[url];
        if (target != null && target.isNotEmpty) m['url'] = target;
      }
      out.add(m);
    } else {
      out.add(item);
    }
  }
  answer['results'] = out;
  return answer;
}
