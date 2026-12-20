import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Unsent composer text, remembered per chat.
///
/// Switching chats keeps whatever you were typing, and the text is written to
/// `<agentDir>/andropi/drafts.json` so it also survives the app being closed.
class ChatDrafts {
  ChatDrafts._();

  static final Map<String, String> _text = {};
  static String? _path;
  static bool _loaded = false;
  static Timer? _timer;

  /// [agentDir] is the agent's own folder (…/.pi/agent); the host reports it.
  static void init(String? agentDir) {
    if (agentDir == null || agentDir.isEmpty || _path != null) return;
    _path = '$agentDir/andropi/drafts.json';
    _load();
  }

  static void _load() {
    if (_loaded || _path == null) return;
    _loaded = true;
    try {
      final f = File(_path!);
      if (!f.existsSync()) return;
      final raw = jsonDecode(f.readAsStringSync());
      if (raw is Map) {
        raw.forEach((k, v) => _text['$k'] = '$v');
      }
    } catch (_) {
      // A damaged file must not break the composer.
    }
  }

  static String get(String key) {
    _load();
    return _text[key] ?? '';
  }

  /// Remembers the text and schedules a write; empty text drops the draft.
  static void save(String key, String text) {
    if (key.isEmpty) return;
    if (text.trim().isEmpty) {
      _text.remove(key);
    } else {
      _text[key] = text;
    }
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), flush);
  }

  /// Writes the drafts out now.
  static void flush() {
    _timer?.cancel();
    _timer = null;
    final path = _path;
    if (path == null) return;
    try {
      final f = File(path);
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      f.writeAsStringSync(jsonEncode(_text));
    } catch (_) {
      // Nothing to do: the draft is still in memory for this run.
    }
  }
}
