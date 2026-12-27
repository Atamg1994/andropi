// Context compaction math: the numbers the app shows ("compact after", "left
// below the window") and the host writes into settings.json.
import assert from "node:assert/strict";
import test from "node:test";
import {
	DEFAULT_AUTO_PCT,
	KEEP_RECENT_TOKENS,
	reserveTokensFor,
	thresholdTokensFor,
} from "../src/compaction_math.mjs";

test("auto percent is 90 and the tail kept is 20 000 tokens", () => {
	assert.equal(DEFAULT_AUTO_PCT, 90);
	assert.equal(KEEP_RECENT_TOKENS, 20000);
});

test("auto (90 %) on the windows the app ships with", () => {
	// [window, compact after, reserve]
	const expected = [
		[100000, 90000, 10000],
		[128000, 115200, 12800],
		[228000, 205200, 22800],
	];
	for (const [window, after, reserve] of expected) {
		assert.equal(thresholdTokensFor(window, 90), after, `after ${window}`);
		assert.equal(reserveTokensFor(window, 90), reserve, `reserve ${window}`);
		assert.equal(thresholdTokensFor(window, 90) + reserveTokensFor(window, 90), window, `sum ${window}`);
	}
});

test("custom percents on the same windows", () => {
	const expected = [
		[100000, 50, 50000, 50000],
		[100000, 95, 95000, 5000],
		[128000, 50, 64000, 64000],
		[128000, 95, 121600, 6400],
		[228000, 77, 175560, 52440],
		[228000, 95, 216600, 11400],
	];
	for (const [window, pct, after, reserve] of expected) {
		assert.equal(thresholdTokensFor(window, pct), after, `after ${window} @ ${pct}%`);
		assert.equal(reserveTokensFor(window, pct), reserve, `reserve ${window} @ ${pct}%`);
	}
});

test("rounds down, so the reserve is never smaller than the share left free", () => {
	// 128 001 × 90 % = 115 200.9 → 115 200
	assert.equal(thresholdTokensFor(128001, 90), 115200);
	assert.equal(reserveTokensFor(128001, 90), 12801);
});

test("never silently adjusted: a tiny reserve stays tiny", () => {
	// 16 384 would be a comfortable reply, but 95 % on a 20 000 window leaves 1 000.
	assert.equal(reserveTokensFor(20000, 95), 1000);
	// A window below 20 000 at 50 % leaves half of it, not a bumped-up number.
	assert.equal(reserveTokensFor(10000, 50), 5000);
});
