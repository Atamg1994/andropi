import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../agent/agent_controller.dart';
import '../agent/webview_search.dart';
import 'theme.dart';

/// Runs the host's `webview_request` searches (web_search step 1: Google) in
/// the app's own WebView, separate from the browser preview's pages.
///
/// The host sends one request at a time and waits for `webview_result`; this
/// service answers with the raw string produced by the page script (the host
/// validates and unwraps it). One WebView means requests are queued.
///
/// Security: nothing is exposed to the page through addJavascriptInterface;
/// the script is evaluated with runJavaScriptReturningResult and its output
/// is treated purely as data by the host.
class WebViewSearchService {
  WebViewSearchService(this.agent, this._context);
  final AgentController agent;
  final BuildContext? Function() _context;

  StreamSubscription<Map<String, dynamic>>? _sub;
  WebViewController? _controller;
  final List<_Request> _queue = [];
  _Request? _current;
  bool _pumping = false;
  Route<void>? _modalRoute;
  BuildContext? _modalContext;
  String? _lastPageUrl;

  void start() {
    _sub ??= agent.client.records.listen(_onRecord);
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
    final active = _current;
    if (active != null) {
      active.cancelled = true;
      _current = null;
    }
    _queue.clear();
  }

  void _log(String line) {
    final dir = agent.client.paths['agentDir'];
    if (dir == null) return;
    try {
      final file = File('$dir/andropi/logs/websearch.log');
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
        '${DateTime.now().toIso8601String()} app: $line\n',
        mode: FileMode.append,
        flush: false,
      );
    } catch (_) {}
  }

  void _onRecord(Map<String, dynamic> r) {
    switch (r['type']) {
      case 'webview_request':
        final req = _Request.fromRecord(r);
        if (req == null) return;
        _queue.add(req);
        _log('queued request=${req.requestId} url=${req.url}');
        _pump();
      case 'webview_cancel':
        final id = (r['requestId'] as num?)?.toInt();
        if (id == null) return;
        _queue.removeWhere((q) => q.requestId == id);
        if (_current?.requestId == id) {
          _current!.cancelled = true;
          _log('cancelled request=$id');
        }
    }
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_queue.isNotEmpty) {
        final req = _queue.removeAt(0);
        _current = req;
        _log('start request=${req.requestId} url=${req.url}');
        try {
          await _run(req);
        } catch (e) {
          if (!req.replied) {
            _log('error request=${req.requestId} ${_short(e)}');
            await _reply(req, error: _short(e));
          }
        } finally {
          if (_current == req) _current = null;
          await _closeModal();
        }
      }
    } finally {
      _pumping = false;
    }
  }

  static String _short(Object? e) => e.toString().replaceAll('\n', ' ');

  WebViewController _ensureController() {
    final existing = _controller;
    if (existing != null) return existing;
    final c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.white)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) => _log('page started ${_safeUrl(url)}'),
          onPageFinished: (url) => _log('page finished ${_safeUrl(url)}'),
          onWebResourceError: (err) => _log('resource error ${err.errorCode} ${err.description}'),
        ),
      );
    final platform = c.platform;
    if (platform is AndroidWebViewController) {
      platform.setAllowFileAccess(false);
      try {
        platform.setOnConsoleMessage((message) {
          _log('console ${message.level}: ${message.message}');
        });
      } catch (_) {}
    }
    _controller = c;
    return c;
  }

  static String _safeUrl(String? url) {
    final text = url ?? '';
    return text.length > 200 ? text.substring(0, 200) : text;
  }

  Future<void> _run(_Request req) async {
    final controller = _ensureController();
    try {
      await controller.loadRequest(Uri.parse(req.url));
    } catch (e) {
      _log('load failed request=${req.requestId} ${_short(e)}');
      await _reply(req, error: 'WebView could not open the search page');
      return;
    }

    final started = DateTime.now();
    final deadline = started.add(Duration(milliseconds: req.timeoutMs));
    final visibleAfter = started.add(const Duration(seconds: 20));
    final backgroundGiveUp = started.add(const Duration(seconds: 5));
    // While the previous page is still on screen (load not committed yet) its DOM
    // belongs to the old request, so answers from it are ignored.
    final staleUrl = _lastPageUrl;
    var attempts = 0;
    var modalShown = false;
    var modalIsHelp = false;
    var lastCount = -1;
    var stableCount = 0;
    DateTime? firstResultsAt;
    _modalClosedByUser = false;

    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (req.cancelled) {
        _log('stopped request=${req.requestId} (cancelled)');
        await _reply(req, error: 'Search cancelled');
        return;
      }
      if (modalShown && _modalClosedByUser) {
        _log('request=${req.requestId} user closed the Google page');
        await _reply(req, error: 'User closed the Google page before results appeared');
        return;
      }
      attempts++;
      final life = WidgetsBinding.instance.lifecycleState;
      final inBackground = life != null && life != AppLifecycleState.resumed;
      if (inBackground && DateTime.now().isAfter(backgroundGiveUp)) {
        _log('request=${req.requestId} app is in background, giving up');
        await _reply(req, error: 'AndroPI is in the background: Google via WebView needs the app open');
        return;
      }
      if (attempts == 1) {
        // First poll: see what is on the page (URL, title, counts) for the log.
        try {
          final where = await controller.runJavaScriptReturningResult(
            'JSON.stringify({url: location.href, title: document.title, links: document.querySelectorAll("a[href]").length, h3: document.querySelectorAll("h3").length, headings: document.querySelectorAll("[role=heading]").length})',
          );
          _log('page request=${req.requestId} ${_short(where)}');
        } catch (e) {
          _log('page request=${req.requestId} eval error ${_short(e)}');
        }
      }
      Object? raw;
      try {
        raw = await controller.runJavaScriptReturningResult(req.script);
      } catch (e) {
        if (attempts % 10 == 0) _log('poll request=${req.requestId} attempt=$attempts eval error ${_short(e)}');
        continue;
      }
      final answer = unwrapWebViewSearchAnswer(raw);
      final pageUrl = answer?['url'] as String? ?? '';
      final resolving = req.url.contains('/goto?') || req.url.contains('/url?');
      // While the previous page is still on screen (the new load has not committed
      // yet) its DOM belongs to the old request, so answers from it are ignored.
      if (answer != null && !resolving && staleUrl != null && pageUrl.isNotEmpty && pageUrl == staleUrl) continue;
      // A redirect resolution is done once the page left Google's own domain
      // (an external site loads its own DOM); same-origin hops stay pending.
      if (answer != null && resolving) {
        final host = Uri.tryParse(pageUrl)?.host ?? '';
        if (host.isEmpty || host.endsWith('google.com') || host.contains('.google.')) continue;
      }
      if (pageUrl.isNotEmpty) _lastPageUrl = pageUrl;
      if (answer == null) {
        if (attempts % 10 == 0) _log('poll request=${req.requestId} attempt=$attempts answer=${_short(raw)}');
        continue;
      }
      final state = resolving ? 'results' : (answer['state'] as String? ?? '').toLowerCase();
      final count = (answer['results'] as List?)?.length ?? 0;
      if (modalShown && _modalClosedByUser) {
        _log('request=${req.requestId} user closed the Google page');
        await _reply(req, error: 'User closed the Google page before results appeared');
        return;
      }
      final diag = answer['diag'];
      if (attempts == 1 || attempts % 4 == 1 || state == 'results' || state == 'captcha' || state == 'consent') {
        final full = attempts == 1 || attempts == 5 || attempts == 13 || state != 'loading';
        final shown = diag is Map
            ? (full
                ? diag
                : {
                    if (diag['anchors'] != null) 'anchors': diag['anchors'],
                    if (diag['h3'] != null) 'h3': diag['h3'],
                    if (diag['headings'] != null) 'headings': diag['headings'],
                    if (diag['title'] != null) 'title': diag['title'],
                  })
            : diag;
        _log('poll request=${req.requestId} attempt=$attempts state=$state results=$count diag=${shown ?? '{}'}');
      }
      if (attempts == 1 || attempts == 9 || attempts == 17) {
        final rawText = _short(raw);
        _log('raw request=${req.requestId} attempt=$attempts ${rawText.length > 6000 ? rawText.substring(0, 6000) : rawText}');
      }
      if (state == 'results') {
        if (resolving) {
          _log('redirect resolved request=${req.requestId} to $pageUrl');
          await _reply(req, value: raw is String ? raw : jsonEncode(raw));
          return;
        }
        // Google renders results in waves: wait until the count stops growing
        // (two equal polls) or fills the page, so the answer is not half a page.
        if (count == lastCount) {
          stableCount++;
        } else {
          lastCount = count;
          stableCount = 0;
        }
        firstResultsAt ??= DateTime.now();
        final waited = DateTime.now().difference(firstResultsAt);
        final settled = stableCount >= 2 || count >= 10 || waited > const Duration(seconds: 5);
        if (!settled) continue;
        _log('results request=${req.requestId} count=$count attempts=$attempts');
        await _reply(req, value: raw is String ? raw : jsonEncode(raw));
        return;
      }
      if (state == 'captcha' || state == 'consent') {
        final title = state == 'captcha' ? 'Google просит проверку' : 'Google просит согласие на cookies';
        final message = state == 'captcha'
            ? 'Пройди проверку ниже — поиск продолжится сам, окно закроется.'
            : 'Прими cookies в окне ниже — поиск продолжится сам, окно закроется.';
        if (!modalShown) {
          modalShown = true;
          modalIsHelp = true;
          _showModal(req, title: title, message: message);
        } else if (modalIsHelp) {
          _modalKey?.currentState?.update(title, message);
        }
        continue;
      }
      // Still loading: after 20 s show the page so the user sees what is going on.
      if (!modalShown && DateTime.now().isAfter(visibleAfter)) {
        modalShown = true;
        modalIsHelp = false;
        _showModal(
          req,
          title: 'Поиск Google…',
          message: 'Страница открыта, ждём результаты. Закроешь окно — поиск пойдёт другим способом.',
        );
      }
    }
    _log('timeout request=${req.requestId} after $attempts polls');
    await _reply(req, error: 'Google via WebView timed out after ${attempts} polls');
  }

  bool _modalClosedByUser = false;
  GlobalKey<_WebViewSearchScreenState>? _modalKey;

  void _showModal(_Request req, {required String title, required String message}) {
    final ctx = _context();
    if (ctx == null || !ctx.mounted) {
      _log('request=${req.requestId} no UI context to show the Google page');
      return;
    }
    _log('show modal request=${req.requestId} title=$title');
    final key = GlobalKey<_WebViewSearchScreenState>();
    _modalKey = key;
    final nav = Navigator.of(ctx);
    final route = MaterialPageRoute<void>(
      builder: (_) => _WebViewSearchScreen(
        key: key,
        controller: _controller!,
        title: title,
        message: message,
      ),
    );
    _modalRoute = route;
    _modalContext = ctx;
    unawaited(
      nav.push(route).whenComplete(() {
        if (_modalRoute == route) {
          _modalRoute = null;
          _modalKey = null;
          _modalClosedByUser = true;
        }
      }),
    );
  }

  Future<void> _closeModal() async {
    final route = _modalRoute;
    final ctx = _modalContext;
    _modalRoute = null;
    _modalKey = null;
    if (route != null && ctx != null && ctx.mounted) {
      try {
        if (route.isActive) Navigator.of(ctx).removeRoute(route);
      } catch (_) {}
    }
  }

  Future<void> _reply(_Request req, {String? value, String? error}) async {
    if (req.replied) return;
    req.replied = true;
    final args = <String, dynamic>{'requestId': req.requestId};
    if (error != null) {
      args['error'] = error;
    } else {
      args['value'] = value ?? '';
    }
    try {
      await agent.client.call('webview_result', args);
    } catch (e) {
      _log('reply failed request=${req.requestId} ${_short(e)}');
    }
  }

}

class _Request {
  _Request({
    required this.requestId,
    required this.url,
    required this.script,
    required this.timeoutMs,
  });

  final int requestId;
  final String url;
  final String script;
  final int timeoutMs;
  bool cancelled = false;
  bool replied = false;

  static _Request? fromRecord(Map<String, dynamic> r) {
    final id = (r['requestId'] as num?)?.toInt();
    final url = r['url'] as String?;
    final script = r['script'] as String?;
    if (id == null || url == null || url.isEmpty || script == null || script.isEmpty) return null;
    return _Request(
      requestId: id,
      url: url,
      script: script,
      timeoutMs: (r['timeoutMs'] as num?)?.toInt() ?? 600000,
    );
  }
}

/// Shows the same search WebView to the user (captcha, consent or a slow page).
class _WebViewSearchScreen extends StatefulWidget {
  const _WebViewSearchScreen({
    super.key,
    required this.controller,
    required this.title,
    required this.message,
  });
  final WebViewController controller;
  final String title;
  final String message;

  @override
  State<_WebViewSearchScreen> createState() => _WebViewSearchScreenState();
}

class _WebViewSearchScreenState extends State<_WebViewSearchScreen> {
  late String title;
  late String message;

  @override
  void initState() {
    super.initState();
    title = widget.title;
    message = widget.message;
  }

  void update(String newTitle, String newMessage) {
    if (!mounted) return;
    setState(() {
      title = newTitle;
      message = newMessage;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        leading: IconButton(
          tooltip: 'Закрыть',
          icon: const Icon(LucideIcons.x, size: 22),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            decoration: BoxDecoration(
              color: p.raised,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Text(message, style: text.bodySmall),
          ),
          Expanded(child: WebViewWidget(controller: widget.controller)),
        ],
      ),
    );
  }
}
