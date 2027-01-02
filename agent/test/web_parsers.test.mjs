import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import {
	cleanResults,
	decodeBingUrl,
	decodeWebViewResult,
	extractGoogleAi,
	extractGoogleResults,
	googleExtractScript,
	googlePageState,
	googleSearchUrl,
	parseBingResults,
} from "../src/web_parsers.mjs";

const fixture = (name) => readFileSync(join(import.meta.dirname, "fixtures", name), "utf8");

// ---------------------------------------------------------------------------
// Bing

test("Bing: parses a saved SERP (h2 > a shape)", () => {
	const results = parseBingResults(fixture("bing-android.html"), 4);
	assert.equal(results.length, 4);
	assert.equal(results[0].url, "https://www.android.com/");
	assert.match(results[0].title, /Android/);
	assert.ok(results[0].snippet.length > 20);
	for (const r of results) assert.match(r.url, /^https:\/\//);
});

test("Bing: parses the other SERP shape (a > h2) and Russian queries", () => {
	const results = parseBingResults(fixture("bing-ru.html"), 3);
	assert.equal(results.length, 3);
	assert.ok(results.every((r) => /^https?:\/\//.test(r.url)));
	assert.ok(results.some((r) => /[\u0400-\u04ff]/.test(r.title)));
});

test("Bing: decodes the ck/a redirect and skips non-http links", () => {
	const target = "https://example.org/a/b?x=1";
	const b64 = Buffer.from(target, "utf8").toString("base64url");
	assert.equal(decodeBingUrl(`https://www.bing.com/ck/a?!!&&p=abc&amp;u=a1${b64}&ntb=1`), target);
	assert.equal(decodeBingUrl("https://plain.example/x"), "https://plain.example/x");
	const html =
		'<li class="b_algo"><h2><a href="https://www.bing.com/ck/a?u=a1' +
		b64 +
		'">Title</a></h2><div class="b_caption"><p>Snippet text</p></div></li>';
	const out = parseBingResults(html, 5);
	assert.equal(out.length, 1);
	assert.equal(out[0].url, target);
	assert.equal(out[0].snippet, "Snippet text");
	assert.deepEqual(parseBingResults("<html>no results</html>", 5), []);
});

// ---------------------------------------------------------------------------
// WebView values

test("WebView result may be JSON encoded once or twice", () => {
	const data = JSON.stringify({ state: "results", results: [{ title: "A", url: "https://a.example", snippet: "" }] });
	assert.deepEqual(decodeWebViewResult(data).state, "results");
	const twice = JSON.stringify(data);
	assert.deepEqual(decodeWebViewResult(twice).state, "results");
	const thrice = JSON.stringify(twice);
	assert.deepEqual(decodeWebViewResult(thrice).state, "results");
	assert.equal(decodeWebViewResult("not json"), "not json");
	assert.equal(decodeWebViewResult(""), null);
});

// ---------------------------------------------------------------------------
// Validation of page data

test("cleanResults keeps only http(s), dedupes, caps lengths and count", () => {
	const out = cleanResults(
		[
			{ title: "  One\n  ", url: "https://one.example/", snippet: "s".repeat(2000), extra: "dropped" },
			{ title: "Dup", url: "https://one.example/", snippet: "" },
			{ title: "Js", url: "javascript:alert(1)", snippet: "" },
			{ title: "File", url: "file:///etc/passwd", snippet: "" },
			{ title: "Two", url: "https://two.example/", snippet: "ok" },
			{ title: "Three", url: "https://three.example/", snippet: "ok" },
		],
		2,
	);
	assert.equal(out.length, 2);
	assert.equal(out[0].title, "One");
	assert.equal(out[0].url, "https://one.example/");
	assert.ok(out[0].snippet.length <= 600);
	assert.equal(out[1].url, "https://two.example/");
	assert.deepEqual(Object.keys(out[0]).sort(), ["snippet", "title", "url"]);
	assert.throws(() => cleanResults([{ title: "x", url: "javascript:1" }]), /no results/);
	assert.throws(() => cleanResults("nope"), /no result list/);
});

// ---------------------------------------------------------------------------
// Google extraction (structure, ads, redirects)

/** A tiny DOM stub: enough for extractGoogleResults (querySelectorAll/getAttribute/textContent/closest). */
function fakeDom(anchors, { headings = [], title = "" } = {}) {
	return {
		title,
		querySelectorAll(sel) {
			if (sel === "a" || sel === "a[href]") return anchors;
			if (sel === "h3") return anchors.filter((a) => a.headingTag === "h3");
			if (sel === "h3, [role='heading']" || sel === "[role='heading']") return headings;
			return [];
		},
	};
}

function anchor({ href, title, text = "", ad = false, tag = "h3" }) {
	const box = { textContent: text + " " + title, parentElement: null };
	const a = {
		headingTag: tag,
		parentElement: box,
		textContent: text + " " + title,
		getAttribute: (n) => (n === "href" ? href : null),
		querySelector: (sel) => (sel.includes("h3") || sel.includes("heading") ? { textContent: title } : null),
		closest: (sel) => {
			if (ad && sel.includes("data-text-ad")) return { textContent: text + " " + title };
			if (sel === "div.g, div.MjjYud, div[data-hveid], div") return { textContent: text + " " + title };
			return null;
		},
	};
	box.parentElement = null;
	return a;
}

test("Google: extracts a>h3 results, resolves /url?q= redirects, skips ads, dedupes", () => {
	const html = [
		anchor({ href: "/url?q=https://one.example/page&sa=U&ved=1", title: "First", text: "First snippet" }),
		anchor({ href: "https://www.googleadservices.com/pagead/aclk?x=1", title: "Ad link", ad: true }),
		anchor({ href: "https://ads.example/", title: "Ad title", ad: true }),
		anchor({ href: "https://two.example/direct", title: "Second", text: "Second snippet" }),
		anchor({ href: "https://one.example/page", title: "First again", text: "dup" }),
		anchor({ href: "/search?q=related", title: "Not a result" }),
	];
	const out = extractGoogleResults(fakeDom(html), 5);
	assert.equal(out.length, 2);
	assert.equal(out[0].url, "https://one.example/page");
	assert.equal(out[0].title, "First");
	assert.match(out[0].snippet, /snippet First/);
	assert.equal(out[1].url, "https://two.example/direct");
});

test("Google mobile: skips ad cards (data-rw aclk, UBFage, data-pcu) and finds role=heading results", () => {
	const el = ({ tagName = "DIV", attrs = {}, children = [], text = "", parent = null } = {}) => {
		const node = {
			tagName,
			className: attrs.class ?? "",
			textContent: text,
			parentElement: parent,
			getAttribute: (n) => (n in attrs ? attrs[n] : null),
			querySelector(sel) {
				for (const c of children) {
					if (sel.includes("heading") && c.role === "heading") return c;
					if (sel === "a[href]" && c.tagName === "A" && c.getAttribute("href")) return c;
					if (sel.includes("h3") && c.tagName === "H3" && !sel.includes("heading")) return c;
					const inner = c.querySelector(sel);
					if (inner) return inner;
				}
				return null;
			},
		};
		for (const c of children) c.parentElement = node;
		return node;
	};
	// Real Google mobile ad anchor shape (trimmed from the user's page dump).
	const adHeading = el({ attrs: {}, text: "Почніть продавати на Prom - За 1900 грн/рік. Легкий старт" });
	adHeading.role = "heading";
	const ad = el({
		tagName: "A",
		attrs: {
			class: "UBFage",
			href: "https://prom.ua/ua/sell-on-prom",
			"data-rw": "https://www.google.com/aclk?sa=L&ai=DChsSEwjS0YK0&adurl=https://prom.ua/",
			"data-pcu": "https://prom.ua/",
		},
		children: [el({ children: [adHeading], text: "ТОВ УАПРОМ Почніть продавати" })],
	});
	const resHeading = el({ text: "Dart API: CheckboxListTile class" });
	resHeading.role = "heading";
	const result = el({
		tagName: "A",
		attrs: { class: "UBFage", href: "/url?q=https://api.flutter.dev/flutter/material/CheckboxListTile-class.html&sa=U" },
		children: [el({ children: [resHeading], text: "Dart API: CheckboxListTile class A Material Design checkbox." })],
	});
	const doc = {
		title: "flutter checkboxlisttile example - Google Search",
		querySelectorAll: (sel) => {
			if (sel === "a[href]") return [ad, result];
			if (sel.includes("heading")) return [adHeading, resHeading];
			return [];
		},
	};
	const out = extractGoogleResults(doc, 5);
	assert.equal(out.length, 1);
	assert.equal(out[0].url, "https://api.flutter.dev/flutter/material/CheckboxListTile-class.html");
	assert.equal(out[0].title, "Dart API: CheckboxListTile class");
});

test("Google: heading and link as neighbours; plain links without a heading are not results", () => {
	// Heading in a sibling element next to the link.
	const link = {
		tagName: "A",
		getAttribute: (n) => (n === "href" ? "https://neighbour.example/a" : null),
		querySelector: () => null,
		closest: () => null,
		textContent: "Neighbour",
		parentElement: null,
	};
	const heading = {
		tagName: "H3",
		textContent: "Neighbour title",
		parentElement: { querySelector: () => null, parentElement: null, tagName: "DIV" },
		querySelector: () => null,
	};
	const parent = {
		querySelector: (sel) => (sel === "a[href]" ? link : null),
		parentElement: null,
		textContent: "Neighbour title Neighbour",
	};
	heading.parentElement.previousElementSibling = parent;
	const doc = {
		title: "t",
		querySelectorAll: (sel) => (sel === "a[href]" ? [link] : sel.includes("heading") ? [heading] : []),
	};
	const out = extractGoogleResults(doc, 5);
	assert.equal(out.length, 1);
	assert.equal(out[0].title, "Neighbour title");
	assert.equal(out[0].url, "https://neighbour.example/a");

	// Without any heading there is no reliable result link: return nothing rather than junk.
	const anchor = (href, text) => ({
		tagName: "A",
		getAttribute: (n) => (n === "href" ? href : null),
		querySelector: () => null,
		closest: () => null,
		textContent: text,
		parentElement: null,
	});
	const plainDoc = {
		querySelectorAll: (sel) =>
			sel === "a[href]"
				? [
						anchor("/search?q=x", "AI Mode"),
						anchor("https://accounts.google.com/ServiceLogin", "Sign in"),
						anchor("https://real.example/result", "Real result"),
					]
				: [],
	};
	assert.deepEqual(extractGoogleResults(plainDoc, 5), []);
});

test("Google: its search chrome and account pages are not results, but Google developer docs are", () => {
	const mk = (href, title) => ({
		tagName: "A",
		getAttribute: (n) => (n === "href" ? href : null),
		querySelector: (sel) => (sel.includes("heading") ? { textContent: title } : null),
		closest: () => null,
		textContent: title,
		parentElement: null,
	});
	const doc = {
		querySelectorAll: (sel) =>
			sel === "a[href]"
				? [
						mk("https://www.google.com/advanced_search?q=x", "Advanced"),
						mk("https://www.google.com/search?q=other", "Other search"),
						mk("https://maps.google.com/maps?q=x", "Maps"),
						mk("https://support.google.com/websearch?p=x", "Help"),
						mk("https://policies.google.com/privacy", "Privacy"),
						mk("https://accounts.google.com/ServiceLogin", "Sign in"),
						mk("https://developers.google.com/web", "WebView docs"),
						mk("https://cloud.google.com/docs", "Cloud docs"),
						mk("https://firebase.google.com/docs", "Firebase docs"),
						mk("https://ai.google.dev/gemini-api", "Gemini API"),
						mk("https://real.example/page", "Real page"),
					]
				: [],
	};
	const out = extractGoogleResults(doc, 20);
	const urls = out.map((r) => r.url);
	assert.ok(!urls.some((u) => /^https:\/\/(www\.google\.com|maps\.google\.com|support\.google\.com|policies\.google\.com|accounts\.google\.com)/.test(u)));
	assert.ok(urls.includes("https://developers.google.com/web"));
	assert.ok(urls.includes("https://cloud.google.com/docs"));
	assert.ok(urls.includes("https://firebase.google.com/docs"));
	assert.ok(urls.includes("https://ai.google.dev/gemini-api"));
	assert.ok(urls.includes("https://real.example/page"));
});

test("Google: another site's /url?q= link is not unwrapped", () => {
	const mk = (href, title) => ({
		tagName: "A",
		getAttribute: (n) => (n === "href" ? href : null),
		querySelector: (sel) => (sel.includes("heading") ? { textContent: title } : null),
		closest: () => null,
		textContent: title,
		parentElement: null,
	});
	const doc = {
		querySelectorAll: (sel) =>
			sel === "a[href]"
				? [
						mk("https://example.com/url?q=abc", "Example page"),
						mk("https://www.google.com/url?q=https://real.example/x&sa=U", "Google wrapped"),
					]
				: [],
	};
	const out = extractGoogleResults(doc, 5);
	assert.equal(out.length, 2);
	assert.equal(out[0].url, "https://example.com/url?q=abc");
	assert.equal(out[1].url, "https://real.example/x");
});

test("Google: captcha/consent pages return no results even if they contain headings", () => {
	const doc = {
		title: "Sorry",
		body: { textContent: "Before you continue to Google" },
		querySelector: () => null,
		querySelectorAll: () => [],
	};
	const script = googleExtractScript(5);
	assert.match(script, /captcha|consent/);
	// pageState is checked before extracting in the script; a captcha URL wins over results.
	assert.equal(googlePageState(doc, "https://consent.google.com/ml?continue=x"), "consent");
});

test("Google: /goto?url= result links are kept for the app to resolve", () => {
	const mk = (href, title) => ({
		tagName: "A",
		getAttribute: (n) => (n === "href" ? href : null),
		querySelector: (sel) => (sel.includes("heading") ? { textContent: title } : null),
		closest: () => null,
		textContent: title,
		parentElement: null,
	});
	const doc = {
		querySelectorAll: (sel) =>
			sel === "a[href]"
				? [
						mk("/goto?url=CAES_gUBxCJF14tic9e4LMlwbh-tuO9ZT2KBldfzGSmE9gIdxQD", "First result"),
						mk("https://real.example/page", "Second result"),
						mk("/search?q=more", "Google chrome"),
					]
				: [],
	};
	const out = extractGoogleResults(doc, 8);
	assert.equal(out.length, 2);
	assert.equal(out[0].url, "/goto?url=CAES_gUBxCJF14tic9e4LMlwbh-tuO9ZT2KBldfzGSmE9gIdxQD");
	assert.equal(out[1].url, "https://real.example/page");
});

test("Google: script embeds the extractor and returns a JSON string", () => {
	const script = googleExtractScript(7);
	assert.match(script, /JSON\.stringify/);
	assert.match(script, /querySelectorAll/);
	assert.match(script, /h3/);
	assert.match(script, /document/);
});

test("Google: URL and captcha/consent detection", () => {
	// With the AI answer on (default) it is the full results page, no gbv=1.
	assert.equal(
		googleSearchUrl("что такое протокол MCP", ""),
		"https://www.google.com/search?q=%D1%87%D1%82%D0%BE%20%D1%82%D0%B0%D0%BA%D0%BE%D0%B5%20%D0%BF%D1%80%D0%BE%D1%82%D0%BE%D0%BA%D0%BE%D0%BB%20MCP&hl=ru&num=10",
	);
	assert.doesNotMatch(googleSearchUrl("hello", "en"), /gbv=/);
	assert.match(googleSearchUrl("hello", "en"), /[?&]hl=en/);
	// With the AI answer off it is Google's basic HTML page.
	assert.equal(googleSearchUrl("hello", "en", false), "https://www.google.com/search?q=hello&hl=en&num=10&gbv=1");
	assert.equal(googlePageState({ body: { textContent: "" } }, "https://www.google.com/sorry/index?continue=x"), "captcha");
	assert.equal(googlePageState({ body: { textContent: "" } }, "https://consent.google.com/ml?continue=x"), "consent");
	assert.equal(
		googlePageState({ body: { textContent: "Before you continue to Google" } }, "https://www.google.com/search?q=x"),
		"consent",
	);
	assert.equal(googlePageState({ body: { textContent: "Loading…" } }, "https://www.google.com/search?q=x"), "loading");
	// A normal results page mentioning "not a robot" must not look like a captcha.
	assert.equal(
		googlePageState(
			{ body: { textContent: "CAPTCHA: why I am not a robot — result page" }, querySelector: () => null },
			"https://www.google.com/search?q=captcha",
		),
		"loading",
	);
	assert.equal(
		googlePageState(
			{ body: { textContent: "" }, querySelector: (sel) => (sel.includes("captcha-form") ? {} : null) },
			"https://www.google.com/search?q=x",
		),
		"captcha",
	);
});

// ---------------------------------------------------------------------------
// Google's own AI answer (AI Overview / AI Mode)

/** A tiny HTML -> DOM stub: enough for extractGoogleAi (childNodes, children, style, queries). */
function domFromHtml(html) {
	const VOID = new Set(["br", "img", "input", "meta", "link", "hr", "source", "wbr", "area", "col", "embed", "param", "track"]);
	const root = { tagName: "ROOT", attrs: {}, children: [], childNodes: [], style: {}, nodeType: 1 };
	const stack = [root];
	const re = /<!--[\s\S]*?-->|<\/?([a-zA-Z0-9]+)([^>]*)>|([^<]+)/g;
	let m;
	while ((m = re.exec(html))) {
		if (m[0].startsWith("<!--")) {
			stack[stack.length - 1].childNodes.push({ nodeType: 8, textContent: "" });
			continue;
		}
		if (m[3] !== undefined) {
			stack[stack.length - 1].childNodes.push({ nodeType: 3, textContent: m[3] });
			continue;
		}
		const raw = m[0];
		const tag = m[1].toLowerCase();
		if (raw.startsWith("</")) {
			for (let i = stack.length - 1; i > 0; i--) {
				if (stack[i].tagName.toLowerCase() === tag) {
					stack.length = i;
					break;
				}
			}
			continue;
		}
		if (tag === "script" || tag === "style") {
			const end = html.indexOf(`</${tag}`, re.lastIndex);
			if (end >= 0) re.lastIndex = html.indexOf(">", end) + 1;
			continue;
		}
		const attrs = {};
		let am;
		const are = /([a-zA-Z-]+)="([^"]*)"/g;
		while ((am = are.exec(m[2] || ""))) attrs[am[1]] = am[2];
		const el = { tagName: tag.toUpperCase(), attrs, children: [], childNodes: [], style: {}, nodeType: 1 };
		if (attrs.style && /display\s*:\s*none/i.test(attrs.style)) el.style.display = "none";
		stack[stack.length - 1].children.push(el);
		stack[stack.length - 1].childNodes.push(el);
		if (!VOID.has(tag) && !raw.endsWith("/>")) stack.push(el);
	}
	const finish = (n) => {
		n.getAttribute = (k) => (k in n.attrs ? n.attrs[k] : null);
		for (const c of n.children) {
			c.parentElement = n;
			finish(c);
		}
		const own = n.childNodes
			.filter((c) => c.nodeType === 3)
			.map((c) => c.textContent)
			.join("");
		n.textContent = own + n.children.map((c) => c.textContent).join("");
		return n;
	};
	root.parentElement = null;
	finish(root);
	const all = [];
	const walk = (n) => {
		for (const c of n.children) {
			all.push(c);
			walk(c);
		}
	};
	walk(root);
	const match = (el, sel) => {
		const mm = sel.trim().match(/^([a-z0-9]*)(?:\[([a-zA-Z-]+)="([^"]*)"\])?$/i);
		if (!mm) return false;
		if (mm[1] && el.tagName.toLowerCase() !== mm[1].toLowerCase()) return false;
		if (mm[2] && el.getAttribute(mm[2]) !== mm[3]) return false;
		return true;
	};
	const qsa = (sel) => all.filter((el) => sel.split(",").some((s) => match(el, s)));
	return { querySelectorAll: qsa, querySelector: (s) => qsa(s)[0] ?? null, title: "" };
}

// Same shape as Google's AI Mode answer: a body container (jsname=KFl8ub), an inner
// wrapper with one block per paragraph/heading/list, source chips as buttons inside
// the text blocks, a "manage favourites" button bar, hidden leftovers, follow-up
// questions at the end and the corroboration (sources) list as the last block.
const AI_MODE_HTML = `
<div jsname="KFl8ub">
 <div style="display: contents">
  <div><div><a href="https://github.com/x/y">EasyCLIProxyAPI</a></div> — это бесплатный открытый (MIT) интерфейс для CLIProxyAPI .
   <span><span><button><span>GitHub</span><span>+2</span></button></span></span>
  </div>
  <div style="display:none;"><div>скрытый черновик</div></div>
  <div><div><button>Управлять избранным</button></div></div>
  <div class="WYczDe">Основные возможности</div>
  <ul>
   <li>Единый локальный прокси: запуск в один клик.<span><button><span>GitHub</span></button></span></li>
   <li>Пул аккаунтов: балансировка и переключение при лимитах.</li>
  </ul>
  <div class="WYczDe"><div>Уточните задачу, чтобы я дал конкретные шаги: Где вы планируете запускать?<button>Локально</button></div></div>
  <div class="SZ6t8c" data-xid="aim-bottom-corroboration-container"><div>GitHub router-for-me/EasyCLIProxyAPI: A desktop GUI ## Key Features</div></div>
 </div>
</div>`;

test("Google AI: takes the AI Mode answer text, bullets included, controls dropped", () => {
	const ai = extractGoogleAi(domFromHtml(AI_MODE_HTML));
	assert.match(ai, /^EasyCLIProxyAPI — это бесплатный открытый \(MIT\) интерфейс для CLIProxyAPI\./);
	assert.match(ai, /Основные возможности/);
	assert.match(ai, /- Единый локальный прокси: запуск в один клик\./);
	assert.match(ai, /- Пул аккаунтов: балансировка и переключение при лимитах\./);
	// Controls, hidden blocks, follow-up questions and the sources list are not the answer.
	assert.doesNotMatch(ai, /Управлять избранным/);
	assert.doesNotMatch(ai, /Уточните задачу|Где вы планируете/);
	assert.doesNotMatch(ai, /Key Features|скрытый черновик/);
	assert.doesNotMatch(ai, /\+2/);
});

test("Google AI: falls back to the AI Overview card under its heading", () => {
	const html = `
	<div class="card">
	 <div role="heading" aria-level="2"><span>Обзор от ИИ</span></div>
	 <div><p>Замыкание — это функция, которая помнит своё окружение.</p><p>Пример: счётчик на основе <code>let</code>.</p></div>
	</div>`;
	const ai = extractGoogleAi(domFromHtml(html));
	assert.match(ai, /Замыкание — это функция, которая помнит своё окружение\./);
	assert.match(ai, /Пример: счётчик на основе/);
});

test("Google AI: a page without an AI block returns nothing", () => {
	assert.equal(extractGoogleAi(domFromHtml("<div><h3><a href='https://example.org'>Результат</a></h3><p>текст</p></div>")), "");
	// The script carries the extractor, so the WebView picks it up with the results.
	assert.match(googleExtractScript(8), /extractAi\(document\)/);
});

test("Google AI: long answers are cut to the limit", () => {
	const long = `<div jsname="KFl8ub"><div style="display: contents"><div>${"Слово ".repeat(1500)}</div></div></div>`;
	const ai = extractGoogleAi(domFromHtml(long));
	assert.ok(ai.length <= 2010, `length ${ai.length}`);
	assert.match(ai, /…$/);
});
