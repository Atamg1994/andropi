/**
 * Pure helpers for web search: Bing HTML parsing, Google WebView result
 * extraction, and validation of what the app's WebView sends back.
 *
 * Plain .mjs so both the bundled host and `node --test` can import it.
 */

const MAX_TITLE = 300;
const MAX_SNIPPET = 600;
const MAX_URL = 2048;

export function decodeEntities(s) {
	return String(s ?? "")
		.replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(Number(d)))
		.replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(parseInt(h, 16)))
		.replace(/&nbsp;/g, " ")
		.replace(/&lt;/g, "<")
		.replace(/&gt;/g, ">")
		.replace(/&quot;/g, '"')
		.replace(/&#39;|&apos;/g, "'")
		.replace(/&amp;/g, "&");
}

export function stripTags(s) {
	return decodeEntities(String(s ?? "").replace(/<[^>]+>/g, ""))
		.replace(/\s+/g, " ")
		.trim();
}

// ---------------------------------------------------------------------------
// Validation of anything that came from a page (WebView or HTTP)

/**
 * Keeps only plain data: http(s) URLs, short strings, no extra fields.
 * Dedupes by URL and stops at `limit`.
 */
export function cleanResults(input, limit = 8, source = "Search") {
	if (!Array.isArray(input)) throw new Error(`${source} returned no result list`);
	const out = [];
	const seen = new Set();
	for (const raw of input) {
		if (!raw || typeof raw !== "object") continue;
		const r = raw;
		if (typeof r.title !== "string" || typeof r.url !== "string") continue;
		const url = r.url.trim().slice(0, MAX_URL);
		if (!/^https?:\/\//i.test(url)) continue;
		const title = r.title.replace(/\s+/g, " ").trim().slice(0, MAX_TITLE);
		const snippet =
			typeof r.snippet === "string" ? r.snippet.replace(/\s+/g, " ").trim().slice(0, MAX_SNIPPET) : "";
		if (!title || seen.has(url)) continue;
		seen.add(url);
		out.push({ title, url, snippet });
		if (out.length >= limit) break;
	}
	if (out.length === 0) throw new Error(`${source} returned no results`);
	return out;
}

/**
 * `runJavaScriptReturningResult` on Android may return JSON wrapped in a JSON
 * string one or two times ("\"{...}\""). Unwrap until it is not a string.
 */
export function decodeWebViewResult(value) {
	let v = value;
	for (let i = 0; i < 4 && typeof v === "string"; i++) {
		const t = v.trim();
		if (!t) return null;
		try {
			v = JSON.parse(t);
		} catch {
			break;
		}
	}
	return v;
}

// ---------------------------------------------------------------------------
// Google (run inside the WebView DOM by googleExtractScript)

export function googleSearchUrl(query, lang) {
	const code = lang || (/[а-яё]/i.test(query) ? "ru" : "en");
	return `https://www.google.com/search?q=${encodeURIComponent(query)}&hl=${encodeURIComponent(code)}&num=10`;
}

/** Google page state when there are no results yet: captcha, cookie consent or loading. */
export function googlePageState(doc, href) {
	const url = String(href ?? "");
	if (/\/sorry\//.test(url)) return "captcha";
	if (/consent\.google|\/consent/.test(url)) return "consent";
	if (doc && typeof doc.querySelector === "function") {
		try {
			if (
				doc.querySelector(
					"#captcha-form, form[action*='sorry'], form[action*='consent'], iframe[src*='recaptcha']",
				)
			)
				return "captcha";
		} catch {}
	}
	const body = doc && doc.body ? String(doc.body.textContent ?? "") : "";
	// The inline "Before you continue to Google" consent form (EU), without matching normal results.
	if (/Before you continue to Google|Прежде чем перейти к Google|Перед переходом к Google/i.test(body)) return "consent";
	return "loading";
}

/**
 * Extracts results from Google's search page by structure, not by its random
 * CSS class names: an <a> that contains an <h3>. Ads are skipped by their
 * markers, redirect links (/url?q=..., /url?url=...) are resolved, and the
 * snippet is the text of the result container minus the title.
 *
 * Runs in the WebView as well as in tests, so it must be self-contained.
 */
export function extractGoogleResults(doc, limit) {
	const str = (v) => (v == null ? "" : String(v));
	const clean = (v) => str(v).replace(/\s+/g, " ").trim();
	const out = [];
	const seen = {};
	const max = Number(limit) > 0 ? Number(limit) : 8;

	const absolute = (href) => {
		let url = str(href).trim();
		if (!url) return "";
		if (url.indexOf("/url?") >= 0) {
			const q = url.match(/[?&](?:q|url)=([^&]+)/);
			if (q) {
				try {
					url = decodeURIComponent(q[1]);
				} catch {}
			}
		}
		if (url.indexOf("//") === 0) url = `https:${url}`;
		return url;
	};

	const isAd = (a, href) => {
		if (/[?&]aclk=|[?&]adurl=|googleadservices|\/aclk\//.test(str(href))) return true;
		if (a && typeof a.closest === "function") {
			try {
				if (
					a.closest(
						"[data-text-ad], [aria-label='\u0420\u0435\u043a\u043b\u0430\u043c\u0430'], [aria-label='Sponsored'], [aria-label='\u041e\u0431\u044a\u044f\u0432\u043b\u0435\u043d\u0438\u0435'], [aria-label='Ads']",
					)
				)
					return true;
			} catch {}
		}
		return false;
	};

	// Candidates: a link that carries a heading. Google now uses both <h3> and
	// <div role="heading" aria-level="3">, so match both, but always by meaning
	// (link + heading), never by its random CSS class names.
	const pairs = [];
	const links = doc && typeof doc.querySelectorAll === "function" ? doc.querySelectorAll("a[href]") : [];
	for (let i = 0; i < links.length; i++) {
		const a = links[i];
		if (!a || typeof a.querySelector !== "function") continue;
		let heading = null;
		try {
			heading = a.querySelector("h3, [role='heading']");
		} catch {}
		if (heading) pairs.push({ a, heading });
	}
	// Fallback when the heading and the link are neighbours instead of nested:
	// walk a few parents up from each heading and take the first link there.
	const addHeadingPairs = () => {
		if (!doc || typeof doc.querySelectorAll !== "function") return;
		let headings = [];
		try {
			headings = doc.querySelectorAll("h3, [role='heading']");
		} catch {}
		for (let i = 0; i < headings.length; i++) {
			const h = headings[i];
			let a = null;
			let el = h;
			for (let up = 0; up < 5 && el && !a; up++) {
				if (typeof el.querySelector === "function") {
					try {
						a = el.querySelector("a[href]");
					} catch {}
				}
				el = el.parentElement;
			}
			if (a && pairs.every((p) => p.a !== a)) pairs.push({ a, heading: h });
		}
	};
	if (pairs.length === 0) addHeadingPairs();

	for (let i = 0; i < pairs.length; i++) {
		const a = pairs[i].a;
		const href = a && typeof a.getAttribute === "function" ? str(a.getAttribute("href")) : "";
		if (!href) continue;
		if (isAd(a, href)) continue;
		const url = absolute(href);
		if (!/^https?:\/\//i.test(url)) continue;
		const title = clean(pairs[i].heading.textContent);
		if (!title) continue;
		let box = a;
		let snippet = "";
		for (let up = 0; up < 4 && box; up++) {
			const text = clean(box.textContent);
			if (text.length > title.length + 20 || up === 3 || !box.parentElement) {
				snippet = text;
				break;
			}
			box = box.parentElement;
		}
		if (snippet.indexOf(title) === 0) snippet = snippet.slice(title.length).trim();
		if (seen[url]) continue;
		seen[url] = true;
		out.push({ title, url, snippet: snippet.slice(0, 400) });
		if (out.length >= max) break;
	}
	const collect = (list) => {
		for (let i = 0; i < list.length; i++) {
			const a = list[i].a;
			const href = a && typeof a.getAttribute === "function" ? str(a.getAttribute("href")) : "";
			if (!href || isAd(a, href)) continue;
			const url = absolute(href);
			if (!/^https?:\/\//i.test(url)) continue;
			const title = clean(list[i].heading.textContent);
			if (!title || seen[url]) continue;
			seen[url] = true;
			out.push({ title, url, snippet: "" });
			if (out.length >= max) break;
		}
	};
	if (out.length === 0) {
		collect(pairs);
		if (out.length === 0) {
			addHeadingPairs();
			collect(pairs);
		}
		// Last structural fallback: a result block that contains both a link and a heading.
		if (out.length === 0 && doc && typeof doc.querySelectorAll === "function") {
			let blocks = [];
			try {
				blocks = doc.querySelectorAll("div.g, div.MjjYud, div[data-hveid]");
			} catch {}
			const blockPairs = [];
			for (let i = 0; i < blocks.length; i++) {
				const b = blocks[i];
				if (!b || typeof b.querySelector !== "function") continue;
				const a = b.querySelector("a[href]");
				const h = b.querySelector("h3, [role='heading']");
				if (a && h) blockPairs.push({ a, heading: h });
			}
			collect(blockPairs);
		}
	}
	return out;
}

/** Counts for the log: enough to see in one run why extraction found nothing. */
export function googleDiagnostics(doc) {
	const clean = (v) => String(v == null ? "" : v).replace(/\s+/g, " ").trim();
	const count = (sel) => {
		try {
			return doc && typeof doc.querySelectorAll === "function" ? doc.querySelectorAll(sel).length : 0;
		} catch {
			return 0;
		}
	};
	const title = doc && typeof doc.title === "string" ? doc.title : "";
	const samples = [];
	try {
		const links = doc.querySelectorAll("a[href]");
		for (let i = 0; i < links.length && samples.length < 10; i++) {
			const a = links[i];
			const href = String(a.getAttribute("href") ?? "");
			if (!href || href.charAt(0) === "#" || href.indexOf("javascript:") === 0) continue;
			const head = a.querySelector ? a.querySelector("h3, [role='heading']") : null;
			samples.push({
				k: "a",
				href: href.slice(0, 120),
				t: clean(a.textContent).slice(0, 60),
				head: !!head,
			});
		}
		const hs = doc.querySelectorAll("h3, [role='heading']");
		for (let i = 0; i < hs.length && samples.length < 22; i++) {
			const h = hs[i];
			let near = "";
			let el = h;
			for (let up = 0; up < 5 && el && !near; up++) {
				const a = typeof el.querySelector === "function" ? el.querySelector("a[href]") : null;
				if (a) near = String(a.getAttribute("href") ?? "");
				el = el.parentElement;
			}
			samples.push({ k: "h", t: clean(h.textContent).slice(0, 60), href: near.slice(0, 120) });
		}
	} catch {}
	return {
		anchors: count("a[href]"),
		h3: count("h3"),
		headings: count("[role='heading']"),
		title: String(title).slice(0, 120),
		samples,
	};
}

/**
 * The JS the WebView runs each poll: returns a JSON string with the state and
 * the extracted results. Kept structural so Google's class names can change.
 */
export function googleExtractScript(limit) {
	const max = Number(limit) > 0 ? Number(limit) : 8;
	return `(() => {
	const extract = ${extractGoogleResults.toString()};
	const diag = ${googleDiagnostics.toString()};
	const pageState = ${googlePageState.toString()};
	const results = extract(document, ${max});
	const state = results.length > 0 ? "results" : pageState(document, location.href);
	return JSON.stringify({ state, url: location.href, title: document.title, results, diag: diag(document) });
})()`;
}

// ---------------------------------------------------------------------------
// Bing (plain HTTP HTML)

/** Bing wraps result links in bing.com/ck/a?...&u=a1<base64url>. */
export function decodeBingUrl(href) {
	let url = String(href ?? "").replace(/&amp;/g, "&");
	const m = url.match(/[?&]u=a1([^&]+)/);
	if (m) {
		const b64 = m[1].replace(/-/g, "+").replace(/_/g, "/");
		try {
			const decoded = Buffer.from(b64 + "=".repeat((4 - (b64.length % 4)) % 4), "base64").toString("utf8");
			if (/^https?:\/\//i.test(decoded)) url = decoded;
		} catch {}
	}
	return url;
}

/**
 * Bing's SERP has two shapes for the title link: <h2><a href="..."> or
 * <a href="..."><h2>…</h2></a>. Handles both.
 */
export function parseBingResults(html, limit = 8) {
	const out = [];
	const seen = new Set();
	const parts = String(html ?? "").split(/<li class="b_algo"/).slice(1);
	for (const part of parts) {
		const block = part.slice(0, 40000);
		const h2 = block.match(/<h2[^>]*>[\s\S]*?<\/h2>/);
		if (!h2) continue;
		// The title link may wrap the h2 (`<a><h2>`) or sit inside it (`<h2><a>`).
		const before = block.slice(0, h2.index + h2[0].length);
		const anchors = [...before.matchAll(/<a[^>]*href="([^"]+)"[^>]*>/g)];
		const href = anchors.length ? anchors[anchors.length - 1][1] : null;
		if (!href) continue;
		const url = decodeBingUrl(href);
		if (!/^https?:\/\//i.test(url) || /bing\.com\/ck\/a|go\.microsoft\.com\/fwlink/i.test(url)) continue;
		const titleM =
			block.match(/<h2[^>]*>\s*<a[^>]*>([\s\S]*?)<\/a>/) || block.match(/<a[^>]*>[\s\S]*?<h2[^>]*>([\s\S]*?)<\/h2>/);
		const title = stripTags(titleM?.[1] ?? h2[0].replace(/<\/?h2[^>]*>/g, ""));
		if (!title) continue;
		const sn =
			block.match(/<p[^>]*class="[^"]*b_lineclamp[^"]*"[^>]*>([\s\S]*?)<\/p>/) ||
			block.match(/<div class="b_caption"[\s\S]*?<p[^>]*>([\s\S]*?)<\/p>/);
		if (seen.has(url)) continue;
		seen.add(url);
		out.push({ title, url, snippet: stripTags(sn?.[1] ?? "") });
		if (out.length >= limit) break;
	}
	return out;
}
