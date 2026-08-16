// Playwright smoke check for Sources/Dashboard/ — serves it over plain
// HTTP and loads it headless, outside the native WKWebView, so syntax and
// rendering errors can be caught in a fast self-contained loop before
// wiring into OverlayPanel.swift. See PHASES.md Phase 5.
//
// Usage: node testing/check-dashboard.mjs
// Exits non-zero on any page error / console error / failed request.

import { chromium } from "playwright";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DASHBOARD_DIR = path.join(__dirname, "..", "Sources", "FocusStream2", "Dashboard");
const FIXTURE_SESSIONS = path.join(__dirname, "fixtures", "sessions.json");
const STAGING_LINK = path.join(DASHBOARD_DIR, "sessions.json");
const PORT = 8791;
const SCREENSHOT_PATH = path.join(__dirname, "last-render.png");

import fs from "node:fs";

function stageFixture() {
  // dashboard.js's loadData() falls back to plain fetch("sessions.json")
  // when not running under the nc:// scheme (see that file's comment) —
  // symlink the fixture in next to index.html for the duration of the
  // check, removed after, so Sources/Dashboard/ never carries a committed
  // data file (the whole point of the nc:// bridge is no file on disk in
  // the real app).
  if (fs.existsSync(STAGING_LINK)) fs.rmSync(STAGING_LINK);
  fs.symlinkSync(FIXTURE_SESSIONS, STAGING_LINK);
}

function unstageFixture() {
  if (fs.existsSync(STAGING_LINK)) fs.rmSync(STAGING_LINK);
}

function startServer() {
  return new Promise((resolve, reject) => {
    const proc = spawn("python3", ["-m", "http.server", String(PORT)], {
      cwd: DASHBOARD_DIR,
      stdio: ["ignore", "pipe", "pipe"],
    });
    proc.stderr.once("data", () => resolve(proc)); // http.server logs its "Serving..." line to stderr
    proc.once("error", reject);
    setTimeout(() => resolve(proc), 1000); // fallback if stderr line format changes
  });
}

async function main() {
  stageFixture();
  const server = await startServer();
  const errors = [];

  try {
    const browser = await chromium.launch();
    const page = await browser.newPage({ viewport: { width: 900, height: 600 } });

    page.on("console", (msg) => {
      if (msg.type() === "error") errors.push(`[console.error] ${msg.text()}`);
    });
    page.on("pageerror", (err) => errors.push(`[pageerror] ${err.message}`));
    page.on("requestfailed", (req) => {
      // Missing sessions.json etc. shows up here — informative, not
      // necessarily fatal (e.g. before a data file exists yet).
      errors.push(`[requestfailed] ${req.url()} — ${req.failure()?.errorText}`);
    });

    const response = await page.goto(`http://localhost:${PORT}/index.html`, {
      waitUntil: "networkidle",
      timeout: 15000,
    });

    if (!response || !response.ok()) {
      errors.push(`[navigation] index.html responded ${response?.status()}`);
    }

    await page.waitForTimeout(500); // let any deferred render settle
    await page.screenshot({ path: SCREENSHOT_PATH });

    await browser.close();
  } finally {
    server.kill();
    unstageFixture();
  }

  console.log(`screenshot: ${SCREENSHOT_PATH}`);

  if (errors.length) {
    console.log(`\n${errors.length} issue(s) found:`);
    for (const e of errors) console.log(`  ${e}`);
    process.exit(1);
  }

  console.log("no console/page/request errors detected");
  process.exit(0);
}

main().catch((err) => {
  console.error("check-dashboard.mjs failed:", err);
  process.exit(1);
});
