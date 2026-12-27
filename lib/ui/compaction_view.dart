import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../agent/compaction.dart';
import '../agent/models.dart';
import 'theme.dart';

/// A compaction outcome in the chat feed (a row, not a toast):
///
///   ⏳ Сжимаю контекст…  0:12
///   ✓ Контекст сжат: 205 400 → 24 100      (tap: the summary)
///   ✕ Не удалось сжать контекст            (full error + Retry)
///   ⊘ Сжатие отменено
///   — Сжимать пока нечего
///   ↻ Повторяю запрос
class CompactionView extends StatefulWidget {
  const CompactionView(this.entry, {super.key, required this.onRetry});
  final CompactionEntry entry;
  final VoidCallback onRetry;

  @override
  State<CompactionView> createState() => _CompactionViewState();
}

class _CompactionViewState extends State<CompactionView> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant CompactionView old) {
    super.didUpdateWidget(old);
    _syncTimer();
  }

  void _syncTimer() {
    if (widget.entry.status == CompactionStatus.running) {
      _tick ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _tick?.cancel();
      _tick = null;
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  static String _elapsed(Duration d) {
    final s = d.isNegative ? 0 : d.inSeconds;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final text = Theme.of(context).textTheme;
    final e = widget.entry;

    final (IconData icon, Color color, String label) = switch (e.status) {
      CompactionStatus.running => (LucideIcons.hourglass, p.accent, 'Сжимаю контекст…'),
      CompactionStatus.done => (
        LucideIcons.check,
        p.success,
        e.tokensBefore != null && e.tokensAfter != null
            ? 'Контекст сжат: ${formatTokens(e.tokensBefore)} → ${formatTokens(e.tokensAfter)}'
            : e.tokensBefore != null
                ? 'Контекст сжат: было ${formatTokens(e.tokensBefore)}'
                : 'Контекст сжат',
      ),
      CompactionStatus.failed => (LucideIcons.x, p.danger, 'Не удалось сжать контекст'),
      CompactionStatus.aborted => (LucideIcons.ban, p.muted, 'Сжатие отменено'),
      CompactionStatus.nothing => (LucideIcons.minus, p.muted, 'Сжимать пока нечего'),
      CompactionStatus.retrying => (LucideIcons.refreshCw, p.accent, 'Повторяю запрос'),
    };

    final expandable = e.expandable;
    final summary = e.summary?.trim() ?? '';
    final head = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 15, color: color),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            label,
            style: text.bodyMedium?.copyWith(color: color, fontWeight: FontWeight.w500),
          ),
        ),
        if (e.status == CompactionStatus.running)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Text(
              _elapsed(DateTime.now().difference(e.startedAt)),
              style: TextStyle(fontFamily: mono, fontSize: 12, color: p.muted),
            ),
          )
        else if (expandable)
          Icon(e.expanded ? LucideIcons.chevronUp : LucideIcons.chevronDown, size: 16, color: p.muted),
      ],
    );

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (expandable)
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => e.expanded = !e.expanded),
            child: Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: head),
          )
        else
          Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: head),
        if (e.status == CompactionStatus.failed) ...[
          const SizedBox(height: 6),
          SelectableText(
            e.error ?? 'Сжатие не удалось',
            style: text.bodySmall?.copyWith(color: p.danger),
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: widget.onRetry,
              icon: const Icon(LucideIcons.rotateCw, size: 14),
              label: const Text('Повторить'),
            ),
          ),
        ],
        if (expandable && e.expanded) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: p.raised,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: SelectableText(summary, style: text.bodySmall),
          ),
        ],
      ],
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: e.status == CompactionStatus.failed ? p.danger.withValues(alpha: 0.35) : p.border),
      ),
      child: body,
    );
  }
}
