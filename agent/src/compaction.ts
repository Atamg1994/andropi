/**
 * Context compaction settings.
 *
 * The app stores "compact after N % of the window" per model in
 * `<agentDir>/andropi/compaction.json`. pi itself understands only token
 * counts (`compaction.reserveTokens`, `compaction.modelOverrides[key]`), so
 * every change is translated here and written into settings.json — without
 * touching any other key in that file — and the caller reloads the
 * SettingsManager so the running session picks it up at once.
 */

import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import {
	DEFAULT_AUTO_PCT,
	KEEP_RECENT_TOKENS,
	MAX_PCT,
	MIN_PCT,
	reserveTokensFor,
	thresholdTokensFor,
} from "./compaction_math.mjs";

export type ModelLike = { provider: string; id: string; name?: string; contextWindow?: number; maxTokens?: number };

type ModelRule = { pct?: number };
export type CompactionStore = { enabled: boolean; autoPct: number; models: Record<string, ModelRule> };

export type CompactionRow = {
	provider: string;
	providerName: string;
	id: string;
	key: string;
	name: string;
	contextWindow: number;
	maxTokens: number;
	/** null = "Auto" (the default percent); a number = a custom percent for this model. */
	pct: number | null;
	autoPct: number;
	threshold: number;
	reserve: number;
	/** The headroom left at the threshold is smaller than the reply can be. */
	warning: boolean;
};

export type CompactionPayload = {
	enabled: boolean;
	autoPct: number;
	keepRecentTokens: number;
	models: CompactionRow[];
};

const inRange = (pct: number) => Number.isFinite(pct) && pct >= MIN_PCT && pct <= MAX_PCT;

export class Compaction {
	constructor(
		private readonly agentDir: string,
		private readonly stateDir: string,
	) {}

	get storeFile() {
		return join(this.stateDir, "compaction.json");
	}

	get settingsFile() {
		return join(this.agentDir, "settings.json");
	}

	private readJson(path: string): any {
		if (!existsSync(path)) return {};
		const parsed = JSON.parse(readFileSync(path, "utf8"));
		if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
			throw new Error(`${path} must contain a JSON object`);
		}
		return parsed;
	}

	private writeJson(path: string, value: unknown) {
		mkdirSync(dirname(path), { recursive: true });
		const tmp = `${path}.tmp`;
		writeFileSync(tmp, `${JSON.stringify(value, null, 2)}\n`, "utf8");
		renameSync(tmp, path);
	}

	/** Reads compaction.json; the first run migrates the old token overrides into percents. */
	readStore(models: ModelLike[]): CompactionStore {
		if (existsSync(this.storeFile)) {
			try {
				return Compaction.normalize(this.readJson(this.storeFile));
			} catch {
				// A broken file is rebuilt from settings.json below.
			}
		}
		const store = this.migrate(models);
		this.writeStore(store);
		return store;
	}

	writeStore(store: CompactionStore) {
		this.writeJson(this.storeFile, store);
	}

	private static normalize(raw: any): CompactionStore {
		const store: CompactionStore = { enabled: raw?.enabled !== false, autoPct: DEFAULT_AUTO_PCT, models: {} };
		const auto = Number(raw?.autoPct);
		if (inRange(auto)) store.autoPct = Math.round(auto);
		const models = raw?.models && typeof raw.models === "object" ? raw.models : {};
		for (const [key, rule] of Object.entries<any>(models)) {
			const pct = Number(rule?.pct);
			if (inRange(pct)) store.models[key] = { pct: Math.round(pct) };
		}
		return store;
	}

	/** Carries the existing settings.json compaction block over as percentages. */
	private migrate(models: ModelLike[]): CompactionStore {
		const settings = (() => {
			try {
				return this.readJson(this.settingsFile);
			} catch {
				return {};
			}
		})();
		const comp = settings?.compaction && typeof settings.compaction === "object" ? settings.compaction : {};
		const store: CompactionStore = { enabled: comp.enabled !== false, autoPct: DEFAULT_AUTO_PCT, models: {} };
		const windows = new Map(models.map((m) => [`${m.provider}/${m.id}`, Number(m.contextWindow) || 0]));
		const overrides = comp.modelOverrides && typeof comp.modelOverrides === "object" ? comp.modelOverrides : {};
		for (const [key, override] of Object.entries<any>(overrides)) {
			const reserve = Number(override?.reserveTokens);
			const window = windows.get(key) ?? 0;
			if (!Number.isFinite(reserve) || window <= 0) continue;
			const pct = Math.round((1 - reserve / window) * 100);
			if (inRange(pct)) store.models[key] = { pct };
		}
		return store;
	}

	/** Applies an edit from the app: switch, default percent, per-model rules or reset-all. */
	update(models: ModelLike[], change: any): CompactionStore {
		const store = this.readStore(models);
		if (typeof change?.enabled === "boolean") store.enabled = change.enabled;
		if (change?.autoPct !== undefined && change?.autoPct !== null) {
			const pct = Number(change.autoPct);
			if (inRange(pct)) store.autoPct = Math.round(pct);
		}
		if (change?.resetAll === true) store.models = {};
		const rules = Array.isArray(change?.models) ? change.models : change?.model ? [change.model] : [];
		for (const rule of rules) {
			const key = String(rule?.key ?? "");
			if (!key) continue;
			if (rule?.pct === null || rule?.pct === undefined) {
				delete store.models[key];
				continue;
			}
			const pct = Number(rule.pct);
			if (inRange(pct)) store.models[key] = { pct: Math.round(pct) };
		}
		this.writeStore(store);
		return store;
	}

	/** Writes the percents into settings.json as pi's token settings; other keys stay untouched. */
	apply(models: ModelLike[], providers: string[] = []): void {
		const store = this.readStore(models);
		let settings: any;
		try {
			settings = this.readJson(this.settingsFile);
		} catch {
			settings = {};
		}
		const current = settings.compaction && typeof settings.compaction === "object" ? settings.compaction : {};
		const overrides: Record<string, any> =
			current.modelOverrides && typeof current.modelOverrides === "object" ? { ...current.modelOverrides } : {};
		const known = new Set(models.map((m) => `${m.provider}/${m.id}`));
		const providerSet = new Set(providers);
		// A deleted model (or a deleted custom endpoint) leaves neither a percent nor an override behind.
		const gone = (key: string) => {
			if (models.length === 0 || known.has(key)) return false;
			const sep = key.indexOf("/");
			const provider = sep > 0 ? key.slice(0, sep) : key;
			return providerSet.has(provider) || provider.startsWith("custom-");
		};
		for (const key of Object.keys(store.models)) {
			if (gone(key)) delete store.models[key];
		}
		this.writeStore(store);
		for (const key of Object.keys(overrides)) {
			if (gone(key)) delete overrides[key];
		}
		for (const model of models) {
			const window = Math.max(0, Math.trunc(Number(model.contextWindow) || 0));
			if (window <= 0) continue;
			const key = `${model.provider}/${model.id}`;
			const pct = store.models[key]?.pct ?? store.autoPct;
			const existing = overrides[key] && typeof overrides[key] === "object" ? overrides[key] : {};
			overrides[key] = { ...existing, reserveTokens: reserveTokensFor(window, pct) };
		}
		settings.compaction = {
			...current,
			enabled: store.enabled,
			keepRecentTokens: KEEP_RECENT_TOKENS,
			modelOverrides: overrides,
		};
		this.writeJson(this.settingsFile, settings);
	}

	/** What the app shows: the switch, the auto percent and one row per available model. */
	payload(models: ModelLike[], providerNames: Record<string, string> = {}): CompactionPayload {
		const store = this.readStore(models);
		const rows: CompactionRow[] = [];
		for (const model of models) {
			const key = `${model.provider}/${model.id}`;
			const contextWindow = Math.max(0, Math.trunc(Number(model.contextWindow) || 0));
			const maxTokens = Math.max(0, Math.trunc(Number(model.maxTokens) || 0));
			const pct = store.models[key]?.pct ?? null;
			const effective = pct ?? store.autoPct;
			const threshold = contextWindow > 0 ? thresholdTokensFor(contextWindow, effective) : 0;
			const reserve = contextWindow > 0 ? reserveTokensFor(contextWindow, effective) : 0;
			rows.push({
				provider: model.provider,
				providerName: providerNames[model.provider] ?? model.provider,
				id: model.id,
				key,
				name: model.name ?? model.id,
				contextWindow,
				maxTokens,
				pct,
				autoPct: store.autoPct,
				threshold,
				reserve,
				warning: contextWindow > 0 && maxTokens > 0 && reserve < maxTokens,
			});
		}
		rows.sort(
			(a, b) =>
				a.providerName.localeCompare(b.providerName) ||
				a.name.localeCompare(b.name) ||
				a.id.localeCompare(b.id),
		);
		return { enabled: store.enabled, autoPct: store.autoPct, keepRecentTokens: KEEP_RECENT_TOKENS, models: rows };
	}
}
