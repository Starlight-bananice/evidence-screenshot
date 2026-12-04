const excluded = [
  "nav", "aside", "footer", "form", "button", "textarea", "input", "script", "style", "noscript",
  "[hidden]", "[aria-hidden=true]", "[role=navigation]", "[role=dialog]", "[role=menu]",
  "[role=button]", "[contenteditable=true]", "[class*=recommend i]", "[class*=related i]",
  "[class*=sidebar i]", "[class*=toolbar i]", "[class*=modal i]", "[class*=popup i]",
  "[class*=searchbar i]", "[class*=AppHeader]", ".topbar-wrapper"
].join(",");
const contentHeaders = "article,main,[role=article],[role=main],[class*=post i],[class*=article i]";
const title = "h1,h2,[role=heading],#activity-name,#js_title,[itemprop=headline]";
const blockTags = "h1,h2,h3,p,li,blockquote,pre,div,section,td,dd,dt,article";
const browserSearchStyle = Symbol.for("linkword.captureSearchStyle");

function suppressSearch() {
  CSS.highlights?.delete("linkdoc-keyword");
  window.getSelection()?.removeAllRanges();
  if (document[browserSearchStyle] || !CSS.supports("selector(::search-text)")) return;
  const rules = `
    ::search-text { background-color: transparent; color: inherit; text-decoration: none; }
    ::search-text:current { background-color: transparent; color: inherit; text-decoration: none; }
  `;
  try {
    if (typeof CSSStyleSheet === "function") {
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(rules);
      document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      document[browserSearchStyle] = sheet;
      return;
    }
  } catch {
    // Some pages replace CSSStyleSheet even when selector support is available.
  }
  const style = document.createElement("style");
  style.textContent = rules;
  (document.head || document.documentElement).append(style);
  document[browserSearchStyle] = style;
}

function restoreSearch() {
  const sheet = document[browserSearchStyle];
  if (!sheet) return;
  if (sheet.nodeType === 1) sheet.remove();
  else document.adoptedStyleSheets = document.adoptedStyleSheets.filter(item => item !== sheet);
  delete document[browserSearchStyle];
}

function accountRects() {
  const selectors = new Set([
    "header [aria-label='Account menu' i]", "header [aria-label^='Google Account' i]",
    "[aria-label='账户菜单']", "[aria-label='账号菜单']", "[aria-label='个人账户']",
    "[class*=topbar i] [class*=userInfo i]", "[class*=navbar i] [class*=userInfo i]",
    "[class*=topbar i] [class*=userAvatar i]", "[class*=navbar i] [class*=userAvatar i]",
    "[class*=header i] [class*=userMenu i]", "[class*=header i] [class*=profileMenu i]"
  ]);
  const hostname = location.hostname;
  if (hostname === "mbd.baidu.com" || hostname === "haokan.baidu.com" || hostname.endsWith(".baidu.com")) {
    selectors.add(".topbar-wrapper ._3EqGX");
    selectors.add(".topbar-wrapper ._3Isr_");
    selectors.add("#s-top-username, #s_username_top, .s-top-username");
    selectors.add("#haokan-header [class*=user i], [class*=header i] [class*=userInfo i]");
  }
  if (hostname === "zhihu.com" || hostname.endsWith(".zhihu.com")) {
    selectors.add(".AppHeader-profileMenu, .AppHeader-profileEntry");
  }
  if (hostname === "weibo.com" || hostname.endsWith(".weibo.com")) {
    selectors.add('[class*="_avatarItem_"]');
  }
  const rects = [];
  for (const el of document.querySelectorAll([...selectors].join(","))) {
    if (el.closest("article, [role=article], #js_content")) continue;
    const css = getComputedStyle(el);
    if (css.display === "none" || css.visibility !== "visible") continue;
    const box = el.getBoundingClientRect();
    if (box.width < 4 || box.height < 4 || box.width > 320 || box.height > 105 ||
        box.left < innerWidth * 0.40 || box.top > Math.min(140, innerHeight * 0.25) || box.bottom < 0)
      continue;
    const x = Math.max(0, Math.floor(box.left - 4));
    const y = Math.max(0, Math.floor(box.top - 4));
    const right = Math.min(innerWidth, Math.ceil(box.right + 4));
    const bottom = Math.min(innerHeight, Math.ceil(box.bottom + 4));
    if (right > x && bottom > y) rects.push({x, y, width: right - x, height: bottom - y});
  }
  return rects;
}

function snapshot(matched = false) {
  const code = performance.getEntriesByType("navigation")[0]?.responseStatus;
  return {url: location.href, width: innerWidth, viewportHeight: innerHeight,
    scrollX, scrollY, matched, accessBlocked: accessBlocked(), pageMissing: [404, 410].includes(code),
    redactions: accountRects()};
}

function accessBlocked() {
  const blockers = document.querySelectorAll(
    'input[type=password],input[placeholder*="验证码"],input[autocomplete=one-time-code],iframe[src*="passport"],iframe[src*="login"],iframe[src*="captcha"]');
  return [...blockers].some(el => {
    const rect = el.getBoundingClientRect();
    const style = getComputedStyle(el);
    return rect.width >= 80 && rect.height >= 20 && rect.bottom > 0 && rect.right > 0 &&
      rect.top < innerHeight && rect.left < innerWidth &&
      style.visibility === "visible" && style.display !== "none";
  });
}

function inViewport(el) {
  const rect = el.getBoundingClientRect();
  if (rect.width < 8 || rect.height < 8 || rect.right <= 0 || rect.bottom <= 0 ||
      rect.left >= innerWidth || rect.top >= innerHeight) return false;
  const style = getComputedStyle(el);
  return style.visibility === "visible" && style.opacity !== "0";
}

async function waitForContent(afterScroll) {
  const start = performance.now();
  const deadline = start + 12000;
  const minimum = afterScroll ? 600 : 4000;
  let lastChange = start;
  let previous = "";
  while (true) {
    const text = document.body?.innerText?.trim() ?? "";
    const media = [...document.querySelectorAll("img,video,svg,canvas,iframe,embed,object")].filter(inViewport);
    const images = media.filter(el => el.tagName === "IMG");
    const loadingText = /^(?:正在加载|加载中|loading)[\s.…。]*$/i.test(text);
    const hasContent = !loadingText && (text.length > 0 ||
      media.some(el => el.tagName !== "IMG" || el.naturalWidth > 0));
    const busy = [...document.querySelectorAll('[aria-busy="true"]')].some(inViewport);
    const ready = hasContent && document.readyState === "complete" && !busy &&
      document.fonts?.status !== "loading" && images.every(img => img.complete);
    const state = JSON.stringify([location.href, innerWidth, innerHeight, scrollX, scrollY,
      text.length, text.slice(0, 1200), images.map(img => [img.currentSrc, img.clientWidth, img.clientHeight])]);
    const now = performance.now();
    if (!ready || state !== previous) lastChange = now;
    if (ready && now - start >= minimum && now - lastChange >= 800) return true;
    if (now >= deadline) return false;
    previous = state;
    await new Promise(resolve => setTimeout(resolve, 250));
  }
}

function visibleText(el) {
  if (!el || el.closest(excluded)) return false;
  const header = el.closest("header");
  if (header && !header.closest(contentHeaders) && !el.closest(title)) return false;
  for (let cur = el; cur; cur = cur.parentElement) {
    const style = getComputedStyle(cur);
    if (style.display === "none" || style.visibility !== "visible" || style.opacity === "0") return false;
  }
  return true;
}

function findRanges(root, patterns) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let node, block, value = "", spans = [];
  const hits = patterns.map(() => []);
  const eligibility = new WeakMap();
  const check = el => {
    if (!eligibility.has(el)) eligibility.set(el, visibleText(el));
    return eligibility.get(el);
  };

  function finishBlock() {
    if (!value) return;
    patterns.forEach((pattern, group) => {
      for (const match of value.matchAll(pattern)) {
        if (hits[group].length >= 180) break;
        const end = match.index + match[0].length;
        const first = spans.find(span => span.end > match.index);
        const last = spans.find(span => span.end >= end);
        const range = document.createRange();
        range.setStart(first.node, match.index - first.start);
        range.setEnd(last.node, end - last.start);
        if (rangeRects(range).length) hits[group].push(range);
      }
    });
    value = "";
    spans = [];
  }

  while ((node = walker.nextNode())) {
    const parent = node.parentElement;
    if (!parent || !node.length) continue;
    const group = parent.closest(blockTags) || root;
    const shown = check(parent);
    if (group !== block || !shown) finishBlock();
    block = group;
    if (!shown) continue;
    spans.push({node, start: value.length, end: value.length + node.length});
    value += node.data;
  }
  finishBlock();
  return hits;
}

function rangeRects(range) {
  return [...range.getClientRects()].filter(rect => rect.width > 1 && rect.height > 1);
}

function exposed(range) {
  const rects = rangeRects(range);
  return rects.length > 0 && rects.every(rect => {
    if (rect.top < 0 || rect.bottom > innerHeight || rect.left < 0 || rect.right > innerWidth) return false;
    const hit = document.elementFromPoint((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2);
    return hit && range.intersectsNode(hit);
  });
}

if (phase === "finish") {
  restoreSearch();
  return snapshot();
}
if (phase === "ready" || phase === "settle") {
  const contentReady = await waitForContent(phase === "settle");
  return {...snapshot(), contentReady};
}
suppressSearch();
if (!document.body || !groups.length || /^(image|video)\//.test(document.contentType)) return snapshot();

const escape = word => word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const patterns = groups.map(words => new RegExp(words.map(escape).join("|"), "giu"));
const hits = findRanges(document.body, patterns);

if (hits.every(group => group.some(exposed))) return snapshot(true);
if (hits.some(group => !group.length)) return snapshot();

const starting = [scrollX, scrollY];
const distance = range => {
  const rect = range.getBoundingClientRect();
  return Math.max(0, -rect.top, rect.bottom - innerHeight);
};
const candidates = hits.filter(group => !group.some(exposed)).flat().sort((a, b) =>
  distance(a) - distance(b) || a.getBoundingClientRect().top - b.getBoundingClientRect().top);
const ancestors = new Map();

for (const range of candidates.slice(0, 18)) {
  const before = range.getBoundingClientRect();
  const margin = Math.min(100, innerHeight / 4);
  const desired = before.bottom > innerHeight ? before.bottom - innerHeight + margin : before.top - margin;
  if (desired !== 0 && Math.abs(desired) < innerHeight * 1.5) {
    window.scrollBy({top: desired, behavior: "instant"});
  } else {
    const anchor = range.startContainer.parentElement;
    for (let el = anchor.parentElement; el; el = el.parentElement) {
      if (!ancestors.has(el) && (el.scrollHeight > el.clientHeight || el.scrollWidth > el.clientWidth))
        ancestors.set(el, [el.scrollLeft, el.scrollTop]);
    }
    anchor.scrollIntoView({block: "center", inline: "nearest", behavior: "instant"});
  }
  if (hits.every(group => group.some(exposed))) return snapshot(true);
}

for (const [el, [left, top]] of ancestors) el.scrollTo({left, top, behavior: "instant"});
window.scrollTo({left: starting[0], top: starting[1], behavior: "instant"});
return snapshot();
