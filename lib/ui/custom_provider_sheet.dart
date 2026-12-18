import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/agent_controller.dart';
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
  _ModelRow({required this.id, this.name = '', this.images = false, this.reasoning = false, this.contextWindow, this.maxTokens, this.compat});
  String id;
  String name;
  bool images;
  bool reasoning;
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

  @override
  void initState() {
    super.initState();
    final provider = widget.provider;
    api = provider?.api ?? 'openai-completions';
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
      _loadApiKey(provider.id);
    }
    widget.agent.loadCustomApis().then((list) {
      if (mounted) setState(() => apis = list);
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
      await widget.agent.saveCustomProvider({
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
            {
              'id': m.id.trim(),
              if (m.name.trim().isNotEmpty) 'name': m.name.trim(),
              'images': m.images,
              'reasoning': m.reasoning,
              if (m.contextWindow != null && m.contextWindow! > 0) 'contextWindow': m.contextWindow,
              if (m.maxTokens != null && m.maxTokens! > 0) 'maxTokens': m.maxTokens,
              if (m.compat != null && m.compat!.isNotEmpty) 'compat': m.compat,
            },
        ],
      });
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
      final list = await widget.agent.discoverModels(baseUrl: url, apiKey: apiKey.text.trim());
      found = [
        for (final m in list)
          if ((m['id'] as String? ?? '').trim().isNotEmpty) {'id': (m['id'] as String).trim(), 'name': (m['name'] as String? ?? '').trim()},
      ];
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
    // Checkbox pick, like the panel: existing models keep their flags.
    final picked = await showDialog<List<_ModelRow>>(
      context: context,
      builder: (context) => _ModelPickDialog(found: found, existing: _models),
    );
    if (picked == null || !mounted) return;
    setState(() => _models = picked);
  }

  Future<void> _editModel([_ModelRow? row]) async {
    final result = await showDialog<_ModelRow>(
      context: context,
      builder: (_) => _ModelEditDialog(row: row),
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
                  decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: BorderRadius.circular(10)),
                  child: Column(
                    children: [
                      for (final m in _models)
                        _ModelTile(
                          row: m,
                          onEdit: () => _editModel(m),
                          onDelete: () => setState(() => _models.remove(m)),
                          onToggleImages: () => setState(() => m.images = !m.images),
                          onToggleReasoning: () => setState(() => m.reasoning = !m.reasoning),
                        ),
                    ],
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
                      label: Text(fetching ? 'Запрос к серверу…' : 'Скачать с сервера'),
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
  const _ModelTile({required this.row, required this.onEdit, required this.onDelete, required this.onToggleImages, required this.onToggleReasoning});
  final _ModelRow row;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onToggleImages;
  final VoidCallback onToggleReasoning;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return ListTile(
      dense: true,
      onTap: onEdit,
      title: Text(row.id, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: mono, fontSize: 13.5)),
      subtitle: Text(
        [
          if (row.name.isNotEmpty) row.name,
          if (row.contextWindow != null || row.maxTokens != null) 'контекст ${row.contextWindow ?? '?'} / вывод ${row.maxTokens ?? '?'}',
          if (row.compat != null && row.compat!.isNotEmpty)
            'compat: ${_CompatCatalog.branchOf(row.compat!) != null ? _CompatCatalog.branchNames[_CompatCatalog.branchOf(row.compat!)!] : '${row.compat!.length} пол.'}',
        ].join(' · '), maxLines: 1, overflow: TextOverflow.ellipsis),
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

/// Checkbox pick of what the server answered, like the panel's model window.
/// Models already in the list keep their capability flags.
class _ModelPickDialog extends StatefulWidget {
  const _ModelPickDialog({required this.found, required this.existing});
  final List<Map<String, String>> found;
  final List<_ModelRow> existing;

  @override
  State<_ModelPickDialog> createState() => _ModelPickDialogState();
}

class _ModelPickDialogState extends State<_ModelPickDialog> {
  late final Map<String, bool> _checked;

  @override
  void initState() {
    super.initState();
    _checked = {for (final m in widget.found) m['id']!: true};
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return AlertDialog(
      title: const Text('Выбрать модели'),
      contentPadding: const EdgeInsets.fromLTRB(0, 12, 0, 0),
      content: SizedBox(
        width: 420,
        height: 380,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final m in widget.found)
              CheckboxListTile(
                dense: true,
                value: _checked[m['id']],
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(m['id']!, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: mono, fontSize: 13)),
                subtitle: (m['name']?.isNotEmpty ?? false) && m['name'] != m['id'] ? Text(m['name']!, maxLines: 1, overflow: TextOverflow.ellipsis) : null,
                onChanged: (v) => setState(() => _checked[m['id']!] = v ?? false),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Отмена')),
        FilledButton(
          onPressed: () {
            final flags = {for (final m in widget.existing) m.id: m};
            Navigator.of(context).pop([
              for (final m in widget.found)
                if (_checked[m['id']] ?? false)
                  _ModelRow(
                    id: m['id']!,
                    name: flags[m['id']!]?.name ?? (m['name'] != m['id'] ? (m['name'] ?? '') : ''),
                    images: flags[m['id']!]?.images ?? false,
                    reasoning: flags[m['id']!]?.reasoning ?? false,
                  ),
            ]);
          },
          child: const Text('Добавить'),
        ),
      ],
    );
  }
}

/// Add or edit one model: id, display name, image input, reasoning.
class _ModelEditDialog extends StatefulWidget {
  const _ModelEditDialog({this.row});
  final _ModelRow? row;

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
  int? _compatBranch;
  late Map<String, Object> _compat;

  @override
  void initState() {
    super.initState();
    _id = TextEditingController(text: widget.row?.id ?? '');
    _name = TextEditingController(text: widget.row?.name ?? '');
    _context = TextEditingController(text: widget.row?.contextWindow?.toString() ?? '');
    _output = TextEditingController(text: widget.row?.maxTokens?.toString() ?? '');
    _images = widget.row?.images ?? false;
    _reasoning = widget.row?.reasoning ?? false;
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
