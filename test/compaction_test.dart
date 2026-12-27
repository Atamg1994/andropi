import 'package:andropi/agent/compaction.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('compaction math', () {
    test('Auto (90 %): threshold = floor(window * 90 / 100), reserve = rest', () {
      expect(compactionThreshold(100000, kAutoCompactionPct), 90000);
      expect(compactionReserve(100000, kAutoCompactionPct), 10000);

      expect(compactionThreshold(128000, kAutoCompactionPct), 115200);
      expect(compactionReserve(128000, kAutoCompactionPct), 12800);

      expect(compactionThreshold(228000, kAutoCompactionPct), 205200);
      expect(compactionReserve(228000, kAutoCompactionPct), 22800);
    });

    test('Custom percentages: 100k window', () {
      expect(compactionThreshold(100000, 50), 50000);
      expect(compactionReserve(100000, 50), 50000);
      expect(compactionThreshold(100000, 75), 75000);
      expect(compactionReserve(100000, 75), 25000);
      expect(compactionThreshold(100000, 95), 95000);
      expect(compactionReserve(100000, 95), 5000);
    });

    test('Custom percentages: 128k window', () {
      expect(compactionThreshold(128000, 50), 64000);
      expect(compactionReserve(128000, 50), 64000);
      expect(compactionThreshold(128000, 80), 102400);
      expect(compactionReserve(128000, 80), 25600);
      expect(compactionThreshold(128000, 95), 121600);
      expect(compactionReserve(128000, 95), 6400);
    });

    test('Custom percentages: 228k window', () {
      expect(compactionThreshold(228000, 50), 114000);
      expect(compactionReserve(228000, 50), 114000);
      expect(compactionThreshold(228000, 77), 175560);
      expect(compactionReserve(228000, 77), 52440);
      expect(compactionThreshold(228000, 95), 216600);
      expect(compactionReserve(228000, 95), 11400);
    });

    test('rounds down the threshold, never up', () {
      // 128001 * 90 / 100 = 115200.9 -> 115200, rest 12801
      expect(compactionThreshold(128001, 90), 115200);
      expect(compactionReserve(128001, 90), 12801);
      expect(compactionThreshold(100001, 95), 95000);
      expect(compactionReserve(100001, 95), 5001);
    });

    test('never silently bumps a small reserve', () {
      // A 20k window at 95 % leaves 1000 tokens; that is what the user asked for.
      expect(compactionReserve(20000, 95), 1000);
      expect(compactionReserve(10000, 50), 5000);
      expect(compactionReserve(1000, 95), 50);
    });

    test('unknown window gives 0 and no warning', () {
      expect(compactionThreshold(0, 90), 0);
      expect(compactionReserve(0, 90), 0);
      final m = CompactionModel.fromJson({
        'provider': 'custom-x',
        'providerName': 'X',
        'id': 'm',
        'name': 'M',
        'contextWindow': 0,
        'maxTokens': 16384,
        'pct': null,
        'autoPct': 90,
      });
      expect(m.hasWindow, false);
      expect(m.threshold, 0);
      expect(m.reserve, 0);
      expect(m.warning, false);
    });
  });

  group('compaction models', () {
    test('auto model uses the default percent', () {
      final m = CompactionModel.fromJson({
        'provider': 'local',
        'providerName': 'Local',
        'id': 'm1',
        'name': 'Model 1',
        'contextWindow': 128000,
        'maxTokens': 8192,
        'pct': null,
        'autoPct': 90,
      });
      expect(m.key, 'local/m1');
      expect(m.custom, false);
      expect(m.effectivePct, 90);
      expect(m.threshold, 115200);
      expect(m.reserve, 12800);
      expect(m.warning, false);
    });

    test('custom model keeps its own percent and warns when the reply may not fit', () {
      final m = CompactionModel.fromJson({
        'provider': 'local',
        'providerName': 'Local',
        'id': 'muse-ember-1.1',
        'name': 'Muse Ember',
        'contextWindow': 238000,
        'maxTokens': 32768,
        'pct': 95,
        'autoPct': 90,
      });
      expect(m.key, 'local/muse-ember-1.1');
      expect(m.custom, true);
      expect(m.effectivePct, 95);
      expect(m.threshold, 226100);
      expect(m.reserve, 11900);
      // 11 900 tokens left < 32 768 max output: the yellow warning shows.
      expect(m.warning, true);
    });

    test('settings payload counts custom models', () {
      final s = CompactionSettings.fromJson({
        'enabled': true,
        'autoPct': 90,
        'models': [
          {'provider': 'local', 'id': 'a', 'contextWindow': 128000, 'maxTokens': 8192, 'pct': null, 'autoPct': 90},
          {'provider': 'local', 'id': 'b', 'contextWindow': 128000, 'maxTokens': 8192, 'pct': 77, 'autoPct': 90},
          {'provider': 'local', 'id': 'c', 'contextWindow': 228000, 'maxTokens': 8192, 'pct': 80, 'autoPct': 90},
        ],
      });
      expect(s.enabled, true);
      expect(s.autoPct, 90);
      expect(s.customCount, 2);
      expect(s.models.length, 3);

      final off = CompactionSettings.fromJson({'enabled': false, 'autoPct': 90, 'models': []});
      expect(off.enabled, false);
      expect(off.customCount, 0);
    });
  });

  group('formatTokens', () {
    test('groups digits with spaces', () {
      expect(formatTokens(null), '—');
      expect(formatTokens(0), '0');
      expect(formatTokens(999), '999');
      expect(formatTokens(1000), '1 000');
      expect(formatTokens(24100), '24 100');
      expect(formatTokens(205400), '205 400');
      expect(formatTokens(228000), '228 000');
    });
  });
}
