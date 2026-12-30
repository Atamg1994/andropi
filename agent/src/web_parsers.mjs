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
	const out = [];
	const seen = {};
	const max = Number(limit) > 0 ? Number(limit) : 8;
	const list = doc && typeof doc.querySelectorAll === "function" ? doc.querySelectorAll("a") : [];
	const anchors = Array.isArray(list) ? list : list && typeof list.length === "number" ? Array.from(list) : [];
	for (let i = 0; i < anchors.length; i++) {
		const a = anchors[i];
		const h3 = a && typeof a.querySelector === "function" ? a.querySelector("h3") : null;
		if (!h3) continue;
		let href = a.getAttribute ? str(a.getAttribute("href")) : "";
		if (!href) continue;
		if (/[?&]aclk=|[?&]adurl=|googleadservices/.test(href)) continue;
		let ad = false;
		if (typeof a.closest === "function") {
			try {
				if (
					a.closest(
						"[data-text-ad], [aria-label='\\u0420\\u0435\\u043a\\u043b\\u0430\\u043c\\u0430'], [aria-label='Sponsored'], [aria-label='\\u041e\\u0431\\u044a\\u044f\\u0432\\u043b\\u0435\\u043d\\u0438\\u0435'], [aria-label='Ads']",
					)
				)
					ad = true;
			} catch {}
		}
		if (ad) continue;
		let url = href;
		if (url.indexOf("/url?") === 0 || url.indexOf("/url?") > 0) {
			const q = url.match(/[?&]q=([^&]+)/) || url.match(/[?&]url=([^&]+)/);
			if (q) {
				try {
					url = decodeURIComponent(q[1]);
				} catch {}
			}
		}
		if (url.indexOf("//") === 0) url = `https:${url}`;
		// Relative leftovers (/search?q=..., /preferences) are Google's own chrome, not results.
		if (!/^https?:\/\//i.test(url)) continue;
		const title = str(h3.textContent).replace(/\s+/g, " ").trim();
		if (!title) continue;
		let snippet = "";
		if (typeof a.closest === "function") {
			try {
				const box = a.closest("div.g, div.MjjYud, div[data-hveid], div");
				if (box) snippet = str(box.textContent).replace(/\s+/g, " ").trim();
			} catch {}
			if (!snippet) snippet = str(a.textContent).replace(/\s+/g, " ").trim();
		} else {
			snippet = str(a.textContent).replace(/\s+/g, " ").trim();
		}
		if (snippet.indexOf(title) === 0) snippet = snippet.slice(title.length).trim();
		if (seen[url]) continue;
		seen[url] = true;
		out.push({ title, url, snippet: snippet.slice(0, 400) });
		if (out.length >= max) break;
	}
	return out;
}

/**
 * The JS the WebView runs each poll: returns a JSON string with the state and
 * the extracted results. Kept structural so Google's class names can change.
 */
export function googleExtractScript(limit) {
	const max = Number(limit) > 0 ? Number(limit) : 8;
	return `(() => {
	const extract = ${extractGoogleResults.toString()};
	const pageState = ${googlePageState.toString()};
	const results = extract(document, ${max});
	const state = results.length > 0 ? "results" : pageState(document, location.href);
	return JSON.stringify({ state, url: location.href, title: document.title, results });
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
