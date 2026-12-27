/// Context compaction: what the user sees and how the numbers are derived.
///
/// The host stores "compact after N % of the window" per model and writes the
/// token values pi understands; the math here mirrors
/// `agent/src/compaction_math.mjs` so the slider on the model sheet can update
/// the preview without asking the host on every drag.
library;

const int kAutoCompactionPct = 90;
const int kMinCompactionPct = 50;
const int kMaxCompactionPct = 95;
const int kKeepRecentTokens = 20000;

/// Context size that triggers compaction: floor(window × pct / 100).
int compactionThreshold(int contextWindow, int pct) {
  final window = contextWindow < 0 ? 0 : contextWindow;
  final percent = pct.clamp(0, 100);
  return (window * percent) ~/ 100;
}

/// Tokens kept free below the window: window − floor(window × pct / 100).
/// Never raised or capped: whatever the percentage gives is what pi gets.
int compactionReserve(int contextWindow, int pct) => (contextWindow < 0 ? 0 : contextWindow) - compactionThreshold(contextWindow, pct);

/// 205 400 → "205 400" (grouped with plain spaces, like the chat rows).
String formatTokens(int? value) {
  if (value == null) return '—';
  final digits = value.abs().toString();
  final out = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(' ');
    out.write(digits[i]);
  }
  return out.toString();
}

/// One model in the "Сжатие контекста" list.
class CompactionModel {
  CompactionModel({
    required this.provider,
    required this.providerName,
    required this.id,
    required this.name,
    required this.contextWindow,
    required this.maxTokens,
    required this.pct,
    this.autoPct = kAutoCompactionPct,
  });

  final String provider;
  final String providerName;
  final String id;
  final String name;

  /// 0 when the model's window is unknown.
  final int contextWindow;
  final int maxTokens;

  /// Custom percent for this model; null = "Авто".
  final int? pct;
  final int autoPct;

  String get key => '$provider/$id';
  bool get custom => pct != null;
  bool get hasWindow => contextWindow > 0;
  int get effectivePct => pct ?? autoPct;
  int get threshold => hasWindow ? compactionThreshold(contextWindow, effectivePct) : 0;
  int get reserve => hasWindow ? compactionReserve(contextWindow, effectivePct) : 0;

  /// The room left at the threshold is smaller than the longest reply.
  bool get warning => hasWindow && maxTokens > 0 && reserve < maxTokens;

  factory CompactionModel.fromJson(Map<String, dynamic> j) => CompactionModel(
    provider: j['provider'] as String? ?? '',
    providerName: j['providerName'] as String? ?? j['provider'] as String? ?? '',
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? j['id'] as String? ?? '',
    contextWindow: (j['contextWindow'] as num?)?.toInt() ?? 0,
    maxTokens: (j['maxTokens'] as num?)?.toInt() ?? 0,
    pct: (j['pct'] as num?)?.toInt(),
    autoPct: (j['autoPct'] as num?)?.toInt() ?? kAutoCompactionPct,
  );
}

/// The whole compaction settings payload (`compaction_get` / `compaction_save`).
class CompactionSettings {
  CompactionSettings({required this.enabled, required this.autoPct, required this.models});

  final bool enabled;
  final int autoPct;
  final List<CompactionModel> models;

  int get customCount => models.where((m) => m.custom).length;

  factory CompactionSettings.fromJson(Map<String, dynamic> j) => CompactionSettings(
    enabled: j['enabled'] != false,
    autoPct: (j['autoPct'] as num?)?.toInt() ?? kAutoCompactionPct,
    models: [
      for (final m in (j['models'] as List? ?? const []))
        if (m is Map) CompactionModel.fromJson(m.cast<String, dynamic>()),
    ],
  );
}
