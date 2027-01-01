// Settings → Health (owner 2026-12-31): the problems this PC's health checks
// found, such as a refused Claude key or a keep-alive server that stopped.
// The checks run outside Glim every 15 minutes and keep the list; Rust only
// reads it (health.rs) and the page only shows it. The tray's tooltip counts
// the same problems. Read again each time the Settings window comes to the front.

import { Bridge, type Health } from "../core/bridge";
import { h, clear } from "../views/dom";
import { t } from "../i18n/i18n";

let listening = false;
let reload: (() => void) | null = null;

export function healthSection(): HTMLElement {
  const list = h("div", { style: "display:flex;flex-direction:column;gap:8px", "data-role": "health-list" });
  const status = h("div", { class: "hint", "data-role": "health-status", role: "status" });

  function draw(health: Health) {
    clear(list);
    if (health.alerts.length === 0) {
      list.append(h("div", { class: "hint", "data-role": "health-none", text: t("No problems found.") }));
    }
    for (const a of health.alerts) {
      list.append(h(
        "div",
        { class: "pill-group", "data-role": "health-alert" },
        h("h3", { text: a.source }),
        h("div", { text: a.text }),
        h("div", { class: "hint", text: t("Since {time}", { time: new Date(a.first * 1000).toLocaleString() }) }),
      ));
    }
    status.textContent = !health.checked_at
      ? t("The health checks haven't run on this PC.")
      : health.checks_running
        ? t("Last checked {time}.", { time: new Date(health.checked_at * 1000).toLocaleString() })
        : t("The health checks stopped: last run {time}.", { time: new Date(health.checked_at * 1000).toLocaleString() });
  }

  function load() {
    void Bridge.healthRead().then((hl) => draw(hl ?? { alerts: [], checked_at: 0, checks_running: false }));
  }
  reload = load;
  load();
  // Settings brought back to the front: read the list again.
  if (!listening && typeof window.addEventListener === "function") {
    listening = true;
    window.addEventListener("focus", () => reload?.());
  }

  return h(
    "section",
    { id: "settings-health" },
    h("h2", {}, h("span", { text: t("Health") })),
    h("div", { class: "hint", text: t("Problems this PC's health checks found, such as a refused Claude key or a stopped keep-alive server. They are also passed on to you in your Claude Code sessions. Glim only reads this list; nothing here is sent anywhere.") }),
    status,
    list,
  );
}
