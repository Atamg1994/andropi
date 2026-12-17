/**
 * Subagents (https://.../pi subagent extension): the extension that spawns a
 * separate pi process, plus the agent definitions it reads.
 *
 * - the bundled extension is copied into <agentDir>/extensions once and never
 *   overwritten afterwards (the user may edit it);
 * - the bundled agent definitions (scout, reviewer, worker) are copied into
 *   <agentDir>/agents when missing, so they can be edited like any other;
 * - agents are plain markdown with frontmatter:
 *     ---
 *     name: scout
 *     description: ...
 *     tools: read, grep, find, ls
 *     model: provider/id
 *     thinking: high
 *     ---
 *     instructions...
 *   pi reads <agentDir>/agents/*.md (user) and <cwd>/.pi/agents/*.md (project);
 *   the project copy wins on a name clash. Both are re-read on every call, so
 *   saving a file is enough — no restart.
 */

import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join, resolve, sep } from "node:path";

export type AgentScope = "user" | "project";

export interface AgentInfo {
	name: string;
	file: string;
	path: string;
	scope: AgentScope;
	/** Shipped with the app and still marked as ours. */
	builtin: boolean;
	description: string;
	/** null means "all tools". */
	tools: string[] | null;
	model: string | null;
	thinking: string | null;
	instructions: string;
	/** A file with the same agent name in the other scope wins over this one. */
	shadowed: boolean;
}

const BUILTIN_MARK = /^andropi:\s*builtin\s*$/m;
const SUBAGENT_LOG = "subagent.log";

function userDir(agentDir: string) {
	return join(agentDir, "agents");
}

function projectDir(cwd: string) {
	return join(cwd, ".pi", "agents");
}

function strip(value: string) {
	const v = value.trim();
	if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) return v.slice(1, -1);
	return v;
}

/** Same shape the extension accepts: a comma/space separated list, or "all". */
function parseTools(value: string | undefined): string[] | null {
	if (!value) return null;
	const raw = strip(value).replace(/^\[|\]$/g, "");
	const list = raw
		.split(/[,\s]+/)
		.map((t) => t.trim())
		.filter(Boolean);
	if (!list.length || list.includes("all")) return null;
	return list;
}

function splitFrontmatter(text: string): { fields: Record<string, string>; body: string } {
	const lines = text.replace(/\r\n/g, "\n").split("\n");
	if (lines[0]?.trim() !== "---") return { fields: {}, body: text.trim() };
	const fields: Record<string, string> = {};
	let i = 1;
	for (; i < lines.length; i++) {
		const line = lines[i];
		if (line.trim() === "---") break;
		if (!line.trim() || line.trimStart().startsWith("#")) continue;
		const at = line.indexOf(":");
		if (at < 0) continue;
		fields[line.slice(0, at).trim().toLowerCase()] = line.slice(at + 1).trim();
	}
	return { fields, body: lines.slice(i + 1).join("\n").trim() };
}

function readAgent(path: string, scope: AgentScope): AgentInfo | null {
	let text: string;
	try {
		if (!statSync(path).isFile()) return null;
		text = readFileSync(path, "utf8");
	} catch {
		return null;
	}
	const { fields, body } = splitFrontmatter(text);
	const file = basename(path);
	const name = strip(fields.name ?? "") || file.replace(/\.md$/i, "");
	if (!name) return null;
	return {
		name,
		file,
		path,
		scope,
		builtin: BUILTIN_MARK.test(text),
		description: strip(fields.description ?? ""),
		tools: parseTools(fields.tools),
		model: fields.model ? strip(fields.model) : null,
		thinking: fields.thinking ? strip(fields.thinking) : null,
		instructions: body,
		shadowed: false,
	};
}

function scan(dir: string, scope: AgentScope): AgentInfo[] {
	if (!existsSync(dir)) return [];
	const out: AgentInfo[] = [];
	for (const entry of readdirSync(dir)) {
		if (!entry.toLowerCase().endsWith(".md")) continue;
		const info = readAgent(join(dir, entry), scope);
		if (info) out.push(info);
	}
	return out.sort((a, b) => a.name.localeCompare(b.name));
}

/** Guard: only files inside the two agent folders may be edited or deleted. */
function assertAgentPath(cwd: string, agentDir: string, path: string) {
	const full = resolve(path);
	const roots = [resolve(userDir(agentDir)), resolve(projectDir(cwd))];
	if (!roots.some((root) => full === root || full.startsWith(root + sep))) {
		throw new Error("Not an agent file");
	}
	return full;
}

function slug(name: string) {
	const s = name
		.trim()
		.toLowerCase()
		.replace(/[^\p{L}\p{N}._-]+/gu, "-")
		.replace(/^-+|-+$/g, "");
	if (!s) throw new Error("Agent needs a name");
	return s;
}

/** Frontmatter the extension understands, plus our builtin mark. */
function render(fields: { name: string; description: string; tools?: string | null; model?: string | null; thinking?: string | null; builtin?: boolean }, instructions: string) {
	const out = ["---", `name: ${fields.name}`, `description: ${fields.description}`];
	if (fields.tools?.length) out.push(`tools: ${fields.tools.join(", ")}`);
	if (fields.model) out.push(`model: ${fields.model}`);
	if (fields.thinking) out.push(`thinking: ${fields.thinking}`);
	if (fields.builtin) out.push("andropi: builtin");
	out.push("---", "", instructions.trim(), "");
	return out.join("\n");
}

export class Subagents {
	private readonly extensionsDir: string;
	private readonly agentsDir: string;
	private readonly seededFile: string;

	constructor(
		private readonly agentDir: string,
		/** Directory with the bundled agent definitions. */
		private readonly bundledAgents: string,
		/** Directory with the bundled extensions (subagent.js). */
		private readonly bundledExtensions: string,
		private readonly stateDir: string,
	) {
		this.extensionsDir = join(agentDir, "extensions");
		this.agentsDir = userDir(agentDir);
		this.seededFile = join(stateDir, "seeded-agents.json");
	}

	/** Put the extension and the default agents in place (first run only). */
	seed() {
		if (existsSync(this.bundledExtensions)) {
			mkdirSync(this.extensionsDir, { recursive: true });
			for (const entry of readdirSync(this.bundledExtensions)) {
				const dest = join(this.extensionsDir, entry);
				// Never overwrite: an edited copy is the user's.
				if (!existsSync(dest)) cpSync(join(this.bundledExtensions, entry), dest, { recursive: true });
			}
		}
		if (!existsSync(this.bundledAgents)) return;
		const seeded: string[] = existsSync(this.seededFile) ? JSON.parse(readFileSync(this.seededFile, "utf8")) : [];
		mkdirSync(this.agentsDir, { recursive: true });
		for (const entry of readdirSync(this.bundledAgents)) {
			if (!entry.toLowerCase().endsWith(".md")) continue;
			const dest = join(this.agentsDir, entry);
			// A deleted default stays deleted, unless the user restores defaults.
			if (existsSync(dest) || seeded.includes(entry)) continue;
			cpSync(join(this.bundledAgents, entry), dest);
			seeded.push(entry);
		}
		writeFileSync(this.seededFile, JSON.stringify(seeded));
	}

	list(cwd: string): AgentInfo[] {
		const project = scan(projectDir(cwd), "project");
		const user = scan(this.agentsDir, "user");
		const projectNames = new Set(project.map((a) => a.name));
		for (const agent of user) if (projectNames.has(agent.name)) agent.shadowed = true;
		return [...project, ...user];
	}

	read(cwd: string, path: string) {
		const full = assertAgentPath(cwd, this.agentDir, path);
		if (!existsSync(full)) throw new Error("Agent file not found");
		return { path: full, text: readFileSync(full, "utf8") };
	}

	save(
		cwd: string,
		input: {
			scope?: AgentScope;
			path?: string;
			name: string;
			description: string;
			tools?: string[] | null;
			model?: string | null;
			thinking?: string | null;
			instructions: string;
			builtin?: boolean;
		},
	) {
		const name = input.name.trim();
		if (!name) throw new Error("Agent needs a name");
		if (!input.description.trim()) throw new Error("Agent needs a description");
		let dest: string;
		if (input.path) {
			dest = assertAgentPath(cwd, this.agentDir, input.path);
		} else {
			const dir = input.scope === "project" ? projectDir(cwd) : this.agentsDir;
			mkdirSync(dir, { recursive: true });
			dest = join(dir, `${slug(name)}.md`);
		}
		writeFileSync(
			dest,
			render(
				{
					name,
					description: input.description.trim(),
					tools: input.tools ?? null,
					model: input.model ?? null,
					thinking: input.thinking ?? null,
					builtin: !!input.builtin,
				},
				input.instructions ?? "",
			),
		);
		return { path: dest, agents: this.list(cwd) };
	}

	remove(cwd: string, path: string) {
		const full = assertAgentPath(cwd, this.agentDir, path);
		if (!existsSync(full)) throw new Error("Agent file not found");
		rmSync(full, { force: true });
		return this.list(cwd);
	}

	/** Overwrite every bundled default with the shipped version. */
	restore(cwd: string) {
		if (!existsSync(this.bundledAgents)) return this.list(cwd);
		mkdirSync(this.agentsDir, { recursive: true });
		const seeded: string[] = [];
		for (const entry of readdirSync(this.bundledAgents)) {
			if (!entry.toLowerCase().endsWith(".md")) continue;
			cpSync(join(this.bundledAgents, entry), join(this.agentsDir, entry));
			seeded.push(entry);
		}
		writeFileSync(this.seededFile, JSON.stringify(seeded));
		return this.list(cwd);
	}

	/** Last lines of the subagent journal. */
	log(lines = 200) {
		const path = join(this.stateDir, SUBAGENT_LOG);
		if (!existsSync(path)) return { path, lines: [] as string[] };
		const all = readFileSync(path, "utf8").replace(/\r\n/g, "\n").split("\n");
		return { path, lines: all.slice(-Math.max(1, lines)) };
	}
}
