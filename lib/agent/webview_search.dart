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
