// Thin wrapper over the Tauri commands/events. Every call is a no-op when the
// page is opened in a plain browser, so the island can be iterated on with
// `npm run dev` alone.

import type { BuildWait, UpdateResult } from "./update-notice";
import type { ResumeCard } from "../views/resume";
import type { LearnView } from "./learn";

/** What is remembered (memory::Memory). */
/** Settings → Health (health.rs): open problems from the PC's health checks. */
export interface HealthAlert {
  key: string;
  source: string;
  text: string;
  first: number;
  last: number;
}
export interface Health {
  alerts: HealthAlert[];
  checked_at: number;
  checks_running: boolean;
}
export interface Memory {
  rules: string[];
  facts: string[];
}
import { invoke } from "@tauri-apps/api/core";
import { emitTo, listen } from "@tauri-apps/api/event";
import { getCurrentWebview } from "@tauri-apps/api/webview";
import type { Settings } from "./state";
import type { PingKind } from "./phone";
import type { RecapHistory, RecapPrefs } from "../recap/summary";

export const IS_TAURI =
  typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;

async function call<T>(cmd: string, args?: Record<string, unknown>): Promise<T | null> {
  if (!IS_TAURI) return null;
  try {
    return await invoke<T>(cmd, args);
  } catch (err) {
    console.error(`[glim] ${cmd} failed`, err);
    return null;
  }
}

export interface BootInfo {
  settings: Settings;
  /** Logical screen rect of the monitor the island lives on. */
  screen: { x: number; y: number; width: number; height: number; scale: number };
  version: string;
  hookPath: string;
  /** False where the OS has no global cursor (Wayland): see Island.followPageCursor. */
  cursorPoll: boolean;
}

/** The built-in pause entries, locked (src-tauri/src/capture/sensitive.rs). */
export interface PauseBuiltins {
  apps: string[];
  sites: string[];
}

/** A built-in app of the writing checker (src-tauri/src/writing/apps.rs). */
export interface KnownApp {
  exe: string;
  name: string;
  defaultOn: boolean;
  /** Relaxed chat rules. */
  chat: boolean;
  /** Fixes are typed (else suggestions only). */
  fixes: boolean;
}

export const Bridge = {
  boot: () => call<BootInfo>("boot"),
  /** The system's languages as the webview sees them, for Rust's own texts (i18n.rs). */
  setSystemLanguages: (languages: string[]) => call<void>("set_system_languages", { languages }),

  saveSettings: (settings: Settings) => call<void>("save_settings", { settings }),
  /** The Settings page has drawn (`ok`) or failed to: one line in glim.log. */
  settingsPage: (ok: boolean) => call<void>("settings_page", { ok }),
  /** The Settings page heard settings-opened / settings-check: it is alive (webview_health.rs). */
  settingsAlive: () => call<void>("settings_page_alive"),

  /** Shrink the window down to the invisible wake strip (hidden) or back to full. */
  setCollapsed: (collapsed: boolean) => call<void>("set_collapsed", { collapsed }),

  /**
   * Pushes the island shape in window coordinates. Rust flips click-through from
   * its own cursor poll, so the flag is never a frame behind a click.
   */
  setIslandRect: (x: number, y: number, width: number, height: number) =>
    call<void>("set_island_rect", { x, y, width, height }),

  /** Give the window keyboard focus (chat field) and take it away again. */
  focusWindow: (focused: boolean) => call<void>("focus_window", { focused }),
  /** A box on a card borrows the keyboard (`on`), then gives it back to the
   *  window the user was typing in before (core/keyboard.ts). */
  lendKeyboard: (on: boolean) => call<void>("lend_keyboard", { on }),
  /** Settings → Calendar: the calendars classic Outlook has open (empty if it isn't running). */
  calendarCalendars: () => call<{ id: string; name: string; mailbox?: string; default: boolean }[]>("calendar_calendars"),
  /** The calendar card's Join: Rust opens that event's checked Teams/Zoom link. */
  calendarJoin: (generation: number, index: number) => call<void>("calendar_join", { generation, index }),

  reposition: () => call<void>("reposition"),

  /** The closed pill is being dragged: Rust moves the window with the cursor
   *  and snaps it to the nearest dock on release ("placement" event). */
  dockDragStart: () => call<void>("dock_drag_start"),
  /** Settings' position picker: the dock on the island's own display. */
  setDock: (dock: string) => call<void>("set_dock", { dock }),
  /** Where the island is docked on its display. */
  placement: () => call<{ dock: string; vertical: boolean } | undefined>("placement"),
  /** Normal (the pill), ember or hidden: Settings' picker and the ember's click. */
  setVisibility: (visibility: string) => call<void>("set_visibility", { visibility }),
  /** The ember's click with writing suggestions waiting (on), the island
   *  closing after it (off): the pill without changing the saved mode. */
  setPeek: (on: boolean) => call<void>("set_peek", { on }),
  /** What is on screen: pill, ember, hidden or the recording indicator. */
  presenceInfo: () =>
    call<{ kind: string; visibility: "normal" | "ember" | "hidden"; recording: boolean } | undefined>("presence_info"),

  /** Displays the island can be pinned to: `key` is what `settings.screen` stores. */
  listMonitors: () => call<{ key: string; label: string }[]>("list_monitors"),

  /** Only a page on this machine opens: Rust checks it against net/'s allowlist. */
  openUrl: (url: string) => call<void>("open_url", { url }),

  /** "Open terminal" → opens the folder in VS Code when `code` is on PATH. */
  openInVSCode: (path: string | null) => call<boolean>("open_in_vscode", { path }),

  /**
   * "Open terminal": the window the session runs in when Rust found it
   * (Windows), else the folder in VS Code.
   */
  openSession: (sessionId: string | null, path: string | null) =>
    call<boolean>("open_session", { sessionId, path }),

  /** The Claude desktop app, for the Claude Desktop pill (Windows only). */
  openClaudeDesktop: () => call<boolean>("open_claude_desktop"),

  /** The diff card's ↗: an existing file, in VS Code; never launched by its type. */
  openFileInVSCode: (path: string) => call<boolean>("open_file_in_vscode", { path }),

  quit: () => call<void>("quit_app"),

  // Writing fixes (1b): ids only. Rust types or copies the checker's own
  // words, never text from here.
  /** A fix button: replacement `choice` of row `index` of list `checkId`. */
  writingFix: (checkId: number, index: number, choice: number) => call<void>("writing_fix", { checkId, index, choice }),
  /** The mini lantern's popover opened or closed (1e): Rust lays its window out. */
  bubblePopover: (open: boolean) => call<void>("bubble_popover", { open }),
  /** The live preview's "…" was clicked: Rust makes its window taller (live_window.rs). */
  liveExpand: (open: boolean) => call<void>("live_expand", { open }),
  /** The live preview's page listens now: Rust sends the revision that came before it. */
  livePageReady: () => call<void>("live_page_ready"),
  liveStatus: () => call<LiveStatus>("live_status"),
  /** Rewrite… in the mini lantern's popover: the same as Ctrl+Alt+Shift+R. */
  bubbleRewrite: () => call<void>("bubble_rewrite"),
  /** Apply all: every row of list `checkId`, each with its first replacement. */
  writingFixAll: (checkId: number) => call<void>("writing_fix_all", { checkId }),
  /** A Copy button (fields Glim can't type in). */
  writingCopy: (checkId: number, index: number, choice: number) => call<void>("writing_copy", { checkId, index, choice }),
  /** Ignore on a row (§7a.3): that word isn't flagged again until Glim quits. Ids only. */
  writingIgnore: (checkId: number, index: number) => call<void>("writing_ignore", { checkId, index }),
  // The rewrite (1c): a tone id, or which rewrite; never text.
  /** A tone on the Rewrite card: sends the paragraph to the Claude API. */
  writingRewrite: (tone: string) => call<void>("writing_rewrite", { tone }),
  /** "Check with AI": the paragraph the caret is in goes to Claude (Haiku). */
  writingAiCheck: () => call<void>("writing_ai_check"),
  /** "Use this": types rewrite `id` in (1b's apply path). */
  writingRewriteApply: (id: number) => call<void>("writing_rewrite_apply", { id }),
  writingRewriteCopy: (id: number) => call<void>("writing_rewrite_copy", { id }),
  writingRewriteDismiss: () => call<void>("writing_rewrite_dismiss"),
  /** Dismiss: the list goes until the text changes. */
  writingDismiss: () => call<void>("writing_dismiss"),

  openSettingsWindow: () => call<void>("open_settings_window"),

  /** Writes to the app's log file (%LOCALAPPDATA%\Glim\glim.log), next to the Rust lines. */
  log: (message: string) => call<void>("log_line", { message }),

  // ── Claude Code hooks ─────────────────────────────────────────────────────
  hooksStatus: () => call<HookStatus>("hooks_status"),
  // Settings → AI (1c). The key goes to Rust once, on Save; only {set, hint}
  // ever comes back. Errors are Rust's words (never the key).
  aiKeyStatus: () => call<AiKeyStatus>("ai_key_status"),
  aiKeySave: (key: string) => callOrThrow<AiKeyStatus>("ai_key_save", { key }),
  aiKeyRemove: () => callOrThrow<AiKeyStatus>("ai_key_remove"),
  // Phone notifications (docs/phone-plan.md): only a kind, a pill and its
  // project go to Rust; phone.rs writes the text and decides whether it goes.
  phoneNotify: (kind: PingKind, pillId: string, project: string) => call<void>("phone_notify", { kind, pillId, project }),
  phoneTest: () => callOrThrow<void>("phone_test"),
  /** Ms since the last keyboard or mouse input on this PC, or null. */
  phoneIdleMs: () => call<number>("phone_idle_ms"),
  /** Settings → Remote: the switch, the list, each entry's status. */
  keepAliveStatus: () => call<KeepAliveStatus>("keepalive_status"),
  /** `consent`: the card's "Turn on" (needed once before the first on). */
  keepAliveSet: (on: boolean, consent: boolean) => callOrThrow<KeepAliveStatus>("keepalive_set", { on, consent }),
  keepAliveAdd: (folder: string) => callOrThrow<KeepAliveStatus>("keepalive_add", { folder }),
  keepAliveRemove: (folder: string) => callOrThrow<KeepAliveStatus>("keepalive_remove", { folder }),
  keepAliveDesktop: (on: boolean) => callOrThrow<KeepAliveStatus>("keepalive_desktop", { on }),
  /** Settings → Remote → Remote tasks (remote/): no transport is wired yet. */
  remoteStatus: () => call<RemoteStatus>("remote_status"),
  /** "Allow screenshots for 10 minutes": answers the end (Unix ms). */
  captureAllow: () => call<number>("capture_allow"),
  captureHideAgain: () => call<number>("capture_hide_again"),
  /** Until when screenshots are allowed (Unix ms), or 0. */
  captureStatus: () => call<number>("capture_status"),
  /** Settings → Privacy → Activity watch: until when it is on (Unix seconds), or 0. */
  activityWatchStatus: () => call<number>("activity_watch_status"),
  /** On for 7 days from now, or off; answers the new end (Unix seconds, 0 = off). */
  activityWatchSet: (on: boolean) => callOrThrow<number>("activity_watch_set", { on }),
  activityWatchReveal: () => call<void>("activity_watch_reveal"),
  remoteSet: (on: boolean, consent: boolean) => callOrThrow<RemoteStatus>("remote_set", { on, consent }),
  /** "Add cloud client": its name and signer's PUBLIC key; its new relay token comes back once. */
  remoteClientAdd: (name: string, key: string) => callOrThrow<RemoteClientAnswer>("remote_client_add", { name, key }),
  remoteClientRemove: (name: string) => callOrThrow<RemoteStatus>("remote_client_remove", { name }),
  /** "Lock now": an agent client's lease ends at once. */
  remoteLeaseLock: (name: string) => callOrThrow<RemoteStatus>("remote_lease_lock", { name }),
  /** The QR code (SVG, drawn by Rust) of an open approval's own link, by its request id. */
  remoteApprovalQr: (rid: string) => callOrThrow<string>("remote_approval_qr", { rid }),
  /** "Add agent client (public key only)": no token; the relay checks its signatures. */
  remoteAgentClientAdd: (name: string, key: string) => callOrThrow<RemoteStatus>("remote_agent_client_add", { name, key }),
  /** The commands a cloud client may send (owner 2026-11-21): set on the PC only. */
  remoteClientCommands: (name: string, commands: string[]) => callOrThrow<RemoteStatus>("remote_client_commands", { name, commands }),
  /** The Claude account a cloud client acts for; "" = none. */
  remoteClientAccount: (name: string, account: string) => callOrThrow<RemoteStatus>("remote_client_account", { name, account }),
  /** Settings → Claude Code & Agents → Accounts (accounts.rs). */
  accountsStatus: () => call<ClaudeAccountView[]>("accounts_status"),
  accountsAdd: (name: string, folder: string) => callOrThrow<ClaudeAccountView[]>("accounts_add", { name, folder }),
  accountsRemove: (name: string) => callOrThrow<ClaudeAccountView[]>("accounts_remove", { name }),
  remoteKill: (killed: boolean) => callOrThrow<RemoteStatus>("remote_kill", { killed }),
  /** The relay's address (https://name.subdomain.workers.dev); "" removes it. */
  remoteRelay: (address: string) => callOrThrow<RemoteStatus>("remote_relay", { address }),
  remoteRequireSealed: (on: boolean) => callOrThrow<RemoteStatus>("remote_require_sealed", { on }),
  remoteRunbookLimits: (perClient: number, perPc: number) => callOrThrow<RemoteStatus>("remote_runbook_limits", { perClient, perPc }),
  remotePairStart: () => callOrThrow<PairView>("remote_pair_start"),
  remotePairStatus: () => callOrThrow<PairView>("remote_pair_status"),
  remotePairConfirm: (name: string) => callOrThrow<RemoteStatus>("remote_pair_confirm", { name }),
  remotePairCancel: () => callOrThrow<PairView>("remote_pair_cancel"),
  remoteApproverRemove: (id: string) => callOrThrow<RemoteStatus>("remote_approver_remove", { id }),
  /** A new PC relay token + result key (cloud tokens are each client's own). */
  remoteSetup: () => callOrThrow<RemoteStatus>("remote_setup"),
  /** Settings → Runbooks: the folder, the runbooks and the last runs. */
  runbooksList: () => call<RunbooksView>("runbooks_list"),
  /** "Approve runbook": only the version shown (`hash`). */
  runbookApprove: (name: string, hash: string) => callOrThrow<null>("runbook_approve", { name, hash }),
  /** Runs it on a thread of its own; `runbook-progress` / `runbook-done` follow. */
  runbookRun: (name: string, hash: string, confirmed: number[], voice: boolean) => callOrThrow<null>("runbook_run", { name, hash, confirmed, voice }),
  /** A runbook asked for by voice before the page listened. */
  runbookTakeRequest: () => call<string | null>("runbook_take_request"),
  /** The last update's result, once per update (null when none is new). */
  updateNoticeTake: () => call<UpdateResult | null>("update_notice_take"),
  /** One build at a time: what runs and what waits (build_lock.rs). */
  buildWaitStatus: () => call<BuildWait>("build_wait_status"),
  /** Settings → Secrets: names and saved dates, never a value. */
  secretsList: () => call<SecretInfo[]>("secrets_list"),
  /** Adds or replaces a secret; the value goes to Rust once and never comes back. */
  secretsSave: (name: string, value: string) => callOrThrow<SecretInfo>("secrets_save", { name, value }),
  secretsDelete: (name: string) => callOrThrow<null>("secrets_delete", { name }),
  phoneKeysStatus: () => call<PhoneKeysStatus>("phone_keys_status"),
  phoneKeysSave: (user: string, token: string) => callOrThrow<PhoneKeysStatus>("phone_keys_save", { user, token }),
  phoneKeysRemove: () => callOrThrow<PhoneKeysStatus>("phone_keys_remove"),
  aiSpend: () => call<AiSpend>("ai_spend"),
  aiModels: () => call<AiModel[]>("ai_models"),
  /** The built-in apps of Settings → Writing → Apps (1d). */
  writingKnownApps: () => call<KnownApp[]>("writing_known_apps"),
  /** The built-in paused apps and sites, for Settings → Privacy (1d). */
  writingPauseBuiltins: () => call<PauseBuiltins>("writing_pause_builtins"),
  /** The Rewrite card's default tone for the field being written in (1d). */
  writingRewriteDefault: () => call<string>("writing_rewrite_default"),
  /** Each category's built-in tone: [category, tone] (1d). */
  writingToneDefaults: () => call<[string, string][]>("writing_tone_defaults"),
  /** "Check writing in [app]?" is in sight (or queued): asked today (1d). */
  writingAskShown: (exe: string) => call<void>("writing_ask_shown", { exe }),
  /** "Pick up where you left off": each repo's HANDOFF.md, newest first. */
  resumeCards: () => call<ResumeCard[]>("resume_cards"),
  /** A click on a repo's row: Claude Code opens there (the name only; Rust finds the folder). */
  resumeOpen: (repo: string) => call<boolean>("resume_open", { repo }),
  /** Its answer: "yes", "later" or "never". */
  writingAskAnswer: (exe: string, answer: string) => call<void>("writing_ask_answer", { exe, answer }),
  /** "Got it" on the Google Docs tip: it never shows again (1d retest). */
  writingDocsTipDismiss: () => call<void>("writing_docs_tip_dismiss"),
  /** The ask-first card's answer (consent.rs): "Turn on" or "Not now". */
  consentAnswer: (feature: string, on: boolean) => call<void>("consent_answer", { feature, on }),
  /** Push-to-talk's card: copies what was heard. False: the clipboard was busy. */
  voiceCopy: (text: string) => call<boolean>("voice_copy", { text }),
  /** An answer typed into Glim's question card (Decision B). False: the question closed. */
  voiceAnswer: (text: string) => call<boolean>("voice_answer", { text }),
  /** The question card closed (Cancel, Close or its clock): nothing waits for an answer. */
  voiceCancel: () => call<void>("voice_cancel"),
  // Glim learns (docs/glim-learns-plan.md §1-§2).
  voiceTryAgain: () => call<boolean>("voice_try_again"),
  voiceRoutineSave: () => call<boolean>("voice_routine_save"),
  learnList: () => call<LearnView>("learn_list"),
  learnForgetShortcut: (key: string, slot: boolean) => call<boolean>("learn_forget_shortcut", { key, slot }),
  learnForgetShortcuts: () => call<void>("learn_forget_shortcuts"),
  learnRoutineRename: (name: string, to: string) => call<string | null>("learn_routine_rename", { name, to }),
  learnRoutineDelete: (name: string) => call<boolean>("learn_routine_delete", { name }),
  // Settings → Memory (Glim learns §3).
  memoryList: () => call<Memory>("memory_list"),
  healthRead: () => call<Health>("health_read"),
  memoryDelete: (kind: "rule" | "fact", text: string) => call<boolean>("memory_delete", { kind, text }),
  memoryForgetAll: () => call<void>("memory_forget_all"),
  /** Windows' microphone privacy page (a fixed link in Rust). */
  openMicSettings: () => call<void>("open_mic_settings"),
  /** The Draft email card (1.5d): ids, indexes and a search's text only. Nothing sends. */
  draftPick: (id: number, index: number, choice: number) => call<void>("draft_pick", { id, index, choice }),
  draftChange: (id: number, index: number) => call<void>("draft_change", { id, index }),
  draftSearch: (id: number, query: string) => call<void>("draft_search", { id, query }),
  draftCreate: (id: number) => call<void>("draft_create", { id }),
  draftCancel: (id: number) => call<void>("draft_cancel", { id }),
  draftForget: (name: string) => call<void>("draft_forget", { name }),
  /** Pill ID → whether that agent's hooks reach the app (read-only, Mac #183). */
  agentHooksStatus: () => call<Record<string, boolean>>("agent_hooks_status"),
  /** Diff to show before anything is written. `install: false` previews removal. */
  hooksPreview: (install: boolean) => callOrThrow<HookPreview>("hooks_preview", { install }),
  /**
   * Writes ~/.claude/settings.json — only ever after an explicit click, and only
   * when the file still matches the preview the user looked at.
   */
  hooksApply: (install: boolean, fingerprint: string) =>
    callOrThrow<string>("hooks_apply", { install, fingerprint }),

  // ── Other agents (Gemini CLI, Codex, Cursor…) ─────────────────────────────
  agentHooksList: () => call<AgentHookStatus[]>("agent_hooks_list"),
  /** Diff to show before anything is written. `install: false` previews removal. */
  agentHooksPreview: (agent: string, install: boolean) =>
    callOrThrow<AgentHookPlan>("agent_hooks_preview", { agent, install }),
  /**
   * Writes the agent's config — only ever after an explicit click, and only when
   * it still matches the preview the user looked at. Returns the backups taken.
   */
  agentHooksApply: (agent: string, install: boolean, fingerprint: string) =>
    callOrThrow<string>("agent_hooks_apply", { agent, install, fingerprint }),
  // ── Plan usage: the status line relay, installed apart from the hooks ──────
  /** Diff of the status line change. `install: false` previews taking the relay out. */
  statusLinePreview: (install: boolean) => callOrThrow<HookPreview>("status_line_preview", { install }),
  /** Same rules as hooksApply: an explicit click, and only for the diff that was shown. */
  statusLineApply: (install: boolean, fingerprint: string) =>
    callOrThrow<string>("status_line_apply", { install, fingerprint }),

  approvalDecision: (requestId: string, decision: "allow" | "deny") =>
    call<void>("approval_decision", { requestId, decision }),
  /** "The card is up" — until this lands the relay only waits a moment. */
  approvalAck: (requestId: string) => call<void>("approval_ack", { requestId }),
  /** Answers a question Claude Code asked: question text → chosen label. */
  approvalAnswer: (requestId: string, answers: Record<string, string | string[]>) =>
    call<void>("approval_answer", { requestId, answers }),

  /** "Nobody can act on this" — Claude Code asks in the terminal right away. */
  approvalDecline: (requestId: string) => call<void>("approval_decline", { requestId }),

  // ── Chat and files ────────────────────────────────────────────────────────
  /** One chat turn with the local model server. File bytes never leave Rust. */
  chatSend: (query: string, context: ChatContext | null) =>
    callOrThrow<{ text: string }>("chat_send", { query, context }),
  chatReset: () => call<void>("chat_reset"),
  /**
   * The models a local server offers, for the picker in the chat view. Rust
   * asks the server only once it has an address.
   */
  chatModels: (provider: string) => callOrThrow<ModelInfo[]>("chat_models", { provider }),
  /** Settings → Local models → Connect: does the server answer, and with which models? */
  localConnect: (provider: "ollama" | "lmstudio", url: string) =>
    callOrThrow<LocalServer>("local_connect", { provider, url }),
  /** Copies a dropped file into the inbox. */
  ingestFile: (path: string) => callOrThrow<DroppedFile>("ingest_file", { path }),

  // ── Global shortcuts ──────────────────────────────────────────────────────
  /** How each global shortcut went when Rust last registered them. */
  shortcutsStatus: () => call<ShortcutsReport>("shortcuts_status"),
  /** Lets go of every global shortcut while Settings records a new one. */
  shortcutsSuspend: (suspended: boolean) => call<void>("shortcuts_suspend", { suspended }),

  // ── Weekly recap ──────────────────────────────────────────────────────────
  /** Turns and decisions from `since` (Unix seconds) on, plus the recap prefs. */
  recapHistory: (since: number) => call<RecapHistory>("recap_history", { since: Math.floor(since) }),
  recapPrefs: () => call<RecapPrefs>("recap_prefs"),
  recapSetEnabled: (enabled: boolean) => call<void>("recap_set_enabled", { enabled }),
  recapSetHideProjects: (hide: boolean) => call<void>("recap_set_hide_projects", { hide }),
  /** `week` is the Monday (YYYY-MM-DD) the recap opened on its own for. */
  recapMarkShown: (week: string) => call<void>("recap_mark_shown", { week }),
  recapClear: () => call<void>("recap_clear"),
  /** Writes the PNG (a data URL) into Pictures or Downloads; returns its path. */
  recapSavePng: (data: string, week: string) => callOrThrow<string>("recap_save_png", { data, week }),
  /** Opens the folder of the image saved last. */
  recapRevealSaved: () => call<void>("recap_reveal_saved"),

  // ── The character on the desktop (src-tauri/src/desktop.rs) ───────────────
  desktopInfo: () => call<DesktopInfo>("desktop_mochi_info"),
  /** Dragged out of the island: (x, y) is the pointer in island-window coordinates. */
  desktopPickUp: (x: number, y: number) => call<boolean>("desktop_mochi_pick_up", { x, y }),
  /** Linux: the pointer moved during that drag (Windows carries him from Rust). */
  desktopCarry: (x: number, y: number) => call<void>("desktop_mochi_carry", { x, y }),
  desktopCarryEnd: (x: number, y: number) => call<void>("desktop_mochi_carry_end", { x, y }),
  /** A drag started on the desktop Mochi; resolves to his top-left corner. */
  desktopDragBegin: () => call<[number, number] | null>("desktop_mochi_drag_begin"),
  /** X11: top-left corner, physical pixels. */
  desktopDragMove: (x: number, y: number) => call<void>("desktop_mochi_drag_move", { x, y }),
  desktopDragEnd: (x: number, y: number) => call<void>("desktop_mochi_drag_end", { x, y }),
  /** From the island to his spot. False: no spot on any connected display. */
  desktopFlyOut: () => call<boolean>("desktop_mochi_fly_out"),
  /** To the island, then hidden. `forget`: he lives in the island again. */
  desktopFlyHome: (forget: boolean) => call<boolean>("desktop_mochi_fly_home", { forget }),
  /** Asleep, the cursor poll stops. */
  desktopSetAsleep: (asleep: boolean) => call<void>("desktop_mochi_set_asleep", { asleep }),
};

export type ShortcutStatus =
  | "active" | "off" | "inUse" | "duplicate" | "invalid"
  | "typesCharacter" | "unsupported" | "notPorted";

export interface ShortcutsReport {
  actions: { id: string; status: ShortcutStatus; typed?: string }[];
  /** "wayland" or "no-display" when no global shortcut can be registered. */
  blocked: string | null;
  /** `<executable> --shortcut`: append an action id for a desktop shortcut. */
  command: string;
}

/** How the desktop character's window works here (platform::DesktopMode). */
export type DesktopMode = "poll" | "window" | "layer" | "off";

export interface DesktopInfo {
  mode: DesktopMode;
  /** He was on the desktop when the app last quit. */
  onDesktop: boolean;
}

/** An event for one window only (island ⇄ desktop character). Never throws. */
export async function emitToWindow(label: string, event: string, payload?: unknown) {
  if (!IS_TAURI) return;
  try {
    await emitTo(label, event, payload);
  } catch (err) {
    console.error(`[glim] emit ${event} failed`, err);
  }
}

export type ChatContext =
  | { kind: "file"; name: string; path: string }
  | { kind: "window"; appName: string; title: string; url?: string };

export interface ModelInfo {
  id: string;
  label: string;
}

export interface LocalServer {
  /** The address as it is stored. */
  url: string;
  models: string[];
  /** The address is this machine. */
  loopback: boolean;
}

export interface DroppedFile {
  name: string;
  path: string;
  size: number;
}

/** Settings → AI: whether a key is saved, and its hint ("sk-ant-…abcd"). */
/** Settings → Remote (keepalive.rs). */
export interface KeepAliveSettings {
  on: boolean;
  consented: boolean;
  folders: string[];
  desktopApp: boolean;
}

export interface KeepAliveEntry {
  id: string;
  /** "" for the desktop app. */
  folder: string;
  /** The fixed command ("" for the desktop app). */
  command: string;
  /** The Claude account it runs under ("" = the default one). */
  account?: string;
  state: "running" | "waiting" | "start-failed" | "off";
  /** Seconds since 1970: running since / next try. */
  at: number;
  lastExit: number | null;
  why: string;
  /** Its last exit asked for a login (owner 2026-12-12). */
  loginNeeded?: boolean;
  failedLastHour: number;
}

export interface KeepAliveStatus {
  settings: KeepAliveSettings;
  entries: KeepAliveEntry[];
}

/** One line of the Remote activity list: no payloads. */
export interface RemoteActivity {
  /** Seconds since 1970. */
  at: number;
  ok: boolean;
  /** The command's kind when accepted, "kill-switch", "allowed-again" or "". */
  kind: string;
  /** The rejection's code ("expired", "bad-signature" …) or "". */
  reason: string;
  id: string;
  /** The cloud client that sent it ("account-2" ...), or "". */
  client: string;
  /** The runbook a runbook task named, or "" (owner 2026-11-20). */
  runbook?: string;
  /** A lease event's summary ("lease-granted" / "lease-ended"), or "". */
  summary?: string;
}

/** One Claude account: signed in = its login file exists (never read). */
export interface ClaudeAccountView {
  name: string;
  configDir: string;
  signedIn: boolean;
  /** The cloud client acting for it ("account-1" ...). */
  client: string;
  /** Keep-alive's server for it exited asking for a login (the login file
   * can be there and expired; owner 2026-12-12). */
  loginExpired?: boolean;
}

/** One cloud client: never more of its key than the fingerprint. */
export interface RemoteClient {
  name: string;
  fingerprint: string;
  /** Seconds since 1970; 0 = from before cloud clients. */
  added: number;
  /** The commands it may send (others are refused not-allowed). */
  commands?: string[];
  /** The Claude account mapped to it, "" none (no transcript-tail, start-session, send-to-session). */
  account?: string;
  /** A token-less agent client: public key only, its relay requests signed. */
  agent?: boolean;
  /** An agent client's lease: its end (seconds since 1970), 0 = locked. */
  leaseUntil?: number;
}

/** Settings → Remote → Remote tasks: never more of the key than its fingerprint. */
export interface RemoteStatus {
  on: boolean;
  consented: boolean;
  killed: boolean;
  /** One per Claude account. */
  clients: RemoteClient[];
  /** "https://name.subdomain.workers.dev", or "". */
  relay: string;
  /** A fixed code: off, connecting, connected, reconnecting, unauthorized … */
  connection: string;
  /** The PC's result key (public, 64 hex), or "" before setup. */
  pcPublicKey: string;
  pcFingerprint: string;
  /** The PC's encryption key (public, 64 hex): cloud Glim's GLIM_PC_ENC_KEY; "" before setup. */
  pcEncKey: string;
  pcEncFingerprint: string;
  /** "Require sealed tasks" (off by default): unsealed tasks are refused as not-sealed. */
  requireSealed: boolean;
  /** Remote runbook tasks an hour, per cloud client and on this PC (set on the PC only). */
  runbooksPerHour?: number;
  runbooksPerHourPc?: number;
  /** Runbooks whose file gives them a remote level: "name (cloud)". */
  remoteRunbooks?: string[];
  /** Phone approvers (owner 2026-11-21): added and removed only here. */
  approvers?: RemoteApprover[];
  /** Every command kind, in order (the clients' checkboxes). */
  commands?: string[];
  /** The Claude accounts and the cloud client each acts for ("" none). */
  accounts?: { name: string; client: string }[];
  /** Newest first. */
  activity: RemoteActivity[];
  /** Open phone approvals, soonest to lapse first (owner 2026-11-22, no Pushover). */
  pending?: RemoteWaiting[];
}

/** One open phone approval: a paused run's step or an agent's lease request. */
export interface RemoteWaiting {
  /** The request id: what `remoteApprovalQr` takes. */
  rid: string;
  kind: "run" | "lease";
  client: string;
  runbook: string;
  step: number;
  total: number;
  stepKind: string;
  hours: number;
  code: string;
  /** When it lapses (Unix seconds). */
  expires: number;
}

export interface RemoteApprover {
  id: string;
  name: string;
  fingerprint: string;
  /** "passkey" | "security-key". */
  kind: string;
  /** A synced passkey (on every device of that Apple ID). */
  synced: boolean;
  added: number;
}

/** A phone pairing in progress (Settings → Remote → Pair a phone). */
export interface PairView {
  /** "none" | "waiting" | "ready" | "failed" | "expired". */
  state: string;
  url: string;
  /** The QR code, an SVG Rust drew. */
  qrSvg: string;
  expires: number;
  fingerprint: string;
  synced: boolean;
}

export interface RemoteClientAnswer {
  status: RemoteStatus;
  /** The new client's relay token: shown once; Glim doesn't keep it. */
  cloudToken: string;
}

/** One runbook step as Rust describes it (secret names only). */
export interface RunbookStepView {
  kind: string;
  text: string;
  ask: boolean;
  /** Asks on the phone when run remotely. */
  phone?: boolean;
}

export interface RunbookView {
  name: string;
  description: string;
  state: "approved" | "new" | "changed" | "invalid";
  error: string;
  hash: string;
  steps: RunbookStepView[];
  /** The file's [remote] level: "cloud" | "phone" | "never". */
  remote?: string;
  folders: string[];
  apps: string[];
  commands: string[];
  /** [allow] scripts (ps_script). */
  scripts?: string[];
  /** The last ps_script output: redacted, truncated; "" for none. */
  lastOutput?: string;
}

export interface RunbookRun {
  time: string;
  name: string;
  trigger: string;
  outcome: string;
  ok: boolean;
  refused: boolean;
  done: number;
  total: number;
}

export interface RunbooksView {
  folder: string;
  books: RunbookView[];
  runs: RunbookRun[];
  /** The last update's result (update_result.rs), if an updater left one. */
  update?: UpdateResult | null;
}

export interface RunbookOutcome {
  step: number;
  total: number;
  kind: string;
  ok: boolean;
  detail: string;
}

/** A saved secret as Settings sees it: never its value. */
export interface SecretInfo {
  name: string;
  /** Milliseconds since 1970. */
  savedMs: number;
}

export interface PhoneKeysStatus {
  set: boolean;
  userHint: string;
  tokenHint: string;
}

export interface AiKeyStatus {
  set: boolean;
  hint: string;
}

/** This month's Claude API spend, Glim's own estimate (ai/spend.rs). */
/** Settings → Writing → Live revisions status (writing/live_stats.rs). */
export interface LiveStatus {
  /** "08:33", or "" when nothing was shown since Glim started. */
  lastAt: string;
  lastApp: string;
  minutesAgo: number;
  /** The last hour's skips: [reason code, count], most first. */
  skipped: [string, number][];
  results: [string, number][];
}

export interface AiSpend {
  month: string;
  usd: number;
  requests: number;
  capUsd: number;
  atCap: boolean;
}

/** A model Settings offers (ai/claude.rs MODELS), $ per million tokens. */
export interface AiModel {
  id: string;
  name: string;
  inputUsdPerMtok: number;
  outputUsdPerMtok: number;
  pricesChecked: string;
}

export interface HookStatus {
  /** Glim's hooks are in at least one Claude config folder. */
  installed: boolean;
  /** Every folder has Glim's current hooks: nothing to update. */
  allUpToDate: boolean;
  /** Every Claude config folder (~/.claude, CLAUDE_CONFIG_DIR, ~/.claude*), in order. */
  folders: { settingsPath: string; installed: boolean; upToDate: boolean }[];
  /** The app's status line relay (plan usage) is the status line in settings.json. */
  planRelayInstalled: boolean;
  settingsPath: string;
  hookPath: string;
  hookReady: boolean;
}

/** One agent other than Claude Code, as agents.rs reports it. */
export interface AgentHookStatus {
  /** The `--agent` name; its pill is `agent_<id>`. */
  id: string;
  name: string;
  installed: boolean;
  /** The file (or files, one per line) the app writes. */
  path: string;
  hookReady: boolean;
  /** The island can allow or deny this agent's permission requests. */
  approvals: boolean;
  /** What to do once it is written. */
  note: string;
}

export interface AgentHookPlan {
  diff: string;
  /** Where each existing file is copied first, one per line; "" when none. */
  backup: string;
  path: string;
  fingerprint: string;
}

export interface HookPreview {
  diff: string;
  backup: string;
  settingsPath: string;
  /** Hand back to hooksApply so only the reviewed diff is ever written. */
  fingerprint: string;
}

/** Same as `call`, but surfaces the error so the UI can show what went wrong. */
async function callOrThrow<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  if (!IS_TAURI) throw new Error("not running inside Glim");
  return invoke<T>(cmd, args);
}

export type BridgeEvent =
  | { name: "cursor"; payload: { x: number; y: number } }
  | { name: "tray"; payload: string }
  | { name: "hook"; payload: Record<string, unknown> }
  | { name: "screen-changed"; payload: null }
  | { name: "placement"; payload: { dock: string; vertical: boolean } };

export interface DragDropPayload {
  type: "enter" | "over" | "drop" | "leave";
  paths?: string[];
}

interface WebView2Bridge {
  postMessageWithAdditionalObjects(message: unknown, objects: ArrayLike<unknown>): void;
}

/**
 * Files dragged onto the island. Only reaches us when the window takes the mouse.
 *
 * On Windows WebView2 takes the drop itself, as in Edge — Tauri's drop handling
 * never sees drags from the classic Explorer folder view (see
 * src-tauri/src/webview_drop.rs). Enter/over/leave come straight from the page;
 * the drop hands the File objects to Rust, which answers with their real paths
 * as a `file-drag` event. Elsewhere (Linux) Tauri's own drag events still do it.
 */
export async function onDragDrop(handler: (e: DragDropPayload) => void, enabled: () => boolean = () => true) {
  if (!IS_TAURI) return () => {};
  const webview = (window as unknown as { chrome?: { webview?: WebView2Bridge } }).chrome?.webview;
  if (!webview) {
    return getCurrentWebview().onDragDropEvent((event) => {
      handler(event.payload as DragDropPayload);
    });
  }
  const hasFiles = (e: DragEvent) => e.dataTransfer?.types.includes("Files") ?? false;
  // dragenter/dragleave fire for every element crossed; only the outermost pair counts.
  let depth = 0;

  // "File drop zone" off: the page doesn't accept the drag (no-drop cursor).
  const onEnter = (e: DragEvent) => {
    if (!hasFiles(e) || !enabled()) return;
    e.preventDefault();
    if (depth++ === 0) handler({ type: "enter" });
  };
  const onOver = (e: DragEvent) => {
    if (!hasFiles(e) || !enabled()) return;
    // Without this WebView2 refuses the drop — or navigates to the file.
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
    handler({ type: "over" });
  };
  const onLeave = (e: DragEvent) => {
    if (!hasFiles(e) || depth === 0) return;
    if (--depth === 0) handler({ type: "leave" });
  };
  const onDrop = (e: DragEvent) => {
    e.preventDefault();
    depth = 0;
    const files = e.dataTransfer?.files;
    if (!files || files.length === 0) {
      handler({ type: "drop", paths: [] });
      return;
    }
    webview.postMessageWithAdditionalObjects("coucou-file-drop", files);
  };

  window.addEventListener("dragenter", onEnter);
  window.addEventListener("dragover", onOver);
  window.addEventListener("dragleave", onLeave);
  window.addEventListener("drop", onDrop);
  const unlisten = await listen<DragDropPayload>("file-drag", (e) => handler(e.payload));
  // Rust disarmed the zone (the drag left it, ended elsewhere or was
  // cancelled): a leave, even if the page never saw one.
  const unlistenDisarm = await listen("file-drag-disarm", () => {
    if (depth === 0) return;
    depth = 0;
    handler({ type: "leave" });
  });
  return () => {
    unlistenDisarm();
    window.removeEventListener("dragenter", onEnter);
    window.removeEventListener("dragover", onOver);
    window.removeEventListener("dragleave", onLeave);
    window.removeEventListener("drop", onDrop);
    unlisten();
  };
}

export async function onEvent<T>(name: string, handler: (payload: T) => void) {
  if (!IS_TAURI) return () => {};
  return listen<T>(name, (e) => handler(e.payload));
}
