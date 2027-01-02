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
  String? _lastMainFrameError;
  /// The address the WebView was sent to while resolving a `/goto` link.
  String? _resolveTarget;
  String? _lastBlockedUrl;
  Completer<String?>? _resolveCompleter;
  bool _resolving = false;

  static bool _isGoogleHost(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host == 'google.com' || host.endsWith('.google.com') || RegExp(r'\.google\.[a-z]+$').hasMatch(host);
  }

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
          onNavigationRequest: (nav) {
            // Search pages may only live on Google (including consent and /sorry).
            if (nav.isMainFrame && !_isGoogleHost(nav.url)) {
              // While resolving a result link this is the answer: the page the
              // /goto token points to. Do not load it, the URL is enough.
              if (_resolving) {
                _resolveTarget = nav.url;
                _lastBlockedUrl = nav.url;
                _log('resolve hit ${_safeUrl(nav.url)}');
                _completeResolve(nav.url);
                return NavigationDecision.prevent;
              }
              _log('blocked navigation ${_safeUrl(nav.url)}');
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageFinished: (url) {
            _log('page finished ${_safeUrl(url)}');
            // WebView still fires onPageFinished ~10ms after a prevented
            // navigation; ignore that trailing event for the previous hit.
            if (url == _lastBlockedUrl) {
              _lastBlockedUrl = null;
              return;
            }
            // A redirect WebView did not report through onNavigationRequest
            // (no interception) ends here as loaded page.
            if (_resolving && url.startsWith('http') && !_isGoogleHost(url)) {
              _log('resolve hit (finished) ${_safeUrl(url)}');
              _completeResolve(url);
            }
          },
          onWebResourceError: (err) {
            if (err.isForMainFrame == true) {
              _lastMainFrameError = '${err.errorCode} ${err.description ?? ''}'.trim();
              _log('main frame error $_lastMainFrameError');
            }
          },
        ),
      );
    final platform = c.platform;
    if (platform is AndroidWebViewController) {
      platform.setAllowFileAccess(false);
      try {
        platform.setOnConsoleMessage((message) {
          // Only errors: YouTube and Google log dozens of harmless warnings.
          if (message.level == JavaScriptLogLevel.error) {
            _log('console error: ${message.message}');
          }
        });
      } catch (_) {}
    }
    _controller = c;
    return c;
  }

  // Full raw answers (HTML-free but large) are written only with
  // --dart-define=ANDROPI_WEBSEARCH_DEBUG=true.
  static const bool _debug = bool.fromEnvironment('ANDROPI_WEBSEARCH_DEBUG');

  static String _safeUrl(String? url) {
    var text = (url ?? '')
        .replaceAllMapped(RegExp(r'([?&](?:gsessionid|gs_lcrp|ved|ei|opi|usg)=)[^&\s]*'),
            (m) => '${m[1]}…')
        .replaceAllMapped(RegExp(r'([?&](?:q|query)=)[^&\s]*'), (m) => '${m[1]}…');
    return text.length > 200 ? text.substring(0, 200) : text;
  }

  Future<void> _run(_Request req) async {
    final controller = _ensureController();
    final started = DateTime.now();
    // A normal answer (results or not) must come fast so the next engine (Bing) can
    // step in; the long timeout is only for a captcha/consent the user is solving.
    var deadline = started.add(Duration(seconds: req.searchTimeoutSec));
    final hardDeadline = started.add(Duration(milliseconds: req.timeoutMs));
    final backgroundGiveUp = started.add(const Duration(seconds: 12));
    _lastMainFrameError = null;
    var aiWait = 0;
    var lastAi = '';
    try {
      // Mark the old document: until the new one replaces it, its DOM belongs to the
      // previous search (a repeated query has the same URL, so URL comparison is not enough).
      try {
        await controller.runJavaScript('window.__andropiOld = true');
      } catch (_) {}
      await controller.loadRequest(Uri.parse(req.url));
    } catch (e) {
      _log('load failed request=${req.requestId} ${_short(e)}');
      await _reply(req, error: 'WebView could not open the search page');
      return;
    }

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
      if (_lastMainFrameError != null) {
        final err = _lastMainFrameError!;
        _log('request=${req.requestId} main frame error: $err');
        await _reply(req, error: 'WebView could not load Google: $err');
        return;
      }
      attempts++;
      final life = WidgetsBinding.instance.lifecycleState;
      final inBackground = life == AppLifecycleState.paused || life == AppLifecycleState.hidden;
      if (inBackground && DateTime.now().isAfter(backgroundGiveUp)) {
        _log('request=${req.requestId} app is in background, giving up');
        await _reply(req, error: 'AndroPI is in the background: Google via WebView needs the app open');
        return;
      }
      Object? raw;
      try {
        final old = await controller.runJavaScriptReturningResult('window.__andropiOld === true').timeout(const Duration(seconds: 6));
        if ('$old' == 'true') {
          if (attempts % 10 == 0) _log('poll request=${req.requestId} attempt=$attempts old page');
          continue;
        }
        raw = await controller.runJavaScriptReturningResult(req.script).timeout(const Duration(seconds: 12));
      } catch (e) {
        if (attempts % 10 == 0) _log('poll request=${req.requestId} attempt=$attempts eval error ${_short(e)}');
        continue;
      }
      if (_debug && attempts == 1) {
        _log('page request=${req.requestId} ${_short(raw).substring(0, _short(raw).length > 240 ? 240 : _short(raw).length)}');
      }
      final answer = unwrapWebViewSearchAnswer(raw);
      if (answer == null) {
        if (attempts % 10 == 0) _log('poll request=${req.requestId} attempt=$attempts answer=${_short(raw)}');
        continue;
      }
      final pageUrl = answer['url'] as String? ?? '';
      final state = (answer['state'] as String? ?? '').toLowerCase();
      final count = (answer['results'] as List?)?.length ?? 0;
      final diag = answer['diag'];
      if (attempts == 1 || attempts % 4 == 1 || state == 'results' || state == 'captcha' || state == 'consent') {
        // Full diagnostics (samples and HTML chains) only with
        // --dart-define=ANDROPI_WEBSEARCH_DEBUG=true: by default log just the counts.
        final shown = diag is Map
            ? (_debug
                ? diag
                : {
                    if (diag['anchors'] != null) 'anchors': diag['anchors'],
                    if (diag['h3'] != null) 'h3': diag['h3'],
                    if (diag['headings'] != null) 'headings': diag['headings'],
                  })
            : diag;
        _log('poll request=${req.requestId} attempt=$attempts state=$state results=$count pass=${answer['pass'] ?? 0} title=${_safeUrl(answer['title'] as String?)} diag=${shown ?? '{}'}');
      }
      if (_debug && (attempts == 1 || attempts == 9)) {
        final rawText = _short(raw);
        _log('raw request=${req.requestId} attempt=$attempts ${rawText.length > 6000 ? rawText.substring(0, 6000) : rawText}');
      }
      if (state == 'results') {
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
        final settled = stableCount >= 2 || count >= 10 || waited > const Duration(seconds: 8);
        if (!settled) continue;
        // Google's AI answer streams in after the links: give it a few polls more
        // before leaving the page, and let it finish streaming.
        final aiText = req.aiAnswer ? (answer['ai'] as String? ?? '').trim() : '';
        if (req.aiAnswer && DateTime.now().isBefore(deadline)) {
          if (aiText.isEmpty && aiWait < 10) {
            aiWait++;
            continue;
          }
          if (aiText.isNotEmpty && aiText != lastAi && aiWait < 20) {
            lastAi = aiText;
            aiWait++;
            continue;
          }
        }
        final total = DateTime.now().difference(started).inMilliseconds;
        _log(
          'results request=${req.requestId} count=$count ai=${aiText.length} pass=${answer['pass'] ?? 0} attempts=$attempts '
          'first_results_ms=${DateTime.now().difference(firstResultsAt).inMilliseconds} total_ms=$total url=${_safeUrl(pageUrl)}',
        );
        // Google wraps result links in opaque /goto?url=CAES… tokens that only
        // redirect from a real browser session: let the same WebView walk them
        // and keep the addresses it lands on. A failure here must not lose the answer.
        var resolved = const <String, String>{};
        try {
          resolved = await _resolveGotoLinks(req, answer);
        } catch (e) {
          _log('resolve failed request=${req.requestId} ${_short(e)}');
        }
        final rawText = raw is String ? raw : jsonEncode(raw);
        await _reply(req, value: resolved.isEmpty ? rawText : jsonEncode(answer));
        return;
      }
      if (state == 'captcha' || state == 'consent') {
        // The user may need a while: allow the full request timeout from now on.
        deadline = hardDeadline;
        final title = state == 'captcha' ? 'Google просит проверку' : 'Google просит согласие на cookies';
        final message = state == 'captcha'
            ? 'Пройди проверку ниже — поиск продолжится сам, окно закроется.'
            : 'Прими cookies в окне ниже — поиск продолжится сам, окно закроется.';
        if (!modalShown) {
          modalShown = true;
          modalIsHelp = true;
          _log('request=${req.requestId} needs user: $state url=${_safeUrl(pageUrl)}');
          _showModal(req, title: title, message: message);
        } else if (modalIsHelp) {
          _modalKey?.currentState?.update(title, message);
        }
        continue;
      }
      // The verify interstitial stays on the page; the script already pressed Continue.
      if (state == 'verifying' && DateTime.now().isAfter(backgroundGiveUp)) {
        _log('request=${req.requestId} stuck on verifying interstitial, giving up');
        await _reply(req, error: 'Google keeps asking to verify the request');
        return;
      }
    }
    _log('timeout request=${req.requestId} after $attempts polls');
    await _reply(req, error: 'Google via WebView timed out after $attempts polls');
  }

  bool _modalClosedByUser = false;
  GlobalKey<_WebViewSearchScreenState>? _modalKey;

  /// Walks the `/goto?…` links of an answer through the WebView while the Google
  /// session is still open, rewriting the answer with the real addresses.
  /// Returns the map url -> resolved url (empty when nothing resolved).
  Future<Map<String, String>> _resolveGotoLinks(_Request req, Map<String, dynamic> answer) async {
    // The user can turn link resolution off in the web_search settings.
    if (!req.resolveLinks) return const {};
    final list = answer['results'];
    if (list is! List) return const {};
    final pending = <String>[];
    for (final item in list) {
      if (item is! Map) continue;
      final url = item['url'];
      if (url is String && url.startsWith('/')) pending.add(url);
    }
    if (pending.isEmpty) return const {};
    final started = DateTime.now();
    final budget = started.add(Duration(seconds: req.resolveBudgetSec));
    final resolved = <String, String>{};
    for (final path in pending) {
      if (req.cancelled || DateTime.now().isAfter(budget)) break;
      final target = await _resolveGoto(path, req.resolveLinkSec);
      if (target != null && target.isNotEmpty) resolved[path] = target;
    }
    _log(
      'resolve request=${req.requestId} goto=${pending.length} resolved=${resolved.length} '
      'ms=${DateTime.now().difference(started).inMilliseconds}',
    );
    if (resolved.isNotEmpty) withResolvedResultUrls(answer, resolved);
    return resolved;
  }

  /// Loads one Google redirect token and waits for the foreign address it leads
  /// to. No WebView call is awaited for long here: a platform channel answer
  /// that never comes back (busy page, dialog) must not hang the search.
  Future<String?> _resolveGoto(String path, int linkSec) async {
    final controller = _controller;
    if (controller == null) return null;
    final full = path.startsWith('/') ? 'https://www.google.com$path' : path;
    _resolveTarget = null;
    final completer = Completer<String?>();
    _resolveCompleter = completer;
    _resolving = true;
    Timer? ticker;
    var ticks = 0;
    try {
      // loadRequest itself is fire-and-forget: only its future is not trusted.
      unawaited(controller.loadRequest(Uri.parse(full)).then<void>((_) {}, onError: (Object _) {}));
      ticker = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (completer.isCompleted) return;
        // Google's "verifying your request" page needs its Continue button pressed.
        if (ticks++ % 2 == 0) unawaited(_pressContinue(controller));
      });
      return await completer.future.timeout(
        Duration(seconds: linkSec),
        onTimeout: () {
          _log('resolve timeout ${_safeUrl(full)}');
          return _resolveTarget;
        },
      );
    } catch (_) {
      return null;
    } finally {
      ticker?.cancel();
      _resolving = false;
      _resolveCompleter = null;
      _resolveTarget = null;
    }
  }

  void _completeResolve(String url) {
    final c = _resolveCompleter;
    if (c != null && !c.isCompleted) c.complete(url);
  }

  /// Presses the Continue button of Google's anti-bot page; bounded so a busy
  /// page cannot block the caller.
  Future<void> _pressContinue(WebViewController controller) async {
    try {
      await controller
          .runJavaScript(
            r'''(() => { const b = Array.from(document.querySelectorAll("a,button,input[type=submit]")).find((el) => /^(Continue|Продолжить|Продовжити)$/i.test((el.textContent || el.value || "").trim())); if (b) b.click(); })()''',
          )
          .timeout(const Duration(milliseconds: 1500));
    } catch (_) {}
  }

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
    this.resolveLinks = true,
    this.resolveBudgetSec = 30,
    this.resolveLinkSec = 12,
    this.searchTimeoutSec = 40,
    this.aiAnswer = false,
  });

  final int requestId;
  final String url;
  final String script;
  final int timeoutMs;

  /// Whether Google's `/goto` links should be walked to their real addresses.
  final bool resolveLinks;

  /// How long the whole resolution may take (seconds).
  final int resolveBudgetSec;

  /// How long one `/goto` link may take (seconds).
  final int resolveLinkSec;

  /// How long the page may take to show Google's results (seconds).
  final int searchTimeoutSec;

  /// Whether Google's AI answer is expected on the page (full page, no gbv=1).
  final bool aiAnswer;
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
      resolveLinks: r['resolveLinks'] != false,
      resolveBudgetSec: ((r['resolveBudgetSec'] as num?)?.toInt() ?? 30).clamp(5, 120).toInt(),
      resolveLinkSec: ((r['resolveLinkSec'] as num?)?.toInt() ?? 12).clamp(3, 60).toInt(),
      searchTimeoutSec: ((r['searchTimeoutSec'] as num?)?.toInt() ?? 40).clamp(10, 120).toInt(),
      aiAnswer: r['aiAnswer'] == true,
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
