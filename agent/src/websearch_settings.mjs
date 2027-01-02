/**
 * User's web_search preferences: which engines to try, in which order, and
 * whether Google's `/goto?…` links should be walked through the WebView.
 *
 * Stored as plain JSON in `<agentDir>/andropi/websearch.json` so the settings
 * screen can edit it; a missing or broken file means "the defaults", which are
 * exactly the behaviour without this file.
 */

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

/** Engines in their default order: Google first, then keys, then plain HTTP. */
export const SEARCH_ENGINES = ["google-webview", "tavily", "brave", "bing", "duckduckgo", "duckduckgo-lite", "brave-html"];

export const SEARCH_ENGINE_IDS = new Set(SEARCH_ENGINES);

export const DEFAULT_RESOLVE_BUDGET_SEC = 30;
export const MIN_RESOLVE_BUDGET_SEC = 5;
export const MAX_RESOLVE_BUDGET_SEC = 120;

/** Timeouts in seconds: generous enough for a slow mobile network. */
export const TIMEOUT_LIMITS = {
	searchTimeoutSec: { def: 40, min: 10, max: 120 },
	resolveLinkSec: { def: 12, min: 3, max: 60 },
	engineTimeoutSec: { def: 25, min: 5, max: 120 },
	fetchTimeoutSec: { def: 45, min: 10, max: 240 },
};

/** @returns {{ enabled: Record<string, boolean>, order: string[], aiAnswer: boolean, resolveLinks: boolean, resolveBudgetSec: number }} */
export function defaultSearchPlan() {
	const enabled = {};
	for (const id of SEARCH_ENGINES) enabled[id] = true;
	const plan = {
		enabled,
		order: [...SEARCH_ENGINES],
		aiAnswer: false,
		resolveLinks: true,
		resolveBudgetSec: DEFAULT_RESOLVE_BUDGET_SEC,
	};
	for (const [key, lim] of Object.entries(TIMEOUT_LIMITS)) plan[key] = lim.def;
	return plan;
}

/**
 * Anything the app or a hand-edited file may contain becomes a valid plan:
 * unknown engines are dropped, a missing engine is appended in its default
 * place, the budget is clamped. The app and the host always agree on the shape.
 */
export function normalizeSearchPlan(input) {
	const plan = defaultSearchPlan();
	const raw = input && typeof input === "object" ? input : {};
	if (raw.enabled && typeof raw.enabled === "object") {
		for (const id of SEARCH_ENGINES) {
			if (id in raw.enabled) plan.enabled[id] = raw.enabled[id] !== false;
		}
	}
	if (Array.isArray(raw.order)) {
		const order = [];
		for (const id of raw.order) {
			if (typeof id === "string" && SEARCH_ENGINE_IDS.has(id) && !order.includes(id)) order.push(id);
		}
		for (const id of SEARCH_ENGINES) if (!order.includes(id)) order.push(id);
		plan.order = order;
	}
	if (typeof raw.aiAnswer === "boolean") plan.aiAnswer = raw.aiAnswer;
	if (typeof raw.resolveLinks === "boolean") plan.resolveLinks = raw.resolveLinks;
	const sec = Number(raw.resolveBudgetSec);
	if (Number.isFinite(sec) && sec > 0) {
		plan.resolveBudgetSec = Math.min(MAX_RESOLVE_BUDGET_SEC, Math.max(MIN_RESOLVE_BUDGET_SEC, Math.round(sec)));
	}
	// Timeouts: each one is clamped to its own sane range.
	for (const [key, lim] of Object.entries(TIMEOUT_LIMITS)) {
		const v = Number(raw[key]);
		if (Number.isFinite(v) && v > 0) plan[key] = Math.min(lim.max, Math.max(lim.min, Math.round(v)));
	}
	return plan;
}

export function searchSettingsPath(stateDir) {
	return join(stateDir, "websearch.json");
}

/** Reads the plan; a missing or unreadable file is the default plan. */
export function readSearchPlan(stateDir) {
	try {
		return normalizeSearchPlan(JSON.parse(readFileSync(searchSettingsPath(stateDir), "utf8")));
	} catch {
		return defaultSearchPlan();
	}
}

/** Merges a patch into the saved plan and returns the normalized result. */
export function saveSearchPlan(stateDir, patch) {
	const current = readSearchPlan(stateDir);
	const next = normalizeSearchPlan({ ...current, ...(patch && typeof patch === "object" ? patch : {}) });
	const file = searchSettingsPath(stateDir);
	try {
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, `${JSON.stringify(next, null, 2)}\n`);
	} catch {}
	return next;
}

/** The engines to try, in order: enabled ones only, keys required for keyed ones. */
export function planEngines(plan, hasKey) {
	const p = plan && Array.isArray(plan.order) ? plan : defaultSearchPlan();
	const keyed = { tavily: "tavily", brave: "brave" };
	return p.order.filter((id) => {
		if (p.enabled && p.enabled[id] === false) return false;
		const need = keyed[id];
		if (need) return !!(hasKey && hasKey(need));
		return true;
	});
}

/** Presets the settings screen offers. */
export function searchPlanPreset(name, current) {
	const base = normalizeSearchPlan(current);
	if (name === "google-off") {
		return normalizeSearchPlan({ ...base, enabled: { ...base.enabled, "google-webview": false } });
	}
	if (name === "google-last") {
		return normalizeSearchPlan({
			...base,
			enabled: { ...base.enabled, "google-webview": true },
			order: [...SEARCH_ENGINES.filter((id) => id !== "google-webview"), "google-webview"],
		});
	}
	// "default": Google first, everything on
	return normalizeSearchPlan({ ...defaultSearchPlan(), resolveLinks: base.resolveLinks, resolveBudgetSec: base.resolveBudgetSec });
}
