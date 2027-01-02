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
export function cleanResults(input, limit = 8, source = "Search", allowRelative = false) {
	if (!Array.isArray(input)) throw new Error(`${source} returned no result list`);
	const out = [];
	const seen = new Set();
	for (const raw of input) {
		if (!raw || typeof raw !== "object") continue;
		const r = raw;
		if (typeof r.title !== "string" || typeof r.url !== "string") continue;
		const url = r.url.trim().slice(0, MAX_URL);
		const okUrl = /^https?:\/\//i.test(url) || (allowRelative && (/^\/goto\?/.test(url) || /^\/url\?/.test(url)));
		if (!okUrl) continue;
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

export function googleSearchUrl(query, lang, ai = true) {
	const code = lang || (/[а-яё]/i.test(query) ? "ru" : "en");
	// The full results page has Google's AI Overview; gbv=1 is Google's basic
	// HTML page: lighter and faster, but with no AI answer at all.
	const gbv = ai === false ? "&gbv=1" : "";
	return `https://www.google.com/search?q=${encodeURIComponent(query)}&hl=${encodeURIComponent(code)}&num=10${gbv}`;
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
	// Google's short anti-bot pause: "Verifying your request … Continue".
	if (/Verifying your request|Проверяем запрос|Проверка запроса|Перевіряємо запит/i.test(body)) return "verifying";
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
	// Google wraps some results in server-side tokens (`/goto?url=CAES…`) that cannot
	// be decoded locally: those links are returned as-is (leading "/") and the app
	// resolves them by opening the link in its WebView (app: resolveRedirect).
	const isResolvable = (url) => url.indexOf("/goto?") === 0 || url.indexOf("/url?") === 0;
	const push = (title, url, snippet) => {
		if (!title || !url || seen[url] || out.length >= max) return;
		if (/^https?:\/\//i.test(url)) {
			if (googleOwn(url)) return;
		} else if (!isResolvable(url)) {
			return;
		}
		seen[url] = true;
		out.push({ title: title.slice(0, 300), url, snippet: clean(snippet).slice(0, 400) });
	};

	const absolute = (href) => {
		let url = str(href).trim();
		if (!url) return "";
		// Only Google's own /url?q= redirect is unwrapped; another site's /url?q= is a real page.
		if (/^(https?:\/\/(www\.)?google\.[a-z.]+)?\/url\?/i.test(url)) {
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
		if (a && typeof a.getAttribute === "function") {
			// Google's ad cards: data-rw holds the /aclk click URL, data-pcu the advertiser page.
			// (class UBFage is used for real results too, so it is not an ad marker.)
			const rw = str(a.getAttribute("data-rw"));
			if (/aclk|googleadservices|\/pagead\//.test(rw)) return true;
			if (a.getAttribute("data-pcu") || a.getAttribute("data-ad")) return true;
		}
		if (a && typeof a.closest === "function") {
			try {
				if (
					a.closest(
						"w-ad-creative-spacer, [data-pcu], [data-rw], [data-ae], [data-text-ad], [aria-label='\u0420\u0435\u043a\u043b\u0430\u043c\u0430'], [aria-label='Sponsored'], [aria-label='\u041e\u0431\u044a\u044f\u0432\u043b\u0435\u043d\u0438\u0435'], [aria-label='Ads']",
					)
				)
					return true;
			} catch {}
		}
		return false;
	};

	// Google's search chrome and account/consent pages are never results, but Google's
	// developer documentation (developers.google.com, cloud.google.com, firebase.google.com,
	// ai.google.dev, ...) is a perfectly good result.
	const googleOwn = (url) =>
		/^https?:\/\/((www\.)?google\.[a-z]{2,3}(\.[a-z]{2})?|maps\.google\.[a-z.]+|support\.google\.[a-z.]+|policies\.google\.[a-z.]+|accounts\.google\.[a-z.]+|consent\.google\.[a-z.]+|translate\.google\.[a-z.]+|webcache\.googleusercontent\.com|([^/]+\.)?googleusercontent\.com|gstatic\.com)(\/|$)/i.test(
			url,
		);

	const snippetOf = (a, title) => {
		// The snippet sits next to the link (e.g. Google's div.VwiC3b), not inside it:
		// prefer the clampi block of the result, then fall back to the nearest container
		// that has more text than the link itself.
		try {
			// Find the smallest ancestor that holds this result only (not the next result).
			// Do NOT stop at [data-hveid]: Google's snippet block (data-snf / VwiC3b) can
			// be a sibling of the [data-hveid] block, inside the same result card.
			let block = a;
			for (let i = 0; i < 10 && block.parentElement; i++) {
				const parent = block.parentElement;
				let tooBig = false;
				try {
					tooBig = parent.querySelectorAll("a h3, a [role='heading']").length > 1;
				} catch {}
				if (tooBig) break;
				block = parent;
			}
			if (block && typeof block.querySelectorAll === "function") {
				const cands = block.querySelectorAll("[data-snf], [style*='line-clamp'], .VwiC3b");
				for (let i = 0; i < cands.length; i++) {
					const x = cands[i];
					if (a.contains && a.contains(x)) continue;
					if (typeof a.compareDocumentPosition === "function" && typeof x.compareDocumentPosition === "function") {
						// A snippet goes below its title link, not above it.
						if (!(a.compareDocumentPosition(x) & 4)) continue;
					}
					const t = clean(x.textContent);
					if (t && t !== title && t.indexOf(title) < 0) return t;
				}
			}
		} catch {}
		const linkText = clean(a.textContent);
		let box = a;
		let containerText = "";
		for (let up = 0; up < 4 && box; up++) {
			const text = clean(box.textContent);
			if (text.length > linkText.length + 20 || up === 3 || !box.parentElement) {
				containerText = text;
				break;
			}
			box = box.parentElement;
		}
		let snippet = linkText && containerText.indexOf(linkText) >= 0 ? containerText.replace(linkText, " ").trim() : containerText;
		if (snippet.indexOf(title) === 0) snippet = snippet.slice(title.length).trim();
		if (!snippet || snippet === title) {
			snippet = linkText.indexOf(title) === 0 ? linkText.slice(title.length).trim() : linkText;
		}
		return snippet;
	};

	// 1. A link that contains a heading: <a href><h3>Title</h3></a>
	const links = doc && typeof doc.querySelectorAll === "function" ? doc.querySelectorAll("a[href]") : [];
	const list = Array.isArray(links) ? links : links && typeof links.length === "number" ? Array.from(links) : [];
	for (let i = 0; i < list.length; i++) {
		const a = list[i];
		if (!a || typeof a.querySelector !== "function") continue;
		let heading = null;
		try {
			heading = a.querySelector("h3, [role='heading']");
		} catch {}
		if (!heading) continue;
		const href = str(a.getAttribute ? a.getAttribute("href") : "");
		if (!href || isAd(a, href)) continue;
		const url = absolute(href);
		const title = clean(heading.textContent);
		if (!/^https?:\/\//i.test(url) && !isResolvable(url)) continue;
		push(title, url, snippetOf(a, title));
	}
	if (out.length > 0) {
		try {
			extractGoogleResults.__pass = 1;
		} catch {}
		return out;
	}

	// 2. A heading whose link is an ancestor, a descendant of an ancestor, or a nearby sibling.
	const headings = doc && typeof doc.querySelectorAll === "function" ? doc.querySelectorAll("h3, [role='heading']") : [];
	const hlist = Array.isArray(headings) ? headings : headings && typeof headings.length === "number" ? Array.from(headings) : [];
	for (let i = 0; i < hlist.length; i++) {
		const h = hlist[i];
		const title = clean(h && h.textContent);
		if (!title) continue;
		let a = null;
		let el = h;
		for (let up = 0; up < 6 && el && !a; up++) {
			try {
				if (el.tagName === "A" && el.getAttribute && el.getAttribute("href")) a = el;
			} catch {}
			if (!a && typeof el.querySelector === "function") {
				try {
					a = el.querySelector("a[href]");
				} catch {}
			}
			if (!a) {
				for (const sib of ["previousElementSibling", "nextElementSibling"]) {
					try {
						const s = el[sib];
						if (!s) continue;
						if (s.tagName === "A" && s.getAttribute("href")) {
							a = s;
							break;
						}
						if (typeof s.querySelector === "function") {
							const inner = s.querySelector("a[href]");
							if (inner) {
								a = inner;
								break;
							}
						}
					} catch {}
				}
			}
			el = el.parentElement;
		}
		if (!a) continue;
		const href = str(a.getAttribute ? a.getAttribute("href") : "");
		if (!href || isAd(a, href)) continue;
		const url = absolute(href);
		if (!/^https?:\/\//i.test(url) && !isResolvable(url)) continue;
		push(title, url, snippetOf(a, title));
	}
	// No last-resort pass over arbitrary links: an empty answer makes the search move on
	// to the next engine (Bing) instead of returning Google's own chrome as results.
	if (out.length > 0) {
		try {
			extractGoogleResults.__pass = 2;
		} catch {}
	}
	return out;
}

/**
 * Google's own AI answer: the "AI Overview" block of a result page or the answer of
 * AI Mode. It is a generated text, not a source, so the caller labels it as such.
 * Everything is structural: the answer body is the container Google marks with
 * jsname="KFl8ub" (AI Mode) or the card right under the "AI Overview"/«Обзор от ИИ»
 * heading; the controls around it (buttons, source chips, follow-up questions, the
 * corroboration list) are dropped.
 * Runs in the WebView, so it must be self-contained.
 */
export function extractGoogleAi(doc) {
	const maxChars = 2000;
	const clean = (v) => String(v == null ? "" : v).replace(/\s+/g, " ").trim();
	const kids = (el) => (el && el.children ? Array.from(el.children) : []);
	const nodes = (el) => (el && el.childNodes ? Array.from(el.childNodes) : kids(el));
	const tagOf = (el) => String((el && el.tagName) || "").toUpperCase();
	const attr = (el, name) => {
		try {
			return el && typeof el.getAttribute === "function" ? el.getAttribute(name) : null;
		} catch {
			return null;
		}
	};
	const hidden = (el) => {
		try {
			if (el && el.style && el.style.display === "none") return true;
		} catch {}
		return false;
	};
	// Buttons are Google's controls (source chips, "manage favourites", question chips),
	// never answer text.
	const skip = (el) => {
		const tag = tagOf(el);
		if (tag === "SCRIPT" || tag === "STYLE" || tag === "BUTTON" || tag === "NOSCRIPT" || tag === "SVG") return true;
		if (attr(el, "role") === "button") return true;
		if (attr(el, "data-xid") === "aim-bottom-corroboration-container") return true;
		return hidden(el);
	};
	// Readable text: one line per paragraph, no space left before punctuation
	// (inline links bring the surrounding spaces of the page).
	const tidy = (v) =>
		String(v == null ? "" : v)
			.replace(/[ \t\u00a0]+/g, " ")
			.split("\n")
			.map((l) => l.trim())
			.filter(Boolean)
			.join("\n")
			.replace(/\s+([.,;:!?])/g, "$1")
			.replace(/\(\s+/g, "(")
			.replace(/\s+\)/g, ")");
	// Answer text = the element's own text nodes plus its inline links, in order.
	// Child nodes (not children) are walked, otherwise the paragraph text that sits
	// beside an inline <a> is lost.
	const textOf = (el) => {
		let out = "";
		const walk = (node) => {
			if (!node) return;
			const type = node.nodeType;
			if (type === 3 || type === 4) {
				out += ` ${String(node.textContent == null ? node.nodeValue || "" : node.textContent)}`;
				return;
			}
			if (type === 8 || skip(node)) return;
			for (const k of nodes(node)) walk(k);
			if (tagOf(node) === "P") out += "\n";
		};
		walk(el);
		return tidy(out);
	};
	const countTag = (el, name) => {
		let n = 0;
		const walk = (node) => {
			if (!node) return;
			if (tagOf(node) === name) {
				n++;
				return;
			}
			for (const k of kids(node)) walk(k);
		};
		walk(el);
		return n;
	};
	// Lists keep one bullet per <li>, otherwise the items melt into one paragraph.
	const listOf = (el) => {
		const out = [];
		const walk = (node) => {
			if (!node) return;
			if (node.nodeType === 3 || node.nodeType === 4) return;
			if (node.nodeType === 8 || skip(node)) return;
			if (tagOf(node) === "LI") {
				const t = textOf(node);
				if (t) out.push(`- ${t}`);
				return;
			}
			for (const k of nodes(node)) walk(k);
		};
		walk(el);
		return out.join("\n");
	};

	// 1. Where the answer lives.
	let root = null;
	try {
		root = doc.querySelector('div[jsname="KFl8ub"]');
	} catch {}
	if (!root) {
		const headRe = /^(\u041e\u0431\u0437\u043e\u0440 \u043e\u0442 \u0418\u0418|AI Overview|\u041e\u0433\u043b\u044f\u0434 \u0432\u0456\u0434 \u0428\u0406)$/i;
		let heads = [];
		try {
			heads = Array.from(doc.querySelectorAll('div[role="heading"], h1, h2, h3'));
		} catch {}
		for (const el of heads) {
			const t = clean(el.textContent);
			if (!t || t.length > 60 || !headRe.test(t)) continue;
			// The card is the nearest ancestor that holds text besides the heading
			// (but not the whole page with all its results).
			let up = el;
			let body = 0;
			for (let i = 0; i < 6 && up && up.parentElement; i++) {
				up = up.parentElement;
				body = clean(up.textContent).length - t.length;
				if (body > 80) break;
			}
			if (up && body > 20 && body < 20000) root = up;
			if (root) break;
		}
	}
	if (!root) return "";

	// 2. The answer is a row of blocks inside one wrapper.
	let blocks = kids(root);
	if (blocks.length <= 2) {
		const inner = blocks.find((b) => kids(b).length > 1) || blocks[0];
		if (inner && kids(inner).length > 0) blocks = kids(inner);
	}
	const parts = [];
	let total = 0;
	for (const block of blocks) {
		if (!block || hidden(block)) continue;
		const items = countTag(block, "LI");
		const text = items > 0 ? listOf(block) : textOf(block);
		if (!text) continue;
		const buttons = countTag(block, "BUTTON");
		if (buttons > 0 && items === 0) {
			// A row of controls: either a small button bar (skip it) or the follow-up
			// questions block that ends the answer (stop there).
			if (text.length < 60) continue;
			if (/[:?]$/.test(text)) break;
		}
		parts.push(text);
		total += text.length;
		if (total >= maxChars) break;
	}
	let text = parts.join("\n").trim();
	if (text.length > maxChars) text = `${text.slice(0, maxChars).replace(/\s+\S*$/, "")}\u2026`;
	return text;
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
			for (let up = 0; up < 6 && el && !near; up++) {
				if (el.tagName === "A" && el.getAttribute && el.getAttribute("href")) near = String(el.getAttribute("href"));
				if (!near && typeof el.querySelector === "function") {
					const a = el.querySelector("a[href]");
					if (a) near = String(a.getAttribute("href") ?? "");
				}
				el = el.parentElement;
			}
			const item = { k: "h", t: clean(h.textContent).slice(0, 60), href: near.slice(0, 120) };
			if (i < 3) {
				try {
					const chain = [];
					let p = h;
					for (let up = 0; up < 6 && p; up++) {
						chain.push(`${String(p.tagName ?? "")}.${String(p.className ?? "").slice(0, 40)}`);
						p = p.parentElement;
					}
					item.chain = chain.join(" < ");
					item.html = String(h.parentElement && h.parentElement.outerHTML ? h.parentElement.outerHTML : h.outerHTML ?? "")
						.replace(/\s+/g, " ")
						.slice(0, 1600);
				} catch {}
			}
			samples.push(item);
		}
		const ext = [];
		for (let i = 0; i < links.length; i++) {
			const a = links[i];
			const href = String(a.getAttribute("href") ?? "");
			if (!/^https?:\/\//i.test(href)) continue;
			if (/google\./.test(href)) continue;
			ext.push({ href: href.slice(0, 120), t: clean(a.textContent).slice(0, 60) });
			if (ext.length >= 5) break;
		}
		if (ext.length) samples.push({ k: "ext", items: ext });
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
	const extractAi = ${extractGoogleAi.toString()};
	const diag = ${googleDiagnostics.toString()};
	const pageState = ${googlePageState.toString()};
	const initial = pageState(document, location.href);
	const blocked = initial === "captcha" || initial === "consent";
	const results = blocked ? [] : extract(document, ${max});
	const ai = blocked ? "" : extractAi(document);
	const state = results.length > 0 ? "results" : initial;
	if (state === "verifying") {
		try {
			const btn = Array.from(document.querySelectorAll("a,button,input[type=submit]")).find((el) =>
				/^(Continue|Продолжить|Продовжити)$/i.test((el.textContent || el.value || "").trim()),
			);
			if (btn) btn.click();
		} catch {}
	}
	return JSON.stringify({ state, url: location.href, title: document.title, results, ai, pass: Number(extract.__pass) || 0, diag: diag(document) });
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
