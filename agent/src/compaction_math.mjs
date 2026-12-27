/**
 * Percent-based context compaction math.
 *
 * The app thinks in percentages ("compact after 90 % of the window"); pi thinks
 * in token counts (compaction.reserveTokens = tokens kept free below the
 * window). Both the host and its tests use these pure functions, and the Dart
 * side mirrors them in lib/agent/compaction.dart.
 *
 * The values are never silently raised or capped: whatever the percentage
 * gives is what gets written, even when it leaves little room for a reply.
 */

export const DEFAULT_AUTO_PCT = 90;
export const MIN_PCT = 50;
export const MAX_PCT = 95;
export const KEEP_RECENT_TOKENS = 20000;

/** Context size that triggers compaction: floor(window × pct / 100). */
export function thresholdTokensFor(contextWindow, pct) {
	const window = Math.max(0, Math.trunc(Number(contextWindow) || 0));
	const percent = Math.min(100, Math.max(0, Number(pct) || 0));
	return Math.floor((window * percent) / 100);
}

/** Tokens kept free below the window: window − floor(window × pct / 100). */
export function reserveTokensFor(contextWindow, pct) {
	const window = Math.max(0, Math.trunc(Number(contextWindow) || 0));
	return window - thresholdTokensFor(window, pct);
}
