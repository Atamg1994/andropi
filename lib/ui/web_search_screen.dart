import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:simple_icons/simple_icons.dart';

import '../agent/agent_controller.dart';
import 'kit.dart';
import 'network_screen.dart';
import 'theme.dart';

/// One search engine row: what it is and whether it needs an API key.
class _Engine {
  const _Engine(this.id, this.title, this.subtitle, this.icon, this.color, {this.needsKey});
  final String id;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;

  /// Engine only works with a key from "Web & DNS".
  final String? needsKey;
}

const _engines = <_Engine>[
  _Engine(
    'google-webview',
    'Google через WebView',
    'Выдача Google в самом приложении. Без ключа, самый полный ответ.',
    SimpleIcons.google,
    Color(0xFF4285F4),
  ),
  _Engine(
    'tavily',
    'Tavily',
    'Поиск по API-ключу. Быстро и без блокировок.',
    LucideIcons.telescope,
    Color(0xFF0EA5E9),
    needsKey: 'tavily',
  ),
  _Engine(
    'brave',
    'Brave Search API',
    'Поиск по API-ключу.',
    SimpleIcons.brave,
    Color(0xFFFB542B),
    needsKey: 'brave',
  ),
  _Engine(
    'bing',
    'Bing',
    'Обычный HTTP-запрос, без ключа.',
    LucideIcons.search,
    Color(0xFF008373),
  ),
  _Engine(
    'duckduckgo',
    'DuckDuckGo',
    'HTML-выдача без ключа. Иногда просит капчу.',
    LucideIcons.compass,
    Color(0xFFDE5833),
  ),
  _Engine(
    'duckduckgo-lite',
    'DuckDuckGo Lite',
    'Облегчённая выдача DuckDuckGo.',
    LucideIcons.compass,
    Color(0xFFDE5833),
  ),
  _Engine(
    'brave-html',
    'Brave HTML',
    'Страница поиска Brave без ключа. Часто блокирует.',
    SimpleIcons.brave,
    Color(0xFFFB542B),
  ),
];

/// Настройки веб-поиска агента: какие движки использовать и в каком порядке.
class WebSearchScreen extends StatefulWidget {
  const WebSearchScreen({super.key, required this.agent});
  final AgentController agent;

  @override
  State<WebSearchScreen> createState() => _WebSearchScreenState();
}

class _WebSearchScreenState extends State<WebSearchScreen> {
  Map<String, dynamic>? plan;
  bool saving = false;
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final p = await widget.agent.features.webSearchGet();
      if (mounted) setState(() => plan = p);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _save(Map<String, dynamic> patch) async {
    setState(() => saving = true);
    try {
      final next = await widget.agent.features.webSearchSave(patch);
      if (mounted) setState(() => plan = next);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  List<String> get _order {
    final o = plan?['order'];
    if (o is List) {
      final list = [for (final id in o) '$id'];
      for (final e in _engines) {
        if (!list.contains(e.id)) list.add(e.id);
      }
      return list;
    }
    return [for (final e in _engines) e.id];
  }

  bool _enabled(String id) {
    final m = plan?['enabled'];
    if (m is Map && m.containsKey(id)) return m[id] != false;
    return true;
  }

  _Engine _engine(String id) => _engines.firstWhere((e) => e.id == id, orElse: () => _engines.first);

  void _toggle(String id, bool on) {
    final enabled = <String, dynamic>{for (final e in _engines) e.id: _enabled(e.id)};
    enabled[id] = on;
    _save({'enabled': enabled});
  }

  void _move(String id, int delta) {
    final order = _order;
    final i = order.indexOf(id);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= order.length) return;
    final item = order.removeAt(i);
    order.insert(j, item);
    _save({'order': order});
  }

  int _sec(String key, int fallback) {
    final v = (plan?[key] as num?)?.toInt() ?? fallback;
    return v;
  }

  /// Live preview while the slider moves; the value is saved on release.
  void _preview(String key, int value) => setState(() => plan = {...?plan, key: value});

  void _timeoutsPreset(String name) {
    if (name == 'mobile') {
      _save({
        'searchTimeoutSec': 60,
        'resolveLinkSec': 20,
        'engineTimeoutSec': 45,
        'fetchTimeoutSec': 90,
        'resolveBudgetSec': 60,
      });
    } else {
      _save({
        'searchTimeoutSec': 40,
        'resolveLinkSec': 12,
        'engineTimeoutSec': 25,
        'fetchTimeoutSec': 45,
        'resolveBudgetSec': 30,
      });
    }
  }

  void _preset(String name) {
    final enabled = <String, dynamic>{for (final e in _engines) e.id: _enabled(e.id)};
    if (name == 'google-off') {
      _save({'enabled': {...enabled, 'google-webview': false}});
    } else if (name == 'google-last') {
      final order = _order.where((id) => id != 'google-webview').toList()..add('google-webview');
      _save({'enabled': {...enabled, 'google-webview': true}, 'order': order});
    } else {
      final order = [for (final e in _engines) e.id];
      _save({'enabled': {for (final e in _engines) e.id: true}, 'order': order});
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: widget.agent.integrations,
      builder: (context, _) {
        final hasTavily = widget.agent.integrations.settings?.hasTavilyKey ?? false;
        final hasBrave = widget.agent.integrations.settings?.hasBraveKey ?? false;
        bool hasKey(String? k) => k == 'tavily' ? hasTavily : k == 'brave' ? hasBrave : true;
        final googleOn = _enabled('google-webview');
        final anyKey = hasTavily || hasBrave;
        final aiAnswer = plan?['aiAnswer'] == true;
        final resolveLinks = plan?['resolveLinks'] != false;
        final budget = ((plan?['resolveBudgetSec'] as num?)?.toInt() ?? 30).clamp(5, 90).toInt();
        return Scaffold(
          appBar: AppBar(
            title: const Text('Поиск'),
            actions: [
              if (saving)
                const Padding(
                  padding: EdgeInsets.only(right: 20),
                  child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                ),
            ],
          ),
          body: loading
              ? const Center(child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)))
              : error != null
                  ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(error!)))
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
                      children: [
                        const SectionLabel('Когда какой движок', padding: EdgeInsets.fromLTRB(4, 8, 4, 10)),
                        Text(
                          'Агент пробует движки по очереди сверху вниз, пока один не ответит. '
                          'Если Google не нужен — выключи его или поставь последним: тогда поиск пойдёт по ключам и HTTP-движкам.',
                          style: text.bodySmall,
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _PresetChip(label: 'Как обычно', onTap: () => _preset('default')),
                            _PresetChip(label: 'Google не использовать', onTap: () => _preset('google-off')),
                            _PresetChip(label: 'Google в конце', onTap: () => _preset('google-last')),
                          ],
                        ),
                        if (!googleOn && !anyKey) ...[
                          const SizedBox(height: 12),
                          SurfaceCard(
                            padding: const EdgeInsets.all(14),
                            child: Row(
                              children: [
                                Icon(LucideIcons.circleAlert, size: 18, color: p.warning),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    'Google выключен, API-ключей нет — останутся только Bing и DuckDuckGo, ответы могут быть пустыми.',
                                    style: text.bodySmall,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SectionLabel('Движки по порядку'),
                        SettingsGroup(
                          children: [
                            for (var i = 0; i < _order.length; i++)
                              _engineRow(_order[i], i, _order.length, hasKey),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextButton.icon(
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(builder: (_) => NetworkScreen(agent: widget.agent)),
                          ),
                          icon: const Icon(LucideIcons.keyRound, size: 16),
                          label: Text(anyKey ? 'Ключи Tavily и Brave — в Web & DNS' : 'Вписать ключи Tavily и Brave (Web & DNS)'),
                        ),
                        const SectionLabel('Выдача Google и ссылки'),
                        SettingsGroup(
                          children: [
                            SettingsRow(
                              icon: LucideIcons.sparkles,
                              color: const Color(0xFF4285F4),
                              title: 'Выдача Google',
                              subtitle: aiAnswer
                                  ? 'Полная с ИИ-ответом: AI Overview / «Ответ в режиме ИИ» печатается перед ссылками. Страница тяжелее и грузится дольше.'
                                  : 'Упрощённая (gbv=1, по умолчанию): лёгкая basic HTML-страница Google — быстрее, но без ИИ-ответа.',
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: _ModeOption(
                                      label: 'Упрощённая',
                                      hint: 'gbv=1, без ИИ',
                                      selected: !aiAnswer,
                                      onTap: () => aiAnswer ? _save({'aiAnswer': false}) : null,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: _ModeOption(
                                      label: 'Полная с ИИ-ответом',
                                      hint: 'AI Overview + ссылки',
                                      selected: aiAnswer,
                                      onTap: () => !aiAnswer ? _save({'aiAnswer': true}) : null,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            SettingsRow(
                              icon: LucideIcons.link,
                              color: p.accent,
                              title: 'Раскрывать ссылки /goto',
                              subtitle: 'Google прячет адреса ссылок за токеном /goto — приложение открывает каждую в WebView и подставляет настоящий адрес.',
                              trailing: Switch(
                                value: resolveLinks,
                                onChanged: (v) => _save({'resolveLinks': v}),
                              ),
                            ),
                          ],
                        ),
                        if (resolveLinks)
                          _SliderRow(
                            label: 'Сколько всего на раскрытие ссылок',
                            hint: 'Общий бюджет на все /goto-ссылки ответа.',
                            value: budget,
                            min: 5,
                            max: 90,
                            divisions: 17,
                            onChanged: (v) => _preview('resolveBudgetSec', v),
                            onDone: (v) => _save({'resolveBudgetSec': v}),
                          ),
                        const SectionLabel('Таймауты'),
                        Text(
                          'Сколько ждать каждый шаг. На мобильной сети интернет отвечает медленнее — '
                          'если поиск часто обрывается по времени, подними значения.',
                          style: text.bodySmall,
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _PresetChip(label: 'Обычные', onTap: () => _timeoutsPreset('default')),
                            _PresetChip(label: 'Мобильная сеть', onTap: () => _timeoutsPreset('mobile')),
                          ],
                        ),
                        const SizedBox(height: 4),
                        _SliderRow(
                          label: 'Выдача Google (WebView)',
                          hint: 'Сколько ждать, пока Google отрисует результаты.',
                          value: _sec('searchTimeoutSec', 40),
                          min: 10,
                          max: 120,
                          divisions: 22,
                          onChanged: (v) => _preview('searchTimeoutSec', v),
                          onDone: (v) => _save({'searchTimeoutSec': v}),
                        ),
                        if (resolveLinks)
                          _SliderRow(
                            label: 'Одна /goto-ссылка',
                            hint: 'Сколько ждать одну ссылку, прежде чем оставить её как есть.',
                            value: _sec('resolveLinkSec', 12),
                            min: 3,
                            max: 60,
                            divisions: 19,
                            onChanged: (v) => _preview('resolveLinkSec', v),
                            onDone: (v) => _save({'resolveLinkSec': v}),
                          ),
                        _SliderRow(
                          label: 'HTTP-движок (Bing, DDG…)',
                          hint: 'Лимит на одну попытку движка без ключа.',
                          value: _sec('engineTimeoutSec', 25),
                          min: 5,
                          max: 120,
                          divisions: 23,
                          onChanged: (v) => _preview('engineTimeoutSec', v),
                          onDone: (v) => _save({'engineTimeoutSec': v}),
                        ),
                        _SliderRow(
                          label: 'Чтение страницы (web_fetch)',
                          hint: 'Сколько ждать загрузки страницы целиком.',
                          value: _sec('fetchTimeoutSec', 45),
                          min: 10,
                          max: 240,
                          divisions: 23,
                          onChanged: (v) => _preview('fetchTimeoutSec', v),
                          onDone: (v) => _save({'fetchTimeoutSec': v}),
                        ),
                      ],
                    ),
        );
      },
    );
  }

  Widget _engineRow(String id, int index, int count, bool Function(String?) hasKey) {
    final e = _engine(id);
    final keyOk = hasKey(e.needsKey);
    final on = _enabled(id);
    final text = Theme.of(context).textTheme;
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
      child: Row(
        children: [
          IconTile(icon: e.icon, color: e.color, size: 34),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(e.title, style: text.titleSmall?.copyWith(color: keyOk ? null : p.faint)),
                const SizedBox(height: 2),
                Text(
                  keyOk ? e.subtitle : 'Нет API-ключа — впиши его в Web & DNS',
                  style: text.bodySmall,
                ),
              ],
            ),
          ),
          if (keyOk)
            Switch(
              value: on,
              onChanged: (v) => _toggle(id, v),
            )
          else
            const SizedBox(width: 12),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _ArrowButton(
                icon: LucideIcons.chevronUp,
                onTap: index == 0 ? null : () => _move(id, -1),
              ),
              _ArrowButton(
                icon: LucideIcons.chevronDown,
                onTap: index >= count - 1 ? null : () => _move(id, 1),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.hint,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
    required this.onDone,
  });
  final String label;
  final String hint;
  final int value;
  final int min;
  final int max;
  final int divisions;
  final ValueChanged<int> onChanged;
  final ValueChanged<int> onDone;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final v = value.clamp(min, max).toInt();
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: text.titleSmall)),
              Text('$v с', style: text.titleSmall),
            ],
          ),
          const SizedBox(height: 2),
          Text(hint, style: text.bodySmall),
          Slider(
            value: v.toDouble(),
            min: min.toDouble(),
            max: max.toDouble(),
            divisions: divisions,
            label: '$v с',
            onChanged: (x) => onChanged(x.round()),
            onChangeEnd: (x) => onDone(x.round()),
          ),
        ],
      ),
    );
  }
}

class _ModeOption extends StatelessWidget {
  const _ModeOption({required this.label, required this.hint, required this.selected, this.onTap});
  final String label;
  final String hint;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    return Material(
      color: selected ? p.accent.withValues(alpha: 0.14) : p.surface,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: selected ? p.accent : p.border, width: selected ? 1.5 : 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    selected ? LucideIcons.circleCheck : LucideIcons.circle,
                    size: 16,
                    color: selected ? p.accent : p.faint,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      label,
                      style: text.titleSmall?.copyWith(color: selected ? p.accent : null),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(hint, style: text.bodySmall),
            ],
          ),
        ),
      ),
    );
  }
}

class _PresetChip extends StatelessWidget {
  const _PresetChip({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      color: p.surface,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Text(label, style: Theme.of(context).textTheme.labelLarge),
        ),
      ),
    );
  }
}

class _ArrowButton extends StatelessWidget {
  const _ArrowButton({required this.icon, this.onTap});
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Icon(icon, size: 18, color: onTap == null ? p.faint.withValues(alpha: 0.4) : p.muted),
      ),
    );
  }
}
