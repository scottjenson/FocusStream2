// FocusStream2 dashboard shell — forked from FocusStream's dashboard.js
// (see PHASES.md Phase 5 fork notes and DECISIONS.md for what's
// deliberately different here).
//
// Only the data-loading and chrome.* surface differ from upstream:
// - loadData() reads live from a custom nc:// WKURLSchemeHandler
//   (OverlayPanel.swift), not chrome.storage.local — Swift owns the
//   SQLite connection, JS can't open it directly. Falls back to plain
//   "sessions.json" so this file still works under
//   testing/check-dashboard.mjs's plain-browser Playwright loop, which
//   has no nc:// handler.
// - fetch() against nc:// silently never reaches the registered scheme
//   handler in WKWebView — no scheme-task start log line at all,
//   "TypeError: Load failed". XMLHttpRequest does not have this problem,
//   so both data loads here use XHR instead of fetch.
// - window.chrome is a small shim (below) covering just what timeline.js
//   actually calls: storage.local.get(["snap:<id>", ...]) for snapshot
//   images (resolved against nc://snapshot/<id>, not chrome.storage) and
//   tabs.create({url}) for click-to-reopen (window.open for web sessions;
//   app sessions carry a synthetic app://<bundleId> url and no-op for now
//   — real native "open this document" is 5c, not yet built).
// - No "Clear data" button, no chrome.storage.onChanged listener: there's
//   no local extension storage here to clear or watch: SQLite is the
//   store, and it's supposed to just keep accumulating.
// - Score table gained a "source" column (app vs web) so mixed data is
//   easy to eyeball while validating the model; displayHost() prefers the
//   app-side appName field over hostOf()'s bundle-id (see that function).
// timeline.js/scoring.js/assembly.js/transit.js are untouched forks —
// don't add source-of-truth logic here that belongs in the audited
// call-site work (PHASES.md Phase 5, 5b) instead.

const log = (...args) => console.log("[FS2 dash]", ...args);

// Display-only host label: S.hostOf(s) stays bundle-id-keyed for
// merge/chain/container grouping (spec's host-keying, unchanged in the
// forked scoring/assembly modules) — but a bundle id
// ("com.microsoft.VSCode") is meaningless to a human in the score table or
// search results. App rows carry a separate appName field for exactly
// this; web rows have no appName, so hostOf()'s real hostname is already
// the right display text.
function displayHost(s) {
  return s.appName || window.FS_SCORING.hostOf(s);
}

let SESSIONS = [];
let LOCK_INTERVALS = [];

// --- snap: shim -------------------------------------------------------
// timeline.js calls chrome.storage.local.get(["snap:<id>", ...]) in
// several places, expecting back a { "snap:<id>": "data:image/jpeg;
// base64,..." } map. We don't have chrome.storage here, so we stub the
// minimal surface timeline.js actually uses and resolve each key against
// nc://snapshot/<id> (OverlayPanel.swift reads straight from
// ~/.focusstream2/snapshots/, the same real directory the native capture
// side writes to — no second copy). Fetches happen once per id then
// cache, since the same snapshot is looked up repeatedly on hover.
const snapCache = new Map(); // id -> data URL or null (missing)
const hasSnapshot = new Set(); // populated once sessions data loads

async function resolveSnap(id) {
  if (snapCache.has(id)) return snapCache.get(id);
  // nc:// only exists inside the real native host (see loadData()) — under
  // testing/check-dashboard.mjs's plain-browser Playwright loop there's no
  // scheme handler to answer it, so skip rather than let every session's
  // hover attempt log a fetch error for a scheme that can't work here.
  if (!hasSnapshot.has(id) || location.protocol !== "nc:") {
    snapCache.set(id, null);
    return null;
  }
  try {
    const blob = await new Promise((resolve, reject) => {
      const xhr = new XMLHttpRequest();
      xhr.open("GET", `nc://snapshot/${id}`);
      xhr.responseType = "blob";
      xhr.onload = () => (xhr.status === 200 ? resolve(xhr.response) : reject(new Error(String(xhr.status))));
      xhr.onerror = () => reject(new Error("XHR error"));
      xhr.send();
    });
    const dataUrl = await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result);
      reader.onerror = reject;
      reader.readAsDataURL(blob);
    });
    snapCache.set(id, dataUrl);
    return dataUrl;
  } catch (e) {
    log(`snapshot fetch failed for ${id}:`, e.message);
    snapCache.set(id, null);
    return null;
  }
}

// Minimal chrome.storage.local.get(["snap:id", ...]) / chrome.tabs.create
// stand-in — enough for what timeline.js actually calls.
window.chrome = {
  storage: {
    local: {
      async get(keys) {
        const out = {};
        for (const key of keys) {
          if (!key.startsWith("snap:")) continue;
          const id = key.slice("snap:".length);
          out[key] = await resolveSnap(id);
        }
        return out;
      },
    },
  },
  // Click-to-open: web sessions have a real URL and open fine. App
  // sessions carry a synthetic app://<bundleId> url — window.open on that
  // just fails silently, which is an acceptable no-op for now (real
  // native "open this document" via document_path is 5c, not yet built —
  // see PHASES.md Phase 5).
  tabs: {
    create({ url }) {
      if (url.startsWith("app://")) {
        log(`click on app session (${url}) — no native open yet (5c)`);
        return;
      }
      window.open(url, "_blank", "noopener");
    },
  },
};

async function loadData() {
  // nc://sessions — a custom WKURLSchemeHandler (OverlayPanel.swift)
  // answers this with a live SQLite query every time, no file on disk, so
  // there's no staleness question (see PHASES.md Phase 5). Falls back to
  // the plain-HTTP "sessions.json" path so this file still works unchanged
  // under testing/check-dashboard.mjs's plain-browser Playwright loop,
  // which has no nc:// handler to intercept it — see that fixture file.
  const url = location.protocol === "nc:" ? "nc://sessions" : "sessions.json";
  const data = await new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open("GET", url);
    xhr.onload = () => {
      try {
        resolve(JSON.parse(xhr.responseText));
      } catch (e) {
        reject(e);
      }
    };
    xhr.onerror = () => reject(new Error(`XHR error, status=${xhr.status}`));
    xhr.send();
  });
  SESSIONS = data.sessions;
  LOCK_INTERVALS = data.lockIntervals;
  hasSnapshot.clear();
  for (const s of SESSIONS) {
    if (s._hasSnapshot) hasSnapshot.add(s.id);
  }
  const bySource = {};
  for (const s of SESSIONS) bySource[s.source] = (bySource[s.source] || 0) + 1;
  log(`loaded ${SESSIONS.length} sessions`, bySource);
}

function renderCount() {
  document.getElementById("count").textContent = `${SESSIONS.length} sessions`;
}

async function render() {
  window.renderTimeline?.(SESSIONS, LOCK_INTERVALS);
  renderCount();
}

// Search (spec §6) — unchanged logic from FocusStream's dashboard.js,
// reading from the in-memory SESSIONS array instead of chrome.storage.
{
  const input = document.getElementById("search");
  const resultsEl = document.getElementById("search-results");

  function matches(session, words) {
    const hay = `${session.title || ""} ${session.url || ""} ${session.pageText || ""}`.toLowerCase();
    return words.every((w) => hay.includes(w));
  }

  function groupResults(sessionList) {
    const byUrl = new Map();
    for (const s of sessionList) {
      if (!byUrl.has(s.url)) byUrl.set(s.url, new Map());
      const byTitle = byUrl.get(s.url);
      const t = s.title || s.url;
      const prev = byTitle.get(t);
      if (!prev || s.endTime > prev.endTime) byTitle.set(t, s);
    }
    const rows = [];
    for (const byTitle of byUrl.values()) rows.push(...byTitle.values());
    rows.sort((a, b) => b.endTime - a.endTime);
    return rows;
  }

  function relTime(ms) {
    const mins = Math.round((Date.now() - ms) / 60000);
    if (mins < 1) return "just now";
    if (mins < 60) return `${mins}m ago`;
    const hrs = Math.round(mins / 60);
    if (hrs < 24) return `${hrs}h ago`;
    const days = Math.round(hrs / 24);
    return `${days}d ago`;
  }

  function renderResults(rows) {
    resultsEl.innerHTML = "";
    if (rows.length === 0) {
      const empty = document.createElement("div");
      empty.className = "sr-empty";
      empty.textContent = "No matches";
      resultsEl.appendChild(empty);
    } else {
      for (const s of rows.slice(0, 20)) {
        const a = document.createElement("a");
        a.className = "sr-row";
        a.href = s.url;
        a.target = "_blank";
        a.rel = "noopener";
        const title = document.createElement("div");
        title.className = "sr-title";
        title.textContent = s.title || s.url;
        const meta = document.createElement("div");
        meta.className = "sr-meta";
        meta.textContent = `${displayHost(s)} — ${relTime(s.endTime)}`;
        a.appendChild(title);
        a.appendChild(meta);
        resultsEl.appendChild(a);
      }
    }
    resultsEl.hidden = false;
  }

  function runSearch() {
    const q = input.value.trim().toLowerCase();
    if (!q) {
      resultsEl.hidden = true;
      return;
    }
    const words = q.split(/\s+/);
    const matched = SESSIONS.filter((s) => matches(s, words));
    renderResults(groupResults(matched));
  }

  input.addEventListener("input", runSearch);
  input.addEventListener("focus", () => {
    if (input.value.trim()) runSearch();
  });
  input.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      resultsEl.hidden = true;
      input.blur();
    }
  });
  document.addEventListener("click", (e) => {
    if (!e.target.closest("#search-wrap")) resultsEl.hidden = true;
  });
}

// Score table: every loaded session scored with the live §6 formula
// (window.FS_SCORING — same functions the timeline renders with), sorted
// by score. Logged as console.table AND copied to the clipboard as TSV.
// Same column set as FocusStream's, plus a leading "source" column (app
// vs web) so mixed data is easy to eyeball while validating the model.
document.getElementById("scores").addEventListener("click", async () => {
  const S = window.FS_SCORING;
  const rows = SESSIONS.map((s) => {
    const a = s.activity || {};
    const score = S.scoreSession(s);
    return {
      source: s.source,
      host: displayHost(s),
      title: (s.title || "").slice(0, 30),
      secs: Math.round((s.endTime - s.startTime) / 1000),
      attended: S.attendedSeconds(s),
      hb: s.heartbeats || 0,
      aud: Math.round((s.audibleMs || 0) / 1000),
      kbd: a.keyboard || 0,
      copy: a.copy || 0,
      cut: a.cut || 0,
      paste: a.paste || 0,
      dl: a.download || 0,
      keyGap: s.lastKeyGapMs ?? "",
      click: a.click || 0,
      mouse: a.mouse || 0,
      scroll: a.scroll || 0,
      scr: s.scrollable === undefined ? "?" : s.scrollable ? "y" : "n",
      score: Math.round(score),
      band: S.bandFor(score),
      tabId: s.tabId,
      opener: s.openerTabId ?? "",
      start: s.startTime,
      reason: s.endReason,
      url: (s.url || "").slice(0, 80),
    };
  }).sort((x, y) => y.score - x.score);
  console.table(rows);
  const bands = ["high", "medium", "low"].map(
    (b) => `${rows.filter((r) => r.band === b).length} ${b}`
  );
  log("bands:", bands.join(" / "), `of ${rows.length}`);

  const header = ["source", "host", "title", "secs", "attended", "hb", "aud", "kbd", "copy", "cut", "paste", "dl", "keyGap", "click", "mouse", "scroll", "scr", "score", "band", "tabId", "opener", "start", "reason", "url"];
  const tsv = [header.join("\t"), ...rows.map((r) => header.map((h) => r[h]).join("\t"))].join("\n");
  const btn = document.getElementById("scores");
  try {
    await navigator.clipboard.writeText(tsv);
    btn.textContent = "Copied!";
  } catch (e) {
    log("clipboard write failed:", e.message);
    btn.textContent = "See console";
  }
  setTimeout(() => (btn.textContent = "Score table"), 1500);
});

// Ribbon view toggle — unchanged from FocusStream's dashboard.js.
{
  const toggleBtn = document.getElementById("ribbon-mode-toggle");
  const labelFor = (mode) => (mode === "cards" ? "Classic view" : "Card view");
  toggleBtn.textContent = labelFor(window.FS_getRibbonMode?.() ?? "cards");
  toggleBtn.addEventListener("click", () => {
    const current = window.FS_getRibbonMode?.() ?? "cards";
    const next = current === "cards" ? "blocks" : "cards";
    window.setRibbonMode?.(next);
    toggleBtn.textContent = labelFor(next);
  });
}

(async () => {
  await loadData();
  await render();
})();
