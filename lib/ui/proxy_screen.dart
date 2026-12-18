import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/agent_controller.dart';
import '../agent/models.dart';
import 'custom_provider_sheet.dart';
import 'kit.dart';
import 'preview_screen.dart';
import 'theme.dart';

/// Endpoints the app talks to on loopback, and where they come from.
const _panelPort = 8720;
const _ecpaPort = 9317;
const _apiPort = 8317;
const _agPort = 8045;

/// Custom APIs and the local proxy: everything that decides which models the
/// agent can see. Endpoints are stored in models.json and take effect as soon
/// as they are saved (no restart). The panel and ECPA live in the Linux
/// container; when it is not installed the screen still reports whether they
/// answer on this device.
class ProxyScreen extends StatefulWidget {
  const ProxyScreen({super.key, required this.agent});
  final AgentController agent;

  @override
  State<ProxyScreen> createState() => _ProxyScreenState();
}

class _ProxyScreenState extends State<ProxyScreen> {
  Map<String, dynamic>? _status;
  Map<String, dynamic>? _secrets;
  String? _note;
  bool _busy = false;
  bool _loaded = false;
  bool _showPw = false;
  bool _showKey = false;
  bool _showAgKey = false;

  AgentController get agent => widget.agent;

  @override
  void initState() {
    super.initState();
    agent.refreshProviders().catchError((_) {});
    _probe();
  }

  Future<void> _probe() async {
    try {
      final s = await agent.features.proxyStatus();
      final k = await agent.features.proxySecrets().catchError((_) => <String, dynamic>{});
      if (mounted) {
        setState(() {
          _status = s;
          _secrets = k;
          _loaded = true;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _note = '$e';
          _loaded = true;
        });
      }
    }
  }

  Future<void> _run(bool start) async {
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final r = start ? await agent.features.proxyStart() : await agent.features.proxyStop();
      if (mounted) {
        final out = (r['output'] ?? '').toString().trim();
        setState(() {
          _status = r;
          _note = out.isEmpty ? (start ? 'Started' : 'Stopped') : out;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _note = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _up(String key) => _status?[key] == true;

  /// Antigravity start may download its binary on first run, so it reports
  /// progress in the note area instead of a spinner that looks stuck.
  Future<void> _agRun(bool start) async {
    setState(() {
      _busy = true;
      _note = start ? 'Starting Antigravity (первый запуск качает бинарник)…' : 'Stopping Antigravity…';
    });
    try {
      final r = start ? await agent.features.agStart() : await agent.features.agStop();
      if (mounted) {
        final log = ((r['log'] as List?) ?? const []).map((e) => '$e').join('\n').trim();
        setState(() {
          if (r['status'] is Map) _status = (r['status'] as Map).cast<String, dynamic>();
          _note = log.isEmpty ? (start ? 'Antigravity started' : 'Antigravity stopped') : log;
        });
        await _probe();
      }
    } catch (e) {
      if (mounted) setState(() => _note = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _secret(String key) => (_secrets?[key] ?? '').toString();

  /// Adds the local proxy as a custom endpoint with the key and model list it
  /// already has, so the models show up in the picker of this copy of the app.
  Future<void> _addProxyEndpoint() async {
    final baseUrl = _secret('baseUrl').isEmpty ? 'http://127.0.0.1:$_apiPort/v1' : _secret('baseUrl');
    final apiKey = _secret('apiKey');
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final list = await agent.discoverModels(baseUrl: baseUrl, apiKey: apiKey);
      // Pressing the button again updates the endpoint it made the first time.
      final clean = baseUrl.replaceAll(RegExp(r'/+$'), '');
      String? existing;
      for (final c in agent.customProviders) {
        if (c.id.startsWith('custom-') && c.baseUrl.replaceAll(RegExp(r'/+$'), '') == clean) existing = c.id;
      }
      await agent.saveCustomProvider({
        if (existing != null) 'id': existing,
        'name': 'ECPA proxy',
        'baseUrl': baseUrl,
        'api': 'openai-completions',
        'apiKey': apiKey,
        'models': [
          for (final m in list) {'id': m['id'], 'name': m['name'] ?? m['id']},
        ],
      });
      await agent.refreshProviders().catchError((_) {});
      if (mounted) {
        setState(() => _note = 'ECPA proxy saved as an endpoint with ${list.length} model${list.length == 1 ? '' : 's'}');
      }
    } catch (e) {
      if (mounted) setState(() => _note = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copy(String what, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$what copied')));
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final container = (_status?['container'] as Map?)?.cast<String, dynamic>();
    final installed = container?['installed'] == true && _status?['installed'] == true;
    final noneUp = !_up('panel') && !_up('ecpa') && !_up('api');

    return Scaffold(
      appBar: AppBar(title: const Text('APIs & proxy')),
      body: RefreshIndicator(
        onRefresh: _probe,
        child: ListenableBuilder(
          listenable: agent,
          builder: (context, _) {
            final endpoints = agent.customProviders;
            return ListView(
              padding: const EdgeInsets.only(top: 8, bottom: 40),
              children: [
                const SectionLabel('Proxy'),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: SurfaceCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'The panel manages the proxy, the model list and checkpoints. '
                          'Models reach the agent through the local API below.',
                          style: text.bodySmall,
                        ),
                        const SizedBox(height: 14),
                        _statusRow(context, 'Control panel', _panelPort, _up('panel')),
                        const SizedBox(height: 8),
                        _statusRow(context, 'ECPA web', _ecpaPort, _up('ecpa')),
                        const SizedBox(height: 8),
                        _statusRow(context, 'Antigravity', _agPort, _up('ag')),
                        const SizedBox(height: 8),
                        _statusRow(context, 'API', _apiPort, _up('api')),
                        if (_note != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            _note!,
                            style: text.bodySmall?.copyWith(fontFamily: 'mono', fontSize: 11.5),
                          ),
                        ],
                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _action(
                              context,
                              icon: LucideIcons.layoutDashboard,
                              label: 'Open panel',
                              enabled: _up('panel'),
                              onTap: () => HtmlPreviewScreen.openUrl(
                                context,
                                title: 'AndroPI',
                                url: 'http://127.0.0.1:$_panelPort/',
                              ),
                            ),
                            _action(
                              context,
                              icon: LucideIcons.shield,
                              label: 'ECPA',
                              enabled: _up('ecpa'),
                              onTap: () => HtmlPreviewScreen.openUrl(
                                context,
                                title: 'ECPA',
                                url: 'http://127.0.0.1:$_ecpaPort/',
                              ),
                            ),
                            _action(
                              context,
                              icon: LucideIcons.gauge,
                              label: 'Antigravity',
                              enabled: _up('ag'),
                              onTap: () => HtmlPreviewScreen.openUrl(
                                context,
                                title: 'Antigravity',
                                url: 'http://127.0.0.1:$_agPort/',
                              ),
                            ),
                            _action(
                              context,
                              icon: LucideIcons.copy,
                              label: 'Copy API address',
                              enabled: true,
                              onTap: () async {
                                final url = (_status?['apiUrl'] ?? 'http://127.0.0.1:$_apiPort/v1').toString();
                                await Clipboard.setData(ClipboardData(text: url));
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context)
                                      .showSnackBar(SnackBar(content: Text('$url copied')));
                                }
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _busy || container?['installed'] != true ? null : () => _run(true),
                                icon: const Icon(LucideIcons.play, size: 16),
                                label: const Text('Start'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _busy || noneUp ? null : () => _run(false),
                                icon: const Icon(LucideIcons.square, size: 16),
                                label: const Text('Stop'),
                              ),
                            ),
                          ],
                        ),
                        if (!installed) ...[
                          const SizedBox(height: 10),
                          Text(
                            container?['installed'] == true
                                ? 'No panel in this container yet. Open «Linux container» → «Install kit» — it adds the panel, '
                                    'the ECPA proxy and the commands right here, then Start works.'
                                : 'The Linux container is not installed in this copy of the app. '
                                    'Services started elsewhere (for example by the kit in another space) '
                                    'still show up here on the same ports. Install the container, then the kit, to '
                                    'start them from here.',
                            style: text.bodySmall?.copyWith(color: p.faint),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                const SectionLabel('Antigravity'),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: SurfaceCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Веб-панель и API-прокси Antigravity на порту 8045 (OpenAI/Anthropic/Gemini). '
                          'В терминале — команда «аг»: первый запуск сам поставит зависимости и бинарник.',
                          style: text.bodySmall,
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _busy || !_up('panel') ? null : () => _agRun(true),
                                icon: const Icon(LucideIcons.play, size: 16),
                                label: const Text('Поднять'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _busy || !_up('ag') ? null : () => _agRun(false),
                                icon: const Icon(LucideIcons.square, size: 16),
                                label: const Text('Остановить'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _up('panel')
                              ? 'Кнопки идут через панель (8720): она ставит аг и держит его живым.'
                              : 'Панель не запущена — сначала «Start» выше, потом эти кнопки.',
                          style: text.bodySmall?.copyWith(color: p.faint),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                const SectionLabel('Keys'),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: SurfaceCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _secretRow(
                          context,
                          label: 'ECPA web password',
                          hint: 'Signs in to http://127.0.0.1:$_ecpaPort/',
                          value: _secret('password'),
                          shown: _showPw,
                          onToggle: () => setState(() => _showPw = !_showPw),
                        ),
                        const SizedBox(height: 14),
                        _secretRow(
                          context,
                          label: 'API key',
                          hint: 'Bearer token for the local endpoint',
                          value: _secret('apiKey'),
                          shown: _showKey,
                          onToggle: () => setState(() => _showKey = !_showKey),
                        ),
                        const SizedBox(height: 14),
                        _secretRow(
                          context,
                          label: 'Antigravity key',
                          hint: 'Пароль веб-панели Antigravity и Bearer-токен её API',
                          value: _secret('agKey'),
                          shown: _showAgKey,
                          onToggle: () => setState(() => _showAgKey = !_showAgKey),
                        ),
                        const SizedBox(height: 14),
                        OutlinedButton.icon(
                          onPressed: _busy || !_up('api') ? null : _addProxyEndpoint,
                          icon: const Icon(LucideIcons.plugZap, size: 16),
                          label: const Text('Use as custom endpoint'),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          'The panel running on this phone hands these out; that copy of the app keeps the ECPA config in its own container.',
                          style: text.bodySmall?.copyWith(color: p.faint),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                SectionLabel(
                  'Custom APIs',
                  trailing: TextButton.icon(
                    onPressed: () => _add(context),
                    icon: const Icon(LucideIcons.plus, size: 16),
                    label: const Text('Add'),
                  ),
                ),
                if (endpoints.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: SurfaceCard(
                      child: Text(
                        'No custom endpoints yet. Add any server that speaks an OpenAI-compatible API — '
                        'the local proxy (http://127.0.0.1:$_apiPort/v1), Ollama, LM Studio, vLLM or your own gateway. '
                        'Models of a saved endpoint appear in the model picker immediately.',
                        style: text.bodySmall,
                      ),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: SettingsGroup(
                      children: [
                        for (final c in endpoints)
                          SettingsRow(
                            icon: LucideIcons.plug,
                            color: const Color(0xFF06B6D4),
                            title: c.name,
                            subtitle: '${c.id} · ${c.baseUrl} · ${c.modelIds.length} model${c.modelIds.length == 1 ? '' : 's'}'
                                '${c.hasKey ? '' : ' · no key'}',
                            trailing: IconButton(
                              icon: const Icon(LucideIcons.pencil, size: 16),
                              onPressed: () => _edit(context, c),
                            ),
                          ),
                      ],
                    ),
                  ),
                const SizedBox(height: 12),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    'Saved endpoints are written to models.json; the agent reloads them on save, so a restart is not needed.',
                    style: text.bodySmall?.copyWith(color: p.faint),
                  ),
                ),
                if (!_loaded)
                  const Padding(
                    padding: EdgeInsets.only(top: 24),
                    child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _secretRow(
    BuildContext context, {
    required String label,
    required String hint,
    required String value,
    required bool shown,
    required VoidCallback onToggle,
  }) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final known = value.isNotEmpty;
    final mask = known && !shown ? '${value.substring(0, value.length < 3 ? value.length : 3)}••••••' : value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label, style: text.bodyMedium)),
            if (known) ...[
              IconButton(
                tooltip: shown ? 'Hide' : 'Show',
                visualDensity: VisualDensity.compact,
                icon: Icon(shown ? LucideIcons.eyeOff : LucideIcons.eye, size: 18),
                onPressed: onToggle,
              ),
              IconButton(
                tooltip: 'Copy',
                visualDensity: VisualDensity.compact,
                icon: const Icon(LucideIcons.copy, size: 18),
                onPressed: () => _copy(label, value),
              ),
            ],
          ],
        ),
        SelectableText(
          known ? mask : '—',
          style: text.bodySmall?.copyWith(fontFamily: 'mono', fontSize: 12.5),
        ),
        const SizedBox(height: 4),
        Text(hint, style: text.bodySmall?.copyWith(color: p.faint)),
      ],
    );
  }

  Widget _statusRow(BuildContext context, String label, int port, bool up) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        Icon(LucideIcons.circle, size: 9, color: up ? p.success : p.faint),
        const SizedBox(width: 8),
        Expanded(child: Text(label, style: text.bodyMedium)),
        Text('127.0.0.1:$port', style: text.bodySmall?.copyWith(fontFamily: 'mono', fontSize: 11.5)),
        const SizedBox(width: 8),
        Pill(up ? 'up' : 'down', color: up ? p.success : p.faint),
      ],
    );
  }

  Widget _action(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return OutlinedButton.icon(
      onPressed: enabled ? onTap : null,
      icon: Icon(icon, size: 16),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  Future<void> _add(BuildContext context) async {
    final saved = await showCustomProviderSheet(context, agent);
    if (saved == true && mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Endpoint saved')));
    }
  }

  Future<void> _edit(BuildContext context, CustomProviderInfo endpoint) async {
    final saved = await showCustomProviderSheet(context, agent, provider: endpoint);
    if (saved == true && mounted) setState(() {});
  }
}
