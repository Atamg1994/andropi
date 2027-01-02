import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
	SEARCH_ENGINES,
	defaultSearchPlan,
	normalizeSearchPlan,
	planEngines,
	readSearchPlan,
	saveSearchPlan,
	searchPlanPreset,
	searchSettingsPath,
} from "../src/websearch_settings.mjs";

test("web search plan: defaults keep the built-in order, everything on", () => {
	const plan = defaultSearchPlan();
	assert.deepEqual(plan.order, SEARCH_ENGINES);
	assert.equal(plan.order[0], "google-webview");
	assert.ok(SEARCH_ENGINES.every((id) => plan.enabled[id] === true));
	assert.equal(plan.aiAnswer, false); // lite page by default
	assert.equal(plan.resolveLinks, true);
	assert.equal(plan.resolveBudgetSec, 30);
	assert.equal(plan.searchTimeoutSec, 40);
	assert.equal(plan.engineTimeoutSec, 25);
	assert.equal(plan.fetchTimeoutSec, 45);
	assert.equal(plan.resolveLinkSec, 12);
});

test("web search plan: junk in the file is repaired, missing engines appended", () => {
	const plan = normalizeSearchPlan({
		enabled: { "google-webview": false, "not-an-engine": true },
		order: ["bing", "google-webview", "bing", 42],
		aiAnswer: true,
		resolveLinks: false,
		resolveBudgetSec: 9999,
		searchTimeoutSec: 1,
		engineTimeoutSec: "oops",
		fetchTimeoutSec: 60,
	});
	assert.deepEqual(plan.order, ["bing", "google-webview", "tavily", "brave", "duckduckgo", "duckduckgo-lite", "brave-html"]);
	assert.equal(plan.enabled["google-webview"], false);
	assert.equal(plan.enabled.bing, true);
	assert.equal(plan.enabled["not-an-engine"], undefined);
	assert.equal(plan.aiAnswer, true);
	assert.equal(plan.resolveLinks, false);
	assert.equal(plan.resolveBudgetSec, 120); // clamped
	assert.equal(plan.searchTimeoutSec, 10); // clamped up
	assert.equal(plan.engineTimeoutSec, 25); // not a number -> default
	assert.equal(plan.fetchTimeoutSec, 60);
});

test("web search plan: engines are tried in the saved order, keyed ones need a key", () => {
	const plan = normalizeSearchPlan({ order: ["google-webview", "brave", "bing", "tavily"], enabled: { bing: false } });
	// No keys at all: Tavily and Brave are skipped, Bing is turned off.
	assert.deepEqual(planEngines(plan, () => false), ["google-webview", "duckduckgo", "duckduckgo-lite", "brave-html"]);
	// Brave key set: only Brave shows up (Tavily still has none).
	assert.deepEqual(planEngines(plan, (k) => k === "brave"), ["google-webview", "brave", "duckduckgo", "duckduckgo-lite", "brave-html"]);
	// Google off: search goes straight to the other engines.
	const noGoogle = normalizeSearchPlan({ ...plan, enabled: { ...plan.enabled, "google-webview": false } });
	assert.equal(planEngines(noGoogle, () => false)[0], "duckduckgo");
});

test("web search plan: presets turn Google off or move it to the end", () => {
	const base = defaultSearchPlan();
	const off = searchPlanPreset("google-off", base);
	assert.equal(off.enabled["google-webview"], false);
	const last = searchPlanPreset("google-last", base);
	assert.equal(last.enabled["google-webview"], true);
	assert.equal(last.order[last.order.length - 1], "google-webview");
	assert.equal(last.order[0], "tavily");
	const back = searchPlanPreset("default", off);
	assert.equal(back.enabled["google-webview"], true);
	assert.equal(back.order[0], "google-webview");
});

test("web search plan: file round-trip, a missing or broken file is the default", () => {
	const dir = mkdtempSync(join(tmpdir(), "andropi-websearch-"));
	assert.deepEqual(readSearchPlan(dir), defaultSearchPlan());
	const saved = saveSearchPlan(dir, { enabled: { "google-webview": false }, searchTimeoutSec: 90 });
	assert.equal(saved.enabled["google-webview"], false);
	assert.equal(saved.searchTimeoutSec, 90);
	assert.deepEqual(readSearchPlan(dir), saved);
	assert.match(readFileSync(searchSettingsPath(dir), "utf8"), /"searchTimeoutSec": 90/);
	writeFileSync(searchSettingsPath(dir), "{ broken json");
	assert.deepEqual(readSearchPlan(dir), defaultSearchPlan());
});
