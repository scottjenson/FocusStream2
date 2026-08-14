// FocusStream2 Phase 3 spike — forked from FocusStream's dashboard.js.
// Only the chrome.storage.local calls are replaced with a fetch() against
// the static sessions.json dump_sessions.py produces; timeline.js itself
// is untouched (see PHASES.md Phase 3, 2026-08-13 spike discussion).
//
// Not live: sessions.json is a point-in-time snapshot, so there's no
// chrome.storage.onChanged equivalent to wire up, and "Clear data" doesn't
// apply (rerun dump_sessions.py against fresh SQLite data instead). The
// snapshot-loading path also differs: timeline.js's chrome.storage.local.get
// calls for "snap:<id>" are intercepted by a tiny shim below rather than
// touching timeline.js, so the 3000+ line file stays a straight copy.

const log = (...args) => console.log("[FS2 dash]", ...args);

// Display-only host label (2026-08-13): S.hostOf(s) stays bundle-id-keyed
// for merge/chain/container grouping (spec's host-keying, unchanged in
// timeline.js) — but a bundle id ("com.microsoft.VSCode") is meaningless to
// a human in the score table or search results. App rows carry a separate
// appName field (dump_sessions.py) for exactly this; web rows have no
// appName, so hostOf()'s real hostname is already the right display text.
function displayHost(s) {
  return s.appName || window.FS_SCORING.hostOf(s);
}

let SESSIONS = [];
let LOCK_INTERVALS = [];

// --- snap: shim -------------------------------------------------------
// timeline.js calls chrome.storage.local.get(["snap:<id>", ...]) in four
// places, expecting back a { "snap:<id>": "data:image/jpeg;base64,..." }
// map. We don't have chrome.storage here, so we stub the minimal surface
// timeline.js actually uses and resolve each key against the snapshots/
// folder dump_sessions.py populated (session id -> "<id>.jpg" file, per
// its _snapshotFile field). Fetches happen once per id then cache, since
// the same snapshot is looked up repeatedly on hover.
const snapCache = new Map(); // id -> data URL or null (missing)
const snapFileById = new Map(); // populated once sessions.json loads

async function resolveSnap(id) {
  if (snapCache.has(id)) return snapCache.get(id);
  const file = snapFileById.get(id);
  if (!file) {
    snapCache.set(id, null);
    return null;
  }
  try {
    const res = await fetch(`snapshots/${file}`);
    if (!res.ok) throw new Error(res.status);
    const blob = await res.blob();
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

// Minimal chrome.storage.local.get(["snap:id", ...]) stand-in — enough for
// timeline.js's four call sites, all of which just await the promise and
// index the result by key.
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
  // Click-to-open (spec §6): web sessions have a real URL and open fine.
  // App sessions carry a synthetic app://<bundleId> URL — window.open on
  // that just fails silently in most browsers, which is an acceptable
  // no-op for this spike (see PHASES.md Phase 3 — activating the real app
  // is native-integration work, deferred past the spike).
  tabs: {
    create({ url }) {
      if (url.startsWith("app://")) {
        log(`click on app session (${url}) — no-op in the spike`);
        return;
      }
      window.open(url, "_blank", "noopener");
    },
  },
};

async function loadData() {
  const res = await fetch("sessions.json");
  const data = await res.json();
  SESSIONS = data.sessions;
  LOCK_INTERVALS = data.lockIntervals;
  snapFileById.clear();
  for (const s of SESSIONS) {
    if (s._snapshotFile) snapFileById.set(s.id, s._snapshotFile);
  }
  const bySource = {};
  for (const s of SESSIONS) bySource[s.source] = (bySource[s.source] || 0) + 1;
  log(`loaded ${SESSIONS.length} sessions`, bySource);
}

function renderCount() {
  document.getElementById("count").textContent = `${SESSIONS.length} sessions (static dump)`;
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
      const S = window.FS_SCORING;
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

// Score table — unchanged from FocusStream's dashboard.js, reading SESSIONS
// instead of chrome.storage. Also logs source so app/web rows are easy to
// eyeball separately while validating the model.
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
      kbd: a.keyboard || 0,
      copy: a.copy || 0,
      cut: a.cut || 0,
      paste: a.paste || 0,
      score: Math.round(score),
      band: S.bandFor(score),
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

  const header = ["source", "host", "title", "secs", "attended", "hb", "kbd", "copy", "cut", "paste", "score", "band", "start", "reason", "url"];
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
