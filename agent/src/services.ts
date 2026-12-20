/**
 * Long-running commands the agent starts: dev servers, bots, watchers.
 *
 * `box -c ...` runs proot with --kill-on-exit, so whatever a normal bash tool
 * call starts dies the moment that call returns — `nohup ... &` does not help.
 * A service instead lives in its own proot session: the session stays open for
 * exactly as long as the command runs, and that is what keeps it alive after
 * the turn, and even after the app is closed (the child is detached).
 *
 * Every service is written to <stateDir>/services.json, which is what the
 * app's dispatcher screen lists, so the user can see what the agent left
 * running and stop it.
 */

import { spawn, type ChildProcess } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Type } from "typebox";

export interface ServiceInfo {
	name: string;
	command: string;
	cwd: string;
	log: string;
	pid: number;
	running: boolean;
	startedAt: number;
	exitedAt?: number;
	exitCode?: number | null;
	uptimeSec: number;
	tail: string;
}

type Rec = {
	name: string;
	command: string;
	cwd: string;
	log: string;
	pid: number;
	startedAt: number;
	exitedAt?: number;
	exitCode?: number | null;
};

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

function alive(pid: number): boolean {
	if (!pid || pid <= 0) return false;
	try {
		process.kill(pid, 0);
		return true;
	} catch (e: any) {
		return e?.code === "EPERM";
	}
}

const text = (t: string) => ({ content: [{ type: "text" as const, text: t }], details: undefined });

function tail(file: string, lines: number): string {
	try {
		if (!existsSync(file)) return "";
		const buf = readFileSync(file);
		const body = buf.subarray(Math.max(0, buf.length - 65536)).toString("utf8");
		const rows = body.split("\n");
		if (rows.length && rows[rows.length - 1] === "") rows.pop();
		return rows.slice(-Math.max(1, lines)).join("\n");
	} catch {
		return "";
	}
}

export class Services {
	private records: Rec[] = [];
	private live = new Map<string, ChildProcess>();
	private file: string;
	private logDir: string;

	constructor(
		private shell: () => string,
		private stateDir: string,
		private defaultCwd: () => string,
	) {
		this.file = join(stateDir, "services.json");
		this.logDir = join(stateDir, "logs");
		this.load();
	}

	private load() {
		try {
			const raw = JSON.parse(readFileSync(this.file, "utf8"));
			const list = Array.isArray(raw) ? raw : Array.isArray(raw?.services) ? raw.services : [];
			this.records = list.filter((r: any) => r && typeof r.name === "string" && typeof r.command === "string");
		} catch {
			this.records = [];
		}
	}

	private save() {
		try {
			mkdirSync(this.stateDir, { recursive: true });
			writeFileSync(this.file, JSON.stringify({ services: this.records }, null, 2));
		} catch {}
	}

	private cleanName(raw: string): string {
		return raw
			.trim()
			.toLowerCase()
			.replace(/[^a-z0-9._-]+/g, "-")
			.replace(/^[-.]+|[-.]+$/g, "")
			.slice(0, 40);
	}

	/** "python3 -m http.server 8080" -> "python3" */
	private nameFrom(command: string): string {
		const word = command.trim().split(/\s+/)[0] ?? "";
		return this.cleanName(word.split("/").pop() ?? "") || "service";
	}

	private isRunning(rec: Rec): boolean {
		const child = this.live.get(rec.name);
		if (child) return child.exitCode === null && !child.killed;
		return alive(rec.pid);
	}

	private info(rec: Rec, lines = 12): ServiceInfo {
		const running = this.isRunning(rec);
		return {
			name: rec.name,
			command: rec.command,
			cwd: rec.cwd,
			log: rec.log,
			pid: rec.pid,
			running,
			startedAt: rec.startedAt,
			exitedAt: rec.exitedAt,
			exitCode: rec.exitCode,
			uptimeSec: running ? Math.max(0, Math.round((Date.now() - rec.startedAt) / 1000)) : 0,
			tail: tail(rec.log, lines),
		};
	}

	list(lines = 12): ServiceInfo[] {
		return this.records.map((r) => this.info(r, lines));
	}

	runningCount(): number {
		return this.records.filter((r) => this.isRunning(r)).length;
	}

	start(name: string, command: string, cwd?: string): { info: ServiceInfo; already: boolean } {
		const cmd = command.trim();
		if (!cmd) throw new Error("Пустая команда");
		const clean = this.cleanName(name) || this.nameFrom(cmd);
		if (!clean) throw new Error("Не получилось придумать имя сервису");
		const old = this.records.find((r) => r.name === clean);
		if (old && this.isRunning(old)) return { info: this.info(old), already: true };

		mkdirSync(this.logDir, { recursive: true });
		const log = join(this.logDir, `${clean}.log`);
		const dir = (cwd ?? "").trim() || this.defaultCwd();
		// The command goes through an environment variable, so its quotes and
		// newlines need no escaping. `exec` makes the session end with it.
		const script = `exec >>"$SVC_LOG" 2>&1
echo "=== $SVC_NAME: started $(date '+%Y-%m-%d %H:%M:%S') ==="
cd "$SVC_CWD" 2>/dev/null || true
exec /bin/sh -c "$SVC_CMD"
`;
		const child = spawn(this.shell(), ["-c", script], {
			cwd: existsSync(dir) ? dir : undefined,
			env: { ...process.env, SVC_NAME: clean, SVC_CMD: cmd, SVC_LOG: log, SVC_CWD: dir },
			stdio: "ignore",
			detached: true,
		});
		const pid = child.pid;
		if (!pid) throw new Error("Не удалось запустить сессию контейнера");
		const rec: Rec = { name: clean, command: cmd, cwd: dir, log, pid, startedAt: Date.now() };
		this.records = [...this.records.filter((r) => r.name !== clean), rec];
		this.live.set(clean, child);
		child.once("exit", (code, signal) => {
			const r = this.records.find((x) => x.name === clean);
			if (r) {
				r.exitedAt = Date.now();
				r.exitCode = code;
			}
			if (this.live.get(clean) === child) this.live.delete(clean);
			this.save();
			try {
				appendFileSync(log, `=== ${clean}: finished (${signal ?? code ?? 0}) ===\n`);
			} catch {}
		});
		child.once("error", () => {
			if (this.live.get(clean) === child) this.live.delete(clean);
			const r = this.records.find((x) => x.name === clean);
			if (r) {
				r.exitedAt = Date.now();
				r.exitCode = -1;
			}
			this.save();
		});
		child.unref();
		this.save();
		return { info: this.info(rec), already: false };
	}

	private async killTree(pid: number): Promise<boolean> {
		const signal = (sig: NodeJS.Signals) => {
			// Detached children lead their own process group: signal the whole group,
			// then the leader alone in case the group id was taken over.
			try {
				process.kill(-pid, sig);
			} catch {}
			try {
				process.kill(pid, sig);
			} catch {}
		};
		const wait = async (ms: number) => {
			const end = Date.now() + ms;
			while (Date.now() < end) {
				if (!alive(pid)) return true;
				await sleep(150);
			}
			return !alive(pid);
		};
		signal("SIGTERM");
		if (await wait(4000)) return true;
		signal("SIGKILL");
		return wait(1500);
	}

	async stop(name: string): Promise<ServiceInfo | null> {
		const rec = this.records.find((r) => r.name === name);
		if (!rec) return null;
		if (this.isRunning(rec)) {
			await this.killTree(rec.pid);
			const r = this.records.find((x) => x.name === name);
			if (r && !r.exitedAt) r.exitedAt = Date.now();
			this.save();
		}
		const now = this.records.find((r) => r.name === name);
		return now ? this.info(now) : null;
	}

	async stopAll(): Promise<number> {
		let n = 0;
		for (const rec of [...this.records]) {
			if (!this.isRunning(rec)) continue;
			await this.stop(rec.name);
			n++;
		}
		return n;
	}

	/** Drops a stopped service from the list (running ones must be stopped first). */
	remove(name: string): boolean {
		const rec = this.records.find((r) => r.name === name);
		if (!rec) return false;
		if (this.isRunning(rec)) return false;
		this.records = this.records.filter((r) => r.name !== name);
		this.save();
		return true;
	}

	logs(name: string, lines = 60): string {
		const rec = this.records.find((r) => r.name === name);
		if (!rec) return "";
		return tail(rec.log, lines);
	}

	/** The agent tool: one entry point for start/list/stop/logs. */
	tool() {
		// pi calls execute() without a receiver, so `this` is not the instance there.
		const self = this;
		return {
			name: "service",
			label: "Service",
			description:
				"Start and manage long-running commands that must keep running after the turn ends: dev servers, bots, watchers, daemons. A plain bash call cannot do that — `box -c` runs the container with --kill-on-exit, so anything started there (even with `nohup ... &`) dies as soon as the call returns. A service runs in its own container session instead, survives the turn and the app being closed, and shows up in the app's dispatcher screen where the user can stop it. Run the command in the foreground inside the service (do not add `&` or `nohup`).",
			promptSnippet: "service: start/list/stop long-running commands (servers, bots) that survive the turn",
			promptGuidelines: [
				"Use the service tool for anything that must keep running after the turn: dev servers, bots, watchers, daemons. `nohup ... &` in the bash tool does not survive — the container session is killed when the command returns.",
				"Give the service a short name (web, bot, api) and pass the command as it would run in the foreground; add `cwd` when it is not the project folder.",
				"Use action=list to see what is still running, action=logs to read output, action=stop to stop one.",
			],
			parameters: Type.Object({
				action: Type.Union([Type.Literal("start"), Type.Literal("list"), Type.Literal("stop"), Type.Literal("logs")]),
				name: Type.Optional(Type.String({ description: "Short service name, e.g. web or bot" })),
				command: Type.Optional(Type.String({ description: "Command to run (action=start), foreground, no & or nohup" })),
				cwd: Type.Optional(Type.String({ description: "Folder to run in (action=start, default: project folder)" })),
				lines: Type.Optional(Type.Number({ description: "Log lines to return (action=logs, default 60)" })),
			}),
			async execute(_id: string, params: any) {
				const action = String(params?.action ?? "list");
				try {
					if (action === "start") {
						const r = self.start(String(params?.name ?? ""), String(params?.command ?? ""), params?.cwd ? String(params.cwd) : undefined);
						if (r.already) {
							return text(`«${r.info.name}» already runs (pid ${r.info.pid}, up ${r.info.uptimeSec}s). Use action=stop first to restart it.`);
						}
						await sleep(600);
						const now = self.records.find((x) => x.name === r.info.name);
						const info = now ? self.info(now, 20) : r.info;
						return text(
							`Started «${info.name}» (pid ${info.pid}) in ${info.cwd}.\n` +
								`It keeps running after the turn; the user can stop it in the app's dispatcher.\n` +
								`Log: ${info.log}\n` +
								(info.running ? "" : `It already exited (code ${info.exitCode ?? "?"}).\n`) +
								(info.tail ? `\n--- output ---\n${info.tail}` : ""),
						);
					}
					if (action === "stop") {
						const name = String(params?.name ?? "").trim();
						if (!name) return text("Нужно имя: action=stop, name=web");
						const info = await self.stop(self.cleanName(name) || name);
						if (!info) return text(`Нет сервиса «${name}».`);
						return text(`Stopped «${info.name}»${info.running ? " — still alive, try again" : ""}.`);
					}
					if (action === "logs") {
						const name = String(params?.name ?? "").trim();
						const lines = Math.min(Math.max(Number(params?.lines ?? 60) || 60, 1), 400);
						const rec = self.records.find((r) => r.name === (self.cleanName(name) || name));
						if (!rec) return text(`Нет сервиса «${name}».`);
						const body = self.logs(rec.name, lines);
						const st = self.isRunning(rec) ? `running, pid ${rec.pid}` : `stopped (code ${rec.exitCode ?? "?"})`;
						return text(`«${rec.name}» — ${st}\n${body || "(no output yet)"}`);
					}
					const list = self.list(20);
					if (!list.length) return text("No services yet. Use action=start with name and command.");
					const rows = list.map((s) => {
						const state = s.running ? `running ${s.uptimeSec}s pid ${s.pid}` : `stopped (code ${s.exitCode ?? "?"})`;
						return `- ${s.name} [${state}] ${s.command}${s.tail ? `\n  last: ${s.tail.split("\n").slice(-3).join("\n  ")}` : ""}`;
					});
					return text(`Services:\n${rows.join("\n")}`);
				} catch (e: any) {
					return text(`service: ${String(e?.message ?? e)}`);
				}
			},
		};
	}
}
