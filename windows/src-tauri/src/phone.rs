// Phone notifications (phone companion step 1, docs/phone-plan.md): a
// one-way push to the owner's phone through Pushover, behind Settings → Phone,
// off by default.
//
// What may leave the PC is decided here, not by the page: the island sends a
// kind, a pill id and a project name; the text comes from fixed templates
// (`message`), the agent's name from a fixed list (`agent_label`), and the
// project name only when Settings allows it, cleaned and cut short. Never a
// command, a file, a prompt or anything typed or captured. The templates are
// English on purpose: short, fixed, and easy to audit.
//
// The request goes through net/mod.rs's phone-only door, `net::push_request`,
// which refuses everything but api.pushover.net, and that too unless the
// setting is on (`apply_settings`); `net::request`, every other module's
// door, never reaches Pushover. The user key and app token live in
// Windows Credential Manager (`Glim/PushoverKeys`); Settings only sees a hint,
// and neither key is ever logged. The log says which kind was sent or failed,
// nothing else.

use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::ai::key::{CredentialManager, Vault};
use crate::i18n::{t, tf};
use crate::net::{self, Method, RequestBuilder, Url};
use crate::settings::Settings;

/// Pushover's message endpoint (https on 443, net::PUSH_HOST).
pub const ENDPOINT: &str = "https://api.pushover.net/1/messages.json";
/// The credential's name in Credential Manager.
pub const TARGET: &str = "Glim/PushoverKeys";
const TIMEOUT: Duration = Duration::from_secs(15);
/// At most one notification this often…
pub const MIN_GAP: Duration = Duration::from_secs(10);
/// …and this many an hour (docs/phone-plan.md §5).
pub const PER_HOUR: usize = 30;
/// The longest project name sent.
pub const MAX_PROJECT: usize = 40;
/// Pushover's user keys and app tokens: 30 letters and digits.
const KEY_LEN: usize = 30;

/// What happened. Each has its own fixed text.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Approval,
    Finished,
    UsageLimit,
    SpendLimit,
    Test,
    /// "Tell me when …" (watch.rs) fired.
    Watch,
    /// Keep-alive (keepalive.rs): 3 restarts ended within an hour.
    KeepAlive,
    /// Keep-alive (owner 2026-12-12): a server's output says its Claude
    /// account must log in again; the project argument is the account's name.
    KeepAliveLogin,
    /// The remote courier's relay line has been down 10 minutes
    /// (remote::courier::Outage), and it's back (owner 2026-11-15).
    RelayDown,
    RelayBack,
}

impl Kind {
    /// The log's word for it.
    pub fn name(self) -> &'static str {
        match self {
            Kind::Approval => "approval",
            Kind::Finished => "finished",
            Kind::UsageLimit => "usage limit",
            Kind::SpendLimit => "spend limit",
            Kind::Test => "test",
            Kind::Watch => "watch",
            Kind::KeepAlive => "keep-alive",
            Kind::KeepAliveLogin => "keep-alive login",
            Kind::RelayDown => "relay down",
            Kind::RelayBack => "relay back",
        }
    }
}

/// The agent's name for a pill: Claude Code's pill, or an agent from
/// agents.rs's list; anything else is "An agent".
pub fn agent_label(pill_id: &str) -> String {
    if pill_id == "integration_claude" {
        return "Claude Code".into();
    }
    // A watch's target, from a fixed list: never the app or the phrase.
    match pill_id {
        "watch_claude_code" => return "Claude Code".into(),
        "watch_codex" => return "Codex".into(),
        "watch_window" => return "A window you asked about".into(),
        _ => {}
    }
    pill_id
        .strip_prefix("agent_")
        .and_then(|id| crate::agents::Agent::ALL.iter().find(|a| a.id() == id))
        .map_or_else(|| "An agent".into(), |a| a.name().to_string())
}

/// The project as it may be sent: the last part of a folder name, no
/// control characters or path separators, at most MAX_PROJECT characters.
pub fn clean_project(raw: &str) -> Option<String> {
    let last = raw.trim().rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = last.chars().filter(|c| !c.is_control()).take(MAX_PROJECT).collect();
    let clean = clean.trim().to_string();
    (!clean.is_empty()).then_some(clean)
}

/// The notification's text: a fixed template, the agent, and the project
/// when there is one.
pub fn message(kind: Kind, agent: &str, project: Option<&str>) -> String {
    let who = match project {
        Some(p) => format!("{agent} in {p}"),
        None => agent.to_string(),
    };
    match kind {
        Kind::Approval => format!("{who} needs approval"),
        Kind::Finished => format!("{who} finished"),
        Kind::UsageLimit => format!("{who} hit a usage limit"),
        Kind::SpendLimit => format!("{who} hit a spend limit"),
        Kind::Test => "Test notification from Glim".into(),
        Kind::Watch => format!("{who}: what you asked Glim to watch for happened"),
        Kind::KeepAlive => format!("{who}: remote control stopped 3 times in an hour"),
        // `project` is the account's name here, never a folder.
        Kind::KeepAliveLogin => format!("{} needs a login: run claude with its config folder once", project.unwrap_or("A Claude account")),
        // Fixed texts: nothing about the tasks, the relay or the network.
        Kind::RelayDown => "Glim's remote tasks link has been down for 10 minutes".into(),
        Kind::RelayBack => "Glim's remote tasks link is back".into(),
    }
}

/// Whether Settings lets this kind through at all.
pub fn wanted(settings: &Settings, kind: Kind) -> bool {
    let p = &settings.phone;
    p.enabled
        && match kind {
            Kind::Approval => p.approval,
            Kind::Finished => p.finished,
            Kind::UsageLimit | Kind::SpendLimit => p.limit,
            Kind::Test => true,
            // Asked for by voice, each time: the master switch is enough.
            Kind::Watch => true,
            // The owner turned keep-alive on: the master switch is enough.
            Kind::KeepAlive | Kind::KeepAliveLogin => true,
            // The owner turned Remote tasks on: the master switch is enough.
            Kind::RelayDown | Kind::RelayBack => true,
        }
}

/// Settings were loaded or saved: the choke point follows the switch.
pub fn apply_settings(settings: &Settings) {
    net::set_push_allowed(settings.phone.enabled);
}

// ── Away from the PC ──────────────────────────────────────────────────────────

/// How long since the last keyboard or mouse input on this PC, in ms
/// (Settings → Phone → Only when I'm away; core/phone.ts decides). None when
/// Windows can't say, and the island then treats the owner as away.
#[cfg(windows)]
pub fn idle_ms() -> Option<u64> {
    use windows::Win32::System::SystemInformation::GetTickCount;
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};
    let mut info = LASTINPUTINFO { cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32, dwTime: 0 };
    // SAFETY: `info` is a valid LASTINPUTINFO with cbSize set.
    if !unsafe { GetLastInputInfo(&mut info) }.as_bool() {
        return None;
    }
    // Both are 32-bit tick counts that wrap after ~49.7 days.
    Some(u64::from(unsafe { GetTickCount() }.wrapping_sub(info.dwTime)))
}

#[cfg(not(windows))]
pub fn idle_ms() -> Option<u64> {
    None
}

/// The island's away / quiet-hours rules (core/phone.ts `away`,
/// `inQuietHours`), for pings Rust sends itself (watch.rs): away when the
/// check is off, Windows can't say, or no input for idle_after_min minutes;
/// never inside quiet hours (which may cross midnight; from = to: never).
pub fn away_and_awake(p: &crate::settings::PhoneSettings, idle_ms: Option<u64>, now: crate::platform::LocalTime) -> bool {
    let after_min = u64::from(p.idle_after_min.clamp(1, 60));
    let away = !p.idle_only || idle_ms.is_none_or(|ms| ms >= after_min * 60_000);
    away && !in_quiet_hours(p, now)
}

/// Settings → Phone's quiet hours, now (they may cross midnight; from = to:
/// never quiet).
pub fn in_quiet_hours(p: &crate::settings::PhoneSettings, now: crate::platform::LocalTime) -> bool {
    let minutes = |hhmm: &str| -> Option<u32> {
        let (h, m) = hhmm.trim().split_once(':')?;
        let (h, m) = (h.parse::<u32>().ok()?, m.parse::<u32>().ok()?);
        (h < 24 && m < 60).then_some(h * 60 + m)
    };
    p.quiet_hours
        && match (minutes(&p.quiet_from), minutes(&p.quiet_to)) {
            (Some(f), Some(t)) if f != t => {
                let n = now.hour * 60 + now.minute;
                if f < t { n >= f && n < t } else { n >= f || n < t }
            }
            _ => false,
        }
}

// ── Rate limit ────────────────────────────────────────────────────────────────

/// One every MIN_GAP, PER_HOUR an hour.
#[derive(Default)]
pub struct Limiter {
    sent: VecDeque<Instant>,
}

impl Limiter {
    /// True (and counted) when one may go now.
    pub fn take(&mut self, now: Instant) -> bool {
        while self.sent.front().is_some_and(|t| now.duration_since(*t) >= Duration::from_secs(3600)) {
            self.sent.pop_front();
        }
        if self.sent.back().is_some_and(|t| now.duration_since(*t) < MIN_GAP) || self.sent.len() >= PER_HOUR {
            return false;
        }
        self.sent.push_back(now);
        true
    }
}

static LIMITER: Mutex<Option<Limiter>> = Mutex::new(None);

fn take_slot() -> bool {
    LIMITER.lock().unwrap().get_or_insert_with(Limiter::default).take(Instant::now())
}

// ── Keys ──────────────────────────────────────────────────────────────────────

/// The user key and app token, as only the request may see them.
#[derive(Clone, PartialEq, Eq)]
pub struct Keys {
    user: String,
    token: String,
}

impl std::fmt::Debug for Keys {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Keys(hidden)")
    }
}

/// What Settings may know: set or not, and the last four characters of each.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KeysStatus {
    pub set: bool,
    pub user_hint: String,
    pub token_hint: String,
}

fn hint(k: &str) -> String {
    let tail: String = k.chars().rev().take(4).collect::<Vec<_>>().into_iter().rev().collect();
    format!("…{tail}")
}

fn valid(k: &str) -> bool {
    k.len() == KEY_LEN && k.chars().all(|c| c.is_ascii_alphanumeric())
}

pub fn vault() -> impl Vault {
    CredentialManager { target: TARGET }
}

/// The saved keys, if both are there.
pub fn load(vault: &dyn Vault) -> Result<Option<Keys>, String> {
    Ok(vault.read()?.and_then(|s| {
        let (user, token) = s.split_once('\n')?;
        (valid(user) && valid(token)).then(|| Keys { user: user.into(), token: token.into() })
    }))
}

pub fn status(vault: &dyn Vault) -> Result<KeysStatus, String> {
    Ok(load(vault)?.map_or_else(KeysStatus::default, |k| KeysStatus { set: true, user_hint: hint(&k.user), token_hint: hint(&k.token) }))
}

/// Saves both keys, pasted from pushover.net. A bad paste keeps what was saved.
pub fn save(vault: &dyn Vault, user: &str, token: &str) -> Result<KeysStatus, String> {
    let (user, token) = (user.trim(), token.trim());
    if !valid(user) {
        return Err(t("That doesn't look like a Pushover user key (30 letters and digits)."));
    }
    if !valid(token) {
        return Err(t("That doesn't look like a Pushover app token (30 letters and digits)."));
    }
    vault.write(&format!("{user}\n{token}"))?;
    status(vault)
}

pub fn remove(vault: &dyn Vault) -> Result<KeysStatus, String> {
    vault.delete()?;
    Ok(KeysStatus::default())
}

// ── Sending ───────────────────────────────────────────────────────────────────

/// One POST (`net::push_request` to ENDPOINT; a local fake server in tests)
/// with exactly these fields; the answer's body is only read for an error.
pub async fn send(post: RequestBuilder, keys: &Keys, text: &str) -> Result<(), String> {
    send_with(post, keys, text, None).await
}

/// `send`, with a link (Pushover's `url`; the approval page only).
pub async fn send_with(post: RequestBuilder, keys: &Keys, text: &str, url: Option<&str>) -> Result<(), String> {
    let mut body = json!({ "token": keys.token, "user": keys.user, "title": "Glim", "message": text, "priority": 0 });
    if let Some(u) = url {
        body["url"] = json!(u);
        body["url_title"] = json!("Review in Glim approvals");
    }
    let response = post
        .json(&body)
        .send()
        .await
        .map_err(|e| tf("Network error: {error}", &[("error", &e.without_url().to_string())]))?;
    let status = response.status();
    if status.is_success() {
        return Ok(());
    }
    let detail = net::read_capped(response, net::MAX_ERROR_BODY).await.map(|b| net::error_detail(&b)).unwrap_or_default();
    // Pushover's errors are a list of strings under `errors`.
    let detail = serde_json::from_str::<serde_json::Value>(&detail)
        .ok()
        .and_then(|v| v.pointer("/errors/0").and_then(|e| e.as_str()).map(str::to_string))
        .unwrap_or(detail);
    Err(tf("Pushover said {status}: {detail}", &[("status", status.as_str()), ("detail", &detail)]))
}

/// A notification from the island (or the test button): checked against
/// Settings and the rate limit, then sent. The log gets the kind and the
/// outcome only.
pub async fn notify(settings: &Settings, kind: Kind, pill_id: &str, project: &str) -> Result<(), String> {
    if !wanted(settings, kind) {
        return Err(t("Phone notifications are off."));
    }
    let Some(keys) = load(&vault())? else {
        return Err(t("Save your Pushover keys first."));
    };
    if kind != Kind::Test && !take_slot() {
        crate::log::line(format!("phone: dropped {} (rate limit)", kind.name()));
        return Ok(());
    }
    // A login ping names the account (not a project): always included.
    let project = if kind == Kind::KeepAliveLogin { clean_project(project) } else { settings.phone.include_project.then(|| clean_project(project)).flatten() };
    let text = message(kind, &agent_label(pill_id), project.as_deref());
    let endpoint = Url::parse(ENDPOINT).map_err(|e| e.to_string())?;
    let sent = match net::push_request(Method::POST, &endpoint, TIMEOUT) {
        Ok(post) => send(post, &keys, &text).await,
        Err(e) => Err(e),
    };
    match &sent {
        Ok(()) => crate::log::line(format!("phone: sent {}", kind.name())),
        Err(_) => crate::log::line(format!("phone: failed {}", kind.name())),
    }
    sent
}

/// A paused remote runbook step's approval request (owner 2026-11-21,
/// docs/remote-runbooks.md §8): the one ping whose text names a runbook, a
/// step, a cloud client and a match code (built in remote/approve.rs from
/// checked names), with a link to the approval page carrying only a request
/// id and the relay's host SEALED to the phone's key. Only while Settings →
/// Phone is on; not held back by quiet hours or idle-only (the owner asked
/// to be asked).
pub async fn send_approval(settings: &Settings, text: &str, url: &str) -> Result<(), String> {
    if !settings.phone.enabled {
        crate::log::line("phone: approval not sent (Phone is off)");
        return Err(t("Phone notifications are off."));
    }
    // Optional (owner 2026-11-21): the request is open either way; the agent
    // can forward its link (run-status, lease-request).
    if !settings.phone.remote_approvals {
        crate::log::line("phone: approval not sent (remote approvals by Pushover are off)");
        return Ok(());
    }
    let Some(keys) = load(&vault())? else {
        return Err(t("Save your Pushover keys first."));
    };
    if !url.starts_with(crate::remote::approve::PAGE_URL) || text.chars().count() > 400 {
        return Err("not an approval request".into());
    }
    let endpoint = Url::parse(ENDPOINT).map_err(|e| e.to_string())?;
    let sent = match net::push_request(Method::POST, &endpoint, TIMEOUT) {
        Ok(post) => send_with(post, &keys, text, Some(url)).await,
        Err(e) => Err(e),
    };
    crate::log::line(if sent.is_ok() { "phone: sent approval request" } else { "phone: failed approval request" });
    sent
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A watch's ping: fixed words, the target's kind from a fixed list
    /// (never the app or phrase), and the island's away / quiet rules.
    #[test]
    fn a_watch_ping_is_fixed_text_and_follows_the_away_and_quiet_rules() {
        assert_eq!(message(Kind::Watch, &agent_label("watch_claude_code"), None), "Claude Code: what you asked Glim to watch for happened");
        assert_eq!(message(Kind::Watch, &agent_label("watch_window"), None), "A window you asked about: what you asked Glim to watch for happened");
        let mut s = Settings::default();
        assert!(!wanted(&s, Kind::Watch), "off with the master switch");
        s.phone.enabled = true;
        assert!(wanted(&s, Kind::Watch));
        let at = |hour, minute| crate::platform::LocalTime { year: 2026, month: 10, day: 28, hour, minute, second: 0 };
        let mut p = s.phone.clone();
        p.idle_only = true;
        p.idle_after_min = 2;
        p.quiet_hours = false;
        assert!(!away_and_awake(&p, Some(30_000), at(12, 0)), "at the PC");
        assert!(away_and_awake(&p, Some(120_000), at(12, 0)), "away 2 min");
        assert!(away_and_awake(&p, None, at(12, 0)), "Windows can't say: away");
        p.idle_only = false;
        assert!(away_and_awake(&p, Some(0), at(12, 0)), "the check is off");
        p.quiet_hours = true;
        p.quiet_from = "22:00".into();
        p.quiet_to = "07:00".into();
        assert!(!away_and_awake(&p, None, at(23, 30)) && !away_and_awake(&p, None, at(6, 59)), "quiet across midnight");
        assert!(away_and_awake(&p, None, at(7, 0)) && away_and_awake(&p, None, at(21, 59)));
        p.quiet_to = "22:00".into();
        assert!(away_and_awake(&p, None, at(23, 0)), "from = to: never quiet");
    }

    /// The relay outage pings (owner 2026-11-15): fixed texts naming
    /// nothing, the master switch, and quiet hours on their own.
    #[test]
    fn relay_outage_pings_are_fixed_text_behind_the_switch_and_quiet_hours() {
        assert_eq!(message(Kind::RelayDown, &agent_label("integration_claude"), Some("local-companion")), "Glim's remote tasks link has been down for 10 minutes");
        assert_eq!(message(Kind::RelayBack, "x", None), "Glim's remote tasks link is back");
        let mut s = Settings::default();
        assert!(!wanted(&s, Kind::RelayDown));
        s.phone.enabled = true;
        assert!(wanted(&s, Kind::RelayDown) && wanted(&s, Kind::RelayBack));
        let at = |hour, minute| crate::platform::LocalTime { year: 2026, month: 11, day: 15, hour, minute, second: 0 };
        let mut p = s.phone.clone();
        p.quiet_hours = true;
        p.quiet_from = "21:30".into();
        p.quiet_to = "06:45".into();
        assert!(in_quiet_hours(&p, at(23, 0)) && in_quiet_hours(&p, at(6, 44)));
        assert!(!in_quiet_hours(&p, at(6, 45)) && !in_quiet_hours(&p, at(12, 0)));
        p.quiet_hours = false;
        assert!(!in_quiet_hours(&p, at(23, 0)));
    }
    use crate::ai::key::MemoryVault;
    use crate::net::tests::{serve_capture, serve_once};

    const USER: &str = "uQiRzpo4DXghDmr9QzzfQu27cmVRsG";
    const TOKEN: &str = "azGDORePK8gMaC0QOYAMyEEuzJnyUi";

    fn block_on<T>(f: impl std::future::Future<Output = T>) -> T {
        tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(f)
    }

    #[test]
    fn the_texts_are_fixed_templates() {
        let p = Some("local-companion");
        assert_eq!(message(Kind::Approval, "Claude Code", p), "Claude Code in local-companion needs approval");
        assert_eq!(message(Kind::Finished, "Claude Code", p), "Claude Code in local-companion finished");
        assert_eq!(message(Kind::UsageLimit, "Codex", p), "Codex in local-companion hit a usage limit");
        assert_eq!(message(Kind::SpendLimit, "Claude Code", None), "Claude Code hit a spend limit");
        assert_eq!(message(Kind::Approval, "Claude Code", None), "Claude Code needs approval");
        assert_eq!(message(Kind::Test, "whatever", p), "Test notification from Glim");
    }

    #[test]
    fn the_agent_comes_from_a_fixed_list() {
        assert_eq!(agent_label("integration_claude"), "Claude Code");
        assert_eq!(agent_label("agent_codex"), crate::agents::Agent::Codex.name());
        for odd in ["agent_rm -rf /", "integration_ollama", "", "Claude Code needs approval: DROP TABLE"] {
            assert_eq!(agent_label(odd), "An agent", "{odd}");
        }
    }

    #[test]
    fn only_the_folder_name_goes_cleaned_and_short() {
        assert_eq!(clean_project("local-companion").as_deref(), Some("local-companion"));
        assert_eq!(clean_project("C:\\Users\\me\\secret-client\\repo").as_deref(), Some("repo"));
        assert_eq!(clean_project("/home/a/b/proj\n").as_deref(), Some("proj"));
        assert_eq!(clean_project("a\u{0007}b").as_deref(), Some("ab"));
        assert_eq!(clean_project(&"x".repeat(100)).map(|s| s.chars().count()), Some(MAX_PROJECT));
        assert_eq!(clean_project("  "), None);
        assert_eq!(clean_project("C:\\"), None);
    }

    #[test]
    fn settings_let_each_kind_through_only_when_on() {
        let mut s = Settings::default();
        assert!(!s.phone.enabled, "off by default");
        for k in [Kind::Approval, Kind::Finished, Kind::UsageLimit, Kind::SpendLimit, Kind::Test] {
            assert!(!wanted(&s, k), "{k:?}");
        }
        s.phone.enabled = true;
        assert!(wanted(&s, Kind::Approval) && wanted(&s, Kind::Finished) && wanted(&s, Kind::UsageLimit) && wanted(&s, Kind::Test));
        s.phone.finished = false;
        s.phone.limit = false;
        assert!(!wanted(&s, Kind::Finished) && !wanted(&s, Kind::SpendLimit));
        assert!(wanted(&s, Kind::Approval));
    }

    #[test]
    fn at_most_one_every_ten_seconds_and_thirty_an_hour() {
        let mut l = Limiter::default();
        let t0 = Instant::now();
        assert!(l.take(t0));
        assert!(!l.take(t0 + Duration::from_secs(9)));
        assert!(l.take(t0 + Duration::from_secs(10)));
        let mut sent = 2;
        let mut t = t0 + Duration::from_secs(10);
        while t + Duration::from_secs(11) < t0 + Duration::from_secs(3600) {
            t += Duration::from_secs(11);
            if l.take(t) {
                sent += 1;
            }
        }
        assert_eq!(sent, PER_HOUR, "30 in the first hour");
        assert!(l.take(t0 + Duration::from_secs(3600 + 11)), "an hour on, a slot frees up");
    }

    #[test]
    fn keys_are_checked_kept_together_and_only_hinted() {
        let v = MemoryVault::default();
        assert_eq!(status(&v).unwrap(), KeysStatus::default());
        assert!(save(&v, "short", TOKEN).is_err());
        assert!(save(&v, USER, "has spaces in it 0123456789012").is_err());
        assert!(v.0.borrow().is_none(), "a bad paste saves nothing");
        let st = save(&v, &format!("  {USER} "), TOKEN).unwrap();
        assert_eq!(st, KeysStatus { set: true, user_hint: "…VRsG".into(), token_hint: "…nyUi".into() });
        let k = load(&v).unwrap().unwrap();
        assert_eq!(format!("{k:?}"), "Keys(hidden)");
        assert!(!format!("{st:?}").contains(USER) && !format!("{st:?}").contains(TOKEN));
        assert_eq!(remove(&v).unwrap(), KeysStatus::default());
        assert!(load(&v).unwrap().is_none());
    }

    #[test]
    fn the_request_carries_exactly_these_fields() {
        let (url, seen) = serve_capture("200 OK", "Content-Type: application/json\r\n", br#"{"status":1,"request":"x"}"#.to_vec());
        let keys = Keys { user: USER.into(), token: TOKEN.into() };
        let endpoint = Url::parse(&format!("{url}/1/messages.json")).unwrap();
        let post = net::request(Method::POST, &endpoint, TIMEOUT).unwrap();
        block_on(send(post, &keys, "Claude Code in local-companion needs approval")).unwrap();
        let request = String::from_utf8(seen.recv_timeout(Duration::from_secs(5)).unwrap()).unwrap();
        assert!(request.starts_with("POST /1/messages.json "), "{request}");
        let body: serde_json::Value = serde_json::from_str(request.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        assert_eq!(
            body,
            json!({ "token": TOKEN, "user": USER, "title": "Glim", "message": "Claude Code in local-companion needs approval", "priority": 0 })
        );
    }

    #[test]
    fn an_error_answer_is_pushovers_own_message() {
        let url = serve_once("400 Bad Request", "Content-Type: application/json\r\n", br#"{"user":"invalid","errors":["user identifier is invalid"],"status":0}"#.to_vec());
        let keys = Keys { user: USER.into(), token: TOKEN.into() };
        let post = net::request(Method::POST, &Url::parse(&url).unwrap(), TIMEOUT).unwrap();
        let err = block_on(send(post, &keys, "x")).unwrap_err();
        assert!(err.contains("400") && err.contains("user identifier is invalid"), "{err}");
        assert!(!err.contains(USER) && !err.contains(TOKEN));
    }

    #[cfg(windows)]
    #[test]
    fn the_idle_time_is_read_from_windows() {
        // Whatever the desktop is doing: a reading, and not a wrapped-around one.
        let ms = idle_ms().expect("GetLastInputInfo");
        assert!(ms < 1 << 32, "{ms}");
    }

    #[test]
    fn keys_and_texts_never_reach_the_log() {
        let src = include_str!("phone.rs");
        let code = &src[..src.find("#[cfg(test)]").unwrap()];
        for line in code.lines().filter(|l| l.contains("log::line")) {
            for banned in ["text", "keys", "token", "user", "project", "pill_id"] {
                assert!(!line.contains(banned), "{banned} in: {line}");
            }
        }
    }
}
