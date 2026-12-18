import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'theme.dart';

/// Renders HTML in a WebView. With [live], it re-renders as the source grows,
/// so a page the agent is still writing builds up in front of the user.
class HtmlPreviewScreen extends StatefulWidget {
  const HtmlPreviewScreen({super.key, required this.title, required this.source, this.baseDir, this.live, this.url});

  /// Opens a URL in the phone's browser. The app sets this once at startup
  /// (`HomeShell`), because the preview is opened from screens that have no
  /// handle on the agent.
  static Future<void> Function(String url)? openExternal;

  /// A running server to show instead of HTML source (dev servers on localhost).
  final String? url;

  /// Opens a live URL, e.g. a dev server the agent started.
  static Future<void> openUrl(BuildContext context, {required String title, required String url}) =>
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => HtmlPreviewScreen(title: title, source: () => '', url: url),
        ),
      );

  final String title;
  final String Function() source;

  /// Directory relative links (css, js, images) resolve against.
  final String? baseDir;
  final Listenable? live;

  static Future<void> open(
    BuildContext context, {
    required String title,
    required String Function() source,
    String? baseDir,
    Listenable? live,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => HtmlPreviewScreen(title: title, source: source, baseDir: baseDir, live: live),
      ),
    );
  }

  @override
  State<HtmlPreviewScreen> createState() => _HtmlPreviewScreenState();
}

class _HtmlPreviewScreenState extends State<HtmlPreviewScreen> {
  late final WebViewController controller;
  final _urlCtrl = TextEditingController();
  final _urlFocus = FocusNode();
  String? loaded;
  String? _url;
  bool _canBack = false;
  bool _canForward = false;
  Timer? debounce;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.white)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            if (mounted) setState(() => loading = true);
            _setUrl(url);
          },
          onPageFinished: (_) {
            if (mounted) setState(() => loading = false);
            _fixTargets();
            _syncNav();
          },
          onUrlChange: (change) {
            final url = change.url;
            if (url != null) _setUrl(url);
            _syncNav();
          },
        ),
      );
    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      // Lets pages the agent wrote load their sibling css/js/images.
      platform.setAllowFileAccess(true);
    }
    widget.live?.addListener(_onSourceChanged);
    _reload();
  }

  /// Keeps the address field showing where the page actually is, unless the
  /// user is typing in it right now.
  void _setUrl(String url) {
    if (url == _url) return;
    _url = url;
    if (!mounted) return;
    setState(() {
      if (!_urlFocus.hasFocus) _urlCtrl.text = url;
    });
  }

  /// Back/forward are what a browser shows: ask the WebView what it can do.
  Future<void> _syncNav() async {
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      final url = await controller.currentUrl();
      if (!mounted) return;
      setState(() {
        _canBack = back;
        _canForward = forward;
        if (url != null && url.isNotEmpty) {
          _url = url;
          if (!_urlFocus.hasFocus) _urlCtrl.text = url;
        }
      });
    } catch (_) {}
  }

  /// Address the user typed: bare hosts get https, anything else loads as is.
  void _go(String input) {
    var text = input.trim();
    if (text.isEmpty) return;
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null) return;
    _urlFocus.unfocus();
    controller.loadRequest(uri);
  }

  Future<void> _openExternal() async {
    final url = (_url ?? '').trim().isNotEmpty ? _url!.trim() : _urlCtrl.text.trim();
    if (url.isEmpty || url.startsWith('about:')) return;
    final open = HtmlPreviewScreen.openExternal;
    if (open == null) return;
    try {
      await open(url);
    } catch (_) {}
  }

  @override
  void dispose() {
    widget.live?.removeListener(_onSourceChanged);
    debounce?.cancel();
    _urlCtrl.dispose();
    _urlFocus.dispose();
    super.dispose();
  }

  /// Pages built for a browser open things in another tab (`target="_blank"`,
  /// `window.open`); a WebView has no tabs, so those clicks look dead. Point
  /// every one of them back at this view.
  void _fixTargets() {
    controller
        .runJavaScript('''
      (() => {
        const fix = () => document.querySelectorAll('a[target], form[target], area[target]').forEach((el) => {
          const t = (el.getAttribute('target') || '').toLowerCase();
          if (t && t !== '_self') el.setAttribute('target', '_self');
        });
        fix();
        if (window.__andropiNav) return;
        window.__andropiNav = true;
        const open = window.open;
        window.open = (url) => { if (url) location.href = String(url); return null; };
        window.__andropiOpen = open;
        try {
          new MutationObserver(fix).observe(document.documentElement, {
            childList: true, subtree: true, attributes: true, attributeFilter: ['target'],
          });
        } catch (e) {}
        document.addEventListener('click', fix, true);
      })();
    ''')
        .catchError((Object _) {});
  }

  void _onSourceChanged() {
    if (debounce?.isActive ?? false) return;
    debounce = Timer(const Duration(milliseconds: 400), _reload);
  }

  void _reload({bool force = false}) {
    if (widget.url != null) {
      controller.loadRequest(Uri.parse(widget.url!));
      return;
    }
    if (!mounted) return;
    final html = widget.source();
    if (!force && html == loaded) return;
    loaded = html;
    final base = widget.baseDir == null ? null : Uri.directory(widget.baseDir!).toString();
    controller.loadHtmlString(html, baseUrl: base);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Row(
          children: [
            Flexible(child: Text(widget.title, overflow: TextOverflow.ellipsis)),
            if (widget.live != null) ...[
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(color: p.success.withValues(alpha: 0.5)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(color: p.success, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 5),
                    Text('Live', style: TextStyle(fontSize: 11, color: p.success)),
                  ],
                ),
              ),
            ],
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Reload',
            icon: const Icon(LucideIcons.refreshCw, size: 20),
            onPressed: () => _reload(force: true),
          ),
          const SizedBox(width: 4),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(47),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Browser-style row: back, forward, address, open in the phone's browser.
              Container(
                height: 45,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Back',
                      icon: const Icon(LucideIcons.chevronLeft, size: 22),
                      onPressed: _canBack
                          ? () async {
                              await controller.goBack();
                              await _syncNav();
                            }
                          : null,
                    ),
                    IconButton(
                      tooltip: 'Forward',
                      icon: const Icon(LucideIcons.chevronRight, size: 22),
                      onPressed: _canForward
                          ? () async {
                              await controller.goForward();
                              await _syncNav();
                            }
                          : null,
                    ),
                    Expanded(
                      child: TextField(
                        controller: _urlCtrl,
                        focusNode: _urlFocus,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        enableSuggestions: false,
                        textInputAction: TextInputAction.go,
                        onSubmitted: _go,
                        style: const TextStyle(fontFamily: mono, fontSize: 12.5),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: 'Адрес',
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                          suffixIcon: IconButton(
                            tooltip: 'Открыть в браузере',
                            icon: const Icon(LucideIcons.externalLink, size: 17),
                            onPressed: _openExternal,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                ),
              ),
              loading
                  ? LinearProgressIndicator(minHeight: 2, color: p.muted, backgroundColor: p.border)
                  : Divider(height: 2, thickness: 1, color: p.border),
            ],
          ),
        ),
      ),
      // Hybrid composition lets Android draw the WebView itself. The default
      // texture mode copies every frame into Flutter, which for animated pages
      // means a buffer lock (and a "lockHardwareCanvas" log line) per frame.
      body: controller.platform is AndroidWebViewController
          ? WebViewWidget.fromPlatformCreationParams(
              params: AndroidWebViewWidgetCreationParams(
                controller: controller.platform as AndroidWebViewController,
                displayWithHybridComposition: true,
              ),
            )
          : WebViewWidget(controller: controller),
    );
  }
}
