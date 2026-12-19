/// Unsent composer text, remembered per chat.
///
/// Switching chats keeps whatever you were typing: leaving one saves its text
/// and coming back restores it, so nothing has to be retyped.
class ChatDrafts {
  ChatDrafts._();

  static final Map<String, String> _text = {};

  static String get(String key) => _text[key] ?? '';

  static void save(String key, String text) {
    if (text.trim().isEmpty) {
      _text.remove(key);
      return;
    }
    _text[key] = text;
  }

  static void clear(String key) => _text.remove(key);
}
