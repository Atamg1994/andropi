import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/agent_controller.dart';
import '../agent/features.dart';
import 'kit.dart';
import 'theme.dart';

/// Uptime as the dispatcher shows it: 45s, 3m 12s, 2h 05m, 1d 4h.
String _dur(int sec) {
  if (sec < 60) return '${sec}s';
  if (sec < 3600) return '${sec ~/ 60}m ${(sec % 60).toString().padLeft(2, '0')}s';
  if (sec < 86400) return '${sec ~/ 3600}h ${((sec % 3600) ~/ 60).toString().padLeft(2, '0')}m';
  return '${sec ~/ 86400}d ${((sec % 86400) ~/ 3600)}h';
}

/// Dispatcher for the long-running commands the agent started: dev servers,
/// bots, watchers. They run in their own container session, so they outlive
/// the chat turn (and the app) — which is exactly why they need a place where
/// the user can see what is still up and stop it.
class ServicesScreen extends StatefulWidget {
  const ServicesScreen({super.key, required this.agent});
  final AgentController agent;

  @override
  State<ServicesScreen> createState() => _ServicesScreenState();
}

class _ServicesScreenState extends State<ServicesScreen> {
  List<ServiceInfo> _items = const [];
  bool _loaded = false;
  bool _busy = false;
  String? _note;
  Timer? _timer;

  AgentController get agent => widget.agent;
  Features get f => agent.features;

  @override
  void initState() {
    super.initState();
    _load();
    // The list has to stay honest: services end on their own and start behind
    // our back while a chat runs.
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _load(silent: true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    try {
      final s = await f.services();
      if (!mounted) return;
      setState(() {
        _items = s.items;
        _loaded = true;
        if (!silent) _note = null;
      });
    } catch (e) {
      if (mounted && !silent) setState(() => _note = '$e');
    }
  }

  Future<void> _stop(String name) async {
    setState(() => _busy = true);
    try {
      final s = await f.serviceStop(name);
      if (!mounted) return;
      setState(() {
        _items = s.items;
        _note = 'Stopped $name';
      });
    } catch (e) {
      if (mounted) setState(() => _note = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopAll() async {
    setState(() => _busy = true);
    try {
      final s = await f.serviceStopAll();
      if (!mounted) return;
      setState(() {
        _items = s.items;
        _note = 'Stopped ${s.json['count'] ?? 0}';
      });
    } catch (e) {
      if (mounted) setState(() => _note = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove(String name) async {
    try {
      final s = await f.serviceRemove(name);
      if (mounted) setState(() => _items = s.items);
    } catch (e) {
      if (mounted) setState(() => _note = '$e');
    }
  }

  Future<void> _showLog(ServiceInfo s) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: context.palette.bg,
      builder: (_) => _LogSheet(service: s, load: () => f.serviceLogs(s.name)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final running = _items.where((s) => s.running).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Dispatcher'),
        actions: [
          if (running > 0)
            TextButton(
              onPressed: _busy ? null : _stopAll,
              child: Text('Stop all', style: TextStyle(color: p.danger)),
            ),
          IconButton(
            tooltip: 'Refresh',
            onPressed: () => _load(),
            icon: const Icon(LucideIcons.refreshCw),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _load(),
        child: ListView(
          padding: const EdgeInsets.only(top: 8, bottom: 40),
          children: [
            const SectionLabel('Services the agent started'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SurfaceCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Long commands run in their own container session, so they keep going after '
                      'the chat turn ends and after the app is closed. Anything left running is '
                      'listed here with its output and a stop button.',
                      style: text.bodySmall,
                    ),
                    if (_note != null) ...[
                      const SizedBox(height: 12),
                      Text(_note!, style: text.bodySmall?.copyWith(color: p.muted)),
                    ],
                  ],
                ),
              ),
            ),
            if (_items.isNotEmpty) ...[
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Pill('$running running', color: running > 0 ? p.success : p.muted, dot: true),
                    const SizedBox(width: 8),
                    Pill('${_items.length} total', color: p.muted),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              for (final s in _items)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: _ServiceCard(
                    service: s,
                    busy: _busy,
                    onStop: () => _stop(s.name),
                    onRemove: () => _remove(s.name),
                    onLog: () => _showLog(s),
                  ),
                ),
            ],
            if (_loaded && _items.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
                child: Column(
                  children: [
                    Icon(LucideIcons.server, size: 34, color: p.faint),
                    const SizedBox(height: 12),
                    Text(
                      'Nothing is running',
                      style: text.titleSmall?.copyWith(color: p.muted),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Ask the agent to start a server or a bot — it shows up here, and you can stop it '
                      'whenever you no longer need it.',
                      style: text.bodySmall?.copyWith(color: p.faint),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ServiceCard extends StatelessWidget {
  const _ServiceCard({
    required this.service,
    required this.busy,
    required this.onStop,
    required this.onRemove,
    required this.onLog,
  });
  final ServiceInfo service;
  final bool busy;
  final VoidCallback onStop;
  final VoidCallback onRemove;
  final VoidCallback onLog;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final s = service;
    final tail = s.tail.split('\n').where((l) => l.trim().isNotEmpty).toList();
    final shown = tail.length > 3 ? tail.sublist(tail.length - 3) : tail;

    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Pill(
                s.running ? 'running' : 'stopped',
                color: s.running ? p.success : p.muted,
                dot: true,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  s.name,
                  style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (s.running)
                IconButton(
                  tooltip: 'Stop',
                  onPressed: busy ? null : onStop,
                  icon: Icon(LucideIcons.square, size: 18, color: p.danger),
                )
              else
                IconButton(
                  tooltip: 'Remove from list',
                  onPressed: busy ? null : onRemove,
                  icon: Icon(LucideIcons.x, size: 18, color: p.muted),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            s.command,
            style: text.bodySmall?.copyWith(fontFamily: 'mono', fontSize: 12),
          ),
          const SizedBox(height: 6),
          Text(
            s.running
                ? 'pid ${s.pid} · up ${_dur(s.uptimeSec)} · ${s.cwd}'
                : 'exit code ${s.exitCode ?? '?'} · ${s.cwd}',
            style: text.bodySmall?.copyWith(color: p.muted, fontSize: 11),
            overflow: TextOverflow.ellipsis,
          ),
          if (shown.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: p.raised,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                shown.join('\n'),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(
                  fontFamily: 'mono',
                  fontSize: 11,
                  color: p.muted,
                  height: 1.35,
                ),
              ),
            ),
          ],
          const SizedBox(height: 4),
          Row(
            children: [
              TextButton.icon(
                onPressed: onLog,
                icon: const Icon(LucideIcons.fileText, size: 15),
                label: const Text('Log'),
              ),
              const Spacer(),
              if (s.running)
                TextButton.icon(
                  onPressed: busy ? null : onStop,
                  icon: Icon(LucideIcons.square, size: 14, color: p.danger),
                  label: Text('Stop', style: TextStyle(color: p.danger)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _LogSheet extends StatefulWidget {
  const _LogSheet({required this.service, required this.load});
  final ServiceInfo service;
  final Future<String> Function() load;

  @override
  State<_LogSheet> createState() => _LogSheetState();
}

class _LogSheetState extends State<_LogSheet> {
  String _log = '';
  bool _loaded = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final l = await widget.load();
      if (mounted) {
        setState(() {
          _log = l;
          _loaded = true;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _log = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final h = MediaQuery.of(context).size.height;
    return SafeArea(
      child: SizedBox(
        height: h * 0.7,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${widget.service.name}.log',
                      style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: _log));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Copied')),
                      );
                    },
                    icon: const Icon(LucideIcons.copy, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(LucideIcons.x, size: 18),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: SelectableText(
                  _loaded ? (_log.isEmpty ? '(no output yet)' : _log) : '…',
                  style: text.bodySmall?.copyWith(
                    fontFamily: 'mono',
                    fontSize: 11.5,
                    height: 1.4,
                    color: p.text,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
