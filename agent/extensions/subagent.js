/**
 * subagent.js — субагенты для pi (AndroPI).
 *
 * Кладётся в ~/.pi/agent/extensions/subagent.js (или extensions/subagent/index.js).
 * Даёт главному агенту инструмент `subagent` и команду `/subagent`.
 *
 * Как работает: каждый субагент — ОТДЕЛЬНЫЙ процесс `pi -p --no-session`,
 * поэтому у него свой контекст и своя история. Главный агент получает только
 * итоговый отчёт, а не весь лог поисков. Внутри субагента расширение молчит
 * (env PI_SUBAGENT=1), так что вложенные субагенты не размножаются.
 *
 * Описание агентов: ~/.pi/agent/agents/*.md и <проект>/.pi/agents/*.md
 * Формат файла:
 *   ---
 *   name: scout
 *   description: Быстрый поиск по проекту
 *   tools: read,grep,find,ls
 *   model: (необязательно)
 *   thinking: low        (необязательно: off|minimal|low|medium|high)
 *   ---
 *   Инструкции агента.
 */

export default function (pi) {
  // Защита от рекурсии: внутри субагента ничего не регистрируем.
  if (process.env.PI_SUBAGENT === "1") return;

  const fs = process.getBuiltinModule("node:fs");
  const path = process.getBuiltinModule("node:path");
  const os = process.getBuiltinModule("node:os");
  const { spawn } = process.getBuiltinModule("node:child_process");

  const ENV = process.env || {};
  const AGENT_DIR =
    ENV.PI_AGENT_DIR && ENV.PI_AGENT_DIR.trim()
      ? ENV.PI_AGENT_DIR.trim()
      : path.join(os.homedir(), ".pi", "agent");
  const TIMEOUT_MS = Number(ENV.PI_SUBAGENT_TIMEOUT_MS || 300000) || 300000;
  const MAX_PARALLEL = Number(ENV.PI_SUBAGENT_MAX_PARALLEL || 4) || 4;

  const LOG_FILE = path.join(AGENT_DIR, "andropi", "subagent.log");

  /** Журнал на диск: иначе расширение «молчит» и причину сбоя не видно. */
  function note(line) {
    const stamped = new Date().toISOString() + " " + line;
    try {
      fs.mkdirSync(path.dirname(LOG_FILE), { recursive: true });
      fs.appendFileSync(LOG_FILE, stamped + "\n");
    } catch {}
    if (ENV.PI_SUBAGENT_DEBUG !== "1") return;
    try {
      console.error("[subagent] " + line);
    } catch {}
  }

  function notify(ctx, text, level) {
    try {
      if (ctx && ctx.ui && typeof ctx.ui.notify === "function") {
        ctx.ui.notify(text, level || "info");
        return;
      }
    } catch {}
    note("notify: " + text);
  }

  // --- разбор frontmatter -------------------------------------------------

  function stripQuotes(v) {
    let s = String(v == null ? "" : v).trim();
    if (s.length > 1 && ((s[0] === '"' && s.endsWith('"')) || (s[0] === "'" && s.endsWith("'")))) {
      s = s.slice(1, -1);
    }
    return s;
  }

  function parseFrontmatter(text) {
    const src = String(text || "");
    if (!src.startsWith("---")) return { fields: {}, body: src };
    const end = src.indexOf("\n---", 3);
    if (end === -1) return { fields: {}, body: src };
    const head = src.slice(src.indexOf("\n", 3) + 1, end);
    const bodyStart = src.indexOf("\n", end + 1);
    const body = bodyStart === -1 ? "" : src.slice(bodyStart + 1);
    const fields = {};
    for (const raw of head.split("\n")) {
      const line = raw.trim();
      if (!line || line.startsWith("#")) continue;
      const i = line.indexOf(":");
      if (i < 1) continue;
      const key = line.slice(0, i).trim();
      let value = line.slice(i + 1).trim();
      if (value.startsWith("[") && value.endsWith("]")) {
        value = value
          .slice(1, -1)
          .split(",")
          .map((s) => stripQuotes(s))
          .filter(Boolean)
          .join(",");
      }
      fields[key] = stripQuotes(value);
    }
    return { fields, body };
  }

  function parseTools(value) {
    if (!value) return undefined;
    const list = String(value)
      .split(/[,\s]+/)
      .map((s) => s.trim())
      .filter((s) => s && s !== "all");
    return list.length ? list : undefined;
  }

  // --- встроенные агенты (работают, даже если папки agents/ нет) ----------

  const BUILTIN = [
    {
      name: "scout",
      description: "Быстрый поиск и разбор: где что лежит, как связано. Только чтение.",
      tools: ["read", "grep", "find", "ls"],
      instructions:
        "Ты исследователь кода. Ищи факты и точные пути файлов. Ничего не меняй.\n" +
        "В отчёте: короткие факты, пути:строки, что нашёл и что не нашёл. Без пересказа кода.",
    },
    {
      name: "reviewer",
      description: "Проверяет названные файлы или изменение, ищет ошибки и риски.",
      tools: ["read", "grep", "find", "ls"],
      instructions:
        "Ты ревьюер. Проверь указанное: ошибки, крайние случаи, тихие провалы, несоответствия.\n" +
        "В отчёте: список находок по важности (критично/средне/мелко) с путями:строками. Не правь код.",
    },
    {
      name: "worker",
      description: "Делает конкретную правку в коде и отчитывается.",
      instructions:
        "Ты исполнитель. Сделай ровно поставленную задачу, минимальными правками, в стиле проекта.\n" +
        "В отчёте: какие файлы менял, что именно, как проверить. Если что-то не вышло — скажи прямо.",
    },
  ];

  function loadAgentsFromDir(dir, source) {
    const out = [];
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return out;
    }
    for (const entry of entries) {
      if (!entry.isFile()) continue;
      if (!/\.md$/i.test(entry.name)) continue;
      const file = path.join(dir, entry.name);
      let text = "";
      try {
        text = fs.readFileSync(file, "utf8");
      } catch {
        continue;
      }
      const { fields, body } = parseFrontmatter(text);
      const name = (fields.name || entry.name.replace(/\.md$/i, "")).trim();
      if (!name) continue;
      out.push({
        name,
        description: (fields.description || "").trim(),
        tools: parseTools(fields.tools),
        model: (fields.model || "").trim() || undefined,
        thinking: (fields.thinking || "").trim() || undefined,
        instructions: body.trim(),
        source,
        file,
      });
    }
    return out;
  }

  function discoverAgents(cwd) {
    const found = [];
    const seen = new Set();
    const dirs = [
      [path.join(cwd || process.cwd(), ".pi", "agents"), "project"],
      [path.join(AGENT_DIR, "agents"), "user"],
    ];
    for (const [dir, source] of dirs) {
      for (const agent of loadAgentsFromDir(dir, source)) {
        if (seen.has(agent.name)) continue;
        seen.add(agent.name);
        found.push(agent);
      }
    }
    for (const agent of BUILTIN) {
      if (seen.has(agent.name)) continue;
      seen.add(agent.name);
      found.push(agent);
    }
    return found;
  }

  function findAgent(cwd, name) {
    const wanted = String(name || "").trim().toLowerCase();
    const agents = discoverAgents(cwd);
    if (!wanted) return agents.find((a) => a.name === "scout") || agents[0] || null;
    return agents.find((a) => a.name.toLowerCase() === wanted) || null;
  }

  // --- поиск CLI pi -------------------------------------------------------

  function resolveCli() {
    const rel = path.join("node_modules", "@earendil-works", "pi-coding-agent", "dist", "cli.js");
    const home = os.homedir();
    const candidates = [];
    if (ENV.PI_CLI_PATH && ENV.PI_CLI_PATH.trim()) candidates.push(ENV.PI_CLI_PATH.trim());
    candidates.push(path.join(AGENT_DIR, rel));
    candidates.push(path.join(home, ".pi", "agent", rel));
    // AndroPI: HOME=<files>/home, а пакет pi лежит в <files>/agent/node_modules
    candidates.push(path.join(path.dirname(home), "agent", rel));
    candidates.push(path.join(home, rel));
    candidates.push(path.join(path.dirname(AGENT_DIR), rel));
    for (const candidate of candidates) {
      try {
        if (candidate && fs.existsSync(candidate)) return candidate;
      } catch {}
    }
    // Последний шанс: если сам pi запущен как CLI (обычная установка pi).
    const argv1 = process.argv && process.argv[1];
    if (argv1 && /(^|[\\/])cli\.(js|mjs|cjs|ts)$/i.test(argv1)) {
      try {
        if (fs.existsSync(argv1)) return argv1;
      } catch {}
    }
    return null;
  }

  // --- запуск одного субагента -------------------------------------------

  function runAgent(agent, task, cwd, signal) {
    return new Promise((resolve) => {
      const cli = resolveCli();
      if (!cli) {
        note("CLI pi не найден: проверены PI_CLI_PATH, agentDir, home/.pi/agent, <parent>/agent/node_modules");
        resolve({ ok: false, agent: agent.name, error: "Не найден CLI pi. Задайте PI_CLI_PATH." , text: "" });
        return;
      }
      const args = ["-p", "--no-session"];
      // AndroPI: пусто в агенте = «как в системе» — берём модель и уровень
      // размышления текущего чата (хост кладёт их в окружение).
      const model = agent.model || (ENV.PI_SUBAGENT_MODEL || "").trim();
      const thinking = agent.thinking || (ENV.PI_SUBAGENT_THINKING || "").trim();
      if (model) args.push("--model", model);
      if (thinking) args.push("--thinking", thinking);
      if (agent.tools && agent.tools.length) args.push("--tools", agent.tools.join(","));

      const sys = [];
      if (agent.instructions) sys.push(agent.instructions);
      sys.push(
        "Ты субагент «" + agent.name + "». Работай самостоятельно, вопросов не задавай.\n" +
          "В конце — короткий отчёт списком: что сделал, результат, точные пути файлов, что мешает. До 20 строк."
      );

      let tmpFile = null;
      try {
        tmpFile = path.join(
          os.tmpdir(),
          "pi-subagent-" + Date.now() + "-" + Math.random().toString(36).slice(2, 8) + ".md"
        );
        fs.writeFileSync(tmpFile, sys.join("\n\n"), "utf8");
        args.push("--append-system-prompt", tmpFile);
      } catch (e) {
        note("не смог записать системный промпт: " + (e && e.message));
        tmpFile = null;
      }
      args.push("Task: " + task);
      note("spawn: " + process.execPath + " " + cli + " " + args.slice(0, -1).join(" "));

      let child;
      try {
        child = spawn(process.execPath, [cli, ...args], {
          cwd: cwd || process.cwd(),
          env: { ...ENV, PI_SUBAGENT: "1" },
          stdio: ["ignore", "pipe", "pipe"],
        });
      } catch (e) {
        resolve({ ok: false, agent: agent.name, error: "spawn: " + (e && e.message), text: "" });
        return;
      }

      let stdout = "";
      let stderr = "";
      let settled = false;
      const cleanup = () => {
        try {
          if (tmpFile) fs.unlinkSync(tmpFile);
        } catch {}
      };
      const done = (result) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (signal && typeof signal.removeEventListener === "function") {
          try {
            signal.removeEventListener("abort", onAbort);
          } catch {}
        }
        cleanup();
        resolve(result);
      };
      const kill = () => {
        try {
          child.kill("SIGKILL");
        } catch {}
      };
      const onAbort = () => {
        kill();
        done({ ok: false, agent: agent.name, error: "отменено", text: stdout.trim() });
      };
      if (signal && typeof signal.addEventListener === "function") {
        if (signal.aborted) {
          kill();
          done({ ok: false, agent: agent.name, error: "отменено", text: "" });
          return;
        }
        try {
          signal.addEventListener("abort", onAbort);
        } catch {}
      }
      const timer = setTimeout(() => {
        note("таймаут " + Math.round(TIMEOUT_MS / 1000) + "с — убиваю субагента");
        kill();
        done({
          ok: false,
          agent: agent.name,
          error: "таймаут " + Math.round(TIMEOUT_MS / 1000) + "с",
          text: stdout.trim(),
        });
      }, TIMEOUT_MS);

      if (child.stdout && typeof child.stdout.on === "function") {
        child.stdout.on("data", (chunk) => {
          stdout += String(chunk);
        });
      }
      if (child.stderr && typeof child.stderr.on === "function") {
        child.stderr.on("data", (chunk) => {
          stderr += String(chunk);
        });
      }
      child.on("error", (e) => {
        note("child error: " + (e && e.message));
        done({ ok: false, agent: agent.name, error: "ошибка процесса: " + (e && e.message), text: stdout.trim() });
      });
      child.on("close", (code) => {
        const text = stdout.trim();
        note(
          "child exit code=" + code + " stdout=" + text.length + " stderr=" +
            stderr.trim().split("\n").slice(-3).join(" | ").slice(0, 300)
        );
        if (code === 0 && text) {
          done({ ok: true, agent: agent.name, text });
          return;
        }
        const err = text
          ? "код выхода " + code
          : (stderr.trim().split("\n").slice(-6).join("\n") || "код выхода " + code);
        done({ ok: false, agent: agent.name, error: err, text });
      });
    });
  }

  function formatReport(agent, result) {
    const head = "🐣 субагент " + result.agent + " (" + agent.description.split(".")[0] + ")";
    if (result.ok) return "✅ " + head + "\n\n" + result.text;
    const body = result.text ? result.text + "\n\n" : "";
    return "⚠️ " + head + " — " + result.error + "\n\n" + body;
  }

  async function executeOne(cwd, agentName, task, signal) {
    const agent = findAgent(cwd, agentName);
    note("executeOne agent=" + (agent ? agent.name : agentName) + " cli=" + (resolveCli() || "НЕ НАЙДЕН"));
    if (!agent) {
      const names = discoverAgents(cwd).map((a) => a.name).join(", ");
      return { ok: false, agent: agentName || "?", error: "нет такого агента. Есть: " + names, text: "" };
    }
    if (!String(task || "").trim()) {
      return { ok: false, agent: agent.name, error: "пустая задача", text: "" };
    }
    return runAgent(agent, String(task).trim(), cwd, signal);
  }

  // --- инструмент для главного агента ------------------------------------

  const PARAMS = {
    type: "object",
    properties: {
      agent: {
        type: "string",
        description: "Имя субагента: scout (поиск, только чтение), reviewer (проверка), worker (правки) или имя из ~/.pi/agent/agents.",
      },
      task: { type: "string", description: "Задача для субагента. Одношаговая цель, без диалога." },
      tasks: {
        type: "array",
        description: "Несколько независимых задач параллельно.",
        items: {
          type: "object",
          properties: { agent: { type: "string" }, task: { type: "string" } },
          required: ["task"],
        },
      },
      chain: {
        type: "array",
        description: "Последовательность шагов. В 'task' можно вставить {previous} — отчёт прошлого шага.",
        items: {
          type: "object",
          properties: { agent: { type: "string" }, task: { type: "string" } },
          required: ["task"],
        },
      },
    },
  };

  const DESCRIPTION =
    "Запускает отдельного агента (свой контекст) на узкую задачу и возвращает только короткий отчёт. " +
    "Так длинные поиски и проверки не засоряют твой контекст. " +
    "Передай agent+task, либо tasks (параллельно), либо chain (по шагам с {previous}).";

  function reportTool(results) {
    const text = results.map((r) => formatReport({ description: "" }, r)).join("\n\n———\n\n");
    const ok = results.every((r) => r.ok);
    return { content: [{ type: "text", text }], details: { ok, results }, isError: !ok };
  }

  note("loaded: subagent (agentDir=" + AGENT_DIR + ", cwd=" + process.cwd() + ")");

  try {
    pi.registerTool({
      name: "subagent",
      description: DESCRIPTION,
      parameters: PARAMS,
      async execute(_toolCallId, params, signal, _onUpdate, ctx) {
        const cwd = (ctx && ctx.cwd) || process.cwd();
        const p = params || {};

        if (Array.isArray(p.chain) && p.chain.length) {
          const out = [];
          let previous = "";
          for (const step of p.chain) {
            const task = String(step.task || "").replace(/\{previous\}/g, previous);
            const res = await executeOne(cwd, step.agent, task, signal);
            out.push(res);
            if (!res.ok) break;
            previous = res.text;
          }
          return reportTool(out);
        }

        if (Array.isArray(p.tasks) && p.tasks.length) {
          const queue = p.tasks.slice(0, MAX_PARALLEL);
          const results = await Promise.all(
            queue.map((item) => executeOne(cwd, item.agent, item.task, signal))
          );
          return reportTool(results);
        }

        const res = await executeOne(cwd, p.agent, p.task, signal);
        return reportTool([res]);
      },
    });
    note("инструмент subagent зарегистрирован");
  } catch (e) {
    note("registerTool не удался: " + (e && e.message));
  }

  // --- команда для пользователя -----------------------------------------

  function agentsLine(cwd) {
    return discoverAgents(cwd)
      .map((a) => a.name + (a.description ? " — " + a.description : ""))
      .join("\n");
  }

  try {
    pi.registerCommand("subagent", {
      description: "Запустить субагента: /subagent <агент> <задача>",
      handler: async (args, ctx) => {
        const cwd = (ctx && ctx.cwd) || process.cwd();
        const raw = String(args || "").trim();
        note("cmd /subagent args=" + JSON.stringify(raw) + " cwd=" + cwd);
        if (!raw) {
          notify(ctx, "Агенты:\n" + agentsLine(cwd) + "\n\nИспользование: /subagent scout найди все вызовы proot", "info");
          return;
        }
        const parts = raw.split(/\s+/);
        const first = parts[0].toLowerCase();
        const known = discoverAgents(cwd).some((a) => a.name.toLowerCase() === first);
        const agentName = known ? parts[0] : "scout";
        const task = known ? parts.slice(1).join(" ") : raw;
        if (!task.trim()) {
          notify(ctx, "Пустая задача. Пример: /subagent worker добавь логирование в panel.py", "warn");
          return;
        }
        note("cmd -> agent=" + agentName + " task=" + task.slice(0, 100));
        notify(ctx, "🐣 " + agentName + ": " + task.slice(0, 80) + (task.length > 80 ? "…" : ""), "info");
        const started = Date.now();
        const res = await executeOne(cwd, agentName, task, ctx && ctx.signal);
        note(
          "result agent=" + res.agent + " ok=" + res.ok + " ms=" + (Date.now() - started) +
            " err=" + (res.error || "-") + " len=" + (res.text || "").length
        );
        const message = formatReport({ description: "" }, res);

        // Отчёт всегда кладём на диск: даже если диалог недоступен, результат не теряется.
        try {
          const dir = path.join(AGENT_DIR, "andropi", "subagent-runs");
          fs.mkdirSync(dir, { recursive: true });
          const file = path.join(dir, new Date().toISOString().replace(/[:.]/g, "-") + "-" + res.agent + ".md");
          fs.writeFileSync(file, message, "utf8");
          note("отчёт сохранён: " + file);
        } catch (e) {
          note("не смог сохранить отчёт: " + (e && e.message));
        }

        // Показать отчёт в диалоге; если такого API нет — уведомлением.
        let shown = false;
        for (const fnName of ["sendUserMessage", "sendMessage"]) {
          try {
            const fn = ctx && ctx[fnName] ? ctx[fnName] : pi[fnName];
            if (typeof fn === "function") {
              await fn.call(ctx && ctx[fnName] ? ctx : pi, message);
              note(fnName + ": отчёт отправлен");
              shown = true;
              break;
            }
          } catch (e) {
            note(fnName + " не сработал: " + (e && e.message));
          }
        }
        if (!shown) {
          try {
            const dir = path.join(cwd, ".pi", "subagent-runs");
            fs.mkdirSync(dir, { recursive: true });
            const file = path.join(dir, new Date().toISOString().replace(/[:.]/g, "-") + "-" + res.agent + ".md");
            fs.writeFileSync(file, message, "utf8");
            notify(ctx, "Отчёт: " + file, "info");
          } catch (e) {
            notify(ctx, message.slice(0, 400), res.ok ? "info" : "warn");
          }
        }
      },
    });
  } catch (e) {
    note("registerCommand не удался: " + (e && e.message));
  }
}
