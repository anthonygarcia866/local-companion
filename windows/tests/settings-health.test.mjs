// Settings → Health (owner 2026-12-31): the open problems the PC's health
// checks found, as Rust reads them (health_read); the status line says when
// the checks last ran, or that they stopped or never ran.

import { test } from "node:test";
import assert from "node:assert/strict";
import { installFakeDom } from "./fakedom.mjs";

installFakeDom();
const { healthSection } = await import("../src/settings/health.ts");
const { replies } = await import("./tauri.mjs");

const tick = async () => { for (let i = 0; i < 4; i++) await new Promise((r) => setTimeout(r, 0)); };
const role = (el, r) => el.find("div").filter((x) => x.getAttribute("data-role") === r);
const now = Math.floor(Date.now() / 1000);

test("open problems are listed with their check's name; the status says when the checks ran", async () => {
  replies.set("health_read", {
    alerts: [
      { key: "api-key-refused", source: "Claude API", text: "The Claude API key saved in Glim is refused (401).", first: now - 3600, last: now },
      { key: "keepalive-main", source: "keep-alive", text: "The Remote Control server isn't running.", first: now - 60, last: now },
    ],
    checked_at: now - 300,
    checks_running: true,
  });
  const el = healthSection();
  await tick();
  const alerts = role(el, "health-alert");
  assert.equal(alerts.length, 2);
  assert.match(alerts[0].textContent, /Claude API/);
  assert.match(alerts[0].textContent, /refused \(401\)/);
  assert.match(alerts[1].textContent, /keep-alive/);
  assert.equal(role(el, "health-none").length, 0);
  assert.match(role(el, "health-status")[0].textContent, /^Last checked /);
});

test("no problems says so; stopped or never-run checks are said plainly", async () => {
  replies.set("health_read", { alerts: [], checked_at: now - 7200, checks_running: false });
  let el = healthSection();
  await tick();
  assert.equal(role(el, "health-alert").length, 0);
  assert.equal(role(el, "health-none")[0].textContent, "No problems found.");
  assert.match(role(el, "health-status")[0].textContent, /^The health checks stopped: last run /);

  replies.set("health_read", { alerts: [], checked_at: 0, checks_running: false });
  el = healthSection();
  await tick();
  assert.equal(role(el, "health-status")[0].textContent, "The health checks haven't run on this PC.");
});
