import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/agent_controller.dart';
import '../agent/compaction.dart';
import 'theme.dart';

/// Settings → «Сжатие контекста»: the auto-compaction switch and, per model,
/// whether it compacts at the default percent or its own.
Future<CompactionSettings?> showCompactionSheet(BuildContext context, AgentController agent) {
  return showModalBottomSheet<CompactionSettings>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: _CompactionSheet(agent: agent),
    ),
  );
}

class _CompactionSheet extends StatefulWidget {
  const _CompactionSheet({required this.agent});
  final AgentController agent;

  @override
  State<_CompactionSheet> createState() => _CompactionSheetState();
}

class _CompactionSheetState extends State<_CompactionSheet> {
  final search = TextEditingController();
  CompactionSettings? data;
  String? error;
  bool busy = false;
  /// Dragged value of the global default percent; null = follow the saved one.
  double? _autoPctDraft;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final next = await widget.agent.features.compactionGet();
      if (mounted) setState(() => data = next);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  /// Saves through the host; the reply is the new state, so the sheet and the
  /// settings hub always show what pi actually has.
  Future<void> _save({bool? enabled, int? autoPct, bool resetAll = false, List<Map<String, dynamic>>? models}) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final next = await widget.agent.features.compactionSave(
        enabled: enabled,
        autoPct: autoPct,
        resetAll: resetAll,
        models: models,
      );
      if (!mounted) return;
      setState(() => data = next);
      widget.agent.applyCompactionSettings(next);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _saveAutoPct(int pct) async {
    await _save(autoPct: pct);
    if (mounted) setState(() => _autoPctDraft = null);
  }

  Future<void> _resetAll() async {
    final ok = await showModalBottomSheet<bool>(
      context: context,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Сбросить настройки всех моделей?', style: Theme.of(c).textTheme.titleLarge),
              const SizedBox(height: 8),
              Text(
                'Каждая модель снова будет сжиматься на ${data?.autoPct ?? kAutoCompactionPct} % окна. Автосжатие останется как есть.',
                style: Theme.of(c).textTheme.bodySmall,
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  Expanded(child: OutlinedButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Отмена'))),
                  const SizedBox(width: 10),
                  Expanded(child: FilledButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Сбросить'))),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    await _save(resetAll: true);
  }

  Future<void> _openModel(CompactionModel m) async {
    final next = await showCompactionModelSheet(context, widget.agent, m);
    if (next == null || !mounted) return;
    setState(() => data = next);
    widget.agent.applyCompactionSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final d = data;
    final q = search.text.trim().toLowerCase();
    final rows = d == null
        ? const <CompactionModel>[]
        : d.models
            .where((m) => q.isEmpty || m.name.toLowerCase().contains(q) || m.providerName.toLowerCase().contains(q) || m.id.toLowerCase().contains(q))
            .toList();

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Сжатие контекста', style: text.titleLarge),
              const SizedBox(height: 4),
              Text(
                'Когда контекст заполнен до выбранного процента окна, pi сжимает старые сообщения в краткое саммари. Команда /compact делает то же вручную и понимает пожелание: /compact оставь только решения.',
                style: text.bodySmall,
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Автосжатие'),
                subtitle: Text(d == null ? '' : (d.enabled ? 'Сжимать при заполнении окна' : 'Сжимать только вручную')),
                value: d?.enabled ?? false,
                onChanged: (d == null || busy) ? null : (v) => _save(enabled: v),
              ),
              if (d != null && !d.enabled)
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.border),
                    color: p.raised,
                  ),
                  child: Text(
                    'Выкл: порог не срабатывает даже при переполнении — запрос упадёт с ошибкой провайдера. /compact работает всегда; настройки моделей сохраняются.',
                    style: text.bodySmall?.copyWith(color: p.muted),
                  ),
                ),
              if (d != null) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Авто по умолчанию',
                        style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                      ),
                    ),
                    Text(
                      '${(_autoPctDraft ?? d.autoPct.toDouble()).round()} %',
                      style: TextStyle(
                        fontFamily: mono,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: d.enabled ? p.accent : p.muted,
                      ),
                    ),
                  ],
                ),
                Text(
                  'Для всех моделей в режиме «Авто»: сжимать при заполнении окна на этот процент. Модели со «Своим» процентом не меняются.',
                  style: text.bodySmall?.copyWith(color: p.muted),
                ),
                Opacity(
                  opacity: d.enabled ? 1 : 0.45,
                  child: IgnorePointer(
                    ignoring: !d.enabled || busy,
                    child: Slider(
                      value: (_autoPctDraft ?? d.autoPct.toDouble())
                          .clamp(kMinCompactionPct.toDouble(), kMaxCompactionPct.toDouble())
                          .toDouble(),
                      min: kMinCompactionPct.toDouble(),
                      max: kMaxCompactionPct.toDouble(),
                      divisions: kMaxCompactionPct - kMinCompactionPct,
                      label: '${(_autoPctDraft ?? d.autoPct.toDouble()).round()} %',
                      onChanged: (v) => setState(() => _autoPctDraft = v.roundToDouble()),
                      onChangeEnd: (v) => _saveAutoPct(v.round()),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                controller: search,
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  prefixIcon: Icon(LucideIcons.search, size: 18),
                  hintText: 'Поиск по модели или провайдеру',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      d == null ? 'Модели' : 'Модели (${rows.length})${d.customCount > 0 ? ' · своих: ${d.customCount}' : ''}',
                      style: text.titleSmall,
                    ),
                  ),
                  TextButton(
                    onPressed: (d == null || busy || d.customCount == 0) ? null : _resetAll,
                    child: const Text('Сбросить всё на Авто'),
                  ),
                ],
              ),
              if (error != null) ...[
                const SizedBox(height: 4),
                Text(error!, style: text.bodySmall?.copyWith(color: p.danger)),
              ],
              const SizedBox(height: 4),
              if (d == null)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (d.models.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Text(
                    'Сначала добавь модель — здесь появятся все модели из провайдеров.',
                    style: text.bodySmall?.copyWith(color: p.faint),
                  ),
                )
              else if (rows.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Text('Нет таких моделей', style: text.bodySmall?.copyWith(color: p.faint)),
                )
              else
                Opacity(
                  opacity: d.enabled ? 1 : 0.45,
                  child: IgnorePointer(
                    ignoring: !d.enabled,
                    child: Container(
                      decoration: BoxDecoration(
                        border: Border.all(color: p.border),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        children: [
                          for (var i = 0; i < rows.length; i++) ...[
                            if (i > 0) Divider(height: 1, color: p.border),
                            _ModelCompactionRow(model: rows[i], onTap: () => _openModel(rows[i])),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ModelCompactionRow extends StatelessWidget {
  const _ModelCompactionRow({required this.model, required this.onTap});
  final CompactionModel model;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(model.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
                  const SizedBox(height: 1),
                  Text(model.providerName, style: text.bodySmall?.copyWith(color: p.faint)),
                  const SizedBox(height: 2),
                  Text(
                    model.hasWindow
                        ? 'окно ${formatTokens(model.contextWindow)} · после ${formatTokens(model.threshold)}'
                        : 'Проверь окно модели',
                    style: text.bodySmall?.copyWith(color: model.hasWindow ? p.muted : p.warning),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              model.custom ? 'Свой · ${model.pct} %' : 'Авто',
              style: text.bodySmall?.copyWith(
                color: model.custom ? p.accent : p.muted,
                fontWeight: model.custom ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
            Icon(LucideIcons.chevronRight, size: 16, color: p.faint),
          ],
        ),
      ),
    );
  }
}

/// One model's sheet: Auto (default percent) or a custom 50–95 % with a live
/// preview of what pi will do. Returns the new settings after saving, or null
/// when dismissed without saving.
Future<CompactionSettings?> showCompactionModelSheet(BuildContext context, AgentController agent, CompactionModel model) {
  return showModalBottomSheet<CompactionSettings>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _CompactionModelSheet(agent: agent, model: model),
  );
}

class _CompactionModelSheet extends StatefulWidget {
  const _CompactionModelSheet({required this.agent, required this.model});
  final AgentController agent;
  final CompactionModel model;

  @override
  State<_CompactionModelSheet> createState() => _CompactionModelSheetState();
}

class _CompactionModelSheetState extends State<_CompactionModelSheet> {
  late bool custom;
  late double pct;
  bool busy = false;
  String? error;

  CompactionModel get model => widget.model;

  @override
  void initState() {
    super.initState();
    custom = model.custom;
    pct = (model.pct ?? model.autoPct).clamp(kMinCompactionPct, kMaxCompactionPct).toDouble();
  }

  int get pctInt => pct.round();

  Future<void> _save(int? value) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final next = await widget.agent.features.compactionSave(
        models: [
          {'key': model.key, 'pct': value},
        ],
      );
      widget.agent.applyCompactionSettings(next);
      if (mounted) Navigator.of(context).pop(next);
    } catch (e) {
      if (mounted) {
        setState(() {
          error = '$e';
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final window = model.contextWindow;
    final maxOut = model.maxTokens;
    final hasWindow = window > 0;
    final shown = custom ? pctInt : model.autoPct;
    final threshold = hasWindow ? compactionThreshold(window, shown) : 0;
    final reserve = hasWindow ? compactionReserve(window, shown) : 0;
    final warn = hasWindow && maxOut > 0 && reserve < maxOut;

    Widget option({required bool selected, required String title, required String subtitle, required VoidCallback onTap}) {
      return InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: busy ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(
            children: [
              Icon(selected ? LucideIcons.circleDot : LucideIcons.circle, size: 18, color: selected ? p.accent : p.faint),
              const SizedBox(width: 10),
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
    }

    Widget valueLine(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(child: Text(label, style: text.bodyMedium?.copyWith(color: p.muted))),
          Text(value, style: TextStyle(fontFamily: mono, fontSize: 13.5, color: p.text, fontWeight: FontWeight.w600)),
        ],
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
              Text(model.name, style: text.titleLarge, maxLines: 2, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 2),
              Text(
                hasWindow
                    ? '${model.providerName} · окно ${formatTokens(window)} · max out ${formatTokens(maxOut)}'
                    : '${model.providerName} · окно не задано',
                style: text.bodySmall?.copyWith(color: p.muted),
              ),
              const SizedBox(height: 12),
              option(
                selected: !custom,
                title: 'Авто (${model.autoPct} %)',
                subtitle: 'Сжимать при заполнении окна на ${model.autoPct} %',
                onTap: () => setState(() => custom = false),
              ),
              option(
                selected: custom,
                title: 'Свой процент',
                subtitle: 'От $kMinCompactionPct до $kMaxCompactionPct % окна',
                onTap: () => setState(() {
                  custom = true;
                  pct = (model.pct ?? model.autoPct).clamp(kMinCompactionPct, kMaxCompactionPct).toDouble();
                }),
              ),
              const SizedBox(height: 4),
              Opacity(
                opacity: custom ? 1 : 0.45,
                child: IgnorePointer(
                  ignoring: !custom,
                  child: Slider(
                    value: pct.toDouble(),
                    min: kMinCompactionPct.toDouble(),
                    max: kMaxCompactionPct.toDouble(),
                    divisions: kMaxCompactionPct - kMinCompactionPct,
                    label: '$pctInt %',
                    onChanged: busy ? null : (v) => setState(() => pct = v.roundToDouble()),
                  ),
                ),
              ),
              Row(
                children: [
                  Text('Процент', style: text.bodyMedium?.copyWith(color: p.muted)),
                  const Spacer(),
                  Text(
                    '$pctInt %',
                    style: TextStyle(
                      fontFamily: mono,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: custom ? p.accent : p.muted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              valueLine('Сжимать после', hasWindow ? formatTokens(threshold) : '—'),
              valueLine('Остаётся', hasWindow ? formatTokens(reserve) : '—'),
              if (!hasWindow) ...[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: p.warning.withValues(alpha: 0.12),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(LucideIcons.circleAlert, size: 16, color: p.warning),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Проверь окно модели: у неё не задан Context window, поэтому порог в токенах посчитать нельзя. Процент сохранится и применится, как только окно появится.',
                          style: text.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ),
              ] else if (warn) ...[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: p.warning.withValues(alpha: 0.12),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(LucideIcons.circleAlert, size: 16, color: p.warning),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Длинный ответ может не поместиться: остаток ${formatTokens(reserve)} меньше максимального вывода ${formatTokens(maxOut)}. Сохранить всё равно можно.',
                          style: text.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (error != null) ...[
                const SizedBox(height: 6),
                Text(error!, style: text.bodySmall?.copyWith(color: p.danger)),
              ],
              const SizedBox(height: 14),
              FilledButton(
                onPressed: busy ? null : () => _save(custom ? pctInt : null),
                child: busy
                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Сохранить'),
              ),
              const SizedBox(height: 4),
              TextButton(
                onPressed: busy ? null : () => _save(null),
                child: const Text('Сбросить на Авто'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
