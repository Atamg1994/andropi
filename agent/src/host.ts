/**
 * AndroPI agent host.
 *
 * Runs inside the bundled Node runtime on the device and exposes the pi SDK to
 * the Flutter app over JSONL on stdin/stdout:
 *
 *   app  -> host   {"id": 1, "type": "prompt", "text": "..."}
 *   host -> app    {"type": "response", "id": 1, "ok": true, "data": ...}
 *   host -> app    {"type": "event", "event": <pi session event>}
 *   host -> app    {"type": "auth_prompt" | "approval" | "task" | "runs" | ...}
 *
 * stdout is reserved for protocol records; logs go to stderr.
 */

import { spawn, type ChildProcess } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
	type AgentSession,
	type AgentSessionEvent,
	createAgentSession,
	DefaultResourceLoader,
	getAgentDir,
	ModelRuntime,
	SessionManager,
	SettingsManager,
	VERSION,
} from "@earendil-works/pi-coding-agent";
import { Checkpoints } from "./checkpoints.js";
import { Compaction } from "./compaction.js";
import { readSearchPlan, saveSearchPlan } from "./websearch_settings.mjs";
import { Container, type Distro } from "./container.js";
import { CUSTOM_APIS, CustomModels } from "./custom_models.js";
import { installDohLookup } from "./dns.js";
import * as gitops from "./gitops.js";
import { Guard } from "./guard.js";
import { Integrations, type Log } from "./integrations.js";
import { installLenientTools } from "./lenient.js";
import { Mcp } from "./mcp.js";
import { type RunSession, Runner } from "./runs.js";
import { Services } from "./services.js";
import { Skills } from "./skills.js";
import { Subagents } from "./subagents.js";
import { webTools } from "./web.js";
import {
	collectFiles,
	dbQuery,
	dbTables,
	detectTests,
	readZip,
	search,
	Templates,
	Tunnels,
	usageSummary,
	writeZip,
} from "./workbench.js";

type Command = { id?: number; type: string; [key: string]: any };

/** Built-in and app tools. Extension tools (subagent, ...) and MCP tools are added per session. */
const TOOLS = ["read", "bash", "edit", "write", "grep", "find", "ls", "web_search", "web_fetch", "service"];

const agentDir = getAgentDir();
const workspace = process.env.ANDROPI_WORKSPACE ?? process.cwd();
const stateDir = join(agentDir, "andropi");

let modelRuntime: ModelRuntime;
let settingsManager: SettingsManager;
let session: AgentSession | undefined;
let integrations: Integrations;
let container: Container;
let skills: Skills;
let templates: Templates;
let checkpoints: Checkpoints;
let runner: Runner;
let mcp: Mcp;
let subagents: Subagents;
const customModels = new CustomModels(agentDir);
const compaction = new Compaction(agentDir, stateDir);
const tunnels = new Tunnels();
// Long-running commands started by the agent (dev servers, bots): they live in
// their own container session, so they outlive the turn and the app.
const services = new Services(proxyShell, stateDir, () => session?.sessionManager.getCwd() ?? workspace);
let unsubscribe: (() => void) | undefined;

const guard = new Guard({
	send: (r) => send(r),
	checkpoint: async (cwd, label) => {
		await checkpoints.snapshot(cwd, label);
	},
	cwd: () => session?.sessionManager.getCwd() ?? workspace,
});

// ---------------------------------------------------------------------------
// Output

/** Plain text of a user message, from string or content-part form. */
function userText(msg: any): string {
	const c = msg?.content;
	if (typeof c === "string") return c;
	if (Array.isArray(c)) {
		return c
			.filter((p) => p && p.type === "text" && typeof p.text === "string")
			.map((p) => p.text as string)
			.join("\n");
	}
	return "";
}

function send(record: object) {
	process.stdout.write(`${JSON.stringify(record)}\n`);
}

function log(...args: unknown[]) {
	process.stderr.write(`${args.map(String).join(" ")}\n`);
}

/** Drop cumulative snapshots from streaming updates, like pi's JSON mode. */
function wireEvent(event: AgentSessionEvent): object {
	if (event.type === "message_update") {
		const { message: _message, assistantMessageEvent, ...rest } = event as any;
		const { partial, ...delta } = assistantMessageEvent ?? {};
		// Tool-call deltas don't name their tool; lift id and name from the snapshot.
		const block = delta.type?.startsWith("toolcall_") ? partial?.content?.[delta.contentIndex] : undefined;
		if (block?.type === "toolCall") Object.assign(delta, { id: block.id, toolName: block.name });
		return { ...rest, assistantMessageEvent: delta };
	}
	return event;
}

// ---------------------------------------------------------------------------
// Sessions

function modelInfo(model: any) {
	if (!model || model.provider === "unknown") return null;
	return {
		provider: model.provider,
		id: model.id,
		name: model.name ?? model.id,
		reasoning: !!model.reasoning,
		contextWindow: model.contextWindow ?? null,
		input: model.input ?? ["text"],
	};
}

// Compaction state: when a run is going, which reason, and how many ends we saw
// (so a failure before the SDK emits its own compaction_end is still reported).
let compactionStartedAt: number | null = null;
let compactionReason: string | null = null;
let compactionRun: Promise<void> | null = null;
let compactionEnds = 0;

// Web search through the app's in-app WebView (lib/ui/webview_search.dart).
// The host asks, the app answers with a `webview_result` command, which is
// handled directly in dispatch (not queued behind a running prompt).
let nextWebViewId = 1;
/** True once the app's `hello` says it has the in-app WebView search. */
let appHasWebViewSearch = false;
const pendingWebView = new Map<
	number,
	{
		resolve: (v: string) => void;
		reject: (e: Error) => void;
		startedAt: number;
		url: string;
		timer?: ReturnType<typeof setTimeout>;
		signal?: AbortSignal;
		onAbort?: () => void;
	}
>();

/** Strip session tokens that Google puts in URLs before writing them to the log. */
function logSafe(text: string): string {
	return text
		.replace(/([?&](?:gsessionid|gs_lcrp|ved|ei|opi|usg)=)[^&\s]*/gi, "$1…")
		.replace(/([?&](?:q|query)=)[^&\s]*/gi, "$1…");
}

function searchLog(line: string) {
	line = logSafe(line);
	const text = `${new Date().toISOString()} ${line}`;
	log("websearch:", line);
	try {
		mkdirSync(join(stateDir, "logs"), { recursive: true });
		appendFileSync(join(stateDir, "logs", "websearch.log"), `${text}\n`);
	} catch {}
}

/** Cap the log file so it does not grow without bound. */
function trimSearchLog() {
	try {
		const file = join(stateDir, "logs", "websearch.log");
		if (existsSync(file) && readFileSync(file).length > 512 * 1024) writeFileSync(file, "");
	} catch {}
}

function webViewSearch(request: { url: string; query: string; script: string; timeoutMs: number }, signal?: AbortSignal): Promise<string> {
	trimSearchLog();
	if (process.env.ANDROPI_NO_WEBVIEW === "1") {
		searchLog(`webview: disabled by env, url=${request.url}`);
		return Promise.reject(new Error("WebView search is disabled by ANDROPI_NO_WEBVIEW=1"));
	}
	if (!appHasWebViewSearch) {
		searchLog(`webview: app did not announce WebView search, url=${request.url}`);
		return Promise.reject(new Error("This app build has no in-app WebView search"));
	}
	const requestId = nextWebViewId++;
	const timeoutMs = Math.min(Math.max(Number(request.timeoutMs) || 600000, 1000), 600000);
	searchLog(`webview: request=${requestId} url=${request.url} timeoutMs=${timeoutMs}`);
	return new Promise<string>((resolve, reject) => {
		const done = () => {
			const p = pendingWebView.get(requestId);
			if (!p) return;
			if (p.timer) clearTimeout(p.timer);
			if (p.signal && p.onAbort) p.signal.removeEventListener("abort", p.onAbort);
			pendingWebView.delete(requestId);
		};
		const timer = setTimeout(() => {
			if (!pendingWebView.has(requestId)) return;
			searchLog(`webview: request=${requestId} timeout after ${timeoutMs}ms`);
			done();
			send({ type: "webview_cancel", requestId });
			reject(new Error(`Google via WebView timed out after ${Math.round(timeoutMs / 1000)} s`));
		}, timeoutMs);
		if (signal) {
			if (signal.aborted) {
				clearTimeout(timer);
				reject(new Error("Search cancelled"));
				return;
			}
			const onAbort = () => {
				if (!pendingWebView.has(requestId)) return;
				searchLog(`webview: request=${requestId} cancelled`);
				done();
				send({ type: "webview_cancel", requestId });
				reject(new Error("Search cancelled"));
			};
			signal.addEventListener("abort", onAbort);
			pendingWebView.set(requestId, {
				resolve: (v) => {
					done();
					resolve(v);
				},
				reject: (e) => {
					done();
					reject(e);
				},
				startedAt: Date.now(),
				url: request.url,
				timer,
				signal,
				onAbort,
			});
		} else {
			pendingWebView.set(requestId, {
				resolve: (v) => {
					done();
					resolve(v);
				},
				reject: (e) => {
					done();
					reject(e);
				},
				startedAt: Date.now(),
				url: request.url,
				timer,
			});
		}
		// Give whoever is waiting for user input (captcha/consent) enough time to act.
		send({
			type: "webview_request",
			requestId,
			url: request.url,
			query: request.query,
			script: request.script,
			timeoutMs,
			resolveLinks: request.resolveLinks !== false,
			resolveBudgetSec: request.resolveBudgetSec,
			resolveLinkSec: request.resolveLinkSec,
			searchTimeoutSec: request.searchTimeoutSec,
			aiAnswer: request.aiAnswer !== false,
		});
	});
}

function state() {
	const s = session!;
	return {
		model: modelInfo(s.model),
		thinkingLevel: s.thinkingLevel,
		thinkingLevels: s.getAvailableThinkingLevels(),
		isStreaming: s.isStreaming,
		compaction: compactionStartedAt !== null ? { since: compactionStartedAt, reason: compactionReason ?? "manual" } : null,
		sessionId: s.sessionId,
		sessionFile: s.sessionFile ?? null,
		sessionName: s.sessionName ?? null,
		cwd: s.sessionManager.getCwd(),
		billingNotice: billingNotice(),
		planMode: guard.planMode,
		approvalMode: guard.mode,
	};
}

/** Every session (chat or background run) is built the same way. */
async function buildSession(sessionManager: SessionManager, opts: { interactive: boolean }) {
	const cwd = sessionManager.getCwd();
	const resourceLoader = new DefaultResourceLoader({
		cwd,
		agentDir,
		settingsManager,
		// Approvals and plan mode only make sense with someone watching.
		extensionFactories: opts.interactive ? [{ name: "andropi", factory: guard.extension, hidden: true }] : [],
	});
	await resourceLoader.reload();
	const mcpTools = mcp.toolDefinitions();
	const result = await createAgentSession({
		cwd,
		agentDir,
		modelRuntime,
		settingsManager,
		sessionManager,
		resourceLoader,
		// No `tools` allowlist here on purpose: pi filters the tool registry by that list
		// before extensions get a chance to register their tools, which hides every
		// extension tool (subagent, ...) from the model. The exact active set is applied
		// below, once the extensions have loaded.
		customTools: [
			...webTools(() => integrations.searchKeys(), webViewSearch, searchLog, () => readSearchPlan(stateDir)),
			services.tool(),
			...mcpTools,
		] as any,
	});
	// App tools + MCP + whatever the extensions registered.
	const extensionTools = result.session.extensionRunner.getAllRegisteredTools().map((t) => t.definition.name);
	result.session.setActiveToolsByName([...new Set([...TOOLS, ...mcpTools.map((t) => t.name), ...extensionTools])]);
	// Some models send "None" or numbers-as-strings for tool arguments.
	installLenientTools(result.session.agent);
	return result;
}

let lastUserText = "";
let fallbackTried = false;

async function openSession(sessionManager: SessionManager) {
	unsubscribe?.();
	guard.cancelAll();
	session?.dispose();
	const result = await buildSession(sessionManager, { interactive: true });
	session = result.session;
	unsubscribe = session.subscribe((event) => {
		send({ type: "event", event: wireEvent(event) });
		onSessionEvent(event);
	});
	if (result.modelFallbackMessage) send({ type: "notice", message: result.modelFallbackMessage });
	syncSubagentDefaults();
	return state();
}

/** Subagents with no model/thinking of their own follow the chat's current ones. */
function syncSubagentDefaults() {
	const model = session?.model && session.model.provider !== "unknown" ? `${session.model.provider}/${session.model.id}` : "";
	process.env.PI_SUBAGENT_MODEL = model;
	process.env.PI_SUBAGENT_THINKING = session?.thinkingLevel && session.thinkingLevel !== "off" ? session.thinkingLevel : "";
}

/** Hooks on the active chat: model fallback and "done" notifications. */
function onSessionEvent(event: AgentSessionEvent) {
	if (event.type === "compaction_start") {
		const e = event as any;
		compactionStartedAt = Date.now();
		compactionReason = typeof e.reason === "string" ? e.reason : "manual";
	}
	if (event.type === "compaction_end") recordCompactionEnd(event as any);
	if (event.type === "message_end") {
		const m = (event as any).message;
		if (m?.role === "assistant" && m.stopReason === "error") void tryFallback(String(m.errorMessage ?? ""));
	}
	if (event.type === "agent_end" || (event as any).type === "agent_settled") {
		const text = session?.getLastAssistantText?.() ?? "";
		send({ type: "agent_done", sessionFile: session?.sessionFile ?? null, preview: text.slice(0, 200) });
	}
}

/** Keeps the compaction outcome in the session file and clears the running marker. */
function recordCompactionEnd(event: any) {
	compactionEnds++;
	const result = event.result;
	const errorMessage = String(event.errorMessage ?? "");
	const aborted = event.aborted === true;
	const nothing = /nothing to compact|already compacted/i.test(errorMessage);
	const status = aborted ? "aborted" : result ? "done" : nothing ? "nothing" : "failed";
	const startedAt = compactionStartedAt ?? Date.now();
	compactionStartedAt = null;
	compactionReason = null;
	const note = {
		status,
		reason: typeof event.reason === "string" ? event.reason : "manual",
		tokensBefore: typeof result?.tokensBefore === "number" ? result.tokensBefore : null,
		tokensAfter: typeof result?.estimatedTokensAfter === "number" ? result.estimatedTokensAfter : null,
		summary: typeof result?.summary === "string" ? result.summary : null,
		error: status === "failed" ? errorMessage || "Compaction failed" : null,
		startedAt,
		endedAt: Date.now(),
		willRetry: event.willRetry === true,
	};
	try {
		session?.sessionManager.appendCustomEntry("andropi_compaction", note);
	} catch (e) {
		log("compaction note:", e);
	}
}

/** Starts a manual compaction in the background; progress arrives as events, like any run. */
function startCompaction(instructions?: string): Promise<void> {
	const s = session!;
	if (compactionRun || s.isCompacting) throw new Error("Compaction is already in progress");
	const endsBefore = compactionEnds;
	const run: Promise<void> = (async () => {
		try {
			await s.compact(instructions);
		} catch (e) {
			// The SDK emits compaction_end on its own failures; only a failure before
			// that (no session, already aborting) needs a report from here.
			if (compactionEnds === endsBefore) {
				const synthetic = {
					type: "compaction_end",
					reason: "manual",
					result: undefined,
					aborted: false,
					willRetry: false,
					errorMessage: `Compaction failed: ${(e as Error)?.message ?? e}`,
				};
				send({ type: "event", event: synthetic });
				recordCompactionEnd(synthetic);
			}
		} finally {
			if (compactionRun === run) compactionRun = null;
		}
	})();
	compactionRun = run;
	return run;
}

function providerNames(): Record<string, string> {
	const out: Record<string, string> = {};
	try {
		for (const p of modelRuntime.getProviders()) out[p.id] = p.name ?? p.id;
	} catch {}
	return out;
}

/** Rewrites settings.json's compaction block from compaction.json and reloads pi's view of it. */
async function applyCompaction(models?: any[]) {
	if (!settingsManager || !modelRuntime) return;
	const list = models ?? (await modelRuntime.getAvailable());
	let providers: string[] = [];
	try {
		providers = modelRuntime.getProviders().map((p: any) => p.id);
	} catch {}
	await settingsManager.flush();
	compaction.apply(list, providers);
	await settingsManager.reload();
}

async function saveCompaction(cmd: any) {
	const list = await modelRuntime.getAvailable();
	compaction.update(list, cmd);
	await applyCompaction(list);
	return compaction.payload(list, providerNames());
}

async function tryFallback(error: string) {
	const chain = integrations.settings.fallbackModels ?? [];
	if (!chain.length || fallbackTried || !session) return;
	if (!/rate|limit|quota|overload|429|5\d\d|unavailable|insufficient|credit|exceeded|timeout/i.test(error)) return;
	const current = `${session.model?.provider}/${session.model?.id}`;
	const next = chain.find((f) => `${f.provider}/${f.model}` !== current);
	const model = next && modelRuntime.getModel(next.provider, next.model);
	if (!model) return;
	fallbackTried = true;
	await session.setModel(model, { persist: false });
	send({ type: "notice", message: `Switched to ${model.name ?? model.id} after an error: ${error.slice(0, 120)}` });
	send({ type: "state", state: state() });
	session.prompt("Continue where you left off (the previous model failed).").catch(() => {});
}

/** Refuses new work once today's spend reaches the configured cap. */
function checkBudget() {
	const cap = integrations.settings.dailyBudget ?? 0;
	if (!cap) return;
	const today = new Date().toISOString().slice(0, 10);
	const spent = usageSummary(join(agentDir, "sessions"), 1)
		.filter((r) => r.day === today)
		.reduce((sum, r) => sum + r.cost, 0);
	if (spent >= cap) throw new Error(`Daily budget of $${cap.toFixed(2)} reached ($${spent.toFixed(2)} spent). Raise it in Settings → Usage.`);
}

/** Mirrors pi's interactive warning: subscription OAuth outside Claude's own apps bills extra usage. */
function billingNotice(): string | null {
	if (session?.model?.provider !== "anthropic" || !modelRuntime.isUsingOAuth("anthropic")) return null;
	if (settingsManager.getWarnings().anthropicExtraUsage === false) return null;
	return "Claude subscription sign-in bills third-party apps like this one per token from extra usage, not your plan limits. Manage it at claude.ai/settings/usage, or use an API key.";
}

/** Rebuilds the active session so tool settings (shell, MCP tools) take effect. */
async function reopenSession() {
	const s = session!;
	if (s.isStreaming) throw new Error("Wait for the agent to finish first");
	const file = s.sessionFile;
	await openSession(file ? SessionManager.open(file) : SessionManager.create(s.sessionManager.getCwd()));
}

/** A headless session for the background runner. */
async function backgroundSession(cwd: string): Promise<RunSession> {
	const { session: bg } = await buildSession(SessionManager.create(cwd || workspace), { interactive: false });
	let error: string | undefined;
	bg.subscribe((e) => {
		const m = (e as any).message;
		if (e.type === "message_end" && m?.role === "assistant" && m.stopReason === "error") error = m.errorMessage;
	});
	return {
		sessionFile: bg.sessionFile,
		prompt: async (text) => {
			checkBudget();
			await bg.prompt(text);
		},
		lastText: () => bg.getLastAssistantText(),
		errorText: () => error,
		abort: () => bg.abort(),
		dispose: () => bg.dispose(),
	};
}

const AGENTS_MARKER = "<!-- andropi:managed (delete this line to keep your own edits) -->";

/** Keeps the environment notes current, unless the user has taken the file over. */
function ensureAgentsFile() {
	const path = join(agentDir, "AGENTS.md");
	if (existsSync(path)) {
		const current = readFileSync(path, "utf8");
		const ours = current.includes(AGENTS_MARKER) || current.startsWith("# Environment\n\nYou are running inside AndroPI");
		if (!ours) return;
	}
	writeFileSync(
		path,
		`${AGENTS_MARKER}
# Environment

You are running inside AndroPI, an Android app, on the user's phone.

- The shell is Android's /system/bin/sh (mksh) with toybox utilities, not bash.
  Prefer POSIX sh syntax. There is no sudo, apt or pkg.
- On PATH: \`node\`, \`git\`, \`ssh\`, \`ssh-keygen\`, \`scp\`, \`rsync\`, \`curl\`, \`rg\`, \`fd\`.
  With scp, pass \`-S ssh\`.
- The workspace directory is ${workspace}. Projects live in subfolders of it.
  Keep files inside it unless asked otherwise.
- When the user has connected accounts in the app:
  - GitHub: \`$GITHUB_TOKEN\` is set and git is already authenticated for
    https://github.com (clone, pull, push work directly). Use the REST API
    with curl for everything else (issues, PRs, repos).
  - Vercel: \`$VERCEL_TOKEN\` is set for the Vercel REST API.
  - SSH: saved servers are aliases in ~/.ssh/config, so \`ssh <name>\` works.
    The device key is ~/.ssh/id_ed25519.
- Linux container: when the user has installed one (Debian or Alpine, via
  proot), \`box -c '<command>'\` runs a command inside it, and \`box\` alone opens
  a shell. When it is enabled as your shell, every command already runs inside:
  use \`apt-get install -y\` (Debian) or \`apk add\` (Alpine) to get Python,
  Node.js, compilers and anything else. The home folder and workspace are the
  same paths inside and out.
- You have \`web_search\` and \`web_fetch\` tools. Use them before guessing how
  to install or use something, and to look up unfamiliar errors.
- Dev servers and anything else that must keep running: start it with the
  \`service\` tool (action=start, name=web, command=\"npm run dev\"), never with
  \`nohup ... &\` — a bash call runs in a container session that is torn down
  when the call returns, so backgrounded commands die with it. Services live in
  their own session, survive the turn and the app closing, and show up in the
  app's dispatcher screen where the user can stop them. After starting one,
  print its URL (e.g. http://localhost:5173); the app offers a live preview and
  a public link for any localhost port it sees.
- Some actions need the user's approval in the app; if one is declined, ask
  what they want instead rather than retrying.
- There is no display server; do not try to open GUIs or browsers. The app can
  preview HTML files you write.
`,
	);
}

// ---------------------------------------------------------------------------
// Login bridge: pi's AuthInteraction is forwarded to the app.

let nextAuthId = 1;
const pendingAuth = new Map<number, { resolve: (v: string) => void; reject: (e: Error) => void }>();

async function login(providerId: string, method: "api_key" | "oauth") {
	const controller = new AbortController();
	await modelRuntime.login(providerId, method, {
		signal: controller.signal,
		prompt: (prompt) =>
			new Promise<string>((resolve, reject) => {
				const authId = nextAuthId++;
				pendingAuth.set(authId, { resolve, reject });
				const { signal, ...rest } = prompt;
				signal?.addEventListener("abort", () => {
					pendingAuth.delete(authId);
					send({ type: "auth_dismiss", authId });
					reject(new Error("cancelled"));
				});
				send({ type: "auth_prompt", authId, provider: providerId, prompt: rest });
			}),
		notify: (event) => send({ type: "auth_event", provider: providerId, event }),
	});
}

async function providers() {
	// Entries pi only knows from models.json are ours to edit and delete.
	const custom = new Set(customModels.list().map((c) => c.id));
	const out = [];
	for (const p of modelRuntime.getProviders()) {
		const auth = p.auth as any;
		out.push({
			id: p.id,
			name: p.name,
			configured: modelRuntime.hasConfiguredAuth(p.id),
			oauth: modelRuntime.isUsingOAuth(p.id),
			methods: [auth.apiKey?.login ? "api_key" : null, auth.oauth ? "oauth" : null].filter(Boolean),
			models: modelRuntime.getModels(p.id).length,
			custom: custom.has(p.id),
		});
	}
	return out;
}

/** pi reloads models.json itself; rebuild the idle chat so it sees the providers. */
/**
 * Local services the panel owns: the control panel, the ECPA web UI and the
 * OpenAI-compatible API the models go through. All three listen on loopback,
 * so a plain TCP connect is enough to say whether they are up.
 */
function probePort(port: number, timeout = 600): Promise<boolean> {
	return new Promise((resolve) => {
		const socket = connect({ host: "127.0.0.1", port });
		const done = (up: boolean) => {
			socket.destroy();
			resolve(up);
		};
		socket.setTimeout(timeout);
		socket.once("connect", () => done(true));
		socket.once("timeout", () => done(false));
		socket.once("error", () => done(false));
	});
}

/**
 * The shell for panel commands: the container's `box` whenever this copy has
 * one, even while it is not set as the agent's shell — the panel and ECPA only
 * exist inside the container, so `/system/bin/sh` would always come up empty.
 */
function proxyShell(): string {
	const candidates = [container.shellPath, join(agentDir, "bin", "box")];
	for (const dir of (process.env.PATH ?? "").split(":")) if (dir) candidates.push(join(dir, "box"));
	for (const file of candidates) {
		try {
			if (file && existsSync(file)) return file;
		} catch {}
	}
	return settingsManager.getShellPath() ?? "/system/bin/sh";
}

function shellRun(command: string, timeout = 30000): Promise<{ ok: boolean; output: string }> {
	return new Promise((resolve) => {
		const shell = proxyShell();
		let output = "";
		let child: ReturnType<typeof spawn>;
		try {
			child = spawn(shell, ["-c", command], { stdio: ["ignore", "pipe", "pipe"], env: process.env });
		} catch (e) {
			resolve({ ok: false, output: String((e as Error)?.message ?? e) });
			return;
		}
		const timer = setTimeout(() => child.kill(), timeout);
		child.stdout?.on("data", (d) => (output += String(d)));
		child.stderr?.on("data", (d) => (output += String(d)));
		child.once("error", (e) => {
			clearTimeout(timer);
			resolve({ ok: false, output: String(e?.message ?? e) });
		});
		child.once("close", (code) => {
			clearTimeout(timer);
			resolve({ ok: code === 0, output: output.trim().slice(-4000) });
		});
	});
}

async function proxyStatus() {
	const [panel, ecpa, api, ag] = await Promise.all([probePort(8720), probePort(9317), probePort(8317), probePort(8045)]);
	const box = container.status(settingsManager.getShellPath());
	let installed = false;
	if (box.installed) {
		const r = await shellRun("test -f /opt/cpanel/panel.py && echo yes || echo no", 20000);
		installed = r.output.includes("yes");
	}
	return {
		panel,
		ecpa,
		api,
		ag,
		ports: { panel: 8720, ecpa: 9317, api: 8317, ag: 8045 },
		apiUrl: "http://127.0.0.1:8317/v1",
		container: box,
		installed,
		shell: proxyShell(),
	};
}

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

/** Waits until the panel answers on 8720; used after starting it inside a session. */
async function waitPanel(seconds: number): Promise<boolean> {
	for (let i = 0; i < seconds; i++) {
		if (await probePort(8720, 1500)) return true;
		await sleep(1000);
	}
	return false;
}

/**
 * The panel runs in its own proot session. `box` starts proot with
 * --kill-on-exit, so anything a short `box -c ...` command starts dies the
 * moment that command returns — which is why starting the panel from one-shot
 * commands never stayed up. Keeping one long-lived session open is what makes
 * the panel (and the ECPA proxy beside it) survive, like a terminal tab does.
 */
let panelSession: ChildProcess | null = null;

const PANEL_SESSION_SCRIPT = `
log=/var/log/cpanel-start.log
# One keeper is enough: repeated Start presses used to leave a session each.
lock=/opt/cpanel/session.pid
mkdir -p /opt/cpanel 2>/dev/null
if [ -f "$lock" ]; then
	pid=$(cat "$lock" 2>/dev/null)
	if [ -n "$pid" ] && [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null; then
		exit 0
	fi
fi
echo $$ >"$lock" 2>/dev/null
trap 'rm -f "$lock" 2>/dev/null' EXIT INT TERM HUP
mkdir -p /var/log 2>/dev/null
if ! curl -fsS -o /dev/null -m 2 http://127.0.0.1:9317/ 2>/dev/null; then
  timeout 90 /usr/local/bin/ecpa-web >>"$log" 2>&1
fi
if ! curl -fsS -o /dev/null -m 2 http://127.0.0.1:8720/ 2>/dev/null; then
  setsid nohup python3 /opt/cpanel/panel.py --port 8720 >>"$log" 2>&1 </dev/null &
fi
echo 0 >/opt/cpanel/boot.fails 2>/dev/null
rm -f "$HOME/.pi/agent/no-autostart" 2>/dev/null
# Stay open while the panel answers; the session is what keeps it alive.
while :; do
  sleep 30
  curl -fsS -o /dev/null -m 2 http://127.0.0.1:8720/ 2>/dev/null || exit 0
done
`;

/** Opens (or reuses) the long-lived session the panel lives in. */
function spawnPanelSession(): boolean {
	try {
		if (panelSession && panelSession.exitCode === null && !panelSession.killed) return true;
		const child = spawn(proxyShell(), ["-c", PANEL_SESSION_SCRIPT], {
			stdio: "ignore",
			env: process.env,
			detached: true,
		});
		const clear = () => {
			if (panelSession === child) panelSession = null;
		};
		child.once("exit", clear);
		child.once("error", clear);
		child.unref();
		panelSession = child;
		return true;
	} catch {
		return false;
	}
}

/** Panel files live in the container; nothing to do until both it and the kit are there. */
async function panelInstalled(): Promise<boolean> {
	try {
		if (!container.status(settingsManager.getShellPath()).installed) return false;
		const has = await shellRun("test -f /opt/cpanel/panel.py && echo yes || echo no", 20000);
		return has.output.includes("yes");
	} catch {
		return false;
	}
}

/**
 * App-level autostart: the app keeps the panel's proot session itself, so the
 * panel comes up on launch without a terminal tab being open. Silently does
 * nothing before the Linux container and the kit exist.
 */
async function autoStartPanel() {
	try {
		if (await probePort(8720, 800)) return;
		if (!(await panelInstalled())) return;
		spawnPanelSession();
	} catch {}
}

/** Starts the panel in its long-lived session and waits for it to answer. */
async function proxyStart() {
	const box = container.status(settingsManager.getShellPath());
	if (!box.installed) {
		return {
			...(await proxyStatus()),
			ok: false,
			output: "This copy of the app has no Linux container yet. Install the container, then the kit.",
		};
	}
	const has = await shellRun("test -f /opt/cpanel/panel.py && echo yes || echo no", 20000);
	if (!has.output.includes("yes")) {
		return {
			...(await proxyStatus()),
			ok: false,
			output: "The panel is not installed in this container. Press «Install kit» above to add it (panel + ECPA + skills).",
		};
	}
	if (await probePort(8720, 800)) {
		return { ...(await proxyStatus()), ok: true, output: "Panel is up: http://127.0.0.1:8720/" };
	}
	// Earlier give-up flags must not block a manual start.
	await shellRun(
		`rm -f "$HOME/.pi/agent/no-autostart"; echo 0 >/opt/cpanel/boot.fails 2>/dev/null; : >/var/log/cpanel-start.log 2>/dev/null; true`,
		20000,
	);
	spawnPanelSession();
	const up = await waitPanel(45);
	const after = await proxyStatus();
	let output = up ? "Panel is up: http://127.0.0.1:8720/" : "Panel did not answer in 45s";
	if (!up) {
		const tail = await shellRun("tail -n 20 /var/log/cpanel-start.log 2>/dev/null || true", 15000);
		if (tail.output.trim()) output += "\n" + tail.output.trim();
	}
	return { ...after, ok: up && after.panel, output };
}

/**
 * Installs the bundled kit (control panel, ECPA proxy, commands, skills) inside
 * this copy's container. [dir] is the unpacked folder the app put in the home
 * directory — same path inside and outside the container.
 */
async function kitInstall(dir: string) {
	const box = container.status(settingsManager.getShellPath());
	if (!box.installed) throw new Error("Install the Linux container first");
	const path = String(dir ?? "").trim();
	if (!path) throw new Error("The kit was not unpacked");
	// python3 is what the panel runs on; the container image ships without it.
	const deps = box.distro === "alpine" ? "apk add --no-cache python3" : "apt-get update -qq && apt-get install -y --no-install-recommends python3";
	const stage = await shellRun(`${deps} >/dev/null 2>&1; python3 -V 2>&1 || true`, 420000);
	const run = await shellRun(`cd ${JSON.stringify(path)} && sh install.sh --yes --no-secrets 2>&1 | tail -60`, 420000);
	// A fresh install should end with a live panel, not just files on disk.
	if (run.ok) {
		await shellRun(`rm -f "$HOME/.pi/agent/no-autostart"; echo 0 >/opt/cpanel/boot.fails 2>/dev/null; true`, 20000);
		spawnPanelSession();
		await waitPanel(45);
	}
	const after = await proxyStatus();
	return {
		...(after),
		ok: run.ok && after.installed,
		python: stage.output,
		output: run.output,
	};
}

/** One JSON GET on loopback; null when nothing answers or the answer is not JSON. */
async function httpJson(url: string, ms = 4000): Promise<any | null> {
	try {
		const res = await fetch(url, { signal: AbortSignal.timeout(ms) });
		if (!res.ok) return null;
		return await res.json();
	} catch {
		return null;
	}
}

/**
 * Antigravity (аг) is installed and started by the panel's own scripts, so the
 * app only forwards the click. The first start downloads the binary, hence the
 * long timeout; the panel answers with the log lines it collected.
 */
async function agAction(what: "start" | "stop"): Promise<{ ok: boolean; log: string[] }> {
	try {
		const res = await fetch("http://127.0.0.1:8720/_cp/ag", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ do: what }),
			signal: AbortSignal.timeout(what === "start" ? 320000 : 60000),
		});
		if (!res.ok) return { ok: false, log: [`panel answered ${res.status}`] };
		const body = (await res.json()) as { log?: string[] };
		return { ok: true, log: Array.isArray(body?.log) ? body.log.map(String) : [] };
	} catch (e) {
		return { ok: false, log: [`panel is not reachable: ${String(e)}`] };
	}
}

const AG_REPO = "lbjlaq/Antigravity-Manager";
const AG_ASSET = "antigravity-server-linux-aarch64.tar.gz";

function agUpdateSettingsPath() {
	return join(agentDir.replace(/\.pi\/agent$/, ""), ".antigravity_tools", "update_settings.json");
}

function readAgChannel(): "stable" | "beta" {
	try {
		const cfg = JSON.parse(readFileSync(agUpdateSettingsPath(), "utf8"));
		return cfg?.update_channel === "beta" ? "beta" : "stable";
	} catch {
		return "stable";
	}
}

function writeAgChannel(channel: "stable" | "beta") {
	try {
		const file = agUpdateSettingsPath();
		let cfg: Record<string, any> = {};
		try {
			cfg = JSON.parse(readFileSync(file, "utf8"));
		} catch {}
		cfg.update_channel = channel;
		cfg.last_check_time = Math.floor(Date.now() / 1000);
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, JSON.stringify(cfg, null, 2) + "\n");
	} catch {}
}

async function agInstalledVersion(): Promise<{ running: boolean; version: string | null }> {
	const ver = await httpJson("http://127.0.0.1:8045/version", 2500);
	if (ver?.version) return { running: true, version: String(ver.version) };
	const health = await httpJson("http://127.0.0.1:8045/health", 2500);
	if (health?.version) return { running: true, version: String(health.version) };
	const running = await probePort(8045, 800);
	return { running, version: null };
}

async function agUpdateCheck(requestedChannel?: string) {
	const channel: "stable" | "beta" =
		requestedChannel === "beta" || requestedChannel === "stable" ? requestedChannel : readAgChannel();
	const local = await agInstalledVersion();
	const res = await fetch(`https://api.github.com/repos/${AG_REPO}/releases?per_page=20`, {
		headers: { "User-Agent": "andropi" },
		signal: AbortSignal.timeout(15000),
	});
	if (!res.ok) throw new Error(`GitHub API returned HTTP ${res.status}`);
	const releases = (await res.json()) as any[];
	const pick = (wantPre: boolean) =>
		releases.find(
			(r) =>
				!r?.draft &&
				!!r?.prerelease === wantPre &&
				Array.isArray(r?.assets) &&
				r.assets.some((a: any) => a?.name === AG_ASSET),
		);
	const release = pick(channel === "beta");
	if (!release) throw new Error(`No ${channel} release with ${AG_ASSET} found`);
	const asset = release.assets.find((a: any) => a?.name === AG_ASSET);
	const shaAsset = release.assets.find((a: any) => a?.name === `${AG_ASSET}.sha256`);
	const latestTag = String(release.tag_name);
	const latestVersion = latestTag.replace(/^v/, "");
	const updateAvailable = local.version ? local.version !== latestVersion : true;
	return {
		channel,
		running: local.running,
		installedVersion: local.version,
		latestTag,
		latestVersion,
		publishedAt: String(release.published_at ?? ""),
		assetSize: Number(asset?.size ?? 0),
		assetUrl: String(asset?.browser_download_url ?? ""),
		sha256Url: shaAsset ? String(shaAsset.browser_download_url ?? "") : "",
		updateAvailable,
	};
}

async function agUpdateInstall(requestedChannel: string, requestedTag?: string) {
	const box = container.status(settingsManager.getShellPath());
	if (!box.installed) throw new Error("Install the Linux container first");
	const info = await agUpdateCheck(requestedChannel);
	const tag = (requestedTag || info.latestTag).trim();
	if (!/^v[0-9A-Za-z._-]+$/.test(tag)) throw new Error(`Invalid release tag: ${tag}`);
	const wasRunning = info.running;
	const url = `https://github.com/${AG_REPO}/releases/download/${tag}/${AG_ASSET}`;
	const shaUrl = `${url}.sha256`;
	const script = `
set -eu
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
echo "Downloading ${tag} (${AG_ASSET})..."
curl -fsSL --retry 2 -o "$TMP/ag.tar.gz" ${JSON.stringify(url)}
if curl -fsSL --retry 1 -o "$TMP/ag.sha256" ${JSON.stringify(shaUrl)} 2>/dev/null; then
	EXPECTED=$(awk '{print $1}' "$TMP/ag.sha256")
	ACTUAL=$(sha256sum "$TMP/ag.tar.gz" | awk '{print $1}')
	if [ -n "$EXPECTED" ] && [ "$EXPECTED" != "$ACTUAL" ]; then
		echo "SHA256 mismatch: expected $EXPECTED, got $ACTUAL"
		exit 1
	fi
	echo "SHA256 OK: $ACTUAL"
else
	echo "SHA256 file unavailable, skipping checksum verification"
fi
echo "Extracting archive..."
tar -xzf "$TMP/ag.tar.gz" -C "$TMP"
[ -x "$TMP/antigravity-server" ] || { echo "antigravity-server missing in archive"; exit 1; }
[ -f "$TMP/dist/index.html" ] || { echo "dist/index.html missing in archive"; exit 1; }
echo "Stopping Antigravity..."
if [ -x /usr/local/bin/ag-stop ]; then
	/usr/local/bin/ag-stop || true
else
	pkill -f '^/usr/local/bin/antigravity-server' 2>/dev/null || true
	sleep 2
fi
echo "Installing binary and web UI..."
install -m 755 "$TMP/antigravity-server" /usr/local/bin/antigravity-server.new
mv -f /usr/local/bin/antigravity-server.new /usr/local/bin/antigravity-server
mkdir -p /usr/local/share/antigravity
rm -rf /usr/local/share/antigravity/dist.new
cp -r "$TMP/dist" /usr/local/share/antigravity/dist.new
rm -rf /usr/local/share/antigravity/dist.old
if [ -d /usr/local/share/antigravity/dist ]; then
	mv /usr/local/share/antigravity/dist /usr/local/share/antigravity/dist.old
fi
mv /usr/local/share/antigravity/dist.new /usr/local/share/antigravity/dist
rm -rf /usr/local/share/antigravity/dist.old
if [ -f /usr/local/bin/ag ]; then
	sed -i 's/^VER="[^"]*"/VER="${tag}"/' /usr/local/bin/ag 2>/dev/null || true
fi
echo "Installed ${tag}"
${wasRunning ? `echo "Restarting Antigravity..."
setsid nohup /usr/local/bin/antigravity-server -p 8045 >/var/log/antigravity.log 2>&1 </dev/null &
for i in $(seq 1 20); do
	[ "$(curl -s -o /dev/null -w '%{http_code}' -m 2 http://127.0.0.1:8045/health 2>/dev/null)" = "200" ] && break
	sleep 1
done
curl -sS -m 3 http://127.0.0.1:8045/version 2>/dev/null || true
echo ""` : ""}
`;
	const run = await shellRun(script, 300000);
	if (run.ok) writeAgChannel(info.channel);
	const local = await agInstalledVersion();
	return {
		ok: run.ok,
		tag,
		channel: info.channel,
		version: local.version ?? tag.replace(/^v/, ""),
		running: local.running,
		output: run.output,
	};
}

/**
 * The two secrets the user has to type somewhere else: the ECPA web password
 * that signs in to the proxy UI, and the API key the local endpoint expects.
 * The panel knows both (`/_cp/ecpa`, `/_cp/models`); without a panel we read
 * the files of our own container. Services may live in another copy of the app
 * (the panel answers on the same loopback ports either way).
 */
async function proxySecrets() {
	const ecpa = await httpJson("http://127.0.0.1:8720/_cp/ecpa");
	const ag = await httpJson("http://127.0.0.1:8720/_cp/ag");
	const models = await httpJson("http://127.0.0.1:8720/_cp/models");
	let password = String(ecpa?.password ?? "");
	let agKey = String(ag?.key ?? "");
	let apiKey = "";
	let baseUrl = "http://127.0.0.1:8317/v1";
	let model = "";
	const take = (id: string, prov: any) => {
		const url = String(prov?.baseUrl ?? "");
		if (id !== "local" && !url.includes(":8317")) return;
		apiKey = String(prov?.apiKey ?? apiKey);
		if (url) baseUrl = url.replace(/\/+$/, "");
		const first = Array.isArray(prov?.models) ? prov.models[0] : null;
		if (first?.id) model = String(first.id);
	};
	for (const [id, prov] of Object.entries((models?.providers ?? {}) as Record<string, any>)) take(id, prov);

	if (!password) {
		const rootfs = process.env.ANDROPI_ROOTFS ?? "";
		if (rootfs) {
			try {
				password = readFileSync(join(rootfs, "opt/ecpa/webui-password.txt"), "utf8").trim();
			} catch {}
		}
	}
	if (!agKey) {
		// Antigravity keeps its key in its own config; read it beside our home.
		for (const root of [agentDir.replace(/\.pi\/agent$/, ""), process.env.ANDROPI_ROOTFS ?? ""]) {
			if (!root) continue;
			try {
				const cfg = JSON.parse(readFileSync(join(root, ".antigravity_tools/gui_config.json"), "utf8"));
				agKey = String(cfg?.proxy?.api_key ?? "");
				if (agKey) break;
			} catch {}
		}
	}
	if (!apiKey) {
		try {
			const cfg = JSON.parse(readFileSync(join(agentDir, "models.json"), "utf8"));
			for (const [id, prov] of Object.entries((cfg?.providers ?? {}) as Record<string, any>)) take(id, prov);
		} catch {}
	}
	return { password, agKey, apiKey, baseUrl, model, panelUp: !!ecpa, apiUrl: "http://127.0.0.1:8317/v1" };
}

async function reloadCustomProviders() {
	await modelRuntime.refresh({ allowNetwork: false });
	// New or changed models need their compaction reserve computed as well.
	await applyCompaction().catch((e) => log("compaction:", e));
	if (session && !session.isStreaming) await reopenSession().catch(() => {});
}

// ---------------------------------------------------------------------------
// Backups

function backupTarget() {
	const stamp = new Date().toISOString().slice(0, 16).replace(/[-:T]/g, "");
	const shared = "/storage/emulated/0/Download";
	const dir = existsSync(shared) ? join(shared, "AndroPI") : join(workspace, "backups");
	try {
		mkdirSync(dir, { recursive: true });
		writeFileSync(join(dir, ".probe"), "");
		unlinkSync(join(dir, ".probe"));
		return join(dir, `andropi-backup-${stamp}.zip`);
	} catch {
		mkdirSync(join(workspace, "backups"), { recursive: true });
		return join(workspace, "backups", `andropi-backup-${stamp}.zip`);
	}
}

function createBackup(includeWorkspace: boolean) {
	// Secrets (provider keys, tokens) are left out on purpose.
	const entries = [
		...collectFiles(join(agentDir, "sessions"), agentDir),
		...collectFiles(join(agentDir, "skills"), agentDir),
		...collectFiles(join(agentDir, "prompts"), agentDir),
		...["settings.json", "AGENTS.md", "andropi/runs.json"]
			.filter((f) => existsSync(join(agentDir, f)))
			.map((f) => ({ name: f, data: readFileSync(join(agentDir, f)) })),
	].map((e) => ({ name: `agent/${e.name}`, data: e.data }));
	if (includeWorkspace) {
		for (const e of collectFiles(workspace, workspace, new Set(["node_modules", ".git", "backups", ".venv", "venv"]))) {
			entries.push({ name: `workspace/${e.name}`, data: e.data });
		}
	}
	const path = backupTarget();
	writeFileSync(path, writeZip(entries));
	return { path, files: entries.length };
}

function restoreBackup(path: string) {
	const entries = readZip(readFileSync(path));
	let restored = 0;
	for (const e of entries) {
		const [root, ...rest] = e.name.split("/");
		const rel = rest.join("/");
		if (!rel || rel.split("/").includes("..")) continue;
		const base = root === "agent" ? agentDir : root === "workspace" ? workspace : null;
		if (!base) continue;
		const target = join(base, rel);
		mkdirSync(dirname(target), { recursive: true });
		writeFileSync(target, e.data);
		restored++;
	}
	return { restored };
}

// ---------------------------------------------------------------------------
// Commands

async function handle(cmd: Command): Promise<unknown> {
	const s = session!;
	const cwd = (cmd.dir as string | undefined) ?? s.sessionManager.getCwd();
	switch (cmd.type) {
		case "hello":
			appHasWebViewSearch = cmd.webview === true;
			return { version: VERSION, node: process.version, agentDir, workspace, tools: s.getActiveToolNames(), ...state() };
		case "state":
			return state();

		case "prompt": {
			checkBudget();
			const rawText = String(cmd.text ?? "");
			const compactMatch = /^\/compact(?:\s+([\s\S]*))?$/.exec(rawText.trim());
			if (compactMatch) {
				if (compactionRun || s.isCompacting) throw new Error("Compaction is already in progress");
				startCompaction(compactMatch[1]?.trim() || undefined).catch((e) =>
					send({ type: "error", message: String((e as Error)?.message ?? e) }),
				);
				return null;
			}
			if (compactionRun || s.isCompacting) {
				throw new Error("Context compaction is in progress. Try again when it finishes.");
			}
			lastUserText = cmd.text;
			fallbackTried = false;
			// Plan mode: ask for a plan first; tools that change things are blocked (guard.ts).
			const text = guard.planMode
				? `${cmd.text}\n\n[Plan mode] Investigate as needed, then reply with a numbered plan only. Do not change files or run commands that modify anything until I approve.`
				: cmd.text;
			// Don't await the run; progress arrives as events.
			s.prompt(text, {
				images: cmd.images,
				streamingBehavior: s.isStreaming ? (cmd.behavior ?? "followUp") : undefined,
			}).catch((e) => send({ type: "error", message: String(e?.message ?? e) }));
			return null;
		}
		case "steer":
			await s.steer(cmd.text);
			return null;
		case "abort":
			guard.cancelAll();
			await s.abort();
			return null;

		// Context compaction: percents in compaction.json, tokens in settings.json.
		case "compact": {
			const instructions = typeof cmd.instructions === "string" && cmd.instructions.trim() ? cmd.instructions.trim() : undefined;
			startCompaction(instructions).catch(() => {});
			return null;
		}
		case "websearch_get":
			return readSearchPlan(stateDir);
		case "websearch_save":
			return saveSearchPlan(stateDir, cmd);
		case "compaction_get":
			return compaction.payload(await modelRuntime.getAvailable(), providerNames());
		case "compaction_save":
			return await saveCompaction(cmd);
		case "compaction_notes": {
			// Compaction outcomes kept in the session file, so the chat rows survive a restart.
			const entries = s.sessionManager.getEntries();
			return entries
				.filter((e: any) => e?.type === "custom" && e.customType === "andropi_compaction")
				.map((e: any) => ({ id: e.id, time: new Date(e.timestamp).getTime(), ...(e.data ?? {}) }));
		}
		case "session_stats":
			return { ...s.getSessionStats(), context: s.getContextUsage() ?? null };

		// Approvals and plan mode (guard.ts).
		case "approval_reply":
			guard.reply(cmd.approvalId, !!cmd.allow, !!cmd.always, cmd.key);
			return null;
		case "plan_mode":
			guard.planMode = !!cmd.on;
			return state();
		case "plan_approve":
			guard.planMode = false;
			s.prompt(cmd.text || "The plan is approved. Carry it out now, step by step.").catch((e) =>
				send({ type: "error", message: String(e?.message ?? e) }),
			);
			return state();

		// Editing and forking the conversation.
		case "fork_points": {
			// Exact ids for the user messages the transcript shows: walk the
			// session projection (same source as `messages`) and number the
			// user messages in order, matching the app's own list of them.
			const proj = s.sessionManager.buildSessionProjection() as any;
			const out: { entryId: string; index: number; text: string }[] = [];
			let index = -1;
			for (const pe of proj.entries ?? []) {
				const src = pe?.sourceEntry;
				for (const m of pe?.messages ?? []) {
					if (m?.role !== "user") continue;
					index++;
					if (src?.id) out.push({ entryId: src.id as string, index, text: userText(m) });
				}
			}
			if (out.length) return out;
			return s.getUserMessagesForForking().map((p: any, i: number) => ({ ...p, index: i }));
		}
		case "edit_message": {
			// Moves back to just before that message; the text returns for editing.
			const r = await s.navigateTree(cmd.entryId, {});
			return { text: r.editorText ?? "", cancelled: r.cancelled };
		}
		case "fork_session": {
			const source = s.sessionFile;
			if (!source) throw new Error("Nothing to fork yet");
			await openSession(SessionManager.forkFrom(source, s.sessionManager.getCwd()));
			const r = cmd.entryId ? await session!.navigateTree(cmd.entryId, {}) : { editorText: "" };
			return { ...state(), text: r.editorText ?? "" };
		}

		case "providers":
			return providers();
		case "models":
			return (await modelRuntime.getAvailable(cmd.provider)).map(modelInfo);
		case "set_model": {
			const model = modelRuntime.getModel(cmd.provider, cmd.model);
			if (!model) throw new Error(`Unknown model ${cmd.provider}/${cmd.model}`);
			await s.setModel(model, { persist: true });
			syncSubagentDefaults();
			await applyCompaction().catch((e) => log("compaction:", e));
			return state();
		}
		case "set_thinking":
			s.setThinkingLevel(cmd.level, { persist: true });
			syncSubagentDefaults();
			return state();

		case "login":
			await login(cmd.provider, cmd.method ?? "api_key");
			return providers();
		case "auth_reply": {
			const pending = pendingAuth.get(cmd.authId);
			pendingAuth.delete(cmd.authId);
			if (cmd.cancel) pending?.reject(new Error("cancelled"));
			else pending?.resolve(String(cmd.value ?? ""));
			return null;
		}
		case "logout":
			await modelRuntime.logout(cmd.provider);
			return providers();

		// Custom endpoints (custom_models.ts): OpenAI-compatible servers pi has no
		// built-in entry for. The app writes them into models.json and pi takes over.
		case "custom_apis":
			return CUSTOM_APIS;
		case "custom_providers":
			return customModels.list();
		case "custom_provider_save": {
			const saved = await customModels.save(cmd.provider ?? {});
			await reloadCustomProviders();
			return { provider: saved, providers: customModels.list(), list: await providers() };
		}
		case "custom_provider_delete": {
			if (!customModels.remove(String(cmd.providerId ?? ""))) throw new Error("No such custom endpoint");
			await reloadCustomProviders();
			return { providers: customModels.list(), list: await providers() };
		}
		case "custom_provider_get":
			return customModels.get(String(cmd.providerId ?? ""));
		case "custom_provider_models":
			return customModels.discover(String(cmd.baseUrl ?? ""), String(cmd.apiKey ?? ""));

		case "new_session":
			return openSession(SessionManager.create(cmd.cwd ?? workspace));
		case "sessions":
			return (await SessionManager.listAll()).map((info) => ({
				path: info.path,
				id: info.id,
				cwd: info.cwd,
				name: info.name ?? null,
				modified: info.modified.getTime(),
				messageCount: info.messageCount,
				firstMessage: info.firstMessage,
			}));
		case "open_session":
			return openSession(SessionManager.open(cmd.path));
		case "rename_session": {
			const name = String(cmd.name ?? "").trim();
			if (!name) throw new Error("Name is empty");
			if (cmd.path === s.sessionFile) s.setSessionName(name);
			else SessionManager.open(cmd.path).appendSessionInfo(name);
			return null;
		}
		case "delete_session":
			if (cmd.path === s.sessionFile) throw new Error("Switch to another session before deleting this one");
			unlinkSync(cmd.path);
			return null;
		case "messages":
			return s.messages;

		// Accounts, repositories, SSH and deploys (integrations.ts).
		case "integrations":
			return integrations.summary();
		case "github_login":
			return integrations.githubLogin(cmd.token);
		case "github_device_start":
			return integrations.githubDeviceStart();
		case "github_device_poll":
			return integrations.githubDevicePoll(cmd.deviceCode);
		case "github_logout":
			return integrations.githubLogout();
		case "github_repos":
			return integrations.repos();
		case "git_clone":
			return integrations.clone(cmd.repo, taskLog(cmd));
		case "projects":
			return integrations.projects();
		case "ssh_key":
			return integrations.sshKey();
		case "ssh_host_save":
			return integrations.saveSshHost(cmd.host);
		case "ssh_host_delete":
			return integrations.deleteSshHost(cmd.hostId);
		case "ssh_test":
			return integrations.sshTest(cmd.hostId, taskLog(cmd));
		case "vercel_login":
			return integrations.vercelLogin(cmd.token);
		case "vercel_logout":
			return integrations.vercelLogout();
		case "ci_watch":
			return integrations.watchProject(cwd, taskLog(cmd));
		case "deploy":
			return integrations.deploy(cmd.target, cwd, cmd.options ?? {}, taskLog(cmd));

		// Git for the project folder (gitops.ts).
		case "git_status":
			return gitops.status(cwd);
		case "git_diff":
			return gitops.diff(cwd, cmd.file, !!cmd.staged);
		case "git_stage":
			await gitops.stage(cwd, cmd.paths ?? "all");
			return gitops.status(cwd);
		case "git_unstage":
			await gitops.unstage(cwd, cmd.paths ?? "all");
			return gitops.status(cwd);
		case "git_discard":
			await gitops.discard(cwd, cmd.paths ?? []);
			return gitops.status(cwd);
		case "git_commit":
			return { commit: await gitops.commit(cwd, String(cmd.message ?? "").trim() || "Update", !!cmd.all) };
		case "git_log":
			return gitops.log(cwd, cmd.limit ?? 40);
		case "git_branches":
			return gitops.branches(cwd);
		case "git_checkout":
			await gitops.checkout(cwd, cmd.branch, !!cmd.create);
			return gitops.status(cwd);
		case "git_pull":
			await gitops.pull(cwd, taskLog(cmd));
			return gitops.status(cwd);
		case "git_push":
			await gitops.push(cwd, taskLog(cmd));
			return gitops.status(cwd);
		case "github_pr_create": {
			const st = await gitops.status(cwd);
			const slug = st.repo ? gitops.githubSlug(st.remote) : null;
			if (!st.repo || !slug) throw new Error("This folder has no GitHub remote");
			if (st.ahead > 0 || !st.upstream) await gitops.push(cwd, () => {});
			const repo = await integrations.githubApi(`/repos/${slug}`);
			const pr = await integrations.githubApi(`/repos/${slug}/pulls`, {
				method: "POST",
				body: JSON.stringify({ title: cmd.title, body: cmd.body ?? "", head: st.branch, base: cmd.base || repo.default_branch }),
			});
			return { url: pr.html_url, number: pr.number };
		}
		case "github_issues": {
			const st = await gitops.status(cwd);
			const slug = cmd.repo ?? (st.repo ? gitops.githubSlug(st.remote) : null);
			if (!slug) throw new Error("This folder has no GitHub remote");
			const list = await integrations.githubApi(`/repos/${slug}/issues?state=${cmd.state ?? "open"}&per_page=50`);
			return {
				repo: slug,
				issues: (list as any[]).map((i) => ({
					number: i.number,
					title: i.title,
					body: i.body ?? "",
					url: i.html_url,
					author: i.user?.login,
					labels: (i.labels ?? []).map((l: any) => l.name),
					comments: i.comments,
					isPr: !!i.pull_request,
					updatedAt: Date.parse(i.updated_at),
				})),
			};
		}

		// Checkpoints (checkpoints.ts).
		case "checkpoints":
			return checkpoints.list(cwd);
		case "checkpoint_create":
			return checkpoints.snapshot(cwd, cmd.label || "Manual checkpoint");
		case "checkpoint_diff":
			return checkpoints.diff(cwd, cmd.checkpoint, cmd.file);
		case "checkpoint_restore":
			if (s.isStreaming) throw new Error("Stop the agent before restoring");
			return checkpoints.restore(cwd, cmd.checkpoint);

		// Project tools (workbench.ts).
		case "search":
			return search(cwd, String(cmd.query ?? ""), { regex: !!cmd.regex, caseSensitive: !!cmd.caseSensitive, glob: cmd.glob });
		case "db_tables":
			return dbTables(cmd.path);
		case "db_query":
			return dbQuery(cmd.path, String(cmd.sql ?? ""), cmd.limit ?? 200);
		case "tests_detect":
			return detectTests(cwd);
		case "tunnel_start":
			return {
				url: await tunnels.start(Number(cmd.port), (u) => send({ type: "tunnel", ...u })),
			};
		case "tunnel_stop":
			tunnels.stop(Number(cmd.port));
			return tunnels.list();
		case "tunnels":
			return tunnels.list();

		// Services started by the agent (services.ts).
		case "services":
			return { services: services.list(20), running: services.runningCount() };
		case "service_start":
			return services.start(String(cmd.name ?? ""), String(cmd.command ?? ""), cmd.cwd ? String(cmd.cwd) : undefined).info;
		case "service_stop": {
			const info = await services.stop(String(cmd.name ?? ""));
			return { services: services.list(20), running: services.runningCount(), stopped: info?.name ?? null };
		}
		case "service_stop_all": {
			const n = await services.stopAll();
			return { services: services.list(20), running: services.runningCount(), count: n };
		}
		case "service_logs":
			return { log: services.logs(String(cmd.name ?? ""), Number(cmd.lines ?? 80) || 80) };
		case "service_remove":
			return { removed: services.remove(String(cmd.name ?? "")), services: services.list(20), running: services.runningCount() };
		case "usage":
			return usageSummary(join(agentDir, "sessions"), cmd.days ?? 30);

		// Subagents (subagents.ts).
		case "agents": {
			const models = (await modelRuntime.getAvailable(cmd.provider)).map(modelInfo);
			return {
				agents: subagents.list(cwd),
				dir: join(agentDir, "agents"),
				providers: await providers(),
				models,
				// «Как в системе»: пустые model/thinking у агента = эти значения.
				defaults: {
					model: session?.model && session.model.provider !== "unknown" ? `${session.model.provider}/${session.model.id}` : null,
					thinking: session?.thinkingLevel ?? null,
					thinkingLevels: session?.getAvailableThinkingLevels() ?? [],
				},
				log: subagents.log(60),
			};
		}
		case "agent_read":
			return subagents.read(cwd, String(cmd.path ?? ""));
		case "agent_save":
			return subagents.save(cwd, cmd as any);
		case "agent_delete":
			return { agents: subagents.remove(cwd, String(cmd.path ?? "")) };
		case "agents_restore":
			return { agents: subagents.restore(cwd) };
		case "subagent_log":
			return subagents.log(cmd.lines ?? 200);

		// Prompt templates: slash commands pi expands.
		case "templates":
			return templates.list();
		case "template_save": {
			const name = templates.save(cmd.name, cmd.description ?? "", cmd.body ?? "", cmd.argumentHint);
			await s.reload();
			return { name, templates: templates.list() };
		}
		case "template_delete":
			templates.remove(cmd.name);
			await s.reload();
			return templates.list();
		case "slash_commands":
			return {
				templates: templates.list().map((t) => ({ name: t.name, description: t.description, hint: t.argumentHint })),
				skills: skills.list().map((k) => ({ name: `skill:${k.name}`, description: k.description, hint: null })),
			};

		// Background runs, queue and schedules (runs.ts).
		case "runs":
			return runner.summary();
		case "run_enqueue":
			checkBudget();
			return runner.enqueue(String(cmd.prompt ?? ""), cwd, cmd.title);
		case "run_cancel":
			await runner.cancel(cmd.runId);
			return runner.summary();
		case "runs_clear":
			runner.clearFinished();
			return runner.summary();
		case "runs_concurrency":
			runner.setConcurrency(cmd.n);
			return runner.summary();
		case "schedule_save":
			runner.saveSchedule({ ...cmd.schedule, cwd: cmd.schedule?.cwd || cwd });
			return runner.summary();
		case "schedule_delete":
			runner.deleteSchedule(cmd.scheduleId);
			return runner.summary();
		case "schedule_run":
			runner.runScheduleNow(cmd.scheduleId);
			return runner.summary();

		// MCP servers (mcp.ts). Tools refresh on the next session rebuild.
		case "mcp_servers":
			return mcp.summary();
		case "mcp_save": {
			const out = await mcp.upsert(cmd.server ?? {});
			if (!s.isStreaming) await reopenSession();
			return out;
		}
		case "mcp_delete": {
			const out = await mcp.remove(cmd.serverId);
			if (!s.isStreaming) await reopenSession();
			return out;
		}

		// Backups.
		case "backup_create":
			return createBackup(!!cmd.includeWorkspace);
		case "backup_restore":
			return restoreBackup(cmd.path);

		// Linux container (container.ts).
		// Control panel and the ECPA proxy it (with the checkpoint cleaner) owns.
		case "proxy_status":
			return proxyStatus();
		case "proxy_secrets":
			return proxySecrets();
		case "proxy_start":
			return proxyStart();
		case "ag_start":
			return { ...(await agAction("start")), status: await proxyStatus() };
		case "ag_stop":
			return { ...(await agAction("stop")), status: await proxyStatus() };
		case "ag_update_check":
			return agUpdateCheck(cmd.channel ? String(cmd.channel) : undefined);
		case "ag_update_install":
			return agUpdateInstall(String(cmd.channel ?? "stable"), cmd.tag ? String(cmd.tag) : undefined);
		case "proxy_stop": {
			const r = await shellRun(
				"sh /usr/local/bin/cp-stop 2>&1; sh /usr/local/bin/ecpa-stop 2>&1; " +
					"sh /usr/local/bin/ag-stop 2>/dev/null || pkill -f '^/usr/local/bin/antigravity-server' 2>/dev/null; true",
				60000,
			);
			// The session only exists to keep the panel alive; ending it cleans up.
			panelSession?.kill();
			panelSession = null;
			return { ...(await proxyStatus()), ok: true, output: r.output };
		}
		case "kit_install":
			return kitInstall(String(cmd.dir ?? ""));
		case "container_status":
			return container.status(settingsManager.getShellPath());
		case "container_install": {
			await container.install(cmd.distro as Distro, taskLog(cmd), integrations.settings.dns);
			// On by default once installed, unless the user turned it off before.
			if (integrations.settings.containerShell !== false) {
				settingsManager.setShellPath(container.shellPath);
				await settingsManager.flush();
				await reopenSession().catch(() => {});
			}
			return container.status(settingsManager.getShellPath());
		}
		case "container_remove":
			if (settingsManager.getShellPath() === container.shellPath) settingsManager.setShellPath(undefined);
			container.remove();
			await reopenSession();
			return container.status(settingsManager.getShellPath());
		case "container_enable":
			if (cmd.on && !container.status(undefined).installed) throw new Error("Install the container first");
			settingsManager.setShellPath(cmd.on ? container.shellPath : undefined);
			integrations.updateSettings({ containerShell: !!cmd.on });
			await settingsManager.flush();
			await reopenSession();
			return container.status(settingsManager.getShellPath());

		// App settings: DNS, search keys, approvals, fallbacks, budget.
		case "settings_get":
			return integrations.publicSettings();
		case "settings_set": {
			const out = integrations.updateSettings(cmd.settings ?? {});
			container.setNameservers(integrations.settings.dns);
			guard.mode = integrations.settings.approvalMode ?? "ask_risky";
			return out;
		}

		// Agent skills (skills.ts). pi rescans them on reload.
		case "skills_list":
			return skills.list();
		case "skills_search":
			return skills.search(cmd.query ?? "");
		case "skills_browse":
			return skills.browse(cmd.spec);
		case "skills_install": {
			const added = await skills.install(cmd.spec, taskLog(cmd));
			await s.reload();
			return added;
		}
		case "skills_remove":
			skills.remove(cmd.path);
			await s.reload();
			return skills.list();

		default:
			throw new Error(`Unknown command: ${cmd.type}`);
	}
}

/** Streams a long command's output to the app as `task` records. */
function taskLog(cmd: Command): Log {
	const taskId = cmd.taskId ?? cmd.id;
	const log: Log = (line: string) => send({ type: "task", taskId, line });
	log.ci = (ci) => send({ type: "task", taskId, ci });
	return log;
}

async function dispatch(line: string) {
	let cmd: Command;
	try {
		cmd = JSON.parse(line);
	} catch (e) {
		send({ type: "response", ok: false, error: `Bad JSON: ${(e as Error).message}` });
		return;
	}
	// The app's reply to a `webview_request`: settled first, never queued behind a running prompt.
	if (cmd.type === "webview_result") {
		const requestId = Number(cmd.requestId);
		const pending = pendingWebView.get(requestId);
		if (!pending) {
			send({ type: "response", id: cmd.id, ok: true, data: null });
			return;
		}
		searchLog(`webview: result request=${requestId} ok=${cmd.error ? "false" : "true"} elapsedMs=${Date.now() - pending.startedAt}`);
		if (typeof cmd.error === "string" && cmd.error) pending.reject(new Error(cmd.error));
		else pending.resolve(typeof cmd.value === "string" ? cmd.value : JSON.stringify(cmd.value ?? null));
		send({ type: "response", id: cmd.id, ok: true, data: null });
		return;
	}
	try {
		const data = await handle(cmd);
		send({ type: "response", id: cmd.id, ok: true, data });
	} catch (e) {
		send({ type: "response", id: cmd.id, ok: false, error: String((e as Error)?.message ?? e) });
	}
}

// ---------------------------------------------------------------------------
// Startup

async function main() {
	mkdirSync(agentDir, { recursive: true });
	mkdirSync(workspace, { recursive: true });
	mkdirSync(stateDir, { recursive: true });
	ensureAgentsFile();

	// Route every lookup through DNS-over-HTTPS (configurable in settings).
	installDohLookup();
	integrations = new Integrations(agentDir, workspace);
	guard.mode = integrations.settings.approvalMode ?? "ask_risky";
	const bundled = fileURLToPath(new URL(".", import.meta.url));
	// Subagents spawn `pi -p`; point them at the bundle we ship instead of guessing.
	const bundledCli = join(bundled, "node_modules", "@earendil-works", "pi-coding-agent", "dist", "cli.js");
	if (!process.env.PI_CLI_PATH && existsSync(bundledCli)) process.env.PI_CLI_PATH = bundledCli;
	skills = new Skills(agentDir, join(bundled, "skills"), () => process.env.GITHUB_TOKEN);
	skills.seed();
	subagents = new Subagents(agentDir, join(bundled, "agents"), join(bundled, "extensions"), stateDir);
	subagents.seed();
	templates = new Templates(agentDir);
	templates.seed(join(stateDir, "seeded-templates.json"));
	checkpoints = new Checkpoints(join(stateDir, "checkpoints"));
	container = new Container(process.env.ANDROPI_FILES ?? join(agentDir, "..", "..", ".."));
	mcp = new Mcp(join(stateDir, "mcp.json"), () => send({ type: "mcp", servers: mcp.summary() }));
	modelRuntime = await ModelRuntime.create();
	settingsManager = SettingsManager.create(workspace, agentDir);
	// Linux container is the agent's shell by default once installed.
	if (
		container.status(undefined).installed &&
		integrations.settings.containerShell !== false &&
		settingsManager.getShellPath() !== container.shellPath
	) {
		settingsManager.setShellPath(container.shellPath);
		await settingsManager.flush();
	}
	await openSession(SessionManager.continueRecent(workspace));
	await applyCompaction().catch((e) => log("compaction:", e));
	runner = new Runner(join(stateDir, "runs.json"), backgroundSession, send, (p) => integrations.githubApi(p));
	// Autostart the panel like the container's login hook does — but owned by
	// the app, so it no longer depends on a terminal tab being open. Nothing
	// happens until the container and the kit are installed.
	void autoStartPanel();

	// Starter skills and MCP connections come up in the background; the chat
	// session is rebuilt afterwards (when idle) so it sees them.
	void Promise.allSettled([skills.installStarter((line) => log("skills:", line)), mcp.connectAll()]).then(() => {
		if (session && !session.isStreaming) return reopenSession().catch(() => {});
	});

	// Split on LF only; readline would also split on U+2028/U+2029.
	let buffer = "";
	process.stdin.setEncoding("utf8");
	process.stdin.on("data", (chunk: string) => {
		buffer += chunk;
		let nl: number;
		while ((nl = buffer.indexOf("\n")) >= 0) {
			const line = buffer.slice(0, nl).replace(/\r$/, "");
			buffer = buffer.slice(nl + 1);
			if (line.trim()) void dispatch(line);
		}
	});
	process.stdin.on("end", () => {
		tunnels.stopAll();
		runner.dispose();
		void mcp.dispose();
		session?.dispose();
		process.exit(0);
	});

	send({ type: "ready", version: VERSION });
}

main().catch((e) => {
	log("fatal:", e?.stack ?? e);
	send({ type: "fatal", message: String(e?.message ?? e) });
	process.exit(1);
});
