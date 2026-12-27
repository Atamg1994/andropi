import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/agent_controller.dart';
import '../agent/compaction.dart';
import '../agent/models.dart';
import 'theme.dart';

/// Adds or edits one endpoint from models.json: any server speaking an API pi
/// already implements, e.g. an OpenAI-compatible one on the local network.
/// Resolves true once the endpoint was saved or removed.
Future<bool?> showCustomProviderSheet(BuildContext context, AgentController agent, {CustomProviderInfo? provider}) {
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: _CustomProviderSheet(agent: agent, provider: provider),
    ),
  );
}

class _CustomProviderSheet extends StatefulWidget {
  const _CustomProviderSheet({required this.agent, required this.provider});
  final AgentController agent;
  final CustomProviderInfo? provider;

  @override
  State<_CustomProviderSheet> createState() => _CustomProviderSheetState();
}

class _ModelRow {
  _ModelRow({required this.id, this.name = '', this.images = false, this.reasoning = false, this.contextWindow, this.maxTokens, this.compat, this.compactionPct});
  String id;
  String name;
  bool images;
  bool reasoning;
  /// Custom compaction percent for this model; null = "Авто".
  int? compactionPct;
  /// Per-model limits; null means "inherit the endpoint-wide value".
  int? contextWindow;
  int? maxTokens;
  /// Provider quirks (compat preset); null = OpenAI defaults.
  Map<String, Object>? compat;
}

/// The three compat shapes models.json accepts (a union: an entry must be a
/// subset of exactly one branch). Mirrors pi's ModelDefinitionSchema.
class _CompatCatalog {
  static const branches = [
    {
      'supportsStore', 'supportsDeveloperRole', 'supportsReasoningEffort', 'supportsUsageInStreaming', 'supportsFinishReason',
      'maxTokensField', 'requiresToolResultName', 'requiresAssistantAfterToolResult', 'requiresThinkingAsText',
      'requiresReasoningContentOnAssistantMessages', 'thinkingFormat', 'cacheControlFormat',
      'supportsOpenAIGrammarTools', 'supportsStrictMode', 'sendSessionAffinityHeaders', 'sessionAffinityFormat',
      'supportsLongCacheRetention',
    },
    {
      'supportsDeveloperRole', 'sessionAffinityFormat', 'supportsLongCacheRetention', 'supportsStrictMode',
      'supportsOpenAIGrammarTools', 'supportsMaxOutputTokens',
    },
    {
      'supportsEagerToolInputStreaming', 'supportsLongCacheRetention', 'sendSessionAffinityHeaders',
      'supportsCacheControlOnTools', 'supportsTemperature', 'forceAdaptiveThinking', 'allowEmptySignature',
      'supportsStrictTools', 'supportsMidConvoEffort',
    },
  ];
  static const branchNames = ['OpenAI (полный)', 'OpenAI (минимальный)', 'Anthropic / Google-стиль'];

  static const boolKeys = {
    'supportsStore': 'Store (OpenAI)',
    'supportsDeveloperRole': 'Developer role',
    'supportsReasoningEffort': 'Reasoning effort',
    'supportsUsageInStreaming': 'Usage в стриминге',
    'supportsFinishReason': 'Finish reason',
    'requiresToolResultName': 'Tool result требует имя',
    'requiresAssistantAfterToolResult': 'Assistant после tool result',
    'requiresThinkingAsText': 'Thinking как текст',
    'requiresReasoningContentOnAssistantMessages': 'Reasoning content в ответе',
    'supportsOpenAIGrammarTools': 'Grammar tools',
    'supportsStrictMode': 'Strict mode',
    'sendSessionAffinityHeaders': 'Session affinity заголовки',
    'supportsLongCacheRetention': 'Long cache retention',
    'supportsMaxOutputTokens': 'Max output tokens',
    'supportsEagerToolInputStreaming': 'Eager tool input streaming',
    'supportsCacheControlOnTools': 'Cache control на tools',
    'supportsTemperature': 'Temperature',
    'forceAdaptiveThinking': 'Adaptive thinking',
    'allowEmptySignature': 'Пустая подпись thinking',
    'supportsStrictTools': 'Strict tools',
    'supportsMidConvoEffort': 'Effort в середине диалога',
  };

  static const enumKeys = {
    'maxTokensField': {'label': 'Поле max tokens', 'options': ['max_completion_tokens', 'max_tokens']},
    'thinkingFormat': {
      'label': 'Формат thinking',
      'options': ['openai', 'openrouter', 'together', 'baseten', 'deepseek', 'zai', 'qwen', 'chat-template', 'qwen-chat-template', 'string-thinking', 'ant-ling'],
    },
    'sessionAffinityFormat': {'label': 'Session affinity формат', 'options': ['openai', 'openai-nosession', 'openrouter']},
    'cacheControlFormat': {'label': 'Формат cache control', 'options': ['anthropic']},
  };

  /// Which branch an existing compat map belongs to (first match), or null.
  static int? branchOf(Map<String, dynamic> compat) {
    final keys = compat.keys.toSet();
    for (var i = 0; i < branches.length; i++) {
      if (branches[i].containsAll(keys)) return i;
    }
    return null;
  }
}

class _CustomProviderSheetState extends State<_CustomProviderSheet> {
  final name = TextEditingController();
  final baseUrl = TextEditingController();
  final apiKey = TextEditingController();
  final contextWindow = TextEditingController();
  final maxTokens = TextEditingController();

  String api = 'openai-completions';
  int _autoPct = kAutoCompactionPct;
  bool _compactionLoaded = false;
  List<CustomApiInfo> apis = const [];
  List<_ModelRow> _models = [];
  bool obscure = true;
  bool busy = false;
  bool fetching = false;
  bool loadingKey = false;
  String? error;

  /// Endpoint-wide fallbacks, written to every model that has no own limits.
  static const _defaultContextWindow = 128000;
  static const _defaultMaxTokens = 16384;

  late final int _initialContextWindow;
  late final int _initialMaxTokens;
  Future<void>? _keyLoadFuture;

  static int _pickDefaultLimit(Iterable<int?>? values, int fallback) {
    if (values == null) return fallback;
    final counts = <int, int>{};
    for (final v in values) {
      if (v != null && v > 0) counts[v] = (counts[v] ?? 0) + 1;
    }
    if (counts.isEmpty) return fallback;
    var best = fallback;
    var bestCount = -1;
    counts.forEach((value, count) {
      if (count > bestCount) {
        best = value;
        bestCount = count;
      }
    });
    return best;
  }

  @override
  void initState() {
    super.initState();
    final provider = widget.provider;
    api = provider?.api ?? 'openai-completions';
    _initialContextWindow = _pickDefaultLimit(provider?.models.map((m) => m.contextWindow), _defaultContextWindow);
    _initialMaxTokens = _pickDefaultLimit(provider?.models.map((m) => m.maxTokens), _defaultMaxTokens);
    contextWindow.text = '$_initialContextWindow';
    maxTokens.text = '$_initialMaxTokens';
    if (provider != null) {
      name.text = provider.name;
      baseUrl.text = provider.baseUrl;
      _models = [
        for (final m in provider.models)
          _ModelRow(
            id: m.id,
            name: m.name == m.id ? '' : m.name,
            images: m.images,
            reasoning: m.reasoning,
            contextWindow: m.contextWindow,
            maxTokens: m.maxTokens,
            compat: m.compat == null ? null : Map<String, Object>.from(m.compat!),
          ),
      ];
      _keyLoadFuture = _loadApiKey(provider.id);
    }
    widget.agent.loadCustomApis().then((list) {
      if (mounted) setState(() => apis = list);
    }, onError: (_) {});
    // Per-model compaction percents come from the shared compaction store, so the
    // block in the model dialog edits the same value as Settings → Сжатие контекста.
    widget.agent.features.compactionGet().then((c) {
      if (!mounted) return;
      setState(() {
        _autoPct = c.autoPct;
        _compactionLoaded = true;
        final providerId = widget.provider?.id;
        if (providerId == null) return;
        final byKey = {for (final m in c.models) m.key: m};
        for (final row in _models) {
          final m = byKey['$providerId/${row.id}'];
          if (m != null) row.compactionPct = m.pct;
        }
      });
    }, onError: (_) {});
  }

  Future<void> _loadApiKey(String providerId) async {
    setState(() => loadingKey = true);
    try {
      final full = await widget.agent.features.getCustomProvider(providerId);
      if (mounted && full?.apiKey != null && full!.apiKey!.isNotEmpty) {
        apiKey.text = full.apiKey!;
      }
    } catch (_) {}
    finally {
      if (mounted) setState(() => loadingKey = false);
    }
  }

  @override
  void dispose() {
    for (final c in [name, baseUrl, apiKey, contextWindow, maxTokens]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final rows = [for (final m in _models) if (m.id.trim().isNotEmpty) m];
    if (name.text.trim().isEmpty || baseUrl.text.trim().isEmpty || rows.isEmpty) {
      setState(() => error = 'Name, base URL and at least one model are required.');
      return;
    }
    // Endpoint-wide defaults; models without their own limits inherit these.
    final window = int.tryParse(contextWindow.text.trim()) ?? _defaultContextWindow;
    final output = int.tryParse(maxTokens.text.trim()) ?? _defaultMaxTokens;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final savedId = await widget.agent.saveCustomProvider({
        // Round-tripping the id keeps an edit in place of the original entry.
        if (widget.provider != null) 'id': widget.provider!.id,
        'name': name.text.trim(),
        'baseUrl': baseUrl.text.trim(),
        'api': api,
        'apiKey': apiKey.text.trim(),
        'contextWindow': window,
        'maxTokens': output,
        'models': [
          for (final m in rows)
            () {
              final effWindow = (window != _initialContextWindow && (m.contextWindow == null || m.contextWindow == _initialContextWindow))
                  ? window
                  : m.contextWindow;
              final effOutput = (output != _initialMaxTokens && (m.maxTokens == null || m.maxTokens == _initialMaxTokens))
                  ? output
                  : m.maxTokens;
              return {
                'id': m.id.trim(),
                if (m.name.trim().isNotEmpty) 'name': m.name.trim(),
                'images': m.images,
                'reasoning': m.reasoning,
                if (effWindow != null && effWindow > 0) 'contextWindow': effWindow,
                if (effOutput != null && effOutput > 0) 'maxTokens': effOutput,
                if (m.compat != null && m.compat!.isNotEmpty) 'compat': m.compat,
              };
            }(),
        ],
      });
      // Persist the compaction percents of these models (new ones keep "Авто").
      final providerId = savedId ?? widget.provider?.id;
      if (_compactionLoaded && providerId != null && providerId.isNotEmpty) {
        try {
          final next = await widget.agent.features.compactionSave(models: [
            for (final m in rows) {'key': '$providerId/${m.id.trim()}', 'pct': m.compactionPct},
          ]);
          widget.agent.applyCompactionSettings(next);
        } catch (_) {
          // The endpoint itself is saved; a failed percent write can be retried from Settings.
        }
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _remove() async {
    final confirm = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Remove ${widget.provider!.name}?', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              Text(
                'Only this endpoint is deleted; its models disappear from the model list. Nothing else on the device changes.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 20),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: context.palette.danger),
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Remove endpoint'),
              ),
            ],
          ),
        ),
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => busy = true);
    try {
      await widget.agent.deleteCustomProvider(widget.provider!.id);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<List<Map<String, String>>> _discoverModelsList() async {
    await _keyLoadFuture;
    final list = await widget.agent.discoverModels(baseUrl: baseUrl.text.trim(), apiKey: apiKey.text.trim());
    final seen = <String>{};
    return [
      for (final m in list)
        if ((m['id'] as String? ?? '').trim().isNotEmpty && seen.add((m['id'] as String).trim()))
          {'id': (m['id'] as String).trim(), 'name': (m['name'] as String? ?? '').trim()},
    ];
  }

  Future<void> _fetch() async {
    final url = baseUrl.text.trim();
    if (url.isEmpty) {
      setState(() => error = 'Enter the base URL first.');
      return;
    }
    setState(() {
      fetching = true;
      error = null;
    });
    List<Map<String, String>> found;
    try {
      found = await _discoverModelsList();
    } catch (e) {
      if (mounted) setState(() => error = '$e');
      return;
    } finally {
      if (mounted) setState(() => fetching = false);
    }
    if (!mounted) return;
    if (found.isEmpty) {
      setState(() => error = 'The server listed no models.');
      return;
    }
    final apiLabel = apis.where((a) => a.id == api).map((a) => a.label).firstOrNull ?? api;
    // Two-pane filterable pick, like the proxy panel: keeps existing models and all their flags/limits/compat intact.
    final picked = await showDialog<List<_ModelRow>>(
      context: context,
      builder: (context) => _ModelPickDialog(
        found: found,
        existing: _models,
        apiLabel: apiLabel,
        onRefresh: _discoverModelsList,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _models = picked);
  }

  Future<void> _editModel([_ModelRow? row]) async {
    final defWindow = int.tryParse(contextWindow.text.trim()) ?? _defaultContextWindow;
    final defOutput = int.tryParse(maxTokens.text.trim()) ?? _defaultMaxTokens;
    final result = await showDialog<_ModelRow>(
      context: context,
      builder: (_) => _ModelEditDialog(row: row, defaultContextWindow: defWindow, defaultMaxTokens: defOutput, autoPct: _autoPct),
    );
    if (result == null || !mounted) return;
    setState(() {
      if (row != null) {
        final i = _models.indexOf(row);
        if (i >= 0) _models[i] = result;
      } else if (!_models.any((m) => m.id == result.id)) {
        _models.add(result);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final editing = widget.provider != null;
    Widget field(
      TextEditingController c,
      String label, {
      String? hint,
      int lines = 1,
      bool simple = false,
      bool secret = false,
      TextInputType? type,
      bool obscure = false,
      VoidCallback? onToggleObscure,
      ValueChanged<String>? onChanged,
    }) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: TextField(
            controller: c,
            maxLines: lines,
            minLines: lines,
            keyboardType: type,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: secret && obscure,
            onChanged: onChanged,
            style: simple ? const TextStyle(fontFamily: mono, fontSize: 13.5) : null,
            decoration: InputDecoration(
              labelText: label,
              hintText: hint,
              suffixIcon: secret
                  ? IconButton(
                      icon: Icon(obscure ? LucideIcons.eye : LucideIcons.eyeOff, size: 18),
                      onPressed: onToggleObscure ?? () => setState(() => obscure = !obscure),
                    )
                  : null,
            ),
          ),
        );

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(editing ? 'Edit endpoint' : 'Add endpoint', style: text.titleLarge),
              const SizedBox(height: 4),
              Text(
                'Any OpenAI-compatible server: Ollama, LM Studio, vLLM, a proxy or a company gateway.',
                style: text.bodySmall,
              ),
              const SizedBox(height: 16),
              field(name, 'Name', hint: 'Home Ollama'),
              field(
                baseUrl,
                'Base URL',
                hint: 'http://192.168.1.20:11434/v1',
                simple: true,
                type: TextInputType.url,
              ),
              DropdownButtonFormField<String>(
                initialValue: apis.any((a) => a.id == api) || apis.isEmpty ? api : null,
                decoration: const InputDecoration(labelText: 'Protocol'),
                items: [
                  for (final a in apis.isEmpty ? [CustomApiInfo({'id': api, 'label': api})] : apis)
                    DropdownMenuItem(value: a.id, child: Text(a.label, maxLines: 2, overflow: TextOverflow.ellipsis)),
                ],
                onChanged: apis.isEmpty ? null : (v) => setState(() => api = v ?? api),
              ),
              const SizedBox(height: 12),
              _ApiKeyField(
                controller: apiKey,
                hasKey: editing && widget.provider?.hasKey == true,
                loading: loadingKey,
                obscure: obscure,
                onToggle: () => setState(() => obscure = !obscure),
              ),
              const SizedBox(height: 8),
              field(
                apiKey,
                'API key (новый)',
                hint: editing && widget.provider?.hasKey == true
                    ? 'Оставь пустым, чтобы оставить текущий'
                    : 'Введите API-ключ или оставьте пустым',
                secret: true,
                obscure: obscure,
                onToggleObscure: () => setState(() => obscure = !obscure),
              ),
              const SizedBox(height: 6),
              Text('Stored on this device in models.json and never included in backups.', style: text.bodySmall),
              const SizedBox(height: 16),
              Text('Модели (${_models.length})', style: text.titleSmall),
              const SizedBox(height: 6),
              if (_models.isEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: BorderRadius.circular(10)),
                  child: Text('Добавь модель вручную или скачай список с сервера.', style: text.bodySmall?.copyWith(color: p.faint)),
                )
              else
                Container(
                  constraints: const BoxConstraints(maxHeight: 300),
                  decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: BorderRadius.circular(10)),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Scrollbar(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: _models.length,
                        separatorBuilder: (_, __) => Divider(height: 1, color: p.border),
                        itemBuilder: (_, i) {
                          final m = _models[i];
                          return _ModelTile(
                            row: m,
                            defaultContextWindow: int.tryParse(contextWindow.text.trim()) ?? _defaultContextWindow,
                            defaultMaxTokens: int.tryParse(maxTokens.text.trim()) ?? _defaultMaxTokens,
                            onEdit: () => _editModel(m),
                            onDelete: () => setState(() => _models.remove(m)),
                            onToggleImages: () => setState(() => m.images = !m.images),
                            onToggleReasoning: () => setState(() => m.reasoning = !m.reasoning),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: fetching ? null : _fetch,
                      icon: fetching
                          ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.8))
                          : const Icon(LucideIcons.download, size: 16),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(fetching ? 'Запрос…' : 'Скачать с сервера'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _editModel(),
                      icon: const Icon(LucideIcons.plus, size: 16),
                      label: const Text('Добавить'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text('🖼 — принимает картинки, 🧠 — поддерживает ресинг. Нажми на модель, чтобы отредактировать.', style: text.bodySmall?.copyWith(color: p.faint)),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: field(
                      contextWindow,
                      'Context window',
                      hint: '128000',
                      simple: true,
                      type: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: field(
                      maxTokens,
                      'Max output',
                      hint: '16384',
                      simple: true,
                      type: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                ],
              ),
              if (error != null) ...[
                const SizedBox(height: 4),
                Text(error!, style: text.bodySmall?.copyWith(color: p.danger)),
              ],
              const SizedBox(height: 14),
              FilledButton(onPressed: busy ? null : _save, child: busy ? const _Busy() : Text(editing ? 'Save' : 'Add endpoint')),
              if (editing) ...[
                const SizedBox(height: 8),
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: p.danger),
                  onPressed: busy ? null : _remove,
                  child: const Text('Remove endpoint'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ApiKeyField extends StatelessWidget {
  const _ApiKeyField({
    required this.controller,
    required this.hasKey,
    required this.loading,
    required this.obscure,
    required this.onToggle,
  });
  final TextEditingController controller;
  final bool hasKey;
  final bool loading;
  final bool obscure;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final value = controller.text;
    final known = value.isNotEmpty || hasKey;
    final hint = hasKey
        ? 'Key saved earlier — leave empty to keep it'
        : 'Leave empty for a server that needs none';
    final mask = known && obscure ? '${value.substring(0, value.length < 3 ? value.length : 3)}••••••' : value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text('API key', style: text.bodyMedium)),
            if (known) ...[
              IconButton(
                tooltip: obscure ? 'Show' : 'Hide',
                visualDensity: VisualDensity.compact,
                icon: Icon(obscure ? LucideIcons.eye : LucideIcons.eyeOff, size: 18),
                onPressed: onToggle,
              ),
              IconButton(
                tooltip: 'Copy',
                visualDensity: VisualDensity.compact,
                icon: const Icon(LucideIcons.copy, size: 18),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: value));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('API key copied')),
                  );
                },
              ),
            ],
          ],
        ),
        SelectableText(
          known ? (loading ? 'Loading...' : mask) : '—',
          style: text.bodySmall?.copyWith(fontFamily: 'mono', fontSize: 12.5),
        ),
        const SizedBox(height: 4),
        Text(hint, style: text.bodySmall?.copyWith(color: p.faint)),
      ],
    );
  }
}

class _Busy extends StatelessWidget {
  const _Busy();

  @override
  Widget build(BuildContext context) => const SizedBox.square(
    dimension: 16,
    child: CircularProgressIndicator(strokeWidth: 2),
  );
}

/// One model row: id, capability toggles, delete. Tapping the row opens the
/// full editor (name, id, flags).
class _ModelTile extends StatelessWidget {
  const _ModelTile({
    required this.row,
    required this.defaultContextWindow,
    required this.defaultMaxTokens,
    required this.onEdit,
    required this.onDelete,
    required this.onToggleImages,
    required this.onToggleReasoning,
  });
  final _ModelRow row;
  final int defaultContextWindow;
  final int defaultMaxTokens;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onToggleImages;
  final VoidCallback onToggleReasoning;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final cw = row.contextWindow ?? defaultContextWindow;
    final mt = row.maxTokens ?? defaultMaxTokens;
    return ListTile(
      dense: true,
      onTap: onEdit,
      title: Text(row.id, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: mono, fontSize: 13.5)),
      subtitle: Text(
        [
          if (row.name.isNotEmpty) row.name,
          'контекст $cw / вывод $mt',
          if (row.compat != null && row.compat!.isNotEmpty)
            'compat: ${_CompatCatalog.branchOf(row.compat!) != null ? _CompatCatalog.branchNames[_CompatCatalog.branchOf(row.compat!)!] : '${row.compat!.length} пол.'}',
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Картинки',
            visualDensity: VisualDensity.compact,
            icon: Icon(LucideIcons.images, size: 18, color: row.images ? p.success : p.faint),
            onPressed: onToggleImages,
          ),
          IconButton(
            tooltip: 'Ресинг',
            visualDensity: VisualDensity.compact,
            icon: Icon(LucideIcons.brain, size: 18, color: row.reasoning ? p.success : p.faint),
            onPressed: onToggleReasoning,
          ),
          IconButton(
            tooltip: 'Удалить',
            visualDensity: VisualDensity.compact,
            icon: Icon(LucideIcons.trash2, size: 17, color: p.faint),
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}

/// Two-pane model picker modeled after the ECPA web panel ("Select Модели"):
/// top card shows unselected models from the server with instant search and
/// "Добавить результаты", bottom card shows selected models with search and
/// "Удалить все". Existing models and all their flags/limits/compat are kept.
class _ModelPickDialog extends StatefulWidget {
  const _ModelPickDialog({
    required this.found,
    required this.existing,
    required this.apiLabel,
    required this.onRefresh,
  });
  final List<Map<String, String>> found;
  final List<_ModelRow> existing;
  final String apiLabel;
  final Future<List<Map<String, String>>> Function() onRefresh;

  @override
  State<_ModelPickDialog> createState() => _ModelPickDialogState();
}

class _ModelPickDialogState extends State<_ModelPickDialog> {
  late List<Map<String, String>> _found;
  late final List<_ModelRow> _selected;
  late final Map<String, _ModelRow> _preservedById;
  final _unselectedSearch = TextEditingController();
  final _selectedSearch = TextEditingController();
  bool _refreshing = false;
  String? _refreshError;

  @override
  void initState() {
    super.initState();
    _found = List<Map<String, String>>.of(widget.found);
    _selected = List<_ModelRow>.of(widget.existing);
    _preservedById = {for (final m in widget.existing) m.id: m};
  }

  @override
  void dispose() {
    _unselectedSearch.dispose();
    _selectedSearch.dispose();
    super.dispose();
  }

  static bool _matches(String query, String id, [String name = '']) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return true;
    final hay = '${id.toLowerCase()} ${name.toLowerCase()}';
    return q.split(RegExp(r'\s+')).every(hay.contains);
  }

  void _addOne(Map<String, String> m) {
    final id = m['id']!;
    if (_selected.any((x) => x.id == id)) return;
    final prev = _preservedById[id];
    final serverName = m['name'] ?? '';
    setState(() {
      _selected.add(
        prev ??
            _ModelRow(
              id: id,
              name: serverName.isNotEmpty && serverName != id ? serverName : '',
            ),
      );
    });
  }

  void _addAll(List<Map<String, String>> items) {
    if (items.isEmpty) return;
    final existingIds = {for (final m in _selected) m.id};
    setState(() {
      for (final m in items) {
        final id = m['id']!;
        if (!existingIds.add(id)) continue;
        final prev = _preservedById[id];
        final serverName = m['name'] ?? '';
        _selected.add(
          prev ??
              _ModelRow(
                id: id,
                name: serverName.isNotEmpty && serverName != id ? serverName : '',
              ),
        );
      }
    });
  }

  void _removeOne(_ModelRow row) {
    setState(() => _selected.removeWhere((x) => x.id == row.id));
  }

  void _removeAll(List<_ModelRow> items) {
    if (items.isEmpty) return;
    final dropIds = {for (final m in items) m.id};
    setState(() => _selected.removeWhere((m) => dropIds.contains(m.id)));
  }

  Future<void> _refresh() async {
    setState(() {
      _refreshing = true;
      _refreshError = null;
    });
    try {
      final fresh = await widget.onRefresh();
      if (!mounted) return;
      setState(() {
        _found = fresh;
      });
    } catch (e) {
      if (mounted) setState(() => _refreshError = '$e');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;

    final selectedIds = {for (final m in _selected) m.id};
    final unselectedAll = [for (final m in _found) if (!selectedIds.contains(m['id'])) m];
    final filteredUnselected = [
      for (final m in unselectedAll)
        if (_matches(_unselectedSearch.text, m['id']!, m['name'] ?? '')) m,
    ];
    final filteredSelected = [
      for (final m in _selected)
        if (_matches(_selectedSearch.text, m.id, m.name)) m,
    ];

    final compactBtnStyle = OutlinedButton.styleFrom(
      minimumSize: const Size(0, 34),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      backgroundColor: p.bg,
      side: BorderSide(color: p.border),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      textStyle: text.labelMedium?.copyWith(fontWeight: FontWeight.w600, color: p.text),
    );

    Widget countBadge(String label) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(color: p.raised, borderRadius: BorderRadius.circular(999)),
          child: Text(label, style: text.labelSmall?.copyWith(color: p.muted, letterSpacing: 0)),
        );

    Widget searchBox(TextEditingController ctrl, String hint) => TextField(
          controller: ctrl,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => setState(() {}),
          style: text.bodyMedium,
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: p.bg,
            hintText: hint,
            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            prefixIcon: const Icon(LucideIcons.search, size: 16),
            prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            suffixIcon: ctrl.text.isEmpty
                ? null
                : IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(LucideIcons.x, size: 15),
                    onPressed: () {
                      ctrl.clear();
                      setState(() {});
                    },
                  ),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: p.border)),
            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: p.border)),
            focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(11), borderSide: BorderSide(color: p.text.withValues(alpha: 0.35))),
          ),
        );

    Widget buildCard({
      required String title,
      required String badge,
      required String actionLabel,
      required VoidCallback? onAction,
      required TextEditingController searchCtrl,
      required String searchHint,
      required Widget list,
    }) =>
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: p.surface.withValues(alpha: 0.55),
            border: Border.all(color: p.border),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Flexible(child: Text(title, style: text.titleSmall, overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 6),
                  countBadge(badge),
                  const Spacer(),
                  OutlinedButton(
                    style: compactBtnStyle,
                    onPressed: onAction,
                    child: Text(actionLabel),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              searchBox(searchCtrl, searchHint),
              const SizedBox(height: 8),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: p.bg,
                    border: Border.all(color: p.border),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: list,
                ),
              ),
            ],
          ),
        );

    final unselectedList = filteredUnselected.isEmpty
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                unselectedAll.isEmpty ? 'Все модели с сервера уже добавлены' : 'Ничего не найдено',
                style: text.bodySmall?.copyWith(color: p.faint),
                textAlign: TextAlign.center,
              ),
            ),
          )
        : ListView.separated(
            itemCount: filteredUnselected.length,
            separatorBuilder: (_, __) => Divider(height: 1, color: p.border),
            itemBuilder: (_, i) {
              final m = filteredUnselected[i];
              final id = m['id']!;
              final name = m['name'] ?? '';
              final hasSub = name.isNotEmpty && name != id;
              return InkWell(
                onTap: () => _addOne(m),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(id, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: mono, fontSize: 13, fontWeight: FontWeight.w500)),
                            if (hasSub)
                              Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(LucideIcons.arrowRight, size: 16, color: p.muted),
                    ],
                  ),
                ),
              );
            },
          );

    final selectedList = filteredSelected.isEmpty
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                _selected.isEmpty ? 'Список выбранных моделей пуст' : 'Ничего не найдено',
                style: text.bodySmall?.copyWith(color: p.faint),
                textAlign: TextAlign.center,
              ),
            ),
          )
        : ListView.separated(
            itemCount: filteredSelected.length,
            separatorBuilder: (_, __) => Divider(height: 1, color: p.border),
            itemBuilder: (_, i) {
              final row = filteredSelected[i];
              final meta = [
                if (row.name.isNotEmpty) row.name,
                if (row.images) '🖼',
                if (row.reasoning) '🧠',
                if (row.compat != null && row.compat!.isNotEmpty) 'compat',
              ].join(' · ');
              return Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(row.id, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: mono, fontSize: 13, fontWeight: FontWeight.w500)),
                          if (meta.isNotEmpty)
                            Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Убрать',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(LucideIcons.x, size: 16, color: p.muted),
                      onPressed: () => _removeOne(row),
                    ),
                  ],
                ),
              );
            },
          );

    final unselectedCard = buildCard(
      title: 'Невыбранные',
      badge: _unselectedSearch.text.trim().isEmpty ? '${unselectedAll.length}' : '${filteredUnselected.length} / ${unselectedAll.length}',
      actionLabel: _unselectedSearch.text.trim().isEmpty ? 'Добавить все' : 'Добавить результаты',
      onAction: filteredUnselected.isEmpty ? null : () => _addAll(filteredUnselected),
      searchCtrl: _unselectedSearch,
      searchHint: 'Поиск моделей…',
      list: unselectedList,
    );

    final selectedCard = buildCard(
      title: 'Выбранные',
      badge: _selectedSearch.text.trim().isEmpty ? '${_selected.length}' : '${filteredSelected.length} / ${_selected.length}',
      actionLabel: _selectedSearch.text.trim().isEmpty ? 'Удалить все' : 'Удалить результаты',
      onAction: filteredSelected.isEmpty ? null : () => _removeAll(filteredSelected),
      searchCtrl: _selectedSearch,
      searchHint: 'Поиск выбранных моделей…',
      list: selectedList,
    );

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, maxHeight: 760),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Выбрать модели', style: text.titleLarge),
                        Text(widget.apiLabel, style: text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(LucideIcons.x, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text('Найдено ${_found.length} · выбрано ${_selected.length}', style: text.bodySmall),
                  ),
                  OutlinedButton.icon(
                    style: compactBtnStyle,
                    onPressed: _refreshing ? null : _refresh,
                    icon: _refreshing
                        ? const SizedBox.square(dimension: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
                        : const Icon(LucideIcons.refreshCw, size: 14),
                    label: Text(_refreshing ? 'Обновление…' : 'Обновить'),
                  ),
                ],
              ),
              if (_refreshError != null) ...[
                const SizedBox(height: 6),
                Text(_refreshError!, style: text.bodySmall?.copyWith(color: p.danger), maxLines: 2, overflow: TextOverflow.ellipsis),
              ],
              const SizedBox(height: 10),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    // Keep the tree identical whether the keyboard is open or not: switching
                    // between Column and SingleChildScrollView recreated the search fields, so
                    // they lost focus and the keyboard closed right away.
                    final cardHeight = ((constraints.maxHeight - 10) / 2)
                        .clamp(180.0, 1000.0)
                        .toDouble();
                    return SingleChildScrollView(
                      child: Column(
                        children: [
                          SizedBox(height: cardHeight, child: unselectedCard),
                          const SizedBox(height: 10),
                          SizedBox(height: cardHeight, child: selectedCard),
                        ],
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('Отмена'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: () => Navigator.of(context).pop(List<_ModelRow>.of(_selected)),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('Применить выбор (${_selected.length})'),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Add or edit one model: id, display name, image input, reasoning.
class _ModelEditDialog extends StatefulWidget {
  const _ModelEditDialog({
    this.row,
    this.defaultContextWindow = 128000,
    this.defaultMaxTokens = 16384,
    this.autoPct = kAutoCompactionPct,
  });
  final _ModelRow? row;
  final int defaultContextWindow;
  final int defaultMaxTokens;
  final int autoPct;

  @override
  State<_ModelEditDialog> createState() => _ModelEditDialogState();
}

class _ModelEditDialogState extends State<_ModelEditDialog> {
  late final TextEditingController _id;
  late final TextEditingController _name;
  late final TextEditingController _context;
  late final TextEditingController _output;
  late bool _images;
  late bool _reasoning;
  late bool _customPct;
  late double _pct;
  int? _compatBranch;
  late Map<String, Object> _compat;

  @override
  void initState() {
    super.initState();
    _id = TextEditingController(text: widget.row?.id ?? '');
    _name = TextEditingController(text: widget.row?.name ?? '');
    _context = TextEditingController(text: '${widget.row?.contextWindow ?? widget.defaultContextWindow}');
    _output = TextEditingController(text: '${widget.row?.maxTokens ?? widget.defaultMaxTokens}');
    _images = widget.row?.images ?? false;
    _reasoning = widget.row?.reasoning ?? false;
    _customPct = widget.row?.compactionPct != null;
    _pct = (widget.row?.compactionPct ?? widget.autoPct).clamp(kMinCompactionPct, kMaxCompactionPct).toDouble();
    _compat = Map<String, Object>.from(widget.row?.compat ?? const {});
    _compatBranch = _compat.isEmpty ? null : _CompatCatalog.branchOf(_compat) ?? 0;
  }

  @override
  void dispose() {
    _id.dispose();
    _name.dispose();
    _context.dispose();
    _output.dispose();
    super.dispose();
  }

  /// «Сжатие контекста» under the limits: auto (default percent) or a custom
  /// 50–95 %, with the same live preview as the Settings sheet. The chosen
  /// percent is written by the sheet's Save; changing the window keeps it.
  Widget _compactionBlock(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final window = int.tryParse(_context.text.trim()) ?? widget.defaultContextWindow;
    final maxOut = int.tryParse(_output.text.trim()) ?? widget.defaultMaxTokens;
    final hasWindow = window > 0;
    final shown = _customPct ? _pct.round() : widget.autoPct;
    final threshold = hasWindow ? compactionThreshold(window, shown) : 0;
    final reserve = hasWindow ? compactionReserve(window, shown) : 0;
    final warn = hasWindow && maxOut > 0 && reserve < maxOut;

    Widget option({required bool selected, required String title, required String subtitle, required VoidCallback onTap}) => InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          children: [
            Icon(selected ? LucideIcons.circleDot : LucideIcons.circle, size: 17, color: selected ? p.accent : p.faint),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: text.bodyMedium?.copyWith(fontWeight: selected ? FontWeight.w600 : FontWeight.w400)),
                  Text(subtitle, style: text.bodySmall?.copyWith(color: p.faint)),
                ],
              ),
            ),
          ],
        ),
      ),
    );

    Widget line(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        children: [
          Expanded(child: Text(label, style: text.bodySmall?.copyWith(color: p.muted))),
          Text(value, style: TextStyle(fontFamily: mono, fontSize: 12.5, fontWeight: FontWeight.w600)),
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Сжатие контекста', style: text.titleSmall),
        const SizedBox(height: 2),
        option(
          selected: !_customPct,
          title: 'Авто (${widget.autoPct} %)',
          subtitle: 'Сжимать при заполнении окна на ${widget.autoPct} %',
          onTap: () => setState(() => _customPct = false),
        ),
        option(
          selected: _customPct,
          title: 'Свой процент',
          subtitle: 'От $kMinCompactionPct до $kMaxCompactionPct % окна',
          onTap: () => setState(() => _customPct = true),
        ),
        Opacity(
          opacity: _customPct ? 1 : 0.45,
          child: IgnorePointer(
            ignoring: !_customPct,
            child: Slider(
              value: _customPct ? _pct : widget.autoPct.clamp(kMinCompactionPct, kMaxCompactionPct).toDouble(),
              min: kMinCompactionPct.toDouble(),
              max: kMaxCompactionPct.toDouble(),
              divisions: kMaxCompactionPct - kMinCompactionPct,
              label: '${_pct.round()} %',
              onChanged: (v) => setState(() => _pct = v.roundToDouble()),
            ),
          ),
        ),
        Row(
          children: [
            Text('Процент', style: text.bodySmall?.copyWith(color: p.muted)),
            const Spacer(),
            Text(
              '$shown %',
              style: TextStyle(
                fontFamily: mono,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: _customPct ? p.accent : p.muted,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        line('Сжимать после', hasWindow ? formatTokens(threshold) : '—'),
        line('Остаётся', hasWindow ? formatTokens(reserve) : '—'),
        if (!hasWindow || warn) ...[
          const SizedBox(height: 4),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              color: p.warning.withValues(alpha: 0.12),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(LucideIcons.circleAlert, size: 15, color: p.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    !hasWindow
                        ? 'Проверь окно модели: без контекстного окна порог не посчитать.'
                        : 'Длинный ответ может не поместиться: остаток ${formatTokens(reserve)} меньше максимального вывода ${formatTokens(maxOut)}.',
                    style: text.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.row == null ? 'Новая модель' : 'Правка модели'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _id,
              autofocus: widget.row == null,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(fontFamily: mono, fontSize: 13.5),
              decoration: const InputDecoration(labelText: 'ID модели', hintText: 'qwen2.5-coder:7b'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _name,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: 'Название (необязательно)', hintText: 'Qwen Coder'),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _context,
                    autocorrect: false,
                    enableSuggestions: false,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(fontFamily: mono, fontSize: 13.5),
                    decoration: const InputDecoration(labelText: 'Контекст', hintText: '128000'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _output,
                    autocorrect: false,
                    enableSuggestions: false,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(fontFamily: mono, fontSize: 13.5),
                    decoration: const InputDecoration(labelText: 'Макс. вывод', hintText: '16384'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text('Пустые поля = значения endpoint’а (по умолчанию 128000 / 16384).', style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 10),
            AnimatedBuilder(
              animation: Listenable.merge([_context, _output]),
              builder: (context, _) => _compactionBlock(context),
            ),
            const SizedBox(height: 8),
            _CompatEditor(
              branch: _compatBranch,
              compat: _compat,
              onChanged: (branch, compat) => setState(() {
                _compatBranch = branch;
                _compat = compat;
              }),
            ),
            const SizedBox(height: 4),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Картинки'),
              subtitle: const Text('Модель принимает изображения'),
              value: _images,
              onChanged: (v) => setState(() => _images = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Ресинг'),
              subtitle: const Text('Модель поддерживает мышление'),
              value: _reasoning,
              onChanged: (v) => setState(() => _reasoning = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Отмена')),
        FilledButton(
          onPressed: () {
            final id = _id.text.trim();
            if (id.isEmpty) return;
            Navigator.of(context).pop(_ModelRow(
              id: id,
              name: _name.text.trim(),
              images: _images,
              reasoning: _reasoning,
              contextWindow: int.tryParse(_context.text.trim()),
              maxTokens: int.tryParse(_output.text.trim()),
              compactionPct: _customPct ? _pct.round() : null,
              compat: _compat.isEmpty ? null : Map<String, Object>.from(_compat),
            ));
          },
          child: const Text('Сохранить'),
        ),
      ],
    );
  }
}
/// Compat editor: pick one of the three models.json compat shapes, then
/// fine-tune its flags. Only the selected branch's keys are written, which
/// keeps models.json valid under pi's strict schema.
class _CompatEditor extends StatelessWidget {
  const _CompatEditor({required this.branch, required this.compat, required this.onChanged});
  final int? branch;
  final Map<String, Object> compat;
  final void Function(int? branch, Map<String, Object> compat) onChanged;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return Container(
      decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: BorderRadius.circular(10)),
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        title: Text('Совместимость (compat)', style: text.titleSmall),
        subtitle: Text(
          branch == null ? 'Не задано — OpenAI по умолчанию' : '${_CompatCatalog.branchNames[branch!]} · ${compat.length} пол.',
          style: text.bodySmall,
        ),
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              ChoiceChip(
                label: const Text('Без compat'),
                selected: branch == null,
                onSelected: (_) => onChanged(null, {}),
              ),
              for (var i = 0; i < _CompatCatalog.branchNames.length; i++)
                ChoiceChip(
                  label: Text(_CompatCatalog.branchNames[i]),
                  selected: branch == i,
                  onSelected: (_) => onChanged(i, _keepKnown(compat, i)),
                ),
            ],
          ),
          if (branch != null) ...[
            const SizedBox(height: 8),
            for (final key in _CompatCatalog.branches[branch!].where(_CompatCatalog.boolKeys.containsKey))
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(_CompatCatalog.boolKeys[key]!, style: text.bodyMedium),
                subtitle: Text(key, style: text.bodySmall?.copyWith(fontFamily: mono, fontSize: 11)),
                value: compat[key] is! bool || compat[key] == true,
                onChanged: (v) {
                  final next = Map<String, Object>.from(compat);
                  next[key] = v;
                  onChanged(branch, next);
                },
              ),
            for (final key in _CompatCatalog.branches[branch!].where(_CompatCatalog.enumKeys.containsKey))
              DropdownButtonFormField<String>(
                initialValue: compat[key] is String ? compat[key] as String : null,
                decoration: InputDecoration(
                  labelText: '${_CompatCatalog.enumKeys[key]!['label']} ($key)',
                  border: const OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem(value: null, child: Text('— не задано —')),
                  for (final o in _CompatCatalog.enumKeys[key]!['options'] as List<String>) DropdownMenuItem(value: o, child: Text(o)),
                ],
                onChanged: (v) {
                  final next = Map<String, Object>.from(compat);
                  if (v == null) {
                    next.remove(key);
                  } else {
                    next[key] = v;
                  }
                  onChanged(branch, next);
                },
              ),
            const SizedBox(height: 8),
            Text(
              'Переключатель ВКЛ = поле сервер поддерживает (по умолчанию), ВЫКЛ = выключить. Набор полей должен совпадать с выбранным пресетом — так требует схема pi.',
              style: text.bodySmall?.copyWith(color: p.faint),
            ),
          ],
        ],
      ),
    );
  }

  /// Keep values whose keys exist in the newly selected branch.
  static Map<String, Object> _keepKnown(Map<String, Object> compat, int branch) {
    final allowed = _CompatCatalog.branches[branch];
    return {for (final e in compat.entries) if (allowed.contains(e.key)) e.key: e.value};
  }
}
