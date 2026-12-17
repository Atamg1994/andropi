import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/agent_controller.dart';
import '../agent/agents.dart';
import '../agent/models.dart';
import 'kit.dart';
import 'theme.dart';

/// Subagents: the `subagent` tool hands a task to another pi process and gets a
/// short report back. Each agent is a markdown file with frontmatter; the host
/// seeds scout/reviewer/worker and keeps them in <agentDir>/agents.
class SubagentsScreen extends StatefulWidget {
  const SubagentsScreen({super.key, required this.agent});
  final AgentController agent;

  @override
  State<SubagentsScreen> createState() => _SubagentsScreenState();
}

class _SubagentsScreenState extends State<SubagentsScreen> {
  AgentsSnapshot? _snap;
  Object? _error;

  AgentController get agent => widget.agent;

  @override
  void initState() {
    super.initState();
    agent.refreshProviders().catchError((_) {});
    _load();
  }

  Future<void> _load() async {
    try {
      final s = await agent.features.agents();
      if (mounted) {
        setState(() {
          _snap = s;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  void _snack(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _edit([AgentInfo? existing]) async {
    final snap = _snap;
    if (snap == null) return;
    final draft = await showModalBottomSheet<AgentDraft>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _AgentSheet(agent: agent, snapshot: snap, existing: existing),
    );
    if (draft == null) return;
    try {
      await agent.features.saveAgent(draft);
      await _load();
    } catch (e) {
      _snack('$e');
    }
  }

  Future<void> _delete(AgentInfo a) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${a.name}?'),
        content: Text('${a.file} will be removed. The model will no longer be able to pick this agent.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await agent.features.deleteAgent(a.path);
      await _load();
    } catch (e) {
      _snack('$e');
    }
  }

  Future<void> _restore() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Restore default agents?'),
        content: const Text('scout, reviewer and worker are replaced with the versions that ship with the app. Your own agents stay as they are.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Restore')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await agent.features.restoreAgents();
      await _load();
    } catch (e) {
      _snack('$e');
    }
  }

  Future<void> _showLog() async {
    List<String> lines;
    try {
      lines = await agent.features.subagentLog();
    } catch (e) {
      _snack('$e');
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) {
        final p = context.palette;
        final text = Theme.of(context).textTheme;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.8,
          maxChildSize: 0.95,
          builder: (context, scroll) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text('Subagent journal', style: text.titleLarge),
              ),
              Expanded(
                child: lines.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text('No runs yet. The journal fills up when the agent uses the subagent tool.', style: text.bodySmall),
                      )
                    : ListView.builder(
                        controller: scroll,
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
                        itemCount: lines.length,
                        itemBuilder: (_, i) => Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: SelectableText(
                            lines[i],
                            style: text.bodySmall?.copyWith(fontFamily: mono, color: p.muted, fontSize: 11),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final snap = _snap;
    final list = snap?.agents ?? const <AgentInfo>[];
    return Scaffold(
      appBar: AppBar(
        title: const Text('Subagents'),
        actions: [
          IconButton(tooltip: 'New agent', onPressed: () => _edit(), icon: const Icon(LucideIcons.plus)),
          PopupMenuButton<String>(
            icon: Icon(LucideIcons.ellipsisVertical, size: 20, color: p.muted),
            onSelected: (v) => v == 'log' ? _showLog() : _restore(),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'log', child: Text('Journal')),
              PopupMenuItem(value: 'restore', child: Text('Restore default agents')),
            ],
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
          children: [
            SurfaceCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IconTile(icon: LucideIcons.gitBranch, color: p.accent),
                      const SizedBox(width: 12),
                      Expanded(child: Text('Hand work to another agent', style: text.titleMedium)),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'The subagent tool starts a separate pi process, gives it one task and returns its report — '
                    'the long searching stays out of this chat. Agents with no model of their own follow the chat\'s '
                    'model and thinking level.',
                    style: text.bodyMedium?.copyWith(color: p.muted),
                  ),
                ],
              ),
            ),
            SectionLabel(
              'Agents',
              trailing: TextButton.icon(
                onPressed: () => _edit(),
                icon: const Icon(LucideIcons.plus, size: 14),
                label: const Text('New agent'),
              ),
            ),
            if (_error != null)
              SurfaceCard(child: Text('$_error', style: text.bodySmall?.copyWith(color: p.danger)))
            else if (snap == null)
              const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))
            else if (list.isEmpty)
              SurfaceCard(
                onTap: () => _edit(),
                child: Column(
                  children: [
                    const SizedBox(height: 8),
                    Text('No agents yet. Create one, or restore the defaults.', style: text.bodySmall),
                    const SizedBox(height: 8),
                    TextButton(onPressed: _restore, child: const Text('Restore default agents')),
                  ],
                ),
              )
            else
              for (final a in list) ...[
                SurfaceCard(
                  padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
                  onTap: () => _edit(a),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    a.name,
                                    style: text.titleSmall?.copyWith(fontFamily: mono),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (a.project) Pill('project', color: p.accent),
                                if (a.project) const SizedBox(width: 6),
                                if (a.builtin) Pill('default', color: p.muted),
                              ],
                            ),
                            if (a.description.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(a.description, maxLines: 2, overflow: TextOverflow.ellipsis, style: text.bodySmall),
                            ],
                            const SizedBox(height: 6),
                            Text(
                              _summary(a, snap),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: text.bodySmall?.copyWith(color: p.muted, fontSize: 11),
                            ),
                            if (a.shadowed) ...[
                              const SizedBox(height: 4),
                              Text(
                                'Overridden by the project copy with the same name.',
                                style: text.bodySmall?.copyWith(color: p.danger, fontSize: 11),
                              ),
                            ],
                          ],
                        ),
                      ),
                      PopupMenuButton<String>(
                        icon: Icon(LucideIcons.ellipsis, size: 18, color: p.muted),
                        onSelected: (v) => v == 'edit' ? _edit(a) : _delete(a),
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'edit', child: Text('Edit')),
                          PopupMenuItem(value: 'delete', child: Text('Delete')),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],
            if (snap != null && snap.dir.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Files: ${snap.dir}',
                  style: text.bodySmall?.copyWith(color: p.muted, fontSize: 11, fontFamily: mono),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _summary(AgentInfo a, AgentsSnapshot snap) {
    final parts = <String>[
      a.model == null ? 'model: as in chat${snap.chatModel != null ? ' (${snap.chatModel})' : ''}' : 'model: ${a.model}',
      a.thinking == null ? 'thinking: as in chat' : 'thinking: ${a.thinking}',
      a.tools == null ? 'tools: all' : 'tools: ${a.tools!.join(', ')}',
    ];
    return parts.join(' · ');
  }
}

class _AgentSheet extends StatefulWidget {
  const _AgentSheet({required this.agent, required this.snapshot, this.existing});
  final AgentController agent;
  final AgentsSnapshot snapshot;
  final AgentInfo? existing;

  @override
  State<_AgentSheet> createState() => _AgentSheetState();
}

class _AgentSheetState extends State<_AgentSheet> {
  static const _allTools = ['read', 'bash', 'edit', 'write', 'grep', 'find', 'ls', 'web_search', 'web_fetch'];

  late final _name = TextEditingController(text: widget.existing?.name ?? '');
  late final _description = TextEditingController(text: widget.existing?.description ?? '');
  late final _instructions = TextEditingController(text: widget.existing?.instructions ?? '');
  late String? _model = widget.existing?.model;
  late String? _thinking = widget.existing?.thinking;
  late List<String> _tools = [...?widget.existing?.tools];
  late String _scope = widget.existing?.scope ?? 'user';
  String? _problem;

  @override
  void dispose() {
    for (final c in [_name, _description, _instructions]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pickModel() async {
    final picked = await showModalBottomSheet<String?>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ModelPicker(agent: widget.agent, selected: _model, chatModel: widget.snapshot.chatModel),
    );
    if (picked == null) return; // cancelled
    setState(() => _model = picked.isEmpty ? null : picked);
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _problem = 'The agent needs a name.');
      return;
    }
    if (_description.text.trim().isEmpty) {
      setState(() => _problem = 'Describe what this agent is for — the model picks agents by description.');
      return;
    }
    Navigator.pop<AgentDraft>(
      context,
      AgentDraft(
        path: widget.existing?.path,
        scope: _scope,
        name: name,
        description: _description.text.trim(),
        instructions: _instructions.text.trim(),
        tools: _tools.isEmpty ? null : _tools,
        model: _model,
        thinking: _thinking,
        builtin: widget.existing?.builtin ?? false,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final snap = widget.snapshot;
    final levels = <String>['off', ...snap.thinkingLevels.where((l) => l != 'off')];
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.9,
        maxChildSize: 0.95,
        builder: (context, scroll) => ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
          children: [
            Text(widget.existing == null ? 'New agent' : 'Edit agent', style: text.titleLarge),
            const SizedBox(height: 16),
            TextField(
              controller: _name,
              autocorrect: false,
              style: const TextStyle(fontFamily: mono),
              decoration: const InputDecoration(labelText: 'Name', hintText: 'scout'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _description,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Description',
                hintText: 'Quick search: where things live and how they connect. Read only.',
              ),
            ),
            if (widget.existing == null) ...[
              const SizedBox(height: 14),
              Text('Where to keep it', style: text.labelMedium?.copyWith(color: p.muted)),
              const SizedBox(height: 6),
              Row(
                children: [
                  ChoiceChip(
                    label: const Text('For all projects'),
                    selected: _scope == 'user',
                    onSelected: (_) => setState(() => _scope = 'user'),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('This project only'),
                    selected: _scope == 'project',
                    onSelected: (_) => setState(() => _scope = 'project'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            Text('Model', style: text.labelMedium?.copyWith(color: p.muted)),
            const SizedBox(height: 6),
            SurfaceCard(
              padding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
              onTap: _pickModel,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _model ?? 'As in chat${snap.chatModel != null ? ' · ${snap.chatModel}' : ''}',
                      style: text.bodyMedium?.copyWith(fontFamily: _model == null ? null : mono),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Icon(LucideIcons.chevronRight, size: 16, color: p.muted),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Text('Thinking level', style: text.labelMedium?.copyWith(color: p.muted)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  label: Text('as in chat${snap.chatThinking != null ? ' · ${snap.chatThinking}' : ''}'),
                  selected: _thinking == null,
                  onSelected: (_) => setState(() => _thinking = null),
                ),
                for (final level in levels)
                  ChoiceChip(
                    label: Text(level),
                    selected: _thinking == level,
                    onSelected: (_) => setState(() => _thinking = level),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Text('Tools', style: text.labelMedium?.copyWith(color: p.muted)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  label: const Text('all'),
                  selected: _tools.isEmpty,
                  onSelected: (_) => setState(() => _tools = []),
                ),
                for (final tool in _allTools)
                  FilterChip(
                    label: Text(tool),
                    selected: _tools.contains(tool),
                    onSelected: (on) => setState(() {
                      if (on) {
                        _tools = [..._tools, tool];
                      } else {
                        _tools = _tools.where((t) => t != tool).toList();
                      }
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _instructions,
              minLines: 6,
              maxLines: 20,
              style: const TextStyle(fontFamily: mono, fontSize: 13),
              decoration: const InputDecoration(
                labelText: 'Instructions',
                alignLabelWithHint: true,
                hintText: 'You research code. Report facts and exact file paths. Change nothing.',
              ),
            ),
            if (_problem != null) ...[
              const SizedBox(height: 10),
              Text(_problem!, style: text.bodySmall?.copyWith(color: p.danger)),
            ],
            const SizedBox(height: 18),
            PrimaryButton(label: 'Save', icon: LucideIcons.check, onPressed: _save),
          ],
        ),
      ),
    );
  }
}

/// Model picker: "as in chat" first, then every model the connected providers offer.
class _ModelPicker extends StatefulWidget {
  const _ModelPicker({required this.agent, this.selected, this.chatModel});
  final AgentController agent;
  final String? selected;
  final String? chatModel;

  @override
  State<_ModelPicker> createState() => _ModelPickerState();
}

class _ModelPickerState extends State<_ModelPicker> {
  String query = '';

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: widget.agent,
      builder: (context, _) {
        final q = query.toLowerCase();
        final models = widget.agent.models
            .where((m) => q.isEmpty || m.name.toLowerCase().contains(q) || m.key.toLowerCase().contains(q))
            .toList();
        final byProvider = <String, List<ModelInfo>>{};
        for (final m in models) {
          byProvider.putIfAbsent(m.provider, () => []).add(m);
        }
        final names = {for (final pr in widget.agent.providers) pr.id: pr.name};
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.8,
          maxChildSize: 0.95,
          builder: (context, scroll) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Row(
                  children: [
                    Expanded(child: Text('Model for this agent', style: text.titleLarge)),
                    TextButton(
                      onPressed: () => Navigator.pop(context, ''),
                      child: const Text('As in chat'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: TextField(
                  autocorrect: false,
                  onChanged: (v) => setState(() => query = v),
                  decoration: const InputDecoration(prefixIcon: Icon(LucideIcons.search, size: 18), hintText: 'Search models'),
                ),
              ),
              Expanded(
                child: models.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          widget.agent.providers.isEmpty
                              ? 'No providers connected yet. Add one in Settings → Models & providers.'
                              : 'No models match.',
                          style: text.bodySmall,
                        ),
                      )
                    : ListView(
                        controller: scroll,
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 28),
                        children: [
                          for (final entry in byProvider.entries) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
                              child: Text(
                                names[entry.key] ?? entry.key,
                                style: text.labelMedium?.copyWith(color: p.muted),
                              ),
                            ),
                            for (final m in entry.value)
                              ListTile(
                                dense: true,
                                title: Text(m.name, style: text.bodyMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
                                subtitle: Text(m.id, style: text.bodySmall?.copyWith(fontFamily: mono, fontSize: 11), maxLines: 1),
                                trailing: widget.selected == m.key
                                    ? Icon(LucideIcons.check, size: 18, color: p.accent)
                                    : null,
                                onTap: () => Navigator.pop(context, m.key),
                              ),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
